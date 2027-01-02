# Changelog

Every release of this repository is one commit; its message and the `RELEASE-OF` file name the
development revision it was built from. Releases between tagged versions are listed here only
when they change how the tool is used.

## [Unreleased]

- A replica with its own history (`vacuum`) on the new module removes what is over its retention before the copy too. Before,
  it pruned only after a successful copy, so a disk too full for the increment stayed full for ever. The snapshot the next
  increment starts from is never removed for room. When the increment still does not fit, the log says how much is missing.
  The old module is unchanged.

## [1.0.91] — 2027-01-02

- The growth guard reads a source's verdicts only when the file and its directory belong to root, no one else may write
  them and neither is a link. Before, a verdict written by another account of the source, where the permissions allowed it, could
  silence an alarm. Otherwise the alarm goes out and names the reason.
- The growth guard's alarm for a disk of a running Windows VM also gives the last start of Windows, its page files and the time of
  Defender's definitions, all rewritten after a restart. Information only: no alarm is withheld.

## [1.0.90] — 2027-01-01

- The growth guard's alarm for a disk of a running Windows VM quotes what Windows recorded about defragmentation since the
  start of the pair: each finished run with its time, and the state and last start of the `ScheduledDefrag` task. Information
  only: no alarm is withheld.

## [1.0.89] — 2027-01-01

- The growth guard takes the datasets it watches from the job list (`gen-cron.sh --job-list`), no longer from the text of
  the crontab lines. One config that cannot be read still alarms, but the others are watched now; it used to stop the
  whole guard. The target of a replica that keeps its own history is no longer watched as if it were a source.
  `growth-guard.sh --compare` is gone; the capacity guard keeps its own.

## [1.0.88] — 2026-12-31

- The daily capacity check runs at 06:30, before the 07:00 digest; it was 08:00, so a warning waited
  almost a day for its mail. A host still on the old default line is moved by the update. Any other time stays,
  and so does 08:00 when `[capacity] check_time` names it: `zfs-backup.sh settings set capacity.check_time=HH:MM --yes`.
- `delsnaps.sh` tries again, at most twice, when the source's sshd drops a read before authentication
  (`kex_exchange_identification`, MaxStartups while several jobs start in one second) and nothing was read yet. A destroy is sent once,
  as before. When the snapshots cannot be listed, the error now says what ssh or zfs said.

## [1.0.87] — 2026-12-30

- The daily capacity check now warns about a disk of a removable replica that is filling up, with the
  same threshold as for pools (90% by default). Until now such a disk was never checked: its pool is
  exported when the check runs. The numbers are those recorded when the disk was last attached.

## [1.0.86] — 2026-12-30

### A new replica module beside the old one (design A10, step R1)

- `zfs-backup.sh replica-module NAME [new|old]` chooses, for one replica, which module runs it. Nothing
  changes for a replica until this is used: the crontab stays byte for byte the same.
- Before a switch both modules are asked what they would do for this replica; any difference refuses the
  switch. Disks, bookmarks and records are shared, so going back continues from the last copy.
- On the new module the config is read when the run starts and again once the disk is attached; a
  change in between means nothing is copied. Runs exclude switches, edits and removals of such a replica;
  `edit-config` refuses to change it. On a host that has used the new module a line of the old one runs only if
  the installed config still gives exactly that line, for a replica on the old module.
- Supported: passive, recursive replicas (mirror, with or without history, and own history), fixed or
  removable. Anything else stays on the old module.
- `delsnaps.sh -B` keeps the bookmark a replica on the new module needs, whatever its age, also when a disk
  is away for a year. It reads that from the configs of the host. A disk taken off the replica's list is no longer kept.
- **Removed: pruning bookmarks on another host.** `delsnaps.sh -B` with a remote dataset fails before any
  connection, and a remote `[prune-bookmarks:user@host:...]` section (and its `ssh_flags`) is refused. Put the
  section into that host's own config.
- Before going back to a release older than this one, put such replicas back on the old module: the
  older generator does not know the field and refuses the config.
- Fixed: `run-replicas --name=NAME` (F7) did not find a replica that has its own `notify` text.

## [1.0.85] — 2026-12-30

### The job list counts the datasets of a section, not the section (REV-20261230-B50)

- `--compare` refused the list of a config with several datasets in one header, e.g.
  `[prune-bookmarks:rpool/a,rpool/b]` or `[dataset:tank/a,tank/b]`. It now counts them. Cron and the guards
  were not affected: nothing uses the list yet.
- A pull with a comma list in `src` is reported as not understood instead of as one oddly named dataset.

## [1.0.84] — 2026-12-30

### One job list from the config, for comparison only (A9 step 1a, REV-20261229-B49)

- `gen-cron.sh --job-list=FILE` writes what every transfer and retention line does as data: source,
  target, host, recursion, retention scope, a removable replica's disks. The cron block is unchanged.
- `capacity-guard.sh --compare` and `growth-guard.sh --compare` print whether the facts each guard reads
  from the job lines today equal that list. They delete nothing, send nothing and take no lock.
- FILE is written only when it is new, empty or an older list: never over the config or another file.
- Nothing uses the list to decide yet. Both guards work as in 1.0.83.

## [1.0.83] — 2026-12-29

### Replica disk: a copy skipped for want of its disk is said, F6 no longer contradicts itself (#Z20261229-1, REV-20261229-B48)

- The daily report called a replica run that found no disk a good one ("0 błędów, aktualne"). It now says
  "kopia pominięta <when>: brak dysku w serwerze", NAJNOWSZA is the last run that did copy, and the
  summary counts such runs. When it cannot tell whether the disk was there, it says "bieg <when>
  niesprawdzony: nie wiadomo, czy był dysk" instead of "aktualne". It is still not an alarm: a disk kept outside is normal, and the age and
  swap monitors watch it. The older table layout (`ZFS_DIGEST_LAYOUT=jobs`) is unchanged.
- F6 showed "disconnected" beside "copy running" while a run was importing its disk. It now reads
  "connecting the disk", and a disk imported while the list is being read counts as here.
- "The current disk in use since" showed the previous disk's date after a swap, until the monitor's next
  look. The date now belongs only to the disk in the server; without one F6 says so.

## [1.0.82] — 2026-12-27

### Growth alarm: which files changed inside a Windows VM's disk (A8)

- The alarm of the growth guard about a VM disk now estimates, for Windows: how many files are new and
  how many changed or renamed, the folders and extensions with most of them, and the largest ones.
  It works on every host that has the disk's snapshots, also when the VM runs elsewhere, and for a
  "snapshots on the source only" relationship over its own ssh.
- It is read from the changed blocks (`zfs send -i`): nothing is mounted, no device of the guest
  appears on the host, no property changes. It decides nothing, and the alarm goes out as before.
- It matches file records by their dates, so the numbers are approximate: a record can be counted twice
  (two volumes, a disk image inside the guest) or missed. Contents and removed files are not checked.
  Linux guests, BitLocker and encrypted copies without a key: no list, but a line saying why. Tried on
  an NTFS disk written by `ntfs-3g` in the lab and read once from a disk written by Windows.

## [1.0.81] — 2026-12-27

### Browsing a VM disk's snapshot no longer hands the guest's partitions to the host (A8, REV-20261227-B46)

- While a VM disk's snapshot is open in "Przeglądaj kopię", the host sees the guest's partitions of
  every snapshot of that disk. In the lab `/dev/disk/by-uuid` then pointed to the guest's partition
  instead of the host's own one with the same ID, and Debian without an LVM filter, restarted meanwhile, tried
  to start the guest's LVM. The browser now first installs `/etc/udev/rules.d/59-zfs-snapshot-shield.rules`:
  udev does not read snapshots of VM disks, nor a disk unlocked with its key in the browser. Other
  disks are not affected. The rule is loaded again before every such opening, and the file stays for
  the next restart. Tried on PVE 9.3 and Debian 13 (the restart on Debian); older PVE not yet.
- If the rule cannot be installed, or the host does not apply it, the disk is not opened and the
  window says why.
- Partition types and labels are read from the disk itself, no longer from udev's records.

## [1.0.80] — 2026-12-25

### Replicas: a second disk installs again, and a prepared disk is not erased twice (#Z20261224-1)

- **Cron's limit is 998 bytes, not 1000.** A replica whose cron line came to 999 or 1000 bytes was
  refused by `crontab` with no reason given: since 1.0.51 this could be the second disk of a rotating
  replica. Such a line now becomes the short one (`run-replicas --name=... --inner`), as longer lines
  already did. Nothing changes in the crontab of a host whose lines fit.
- The staleness monitor of a fixed replica with many sources is split over several lines, as every
  other monitor already was.
- When `crontab` refuses, its own message is shown, with the length of the command in bytes.
- **"Dodaj dysk" recognises a disk that already carries this replica's pool** and offers to add it
  without erasing. Before, a disk formatted before a failed save had to be formatted again.
- **A disk with a pool is no longer shown as empty.** Right after a format the system's device
  record can be blank or stale; `prepare-media` now takes a pool's ID only from the disk itself. A disk
  that cannot be read is called unreadable; the replica window asks separately before formatting it,
  and the command-line plan says it may hold copies.

## [1.0.79] — 2026-12-23

### Growth guard: the alarm of a file dataset says what changed (#D14, part 1)

- The alarm mail now lists, for a mounted file dataset of this host (a container, a file share), how
  many files are new, changed, removed and renamed, where most of them are, and the most frequent
  extensions of new and renamed files. A copy that rewrote one image and thousands of files turned
  into `.locked` no longer look the same in the mail.
- The list never stops, changes or silences an alarm. All lists of a run together take at most a minute;
  what could not be read is named as missing or incomplete. A VM's disk and a dataset on a remote
  source have no list.

## [1.0.78] — 2026-12-23

### Growth guard: a remote source's own verdict stops a false alarm (#A6)

- With a "snapshots on the source only" relationship, the collector alarmed on a VM disk's growth
  even when the source's guard had already proved the cause (a Windows or Edge update). It now
  reads the source's verdict first, by the rules used for replicas since 1.0.68: a proved
  cause under its cap means no mail and a log line.
- No verdict, no answer from the source, or growth over the cap: the alarm goes out as before, and
  its line says why. When the source's guard has not run since the snapshot, the pair waits one run.
- The source needs `[growth] alert = on`, or it writes no verdicts. A container or a file share is
  not asked about: as before, only an hours entry of this host can stop its alarm.
- A damaged number in the source's verdicts no longer breaks off the check (this also concerned
  replicas, since 1.0.68). Before, that dataset's alarm was lost and the datasets after it were not
  checked in that run. Now the file counts as bad, the alarm goes out and the check goes on.
- A cap or a `--min-new` with a leading zero (`0900`) is refused by `growth-known add` and skipped
  as a bad line in the file. Such a cap could break off the check or be read as another number. A
  `[growth]` number with a leading zero is now reported as a bad setting, for the same reason.

## [1.0.77] — 2026-12-22

### Capacity guard: every replica, every disk (#Z20261222-2)

- The guard recognised a replica as a transfer only when its line had one source and no `keep` or
  `vacuum`. It now also reads replicas with several sources, with `keep`/`vacuum`, with a line over cron's
  1000 bytes, and with `:` in a source name. Their sources get the same protection as any other
  transfer's: nothing from the oldest anchor bookmark up is destroyed, and a dataset without the
  anchor is left alone.
- A removable replica with `media_guids` needs the anchor of **each** listed disk
  (`med-<pool GUID>-<hash>`). Before, one disk's anchor stood for all, so the base of a disk without
  one could be destroyed. **What changes for you:** such a dataset is blocked for the guard, and the
  alert names the disk, until that disk has been back for a copy or is withdrawn from the
  replica. This includes a new disk that has had no copy yet. An old `tgt-` anchor does not
  replace a disk's own.

### Withdrawing a disk from a replica (#Z20261222-2)

`add-replica --install` that takes a disk off `media_guids` refuses while a copy of that replica is
running or its medium is still imported by such a copy, or while the operator holds the medium (`media-attach`). Before, a copy ending after
the withdrawal made the disk's anchor again, and nothing removed it. Scheduled copies of the replica are skipped
during the install, the disk's record goes with its anchors, and a copy started from an older
schedule no longer uses the withdrawn disk. Adding the disk back lifts that. A withdrawal that was
cut short, or could not remove an anchor, is finished by the next `add-replica --install` of that
replica. A record of such a withdrawal that cannot be read whole stops the command, which names the
file and what to check; nothing is changed.

Known limit: a dataset left out of a replica with `-X` still counts for the guard as one of its
sources. It never gets an anchor, so the guard destroys nothing in it.

## [1.0.76] — 2026-12-22

### Removable replicas: each disk has its own anchor bookmarks (#Z20261222-1)

Two rotating disks with the same pool name shared one `#tgt-` anchor on the source. A copy to
one disk moved it, so the other disk, back after the source's retention, was refused ("shares
no common snapshot"). Each accepted disk now has its own anchor, `med-<pool GUID>-<hash>`
(`snapget.sh`), which the default age-based bookmark prune (`tgt-`) does not match. The
capacity guard counts these anchors as the target's base, taking the oldest disk's. Removing
a disk from a replica's `media_guids` with `--install` removes that disk's anchors when the list
still names other disks; removing the replica does not. A disk that already got the refusal has no anchor: a full copy or
another disk. A disk away at the update still depends on its old `tgt-` anchor until its
first copy.

## [1.0.75] — 2026-12-21

### Growth guard: hours entries for a remote source's dataset (#M2)

- A "snapshots on the source only" relation names its source's dataset `ACCOUNT@HOST:DATASET`
  (as in `pairs.tsv`). `growth-known add ID --dataset=ACCOUNT@HOST:DATASET --hours=HH-HH --cap=`
  now accepts that name, and a hot pair of that remote dataset is checked against it, as a local
  dataset's is; no guest is asked. Before, a remote pair was never checked, and both `add` and
  `diagnose` failed on such a name ("trailing slash in name").
- `add` and `growth-known diagnose ACCOUNT@HOST:DATASET@SNAPSHOT` read the source only through a
  relation of this host's configs whose root is that dataset or, recursive, above it, with that
  relation's ssh options and host-key checking. Any other account, host or dataset is refused
  before any connection, as is a remote name with a leading dash or a quote.
- An entry for the bare name (`rpool/data/vm-106-disk-0`) still covers only this host's dataset.

## [1.0.74] — 2026-12-21

### Growth guard: a Microsoft Edge update is a known cause (#260)

- New check kind `win-dir` for the known causes (`hostscripts/growth-known.tsv`): proved when a directory matching
  an absolute guest path (wildcards `*` and `?` only) was created between the two snapshots of
  the pair, read through the QEMU guest agent like the other checks. A path with a quote, `$`,
  brackets, a backquote, `;`, `|` or no drive letter is a bad line and never reaches the guest.
- Shipped entry `edge-update`: a new version directory under
  `C:\Program Files (x86)\Microsoft\Edge*\Application\`, cap 6144 MiB, no floor of new data. The
  Edge update to 159.0.4402.72 raised false alarms on three Windows guests at once; Edge rewrites
  its files in place, so the share of new data does not tell it from encryption, and one guest
  logged no install event. Remaining risk, the owner's choice: encryption within the window of
  an Edge update and under 6144 MiB sends no alarm.

## [1.0.73] — 2026-12-21

### Freezing: one VM of a dataset left unfrozen; a false agent warning; a dropped connection retried (#P11, #D13, #P12, #M1)

- New `zfs-backup.sh quiesce-skip NAME --vm=ID[,ID...] | --none [--yes] | --show`, and the
  "VM freeze" row in the relation change (GUI). The named VMs are not frozen by that relation;
  the others are, as the tiers say. A skipped VM's disks are crash-consistent in the snapshots,
  by choice: no `_crash_` name, no exit code 8. Before, freezing could be turned off only for a
  whole tier, so one VM without a working agent (or with a slow VSS) degraded every run of a
  relation that also froze another VM.
- Config: `quiesce_skip = 106` (VM numbers) in a `[dataset:]` or `[snaponly:]` section. gen-cron
  carries it on `-q` as `,skip=106`; `snapsend.sh` and `snapget.sh` (remote source too) skip those
  guests. Every change to the relation's sections keeps each section's own list; a section
  `set-datasets` adds gets the list when all sections have the same one, and with different
  lists that change is refused. A section with `quiesce_skip` and a `-q` in its `flags` is
  refused by gen-cron, because that `-q` would still freeze the VM. A guest number must be a
  Proxmox VMID (100..999999999; leading zeros dropped, `0106` is 106); anything else is refused
  by gen-cron, by `-q ...,skip=` and by `quiesce-skip --vm=`.
- gen-cron, as a delegated account: a guest config it cannot read (`/etc/pve/qemu-server/ID.conf`,
  0640) is now reported as "not checked". Before, that VM was named as having no
  qemu-guest-agent, which was false.
- The loopback check (the first ssh to a source) retries a connection that sshd dropped before
  authentication (`kex_exchange_identification ... Connection reset by peer`, MaxStartups while
  several jobs start in one minute), at most 3 attempts. Before, that run ended with rc 1.

## [1.0.72] — 2026-12-20

### GUI and plans: small faults from the grumpy-admin test (#245-#257, #259)

- F10: a changed window language takes effect at once, and the status line names it. Before,
  it was saved without a word and the windows spoke the old language until the GUI restarted.
  A language given at start (`--lang`, `ZFS_TUI_LANG`) stays, and the line says so.
- New relation: the step title is "krok N" without a total. The total depends on later answers,
  so it grew during the wizard ("2 z 5", then "3 z 6"). New replica: the windows after "6/6"
  (custom schedule, warning, on connect, disk swap, beep) are numbered 6/6.
- The plans of settings, mail, a saved template and a new source address start on "Uruchom",
  as the plans of a relation and a replica do. The other windows keep their default.
- "Plan ODRZUCONY" closes with Enter when it fits the window. Before, it needed Tab first.
- The tree legend wraps between its marks, never inside one mark's description, in up to five
  lines (before, three).
- "zbiory danych" in one window is "datasety", as in the rest of the GUI.
- Changing a replica: the plan no longer says the history starts "today". It says each
  dataset's history runs from its own first copy, and datasets already on the disk keep theirs.
  The edited `[replica:]` section keeps its place in the config. Before, it moved to the end,
  so the list order changed, and the plan showed unchanged cron lines as removed and added.
- F6: after a replica is changed, the cursor stays on that replica.
- F3 after a full refresh (e.g. after a wizard): a relation without a monitor line says
  "sprawdzam…" until the monitor has been read again. Before, a new relation said "bez
  monitora" until then, from the list read before the wizard.
- The option "Kopia kolektora z pełną historią -- bez najstarszej migawki" is reworded as "od
  drugiej najstarszej migawki każdego datasetu (najstarsza pominięta)". The behaviour is
  unchanged.
- New replica plan, "Kiedy": the hour the program chose (e.g. "codziennie o 23:07"), not "auto".
  The English engine line with that hour is no longer repeated under the plan.
- Deleting a local snapshots-only relation: the plan says `peer=local` and "copies: none".
  Before, it said `peer=?` and advised `--destroy-copies`, though there was nothing to destroy.
- `install.sh --check` / `deploy.sh --check-only`: one held update is one problem. The line
  naming the way out is its continuation.

## [1.0.71] — 2026-12-19

### GUI: a dataset another relation covers is refused right after the tree (#242-#244)

- New relation, local copy or local snapshots: right after the datasets tree the wizard asks
  `zfs-backup.sh coverage` (new, read only). It uses the rule by which `local-backup` refuses an
  overlap. It reads the active configs of the host: the resolved one and the one each account's
  managed cron block names. A dataset that another relation covers is named with that relation,
  and the tree comes back with the selection. Before, the wizard went through all its steps, and
  the plan was refused ("would overlap coverage"). That refusal now names each section once; it
  listed one twice. If the operator then goes back, the last accepted selection returns, not
  the refused one.
- `coverage` is an advisory: a row is a found relation, and an empty answer proves nothing. It
  returns 3 for any read it could not finish: a crontab, a managed block without `# Source:`, a
  config that is missing or not a regular file or could not be read, or a non-root caller. It
  names the gap on stderr and still prints what it found.
- The window "Migawki naszej rodziny już są na źródle" of a local copy says only that no relation
  that makes those snapshots was found in the configs read. It says so only after a complete
  answer. Before, it guessed "most often pvesr".
- The replica panel's hint for a disk swap that is not watched says "Enter on the replica, then
  e". Before, it said "e", and `e` on the F6 list goes to the command line.

### `install.sh --check`: what blocks, what the install makes, what was found (REV-20261218-B35)

- The audit's last lines split its count. They list what blocks the install, count what the
  install creates or repairs by itself, and list what was found on the host and what to look
  at. Before, one number ("audit found 29 issue(s)") mixed a missing package that apt installs
  with one apt cannot fetch. The first line and the exit code are unchanged.
- Each package the host lacks is asked of apt, as the install asks:
  `apt-get install --print-uris --no-install-recommends`, plus a HEAD request per file. The
  files that cannot be fetched are named. What happens depends on the package:
  - an optional one (`mc`, `zstd`, `mail`, ...) is a degradation: the install goes on without it;
  - a required one MAY block, because the install retries with `apt-get update` and the
    main-archive version. It is never a sure BLOCK: the audit sees only today's package lists,
    and the update refreshes the live sources even when a dead one fails (review F6).

  For an end-of-life Debian release (buster) the audit names archive.debian.org and changes
  nothing. An apt source whose `InRelease` and `Release` both answer 404 is reported as found
  (`.list` files only).
- Active cron lines of the old v1.x scripts (`zfs-clone-all.sh`, `zfs-prune-snapshots.sh`,
  `zincrsend.sh`, `zfs-snapshot-all.sh`) are found in root's crontab, `/etc/crontab` and
  `/etc/cron.d`, in any directory, with a count of the `automated_*` snapshots per family. This
  runs on an install too. Before, nothing looked outside the package directory. `--move-old`
  still moves only that directory: scripts elsewhere are named, not moved.
- Proxmox leftovers: a directory in `/etc/pve/nodes` that is no node of the cluster, and an
  enabled `pvesr` job whose target is no node of the cluster. The audit reports them and
  changes nothing.

### GUI: the replica beep is Yes or No, and a new replica asks it (REV-20261218-B34)

- The beep window of a replica is a choice: "Nie", "Tak (pon-pt, 08-16)" or "Tak, w innych
  godzinach…", which then asks the hours. Before, it was a text field for `HH-HH`, "tak" or empty.
  The window no longer talks about the speaker. When the host cannot beep, the plan says so
  (`BEEP:`), and Run sets the beep up, as before.
- The new-replica wizard asks about the beep right after "Wymiana dysku". Before, only editing an
  existing replica could set it.

### GUI: the family window says what each answer does; a leaf under a skipped parent (REV-20261218-B33)

- New relation, window "Migawki naszej rodziny już są na źródle": the answers name their effect.
  "Przejmij" goes on making the same snapshots and prunes the old ones by retention. "Tylko
  kopiuj" (a copy) creates and deletes nothing on the source. "Osobna rodzina obok" (snapshots on
  a remote host) leaves the other family alone. The old words ("resztki", "przyjmuję") read the
  other way round.
- A local relation that only makes snapshots (no copy) now asks too when the source already has
  snapshots of our family. It has one answer, take over, and the plan says so (`PRZEJĘTE`).
  Before, the old snapshots went into its retention without a word.
- The dataset tree (new relation and Edit relation) selects a dataset under a skipped parent on
  its own; the parent stays skipped. Before, it refused ("Zaznacz najpierw ..."), and selecting
  the parent put snapshots on empty parents. Such a relation reopened in Edit relation keeps
  that dataset; before, an unchanged save dropped it.
- The tree marks a dataset that is not selected itself, but has something selected below it, with
  `[.]`. `[-]` now means only a selected dataset with part of its children, or with the current
  ones only. Before, both showed `[-]`. The legends of the copy, snapshot and restore windows
  name `[.]`.
- Selecting a skipped parent again keeps a dataset that was selected on its own deeper down,
  under another skipped dataset. Before, that dataset was silently dropped from the relation
  (review F4).

## [1.0.70] — 2026-12-18

### `growth-known diagnose` on a pair over 2 GiB (REV-20261218-B32)

- `diagnose` stopped with `syntax error: invalid arithmetic operator` when the largest pair of
  the last 8 days was over 2^31 bytes: mawk prints such a number as `5.71401e+09`. The run then
  went on as a `--plan` run of the guard and printed "Brak naszych datasetów". The number is now
  printed whole, and a verb that fails ends there with an error code.

## [1.0.69] — 2026-12-17

### Growth guard: a window of hours for one dataset, `$` in an event provider (REV-20261217-B31)

- `zfs-backup.sh growth-known add ID --dataset=DATASET --hours=HH-HH --cap=MiB --why=TEXT`
  adds a local entry for one dataset of this host, of any kind: a container, a Linux VM. A pair
  of that dataset lying wholly inside those hours of one local day, under the cap, is a known
  cause: no mail, a log line. Outside the hours or over the cap the pair alarms as before. No
  guest is asked. The entry stays on the host. There is nothing to report, and the same line in
  `hostscripts/growth-known.tsv` is refused as bad. The hours are checked to the second. The
  entry always ends: a local line without an expiry is bad, and the alarm names it.
- `--event` accepts `$` in the provider: a named SQL Server instance logs as
  `MSSQL$<instance>`. A quote stays refused.
- `growth-known diagnose` printed each number twice, glued (`5449 MiB5714013792`, `7%7`); it
  prints it once. It also shows the largest pair of the dataset in the last 8 days, for the cap,
  and judges the hours entries of a dataset that is no VM disk.

## [1.0.68] — 2026-12-16

### A replica of a Windows VM disk is judged by its source (REV-20261216-B30)

- With `[growth] alert = on`, the growth guard on every host judges the disks of its own
  running Windows VMs. It does this with or without a config. A pull source has no config, and
  its guard judged nothing before.
- The verdicts go to `/var/lib/zfs-growth-verdicts/verdicts.tsv` and send no alarm mail. A
  failure to judge goes into the guard's error mail. A verdict is `small`, `known:<id>` (with
  its cap) or `none`.
- A collector that sees a hot pair on the replica of such a disk reads those verdicts with the new
  verb `zfs-backup.sh growth-verdicts`. It goes through the relationship's own account and key,
  with no root on the source.
- No mail goes out when every source pair inside the collector's pair is `small` or `known`, at
  least one is `known`, the growth here is under the least cap, and the share of new data here
  is at least the largest `min_new_pct`.
- If the source has no verdict yet and has not run since the snapshot, the pair waits one run,
  and only while that snapshot is under 2 days old; other waiting pairs never cut the wait short
  or renew it. A verdicts file with two lines for one snapshot is rejected, and a source keeps its
  earlier verdicts only from a file root alone could have written.
  Otherwise the alarm goes out and names the reason.
- `deploy.sh --uninstall` removes the new directory.

### Windows Update proves a known cause only with a KB install (REV-20261216-B29)

- A new check `win-update-kb` counts the guest's Windows Update installs (event 19) whose title
  names a KB number, minus the services and KBs listed in the file. The KB number is the same in
  every language.
- The shipped `win-update` now uses it. It leaves out Store app updates (one service) and the
  frequent small updates: Defender definitions KB2267602, the removal tool KB890830 and the
  Defender platform KB4052623. Before, any event 19/43/44 counted.
- On a measured Windows 11 guest, Store and definitions came several times a day; the OS
  updates (once a month) came from a service other than Windows Update's own.
- A Store app update no longer silences an alarm on its own.

## [1.0.67] — 2026-12-16

### The growth guard checks known causes before it alarms (REV-20261216-B28)

- `hostscripts/growth-known.tsv` lists known causes of false alarms. It ships with the package
  and is changed by a release. The first entry is Windows Update (events 19/43/44), with a cap of
  4096 MiB and at least 40% new data in the increment: on a Windows 11 guest these events come
  several times a day (Store apps, Defender definitions), so alone they prove nothing.
- A suspicious increment on a local zvol that is a disk of a Windows VM running on the host
  (checked with `qm config` and `pvesm path`): the guard reads
  the guest's event log for the two snapshots' window through the QEMU agent (`qm guest exec`).
  If a cause is proved and the increment is under its cap, no mail is sent; a log line and
  `/var/lib/zfs-snapshot-all/growth-guard/known` record it. Otherwise the alarm goes out as
  before, and says what was checked. A replica on a collector and a remote entry are not
  checked yet. The guest's answer counts only as one complete JSON document from a command
  that ended with code 0, read by `python3`; any other answer, or no `python3`, keeps the alarm.
- `zfs-backup.sh growth-known list | add | remove | diagnose`. `add` takes effect on this host at once
  (`/etc/zfs-snapshot-all/growth-known.local.tsv`) and prints the line to report for the
  repository file. `remove` takes only local entries. `diagnose` shows a pair's window, each
  cause's verdict and the guest's events, and changes nothing.
- A known cause may name the least share of new data in the increment (`--min-new`, the 6th
  column). A local entry expires (`--expires`, by default 30 days).
- The growth guard keeps the features of each judged pair of at least `min_mib` in
  `/var/lib/zfs-snapshot-all/growth-guard/pairs.tsv`, to build signatures later. Nothing reads
  them yet.

### The Runs tab of a replica names the disk of each run (REV-20261216-B27)

- The media gate logs `medium '<pool>' for '<label>': disk ID <guid> accepted` when attach
  accepts a disk. `job-stats --json --runs` adds `disk` to each run: the ID from that line when
  it falls inside the run (empty otherwise; a run with no disk, and runs logged before this
  version, have none).
- F6, Przebiegi / Runs: a new Dysk / Disk column, with the disk named as in the replica's disk list
  (model and the last 4 characters of the serial; `disk …NNNN` with no record; `-` with no ID).

## [1.0.66] — 2026-12-16

### Each disk of a removable replica has its own record (REV-20261216-B26)

- The media gate keeps one record per disk, `<label>.disk.<guid>` in its state directory
  (`key=value`). Attach writes `seen`, `model` and `serial` for a disk the checks accepted.
  A recorded copy, and a skip because the disk is already current, write `current`. Detach writes
  `size` and `alloc` when `zpool list` answers, and `newest` (the newest snapshot) only when this
  run's tree reading succeeded. A record that cannot be written is a `note:` line; the gate's result does not change.
  `forget` removes the records with the replica.
- `list-replicas --json` adds `here_guid` (the ID of the disk in the slot: the imported pool's,
  or the import scan's) and `disks` (one object per disk in the order of `media_guids`, from the
  records). A disk with no `current` yet that `.synced` names gets the `.current` time as its copy.
- F6: the Dysk / Disk column names the disk in the slot (model, then the last 4 characters of the
  serial). Wykonana / Done is the copy on THAT disk ("brak na tym dysku" / "none on this disk"
  when it has none). With no disk in the slot it is the newest copy on any disk, with that disk's
  name. The Nośnik / Replica disk line uses the same date. The replica details list each disk
  under Dyski / Disks with ► at the one in the slot.
- Review fixes: a disk whose allocation is unknown shows `zajęte ? z …` / `used ? of …`, not
  0%. A backslash in a disk's model or serial no longer breaks the `list-replicas --json`
  output with mawk (Debian's default awk).

### Adding and removing a replica disk from the replica window (REV-20261216-B25)

- F6 replica window: `e edycja` / `e edit` (was "e zmienia replikę"); for a removable replica
  `a` adds a disk and `u` removes one (only with two disks or more). The key runs that one
  action and then the plan. They were two levels down: change → Nośnik → removable.
- The change card is titled `Edycja: NAZWA` / `Edit: NAME` and lists `Dodaj dysk` and `Usuń dysk`
  at the first level (under the line). The Nośnik step keeps them.
- Disk swap, when not watched, says what watching gives and where to turn it on.
- Adding a disk: the list of disks to format names a disk already recorded in this replica
  (`UWAGA: dysk TEJ repliki, kasuje jej kopie; ID …` / `WARNING: a disk of THIS replica, erases
  its copies; ID …`) instead of only "has pool". The format plan
  says `THIS disk holds pool 'X' (ID …)` for the selected disk, and "another disk with a pool
  'X' is in the slot" only for another disk (with its ID); before, it said "another disk" also
  about the selected one. `prepare-media --list` has a 6th column: the pool ID on the disk.

### A replica run without its disk is "no disk", not OK (REV-20261216-B24)

- `job-stats --runs`: a replica copy run whose media gate wrote `SKIPPED: medium ... is not here`
  ends rc 0 by design; it now gets rc `-4` and the gate's line as its text. Matched by replica
  name and time, so another job or another replica's line in between does not mark it.
- F6/F2: such a run reads `brak dysku` / `no disk` in Runs, in the F6 list's Last run column and
  in Health; Health adds `Ostatnia kopia` / `Last copy`, the end of the newest rc 0 run in the
  runs window. It is not a failure and not an alarm.
- F6 lower tab [Runs]: a running run shows Time (how long it has run) and Sent (how much has
  arrived, and the rate when the engine reports one), as F2 does. It showed `-` and `-`.
- The mail digest still counts such a run as a run with rc 0 (its twin text is unchanged).

## [1.0.65] — 2026-12-15

### How much space a copy takes (REV-20261215-B23)

- F4 Kopie: the copy panel has a `Zajętość` row with the size of the copy and the ZFS split
  (`dane` + `migawki`, and `podrzędne` and `rezerwacja` when non-zero). Below it, `Cała relacja`
  (or `Kopie na nośniku` for a replica) sums the group's datasets without counting a child twice.
  A value ZFS did not give is said as not read, never 0.
- F4 Przeglądaj: the dataset tree shows each dataset's size (it showed none). The facts line
  `Użyte` adds how much of that is snapshots.
- `zfs-tree --json` carries `used`, `used_ds`, `used_snap`, `used_child` and `used_refres`
  (bytes, or null).
- The GUI label for bytes sent by runs is `Przesłane` (EN `Sent`), not `Dane`, in F2, F3 and F6,
  so it is not taken for space used.

## [1.0.64] — 2026-12-15

### The installer says what a production host lacks: beep, mail route, guest agent (REV-20261215-B22)

- `add-replica` with `rotate_beep` on a host that cannot beep: the plan says what is missing and
  `--install` runs `deploy.sh --enable-beep --yes`; when that fails the replica stays installed and
  the verb ends with rc 1. New read-only `deploy.sh --beep-status`: it reads the card's mixer as it
  is now (muted or unreadable = not set up) and a saved mixer of another card, which
  `--enable-beep` refuses to touch; `add-replica` reads it again after the set-up.
- An edit of an installed replica keeps `source` and `dst` when the call does not give them
  (`add-replica NAME --schedule=...` was refused for want of `--source`).
- `deploy.sh` checks the mail route at every run: with no relay and port 25 of the recipient's mail
  server not answering it says MAIL WILL NOT LEAVE THIS HOST (a counted problem). A new relay
  (`mail set`, `--smtp-relay`) first resends the mails waiting on the old route (`postqueue -f`).
- `gen-cron.sh` names at render the VMs under a freezing local source whose config has no agent
  enabled; the run could not freeze them (a `_crash_` snapshot, rc 8; with `,strict` none).
- The replica window, after a disk is prepared in the slot, says the copy starts at its scheduled
  time and the run on insert (if enabled) works from the next insertion.

### The run statistics show alarms sent at once; a passive source is aged on its copy (REV-20261215-B21)

- With `errors = immediate` (or `warnings = immediate`) a finding was mailed at once and never
  queued, so the run statistics ("Zdarzenia z okresu") showed the warnings before a CRITICAL and
  not the CRITICAL itself. It is now queued in both modes; the mode decides only when the mail goes
  (the repeat cooldown of alerts still limits their mails).
- A relation tier's monitor read the source and the copy and took the worse; a `passive = yes`
  source keeps only what others leave there (pvesr, a short source retention) and raised CRITICAL
  while the copy was complete. Such a source is now left out of the monitor when the relation's
  copy (`[prune:]`) monitors that tier; without a monitored copy it stays monitored.

### The copy that waits for the scrub of its disk says so (REV-20261214-B20)

- After a good copy the export of the medium still waits for the scrub to end (#191, unchanged); while
  it waits, the job's log gets one line at once, and `zfs-media-gate.sh status`, the age monitor
  and F6 say "the copy ended HH:MM; the disk is being scrubbed (NN% done) -- DO NOT UNPLUG" (F6:
  "kopia gotowa ..., trwa scrub dysku -- NIE ODŁĄCZAJ"). With the disk imported the age monitor shows
  a scrub running or paused on that disk; an error or a failure of the last scrub stays a WARNING
  while a new one runs. New gate verb `scrubwait` (read-only; used by `list-replicas`:
  `scrub_wait_since`, `scrub_wait_pct`).
- A scrub started by `scrub-media` (no copy) says "a scrub of this disk without a copy" in `status`
  and the age monitor, which no longer calls it "a copy is running"; F6 shows no "kopia gotowa" for
  it. A wait record with no GUID, of another disk, or whose waiter is gone is not read.

### alsa-utils installed when a security update cannot be fetched (REV-20261214-B19)

- `deploy.sh --enable-beep --yes`: when `apt-get install alsa-utils` fails (seen on Debian 11: the security
  archive answered 404 for `libatopology2`), it refreshes the package lists and tries again, then installs
  from the release's own packages (`-t <VERSION_CODENAME>` from `/etc/os-release`) with a warning; without a
  codename it refuses as before.

## [1.0.63] — 2026-12-14

### The beep also through the sound card (REV-20261214-B17)

- On an HP EliteDesk (a production host) the PC speaker's BEL was silent while a tone through the audio codec
  was loud. The rotation monitor now beeps both ways a host has: a sound card whose codec drives an
  internal speaker plays three 0.3 s tones of 1 kHz (`aplay`), and the PC speaker gets its BEL. The
  mail line says which: "beep sent (sound card, PC speaker)", "beep FAILED (...)", or "no beep: no
  speaker on this host".
- `deploy.sh --enable-beep` (plan; `--yes`): for such a sound card installs `alsa-utils` when missing, saves the
  mixer once (`/etc/zfs-snapshot-all/beep-mixer-before.state`), sets Master and Speaker to 100%
  unmuted, stores it for the boot and plays the beep once; `--disable-beep` restores the saved mixer to the card it came from and keeps the save (rc != 0) if
  restoring or storing it fails; every refusal comes before the first change.

## [1.0.62] — 2026-12-14

### The replica disk left in the server beeps (rotate_beep, REV-20261214-B16)

- New replica field `rotate_beep = yes|HH-HH|no` (`add-replica --rotate-beep`, GUI F6 "Pisk przy dysku" /
  "Disk beep", also shown in the replica panel under "Disk swap"), with `rotate_every`: while the disk is not swapped in time, the rotation monitor also
  beeps the PC speaker at every run (a quarter of an hour by default), Monday to Friday within the hours
  (`yes` = 08-16). The mail stays the alarm; its line says "beep sent", that the host has no speaker,
  or "beep FAILED".
- `deploy.sh --enable-beep` (plan; `--yes` to do it) loads the speaker module `pcspkr` (blacklisted on
  Proxmox VE 9, measured on the lab) now and at every boot (`/etc/modules-load.d/zfs-snapshot-all-beep.conf`);
  `--disable-beep` undoes it; `--uninstall` removes that file when it is ours.

## [1.0.61] — 2026-12-14

### A failed look for the replica disk is not "no disk" (rotate_every, REV-20261214-B15)

- The swap monitor read any failed `zpool` call as "no disk of this replica in the server"; two
  such looks counted a single disk as taken out, so the next look counted as a swap. Now a
  `zpool list` error other than "no such pool", a scan that fails or says neither pools nor "no
  pools available to import", and a `--dir` that does not exist (ZFS 2.4.4 reports it as "no pools
  available", measured), and an imported pool whose guid cannot be read, are UNKNOWN (rc 3), and
  the rotation record is left as it was.

### Crontabs are compared after the update to 1.0.60 too; the replica plan shows removed cron lines (REV-20261213-B14)

- The update to 1.0.60 was applied by 1.0.59's updater, which has no crontab comparison, so no
  crontab was compared until the next release. The hourly update now compares once whenever no
  comparison is recorded for the current release (`cron-refresh-rev` in the update state directory),
  so a host that comes to this release from 1.0.59 or older (an update held back, say) compares at
  the first hourly run after it; a host at 1.0.60 compares when this release is applied.
- F6, replica plan: "Zadanie w cronie" lists lines that go (`-`, e.g. the swap monitor after
  "Wymiana dysku" is cleared) as well as those that come (`+`).

## [1.0.60] — 2026-12-12

### A replica's disk that is not swapped is reported (1.1, owner 2026-12-12)

- New replica setting `rotate_every` (CLI `add-replica --rotate-every=7d`, GUI F6 "Disk swap"): the
  disk must be swapped at least this often, or the monitor mails "disk not swapped". With several disks
  a swap is a different disk; with one, taking it out and putting it back. The age monitor alone did
  not see a disk copied every night and never taken out of the server.
- `zfs-media-gate.sh status` says "in the slot but not imported" for a disk left in the server after
  its run (it said "away").
- An edit of a replica with `first_copy = second-oldest` (GUI: "Collector copy with full history") was
  refused ("first_copy is not a replica field"); the field is read and kept now.
- `restore --from-copy` is in the general `--help`.

### Crontabs follow a release (1.1, owner 2026-12-10)

- After every applied release the hourly self-update runs `zfs-backup.sh cron-refresh --yes`: each
  account's managed cron block is compared with what the release renders from the same config, as
  that account. The same jobs (every word of the command but the engines' checkout path: datasets and
  endpoints in order, accounts included) at another time or with a `-X` pattern quoted differently are rewritten by gen-cron --install as that account under the config's commit lock (the config file itself is not replaced; any failure puts the crontab back); any other difference (jobs added,
  removed or with other arguments) changes nothing and send one alarm mail listing them (once per distinct alarm); an account whose checkout stays behind the release for over a day is an alarm too, and the whole comparison is bounded at 30 minutes (one stopped there is not retried hourly; the next release compares again). Until now an installed block kept
  the old form until a relation was edited (a lab collector still ran `-X ^.../photos$`, the form
  before #225's quoting). Configs are never touched. `cron-refresh` without `--yes` only shows it.

### Mail is set up and watched from the GUI: F10 -> Mail (1.1, owner 2026-12-07, #181)

- A Mail window (F10, item "Mail: recipient, sender, relay server, test mail"; CLI `zfs-backup.sh mail`): recipient, sender, the relay server of
  your mail provider and its account with a password box. Save shows the plan; Run saves the postfix
  files first, puts them back on any failure, and sends a test mail whose result from the postfix log
  is shown: delivered, refused with the server's reason and what to change, or waiting. Until now a
  relay needed `deploy.sh --smtp-relay` on a terminal.
- A red "MAIL IS NOT GETTING OUT (F10)" (Polish: "POCZTA NIE WYCHODZI") on the GUI's top bar when a mail was refused since the last one
  that got out (24 h) or waits in the queue over an hour (`zfs-backup.sh mail health`). A queue that
  cannot be read, or a host where neither postfix's journal nor the mail log can be read, is
  "cannot tell" (rc 3), never "fine".
- A change of recipient and relay is one step: the password, postfix and the relay's port are
  checked before anything is written, the recipient is written last, and any failure puts the
  postfix files back, so a refused relay never leaves alerts going to a new address.
- `deploy.sh`'s mail checks and `--smtp-relay` moved to `lib-mail.sh`, shared with the window;
  unchanged for `deploy.sh`. A relay switched off (`relay=-`) also puts TLS back to opportunistic.

## [1.0.59] — 2026-12-12

### A replica "with full history" is complete after its first run (#D11, REV-20261212-B09)

- A replica with `first_copy = second-oldest` (GUI: "Collector copy with full history") copied
  only each dataset's second-oldest snapshot on its first run and left the rest for the next run,
  while its status already said OK. The same run now makes a second pass with `-I` up to the
  newest snapshot, so the medium ends the job current. A failed second pass fails the job.
- `first_copy = second-oldest` is refused together with `history = newest` (or `keep` without
  `history`), and the engine refuses `--first-copy=second-oldest` with `-i` or `-f`: either would
  have ended without the history it promises.

### Short source retention and passive relationships vs the GUI (#D10, REV-20261211-B08)

- `set-tiers --keep=N` on a tier holding an age in another unit (yearly `-h768` under the short
  source retention) made it `-h1`: the yearly tier pruned after an hour. Refused now, naming
  `--retain=-Y1` (count) and `--retain=-h1` (age); the tier's own unit (`-w4` -> `-w6`) is unchanged.
- Change relationship: under the short source retention, Schedule -> Set manually no longer opens the
  count table (it says N h and how to return to counts); changing N is refused when a dataset of
  the relationship has no archive, by name. The new-relationship plan names each such dataset.
- A passive relationship has no source retention: no "Retencja źródła" row or window in the GUI,
  and `set-tiers` refuses source-side ops.

## [1.0.58] — 2026-12-10

### Documentation and the interactive tutorial brought to 1.0.57

No code change. `docs/pl` and `docs/en` describe the commands and behaviour added since 1.0.26,
use the English GUI labels in English, and correct statements that no longer held (the hourly
update is `update-control.sh --self-update`; `migrate-profile` is `edit-relation --profile`;
a full-subtree relation takes new datasets by itself). The tutorial (`docs/tutorial/index.html`)
shows screens recorded on 1.0.57, including the "snapshots of our family" step of the backup,
mirror and remote-snapshots wizards.

## [1.0.57] — 2026-12-10

### Copies on a replica's medium that no source feeds any more (REV-20261210-B07)

- **Named, never removed by a run** (#D8). A replica copies `<source>` to `<dst>/<source>`.
  When a source left the replica, or a dataset left the source, its copy stayed on the medium
  and nothing refreshed or named it (565G on one medium). `list-replicas`, the replica panel
  on F6 ("Bez źródła") and the daily report now list such copies with their size and newest
  snapshot. A removable medium is read at every detach that exports it (the gate writes `<label>.tree`), so
  the list exists when the disk is out, and says which reading it comes from.
- **The plan of a replica edit says what stays.** For each source an edit drops while keeping
  the target, the plan says its copy stays on the medium, with its size when the medium is
  connected.
- **`replica-orphans NAME`** lists those copies (name, size, newest snapshot; from the medium,
  or from its last reading when it is not connected). It only lists: nothing in the package
  removes them. Check each copy and remove it by hand (`zfs destroy -r`) when it is not needed.
  `--yes` is refused and changes nothing (Owner 2026-12-10; REV-20261210-B07).

### The replica run log names the disk (REV-20261210-B06)

- **Which disk took the copy** (#R1). With two disks in rotation the run log did not say which
  one was in the slot. It now has two lines, one after the import (`medium in '<pool>': ...`)
  and one before the export (`exporting the medium in '<pool>': ...`). Both give the pool GUID
  and, where the system reports them, the disk model, serial and device path. The
  `exported '<pool>' -- the disk can be unplugged.` line is unchanged. The alert digest treats
  the new lines as reports, never as the cause of a failed run.

## [1.0.56] — 2026-12-10

### A relationship record keeps one line per field (REV-20261210-B04)

- **Records no longer grow with every activation** (#231). Most writers appended the changed
  fields to the old record, so a relationship record repeated `STATE`, `ACTIVATED_AT`,
  `MANAGED_DATASETS` and others once per activation (135 lines after 13 activations on one
  host). Every write now keeps only the last line of each field, which is the value every reader
  already took; a record is compacted the next time it is written. No value changes. A record
  with a line the reader refuses is written as it is, and still refused.

## [1.0.55] — 2026-12-10

### A failed self-update apply is retried; a clearer activate-client --plan refusal (REV-20261210-B02)

- **A self-update whose `deploy.sh` failed is applied again at the next hourly run** (#228). The
  checkout moved, the apply failed (on lab .96 the delegated account's pull hit a full disk), and
  every later run said "already at ... nothing to update", so the account stayed on the old
  release. `update-control.sh` now records the revision the host was applied at
  (`applied-revision` in its state directory) and applies again until it matches. A host without
  that record yet re-applies once. `no-auto-apply` still means "track, do not apply".
- **`activate-client NAME --plan` on a relationship with a copy names `--plan`** (#227). It used to
  refuse with "--profile/--source-profile change an installed relationship", options nobody had
  given; now it points at `edit-relation NAME --profile=NAME --plan`.

## [1.0.54] — 2026-12-10

### ssh failures named as such, spread remote monitors (REV-20261209-B04)

- **A peer that cannot be reached, or shows a wrong host key, is reported as a connection failure.**
  The loopback check (machine-id) ran first and reported a failed read of the id, with no word of
  the connection. Now it says "CONNECTION-level failure" and quotes ssh's own reason (#220, #222).
- **The age monitors of one remote peer no longer start in the same second.** 15 of them hit the
  source's sshd at once, it throttled (MaxStartups) and some ended as UNKNOWN "could not reach".
  A remote `*/15` monitor now takes the next minute of its window per peer: `*/15`, `1-59/15`,
  `2-59/15`... The cadence is the same (#224).
- **A relationship with an excluded child, installed before 2026-12-05, can be re-activated again.**
  The generator now writes `-X "^pool/ds\$"` where an old crontab has `-X ^pool/ds$`; the install
  guard took that for a deleted job and refused (#225).
- test/snapsend: the four resume cases clean up their data; left in place, they filled the suite pool (#221).

### activate-client on a local relationship (REV-20261209-B05)

- `activate-client NAME` on a local relationship (local-backup) stopped with
  `PEER_HOST: unbound variable`. It now says that the relationship is local and names the commands
  that change one: edit-relation, set-tiers, add-source/remove-source, edit-config (#226).

### The wizard warns about another package version on the source (REV-20261209-B06)

- **New relation, source check (step 3):** when the package on the source is another version than the collector's,
  the window says so, shows both commits and the command that updates the source
  (`update-control.sh --self-update`). Next goes on as before; it is a warning, not a block.
  `check-source --json` gains `package.release_of`, `package.same_as_collector` and `collector` (#95).

## [1.0.53] — 2026-12-09

### Faster plans, custom vacuum numbers, installer fixes (lab pass 2026-12-09)

- **Plans are faster.** gen-cron renders a config without a subshell per line (5.4 s to 3.0 s on a
  300-line config, the same output), and one command renders the same config once instead of up to
  three times. An edit-relation plan on the lab collector went from 34 s to 10 s.
- **Refreshing a relation from its own template no longer adds a blank line** to the config on every
  refresh (local and remote relations).
- **Vacuum: custom numbers.** The replica window's vacuum offers, next to the three variants, custom
  daily, weekly and monthly numbers; 0 = that family is not copied. Hourly and yearly are not copied,
  as with the variants.
- **A hand-written `-X` pattern of a replica survives an edit in the window.** It was dropped, and the
  edit's `add-replica --replace` went out without it.
- **A relation without copies is not described in copy words** on F3 and in its template window.
- **prepare-media --list** leaves out 0-byte disks (a card reader without a card); the window warns
  that a disk holding a file system will be erased.
- **install.sh**, when installing git fails, runs `apt-get update` and tries once more; `install.sh --check`
  hints name `install.sh` without `--check`. **deploy.sh** numbers its phases in the order they run,
  and leaves the account's alert scripts alone when they are already the same.

## [1.0.52] — 2026-12-09

### Attaching a replica medium from the menu; local add-source grants; scrub and copy logs (REV-20261209-B02)

- **The operator can attach a replica's medium and hold it.** `zfs-backup.sh media-attach NAME --yes`
  (GUI: F6 Replica, F9) imports the medium's pool -- only a disk of that replica when its disks are named by GUID -- and loads the key
  of an encrypted medium from its file on this host. Until `media-detach NAME --yes` (F9 again), the
  replica's scheduled copy skips its run: it copies nothing and exports nothing, so a restore or a
  browse is never pulled from under the operator. F6 shows "held by operator"; the age monitor
  alerts, as for any medium left without copies past its threshold. `media-attach` refuses while a copy is running.
  `media-detach` exports only a pool `media-attach` imported, and ends the hold only once the pool is
  put away: when the export fails, a copy holds the pool, or the pool was imported by hand before, the
  hold stays (a pool imported by hand is exported by hand, then `media-detach` again). A second
  `media-attach` keeps the first hold, and a failed one ends only a hold it made itself, never while
  the pool is imported. Operator attach and detach of one replica run one at a time.
  The "Restore from disk" window offers to attach a replica medium that is in the slot with its pool
  not imported, and asks at the end whether to detach it. Before, a restore from a replica needed
  `zpool import` typed outside the package, and the next scheduled copy wrote to that pool.
- **A local add-source grants the delegated account.** `add-source` on a local relationship run as
  the account wrote its sections and cron lines but granted no ZFS permissions on the new source, so
  its first snapshot failed (`permission denied`). It now grants what `set-datasets` grants an added
  dataset, before installing; a failed grant changes nothing.
- **A resumed scrub is not repeated every night.** A scrub paused in one run and finished after an
  export and import ends with "in 213503982313813 days ... on Thu Jan  1 01:00:00 1970" in
  `zpool status`. That 1970 end made the scrub due again at every copy. The gate now keeps its own
  end per medium GUID and uses it when the pool's end is before 2000; the log line drops the false
  duration and date.
- **The copy log says what each dataset carried.** The engines' (snapget.sh, snapsend.sh) line "Transfer
  completed successfully" now names the stream -- `full`, `full with history`, `incremental from <snapshot>`,
  `incremental from bookmark <name>` -- and its size (or `size not measured` when progress is off).

## [1.0.51] — 2026-12-09

### A replica with a source that has no snapshot (REV-20261208-B18)

- **One copied source makes the medium current.** Since 1.0.46 a replica was marked current only
  when the medium held a copy of every source, so a source with no snapshot of its own (an empty
  `rpool/data`) left the relationship never current, and its age monitor counted from the last run
  before. Now one copied source is enough; each run names the sources with nothing on the medium.
  A medium with no copy of any source is still not marked current.

### Snapshots-only relationships, replica history, a reused snapshot name (REV-20261208-B17)

- **Old snapshots-only local relationships stop copying at update.** A no-copy section written before
  1.0.48 had no `dst` line, so a `[defaults] dst` still turned it into a copy. An update now runs
  `migrate-nocopy`: such a section gets a blank `dst =` and its cron is re-rendered in the same
  install. Run it by hand (root) with `zfs-backup migrate-nocopy`; `--plan` writes nothing.
  Only a section that names the relationship (`pair_label`) is changed; a record field that cannot
  be read, or a section that cannot be rewritten, leaves that relationship as it was and the run
  fails. A section that names another relationship is reported as a partial migration.
- **A replica with full history.** `add-replica --first-copy=second-oldest` (gen-cron field
  `first_copy`, GUI item "Kopia kolektora z pełną historią") starts each dataset's first copy at its
  second-oldest snapshot when that one is weekly, monthly or yearly; the next run brings the rest
  with `-I`. Each dataset's oldest snapshot is left out. Otherwise, and by default, the first copy
  is the newest snapshot. Needs `passive = yes`.
- **The plan says where the medium's history starts.** The add-replica plan and the GUI say that a
  default first copy starts the history on the medium and that older source snapshots will not reach
  it; the CLI plan also gives their number. `--history` is described as governing later runs.
- **A reused snapshot name no longer stops a passive replica.** When the source destroys a snapshot
  and makes a new one under the same name (Proxmox weekday snapshots), the old one on the medium is
  renamed to `prev_<name>_<its GUID>` before the receive, and the log names it. Nothing is
  destroyed. Before, every run failed with "destination already exists". The rename happens only
  for a name the run is about to receive. It never happens for a Proxmox-reserved name, or for a
  snapshot newer than the copy's base. Both sides are read again just before the rename.
  A vacuum replica keeps 7 such copies per dataset (`prev_:N` in its vacuum field sets
  another number). The vacuum prunes only a `prev_` snapshot that the rename marked with a locally set
  `zfsbackup:s1-prev` property, and whose name matches that mark and its own GUID
  (`delsnaps.sh -S`). Any other `prev_` snapshot is kept, including a copy that arrived with
  the mark. A delegated account without the ZFS
  `userprop` and `rename` permissions gets a failed run, and nothing on the medium changes.

### Hidden host templates retired, snaponly monitor start (REV-20261208-B16)

- **Hidden templates are moved out at update.** An update now runs `migrate-templates`: a relationship
  that names a hidden template (`hidden = yes`) or a `relacja-*` one is shown as "no template", and the
  hidden files move to `<template dir>.retired-DATE`. Run it by hand (root) with `zfs-backup migrate-templates`;
  `--plan` shows the changes and writes nothing. `save-profile --hidden` is refused. The files move
  only when every relationship record was listed and read. A retired file of the same name is never
  overwritten: a different one is kept and the new one gets a `.2` suffix.
- **Re-activating a snaponly relationship gives its monitored tiers a start.** `activate-client` on an
  installed snaponly relationship adds the missing `monitor_since` (the relationship's creation time),
  so an age monitor no longer alarms for a dataset whose first yearly or monthly snapshot is not due
  yet. The cron install guard accepts an age monitor whose only change is its start (`-S`).

## [1.0.50] — 2026-12-08

### Scratch files in /tmp (REV-20261208-B15)

- **A refused command leaves nothing in the temp directory.** A local-backup refused inside one
  of its checks left its candidate config there, and a refusal over an unreadable crontab left
  its copy of the crontab. Both are now removed when the command refuses.

### Monitoring an added dataset, scrubbing the medium (REV-20261208-B14)

- **An added dataset is monitored from the moment it is added.** `set-datasets` (the relationship's
  dataset list in the GUI) gives a dataset added to a relationship its own `monitor_since`: its age is
  measured from that moment, so its monitors do not alarm before its first snapshots are due (the GUI
  shows WAITING). Datasets
  already in the relationship keep their start. gen-cron takes the later of the section's and the
  template's start. A new tier (`set-tiers`) already started its monitor when it was added.
- **The scrub due every 30 days has no time limit.** `MEDIA_SCRUB_WAIT` now defaults to 0: the export of
  a medium waits until the scrub that falls due ends, instead of pausing it after an hour. On a
  slow medium the export, and the disk's slot, are held for as long as the scrub runs (about 3 h on the
  field medium). Setting `MEDIA_SCRUB_WAIT` to a number of seconds restores a limit.

### Prune log noise and floor ownership (REV-20261208-B13)

- **Prune logs say what matters.** A prune that finds nothing of its family no longer writes
  "No snapshots found ..." for every dataset and tier on every run (`-v` still shows it). A replica
  prune skipping a medium dataset that does not exist yet no longer prints zfs's own "cannot open ..."
  before its SKIPPED line; a real listing failure still shows it.
- **A reserved-prefix floor follows its relationship's template.** After a template change, an
  `[excluded:]` floor with the same `keep` is marked as the new template's when no other relationship
  on the host still uses the old one. With another relationship still on it, the marker stays. If any
  relationship record cannot be read, the marker also stays, and a failed rewrite of the marker stops
  the command before anything is installed.

### Owner notes, small defects (REV-20261208-B12)

- **F2 history moves at once.** The history view (Ctrl-K) re-read every engine statistics record for
  every row on each redraw: 4.1-12.8 s per cursor move on a lab collector. The records are now indexed once
  per data refresh; a move takes tens of milliseconds and the numbers are the same.
- **A GUI left without a terminal ends.** A GUI started through `su` kept running after its SSH session
  dropped (no hangup signal reaches it) and used most of a CPU core; it now notices the terminal is gone
  and exits.
- **The same template again says what it does.** Choosing a relationship's current template once more
  rebuilds its sections; the pending change reads "(rebuilt from the template)" instead of "d30h24 -> d30h24".
- **An ext4 root is not a deploy problem.** On Proxmox VE installed on Debian (root on ext4), the
  missing `rpool/ROOT/pve-1` is a plain line instead of a "!!!" warning; any other missing dataset still
  warns.
- **Editing a replica with its medium away: the first-copy estimate counts only the new data.** A source already in the replica
  is listed on its own line (a full copy only onto a medium that does not hold it yet) instead of as a
  first copy; editing a replica no longer adds a blank line to the config each time.

## [1.0.49] — 2026-12-08

### After the local-snapshots incident (REV-20261207-B11)

- **A plan and its cron must agree, or nothing is installed.** `local-backup` compares the cron its
  candidate config renders with the plan: a snapshot-only relationship whose cron would copy, or a
  copy to another target than the plan names, is refused with the offending lines.
- **Removing a local relationship reports what its cron left.** Existing copies its cron made that its record
  does not name are listed with the `zfs destroy -r` command (never destroyed). An in-flight record
  an aborted run left on its sources is listed with the commands to release its hold and remove the record; nothing is
  released automatically, since a record does not say which relationship owns it.
- **A removed relationship's reserved-prefix floor loses its owner.** `[excluded:]` sections it
  declared keep their `keep=`, but no longer name the deleted relationship as their profile, so the
  next relationship with another number is not refused in the name of one that is gone.
- **Grant inheritance is stated.** `remove-source` and `set-datasets` take a child out of a
  relationship; while its parent is still in the scope, the parent's grant (Local+Descendent,
  needed to prune the copy) still covers it. The `remove-source` help and the reference now say so.

## [1.0.48] — 2026-12-07

### A local-snapshots relationship copied data (REV-20261207-B09)

- **`--no-copy` ("local snapshots") no longer inherits a `[defaults] dst`.** The relationship's
  section had no `dst` line; gen-cron takes `dst` from the section, the template, then
  `[defaults]`. On a field host a `[defaults] dst` left by an earlier relationship turned the new
  snapshot-only relationship into a full copy onto the source's own pool, while the plan said
  "nothing is copied". The section now carries a blank `dst =`, which overrides `[defaults]`.
  A relationship installed before this release keeps its old section until it is created again.

### Three defects from the lab (REV-20261207-B08)

- **A vacuum replica's plan says when no relationship makes a family.** It said only "the disk
  gets none until the source makes them" when the source's relationship (d30h24) makes no
  weekly or monthly snapshots at all, and the same for a source no relationship covers. The plan
  now reads the host's relationship jobs and names both cases. A passive relationship (no prefix)
  takes what the other side has; then the plan does not guess. (#156)
- **A local-snapshots relationship gets no "copy source" window.** After choosing a template, the
  edit showed "Retention: ON THE COPY SOURCE" (HERE (target) / AT SOURCE, 24/24, 30/30) and the warning
  that the template overwrites the source's numbers; such a relationship has only the source.
  The window's note no longer says the source keeps fewer. (#158)
- **An ssh option's value is checked, not only its name.** `-O CheckHostIP=no,StrictHostKeyChecking=no`
  passed as CheckHostIP and was installed; ssh refused it on every run. gen-cron now refuses a value
  ssh does not take for that option (yes/no, a number, a name). (#168)

## [1.0.47] — 2026-12-07

### A vacuum replica before its first family snapshot (REV-20261207-B05)

- **Only excluded families on the source are not a failure.** A replica with vacuum excludes the
  hourly family; right after the install the source held only hourly snapshots and the first run
  ended ERROR rc=1 ("No matching family anywhere"). It now ends rc 0 with
  one line, "Nothing to copy yet ... only snapshots of skipped families (-E) there". A snapshot
  that is neither the family nor excluded (a wrong prefix) still fails the run. A copy that never
  comes is reported by the medium's age monitor. (#179)
- **The same for a push** (`snapsend.sh -e -R`, a passive push relation): only excluded families
  on every member end rc 0 with the same line; a wrong prefix still fails. (#179, REV-20261207-B07)

## [1.0.46] — 2026-12-07

### Vacuum replicas in F6 and the delete plan (REV-20261207-B04)

- **A replica with vacuum is shown as one.** F6 said "collector history -- the disk gets the
  snapshots that are already there" and "History: all snapshots"; it says "vacuum", what the
  disk keeps per family, and `list-replicas` says `vacuum` instead of `all`.
- **Deleting a relation names the replicas that live on it.** A passive replica over a dataset
  the relation snapshots gets nothing new after the delete; the plan (and the GUI's Del) says so.

### Report rows, counts and cadence; last run of local snapshots (REV-20261207-B03)

- **Two cron lines with the same label are no longer one dataset.** The run logs know a
  run only by its label, so two lines sharing one ("pve0-data" for hdd/data and rpool/data)
  are one row. The row named only the first line's dataset beside both lines' runs. It now
  names the datasets of every line, sums their volume, and says "(2 linie crona)".
- **The report counts replicas apart from relations.** The subject said "OK, 2 relacje"
  for one relation and one replica; it says "OK, 1 relacja, 1 replika", and the table
  header is "RELACJA / REPLIKA" when there is a replica.
- **The cadence line names where the value came from**: the environment, settings.ini
  (`[alerts] all_ok_mail`), the conf file or the default. It always said
  /etc/zfs-alert.conf.
- **GUI: the last run of local snapshots.** A snapshot-only relation writes no transfer
  record, so F3 said "no entry in the transfer history" beside "Calls 1, errors 0". It
  shows the last run from the cron logs now.
- **No "/proc/N/cmdline: No such file" lines in cron.log** from the report when a process
  ends while the list of running jobs is read.

### Interrupted runs, retry, restore, export and warnings (REV-20261207-B02)

- **A run that was killed is no longer invisible.** A job killed in the middle (kill -9, a
  reboot) writes no end mark. The run counts and the GUI counted only finished runs, so the
  report said "4 runs, 0 errors" for five starts and the GUI said "OK". A start with no end
  mark and no running process of that job is now an interrupted run. It counts as a run and as
  a failure. When it is the newest run, the GUI and the report say "PRZERWANY". A run still in
  progress is not counted. If the process list cannot be read, nothing changes. The disk line
  of the replica panel now says "pełna kopia z" (complete copy) for the disk's
  current marker.
- **Retry in the new-relation wizard works after a later step failed.** With "make our own"
  (`--own-snapshots`), a failure after the relation became active (the tier table, for
  example) left Retry refused with "is active already". The same answer again now passes, and
  the retry goes on to the failed step.
- **`restore` with repeated `--from-copy`/`--onto`** adds each one to its list, in order,
  like the comma form. Before, only the last pair was used, and the plan showed it alone.
- **Export of a local relation keeps its exclusions.** `export-relation` did not write a local
  relation's `--exclude-child`/`--exclude-family`, so an import rebuilt it without them. They
  are now read from the relation's config section, the way edit-relation reads them.
- **rc=8 (a run without guest freeze) is a warning in the GUI too**, as in the mail: "bez
  zamrożenia" instead of "błąd przebiegu" (also in F2's grouped rows), "OSTRZEŻENIE rc=8" as the last run, and the calls
  line counts warnings ("błędów 0, ostrzeżeń 1").

### Report and replica fixes (REV-20261207-B01)

- **An empty replica run no longer marks the disk current.** When a source had no snapshot yet,
  the engine said "nothing to copy" with success, and the disk was recorded as up to date: the
  age monitor stayed green on a disk that held nothing. The disk is now current only when it
  holds a snapshot of the replica's family for every source; otherwise the run says why.
- **Replica rows in the weekly report show what was copied.** "dopisane" and "transfer" read
  "-" for every replica. The row now takes the replica's sources and disk from
  `list-replicas`, and the engine's own byte count. That count is also used on a host whose
  logs start inside the window, when the job's first run there was already recorded.
- **"bez biegu w oknie" only for a job that had time to run.** With a few minutes or hours of
  logs, daily snapshots, hourly prunes and daily replicas were listed as missing. A job is
  listed only once the logs cover its own cron period. "(źródło)" is no longer shown on these
  jobs for a relation with no copy (none of its jobs, run or not, copies).

## [1.0.45] — 2026-12-06

### Lab walk of 1.0.44 (2026-12-06): restore, import, cron identity

- **Restore of a source with a snapshot taken in the same second as the recovery point.** The
  check for "is the source ahead of the point" compared creation seconds, so such a snapshot
  (with nothing written after it) was not seen: `--check` showed no loss, no rollback ran, and
  the run ended NOT recovered. It now compares `createtxg`, the order `zfs rollback` uses:
  `--check` names the snapshot and its bookmark as destroyed, and the run restores.
- **`import-relation` that stops half-way keeps the file's own settings.** When the import
  stopped after creating the relationship (for example refused by the guard against a second
  collector pruning the same source) and the operator re-ran `activate NAME --yes` as told,
  the relationship was built with the template's tiers and the source retention from the file
  was lost. The file's relation block now waits in `clients/NAME.import-pending.json`, and the
  activation that completes applies it -- only when it is proved to be that relationship's
  import (the record is no older than the import, and the same `FAMILY_BORN_AT` when the file
  has one; a relationship created any other way removes such a file). Otherwise `activate`
  refuses before changing anything and keeps the file, saying how to remove it. `remove-client`
  removes it.
- **`gen-cron.sh --install` refuses a job that another account already runs.** A job is the
  same when host, tier, kind and label are the same; the minute does not matter.
  Before, a copy of the delegated account's config installed into root's crontab ran every job
  twice. Root reads the other crontabs itself; a delegated account compares against the job
  lists every install publishes in `/var/lib/zfs-snapshot-all-inventory` (`jobs.<account>.names`;
  a root-owned directory of its own, made by `deploy.sh`), and without
  root's list it refuses (`gen-cron.sh --publish-inventory` as root writes it; `deploy.sh` does
  that on every deploy, `zfs-backup.sh` before every install it runs for an account). A list
  counts only when it is that account's own file (owner, mode, one link); a list replaced by
  another account refuses. The check, the write and the publication run under one lock shared
  by all accounts (`cron-inventory.lock`, created only by root, checked after locking), and a
  list that cannot be published refuses the install. A paused job keeps its name, so another
  account cannot take it while it is paused; `deploy.sh --resume` and the restore of an old
  crontab after a failed install refuse a job another account runs, and keep the pause or the
  saved copy. Root publishes every account's list (on every `deploy.sh` that installs), so accounts
  installed by an older version are counted; an account whose list cannot be refreshed loses its
  old one, so installs refuse instead of trusting it. `deploy.sh` leaves root's lock as it is (its
  usual lock repair skips it). The lock directory `/var/lib/zfs-snapshot-all/locks` stays 2775:
  with the sticky bit, root could not open a lock file an account had created on Debian 13
  (`fs.protected_regular=2`). Nothing is written when refused. Editing a
  crontab by hand bypasses all of this.
- **`gen-cron.sh --install` run by hand as the delegated account** writes that account's alert
  scripts (`~/notify-fail.sh`, `~/notify-warn.sh`, no digest), as `zfs-backup.sh` does; it wrote
  `/root/scripts/notify-fail.sh`.
- `restore`: the explanation of a missing restore grant is printed once per machine and mode in a
  run, not once per dataset; `restore --from-copy` names the positions as you gave them when a source repeats.
- `run-replicas`: when another run wrote to the same log meanwhile, the excerpt says the lines are
  interleaved instead of calling them all "this run".

## [1.0.44] — 2026-12-06

### Report noise (owner #103, #104, 2026-12-04)

- The statistics page lists a state that repeats as **one row**: events of one job, one severity
  and the same last line (digits aside) show the count, the first and the last time, and the last
  line (`68× -- ostatnio: ...`). A new replica gave 68 identical rows in one report (#103).
- A replica that has never been copied is no longer a WARNING from its first minute. The monitor
  remembers when it first watched it (`<label>.watched-since` in the media state directory) and
  applies the same `--warn`/`--crit` to that age: OK "no copy yet" until warn, then WARNING, then
  CRITICAL. `remove-replica` deletes the record. If the state directory cannot be written, the old
  answer stays: WARNING at once (#104).
- "ostatni błąd" of a replica names the cause, not the media gate's `exported '<pool>' -- the disk
  can be unplugged.` that follows a failed copy too; snapget's "No matching family" counts as a
  cause (#102).
- A host whose logs begin inside the report window (set up a few days ago) is judged by the history
  it has: a weekly tier is not "bez biegu w oknie" before the host has a week of logs (#105), and
  the footer reads `(41 h; logi od 03.12 13:00)` instead of the nominal `(7 dni)` (#106). The
  limit is plain: on such a host a missed weekly run shows only once a week of logs exists.
- A new replica's first run no longer ends rc=1 when a source has no snapshot yet: the copy
  had nothing to send, the medium dataset did not exist, and the keep/vacuum prune failed on
  the listing. `delsnaps.sh -A` skips an absent dataset (ZFS's own "dataset does not exist");
  gen-cron gives it to a replica's medium prune. Existing crontabs keep their lines until
  regenerated -- the case only arises before a replica's first copy (#99).
- A replica run no longer leaves `<label>.running` behind with the pid of a process long gone. The
  cron line runs attach and detach under different subshells, so detach never recognised the
  record as its own; it now removes the record when it is its own or its run has ended, under
  attach's lock. A live run's record stays. A leftover from an older package goes with the next
  run's detach (#107).

### Audit 2026-12-04

- **Reviewer's round on the audit packages** (A-B51, A-B54, A-B56, A-B69, A-B75, A-B76, A-B77).
  - A config's `-O` (in `flags` and in `ssh_flags`) may set only `HostKeyAlias`,
    `GlobalKnownHostsFile=/dev/null`, `CheckHostIP` and connection tuning (`ConnectTimeout`,
    `ConnectionAttempts`, `ServerAliveInterval`, `ServerAliveCountMax`, `ControlMaster`,
    `ControlPersist`, `IPQoS`, `AddressFamily`, `Port`, `Compression`). The engines put `-O` first
    and ssh keeps the first value, so `-O StrictHostKeyChecking=no` switched off the pinned host
    key, and `ProxyCommand` ran a command. Installing such a config is now refused by name.
  - The engine options in a cron line reach the engine as the words gen-cron checked. Outside an
    `-X` pattern a word may use only letters, digits and `. _ / @ : = , + -`, so a quoted or escaped
    option letter (`'-O' StrictHostKeyChecking=no`) is refused. An `-X` pattern keeps its regular
    expression (`-swap$`); one with a character the shell would read is written into the line
    double-quoted, so the shell no longer expands a glob in it. A pattern with `'` or `%` is refused.
    A line whose words are all plain is unchanged.
  - A remote restore that rolls the target back checks every dataset first: its base snapshot must
    be the copy's (same GUID), otherwise nothing is rolled back. What the rollback destroys
    (`--check` and the run) now includes bookmarks and a snapshot made in the same second as the
    base, and only datasets that are really rolled back. A failed read of the target is a refusal,
    never "no common base" (which led to a full replace).
  - `restore --from-copy --overwrite` onto a guest-disk name (`vm-N-disk-M`, `subvol-N-disk-M`):
    `qm`/`pct` missing from PATH passes only on a host with no Proxmox VE on disk; a guest that no
    node defines passes only when this node's own directory in `/etc/pve/nodes` is there. Both also
    need no process of that guest on this host. Otherwise the restore is refused.
  - A recursive copy proves each child by GUID: a child whose snapshot has the right name and
    another GUID fails the run instead of passing.
  - `/etc/zfs-alert.conf`: an empty value (`ZFS_X=`) stays empty; it was read as `0`.
  - The engines' once-per-run warning about a snapshot name with a space uses the run's own
    private temporary file.

- **Audit stage 5: restore --check, and an import without a table** (A-R2c, A-R2d, A-R2e, A-T3b,
  A-T4, A-T5; A-B77).
  - `restore --from-copy ... --check` and `restore --snapshot ... --check` refuse before anything.
    `--check` is the pre-flight of a relationship-addressed restore; these two forms ignored it and
    ran: an overwrite, a restore into the restore namespace (A-R2c).
  - When the target cannot be read (ssh down, a failed `zfs list`), the pre-flight says it could
    not tell what the rollback destroys, and refuses. It used to say "destroyed on the target: no
    snapshot" in the verdict and in the GUI's question (A-R2d).
  - `import-relation` refuses a file whose relationship has no template and no `[relation:]`
    block, with nothing imported. Before, add-client took the `default` template: other tiers and
    retention than the relationship had (A-T3b).
  - An import of a relationship without a template, created from `default` and then given the
    file's table, failed when `default` had a tier the table did not: that tier's start stayed in
    the block, gen-cron refused it, and the relationship was left on `default`'s numbers. Only the
    starts of the file's tiers are kept now (A-T3b).
  - A test of the engine's own `--check` (an older common base, the snapshots that go, a dataset
    left alone), and of set-tiers -> export -> import keeping the tier table (A-R2e, A-T3b).
  - The new-relation wizard's "half created" window says, when the wizard still had to apply its
    tier table (Manual, source retention, short retention), that the relation now runs on the
    base template's numbers, not on that table, and that Undo or Retry is the way on (A-T4; the
    one-write wizard is for 1.1).
  - The template lists in the GUI no longer hide names with `-src-` in them, and a relationship's
    edit no longer removes `relacja-<NAME>-src-...` templates. Nothing has written such a
    template since A-B65 (the source-retention window passes `--src-tier` options instead), and
    none was found on the production hosts read (A-T5).

- **Section 5: the owner's decisions** (S7, M4, M5; A-B76).
  - The guard that stops two accounts from installing the same jobs now treats the same job at
    another time as the same job (relation, tier and kind from the job's label, the engine, and the
    datasets). Before, a copy at :31 under root and at :45 under the delegated account were both
    installed and ran twice an hour. The migration still compares whole lines (S7).
  - `status <relation>` of a local relation lists `#tgt-` bookmarks on its sources that match no
    snapshot of its copies, with a warning that they may belong to a copy made from another host.
    Nothing is removed and no removal command is given (M4).
  - A hand-made snapshot whose name has a space or a tab (`@przed aktualizacja`) is skipped by the engines,
    with one warning per dataset per run: it is never a base, a point or a mirror deletion, and an
    incremental still carries it. Before, when it was the newest point, the copy failed (M5).

- **Section 5: what stages 2 and 3 left open** (D1-D4, D6, R3, R4, R5, R9, S7, S9, M3, W5; A-B75).
  - `activate-client` no longer runs each source's copy job at once: the first copy is the first
    cron run (the owner's decision of 2026-11-01). Until then the monitor says WAITING (D1).
  - `/etc/zfs-alert.conf` is read as data: `ZFS_*=value` lines only (quotes, `export` and a trailing
    comment allowed). It was sourced, so any line in it ran as root in every alert script (D2).
  - `restore` refuses the colon spelling (`RELATION:DATASET`, `FROM:ds TO:ds2`), retired on
    2026-08-30, and names `--target` / `--onto` (D3). A restore with no point named picks the newest
    by creation time; two snapshots sharing it is a tie that refuses, as under `--at` (R9). A
    `restore` with no relation, `--plan` or `--snapshot` names the recovery command (R5).
  - A delegated account's cron lines log to `$HOME/cron.log` when no `cron_log` is set; root keeps
    `/root/scripts/cron.log` (D6). The local-backup preview says "target X is in the same pool as
    source Y" (D4).
  - `status` with no argument lists every restore grant still outstanding on this machine, with the
    command that takes it back (R3). `move-to-client` run again after a completed move ends with
    "nothing to do" and rc 0 (R4).
  - gen-cron's loose-lines check sees `snapget.sh` lines too (S7). A comment inside the managed
    block is kept, not removed as a loose copy (S9).
  - A failed or empty ssh read in the loopback check stops that dataset's transfer; before, it
    passed as "another machine" and was cached (M3).
  - A guest frozen on this host is thawed by a detached watcher when the run dies with `kill -9`
    or by the OOM killer, or after `QUIESCE_LOCAL_DEADMAN` seconds (default 120). Before, only the
    exit trap thawed it (W5).
  - Not changed, waiting for the owner: S8 (WAITING without the date of the first run), M4
    (pruning orphaned bookmarks), M5 (what to do with a snapshot name containing a space), and the
    second half of S7 (the install guard comparing job identity instead of line text).

- **Warnings that went nowhere, rows that hid a difference, tests that ran** (A-W3b, S&M-1, S3;
  R1, R7, R8, S1, W4, D5; A-B74).
  - A job that ends with exit 8 (snapshots taken without quiescing the guest) and has no executable
    warnings script writes `zfs-job: WARNING NOT SENT -- ...` to its log and to syslog
    (`user.warning`); before, only the END marker recorded it (A-W3b).
  - The digest's events table: a row whose lines differ in more than a time, a date, a duration or an
    `age=` / `since=` / `took=`-like value shows the first line too (`3× -- ostatnio: <last>; pierwszy: <first>`); before, two failures of
    one job on different disks showed only the last (S&M-1).
  - Reference: under `-r` there is no bookmark to fall back on, so after a long break `zfs recv -F`
    discards the target's newer snapshots; `--recursive=flat` keeps bookmarks (S3).
  - `zfs-restore.sh`: the remote and local rewind loops of `restore_one` are functions of their own
    (`restore_remote_rewind`, `restore_local_rewind`), so the tests run them instead of grepping
    their text. No change in behaviour.
- **A template is applied only when someone chooses it** (B6, A-T2, B4, B5, B10, B11, B12; A-B73;
  A-T5 and B8 still open).
  - `edit-relation NAME` needs `--profile=TEMPLATE` for every kind of relationship (copy, local,
    snapshots only). Before, without it, the relationship was rebuilt from the template named in
    its record, which only says what the relationship was created from. The record's source
    template is not passed on either: without `--source-profile` the source side gets no template of
    its own, which means the chosen one on both sides (B6).
  - A dataset added to a relationship that has no dataset whose sections it could take is refused
    with the way out (`edit-relation NAME --profile=...`); before, its sections were rendered from
    the template named in the record (A-T2).
  - The edit window's warning about settings that differ compares with the template chosen in the
    window, not with the one in the record (B5). "Save as template" on a snapshot-only relationship
    says at once that there is nothing to save, and the hint to press `s` is not shown for it (B4).
  - Plans print `Profile: none (its own tier table)` for a relationship without a template; before,
    the name of the profile the engine had loaded, usually `default` (B11).
  - `import-relation` removes its helper template directory on every normal exit, a refusal included
    (an EXIT trap; a killed process still leaves it) (B10).
  - Commands reference: `edit-relation` needs `--profile=`, `set-tiers` leaves the relationship without
    a template, and `save-profile --from-relation` is listed (B12).
- **Template counter and the events table** (B9, S&M-2; A-B72).
  - The number of relationships next to a template says "created from" ("Utworzone z" in the
    templates list, "Utworzono z niego relacji" when deleting, `created from it:` in
    `delete-profile`). By the rule of A-B62 the record's template name says what a relationship
    was created from (B9).
  - The digest's events table no longer joins a state that went away and came back into one row
    across the gap. A row continues while its events keep their rhythm; an event more than twice
    the row's shortest interval after the last one starts a new row (S&M-2).
- **A template applied together with changed numbers leaves no template name** (A-T1, A-B71).
  "Use template" with different source numbers in the same window (`edit-relation --profile=P`
  with set-tiers words) recorded `P`, although the tiers were no longer `P`'s. Now the record names
  no template, as after `set-tiers`, and the plan says so. Without changed numbers the name stays.
- **Audit stage 4 corrections** (A-R7b, A-R1b, A-R2b, A-T3; A-B70).
  - `restore --from-copy` with several pairs reports each pair's own result; after a failed pair,
    a later pair that succeeded was reported FAILED (A-R7b).
  - New `restore ... --check`: the checks before the run and nothing else. Per dataset it names
    the mode, the older common snapshot when the target no longer has the point, what the rollback
    destroys on the target, and the datasets under the target that the copy does not have (they are
    left alone). With `--yes` the same list goes to the run's log; the GUI's "Restore in place"
    window shows it before "Run" (A-R1b, A-R2b).
  - A failed `zfs list` on the copy no longer counts as "the copy does not have this dataset". Only
    ZFS's "dataset does not exist" does; any other failure refuses the rollback of that dataset
    (A-R1b).
  - A relationship exported without a template is imported without one; before, the record named
    `default` (A-T3).
- **Restore onto a remote machine that no longer has the recovery point** (A-R2, A-B69). The
  machine is rolled back to the newest older snapshot it shares with the copy (matched by guid) and
  receives the increment from there, under the `rewind` grant. Before, such a restore asked for
  `replace`: destroy the dataset and send it whole. A full replace is now used only when there is no
  common snapshot at or before the recovery point. If the machine cannot be asked, the restore
  refuses; it does not fall back to a full replace.
- The edit window's schedule row, with a table change pending, shows the numbers after the change
  ("[change] no template: 12 h, 7 days ..."). Before, the row showed the numbers from
  before the change (A-L15).

- **Second live GUI walk on the lab** (A-L8..A-L14, A-B68).
  - A relationship's prune no longer fails, and no longer raises an alert, when its copy target does not
    exist yet (a new relationship whose prune minute comes before its first copy). The job writes
    `SKIPPED: ... does not exist` and ends 0. This applies only to a relationship's own job (`-L`), and
    only when ZFS says "dataset does not exist"; any other failure is still an error. A target that never
    appears is still reported by the monitor: waiting, then stale after its thresholds (A-L8).
  - The wizard plan and summary for "Manual" describe the table (tiers, numbers, method, freezing),
    not the base template, and no longer paste raw `set-tiers` words into the template line (A-L9,
    A-L12).
  - The "use template" plan in the edit window lists the jobs that disappear without a successor
    (for example a weekly tier the new template does not have); before, it only counted them (A-L10).
  - The description of a local copy shows the copy time from cron (the source section), not the
    relation block's default (A-L11).
  - "Save as template" says what the relationship keeps now (from its config), instead of "no template" (A-L13).
  - A relationship's description opened before the monitor answered said "no monitor"; it now says
    "checking" (A-L14).
- **Live GUI walk on the lab: template and table defects** (A-L1..A-L7, A-B67).
  - "Manual" in the wizard opened a second time shows the table chosen before, not the
    template's numbers again (A-L1).
  - A table change on the target side now gives the source the same numbers; before, the source
    stayed at the template's numbers. In the wizard that is every changed tier (the source starts
    from the template, as the target does); in the edit window only tiers where the source kept what
    the target kept, and tiers added now. The source window's own choice wins. Not for remote
    snapshots, no-copy relationships or passive copies (A-L2).
  - `set-tiers` replaces the template fields in the record instead of appending two lines each
    run (A-L3).
  - The relationship card says "Template" instead of "Created from"; the table note no longer names a
    config file when the table comes from a template (A-L4).
  - The edit plan of a local relationship shows what changes in the crontab; before, it said "no
    change" while the plan dropped and changed jobs (A-L5).
  - The edit plan says that after a table change the relationship follows no template, and that
    `s` saves one from its settings (A-L6).
  - "Save as template" writes a count (`-D14`) as `keep = 14`; written as `retain` the template
    read "by age" in F5 (A-L7).
- **Importing a relationship whose template is not on this host leaves no template behind** (A-B66).
  `import-relation` built a hidden helper template `import-<NAME>` in a temporary directory, kept that
  directory, and wrote the absent template's name into the record. The record now names no template
  (the relationship follows none here, as after `set-tiers`), and the helper's directory is removed once
  the import completes.
- **Source retention in the wizard leaves no source template** (A-B65). A changed source
  retention saved a template `<template>-src-<tiers>` (hidden from the lists by its name; for an own
  relationship `relacja-<NAME>-src`, hidden by the flag) and passed it as `--source-profile=`. The
  window now gives `set-tiers` words (`--src-tier ... --keep=`/`--retain=`, `--drop-src-tier`), put
  onto the relationship's config right after the create -- the edit window's own path. No GUI window
  saves a hidden template any more.
- **Short source retention in the wizard leaves no hidden template** (A-B64). "Remote snapshots"
  with short retention (Advanced) saved a hidden copy of the chosen template,
  `relacja-<NAME>-fastprune`, and created the relationship from it. The relationship is now created
  from the chosen template, and right after the create the retention goes onto its config the way the
  edit window does it: `show-tiers` -> every tier `retain=-h<N>`, pruned hourly -> one `set-tiers`.
- **"Manual" in the new-relation wizard leaves no hidden template** (A-B63). Step 6 "Manual"
  saved the edited tier table as a hidden template `relacja-<NAME>` and created the relationship
  from it. The relationship is now created from the visible template the table started from, and
  the table goes onto its config with one `set-tiers` right after (shown in the plan), the same as
  "Manual" when editing a relationship. With no change in the table it is just that template.
- **A changed tier table means the relationship follows no template** (A-B62; replaces #94,
  which was not released). After Edit -> Schedule -> Set manually the relationship kept naming the
  template it no longer followed. `set-tiers` now clears the template names in the record; F3 and
  the relationship windows say "no template", and the edit menu shows what the config keeps.
  Applying a template again ("Use template", `edit-relation --profile=`) names it again. Without a
  template, `edit-relation` is refused until one is named (it rebuilds from it), and a new dataset with no dataset
  in the relationship to copy from is refused instead of taking the `default` template.
- **"Save as template" saves what the relationship does now** (A-B4). In the relationship card
  it copied the template the relationship was once created from, so after a tier change it saved
  the old settings, and with no template recorded it refused. `save-profile --from-relation=NAME`
  builds the template from the relationship's own settings; the card uses it.
- **Templates: the first copy and the catch-up follow the relationship, not its template** (A-B3,
  A-B7). They took the snapshot family from the template file named in the relationship record,
  also after the relationship had been changed (or imported, with no such file on the host). They
  now read the relationship's own block; the template is read only while the relationship is
  being created. A snapshot-only relationship with no template recorded is no longer rebuilt from
  `default` -- the run asks for a template to be chosen.
- **Restore to a remote target: a child that is not in the copy is left alone** (A-R1). Rolling a
  remote target back went through every dataset under it, so a child the copy does not have was
  rolled back too whenever it carried a snapshot of the same name. It is now skipped, as the local
  rewind already did, and the question before the overwrite names every such dataset ("left alone,
  not in the copy"). Owner decision 2026-12-04: such datasets are kept, not destroyed.
- **Generator: config values that reach the cron line are checked** (A-S5, A-S6). `[excluded:]`
  `keep` accepted `12abc` and `12$(...)` (a glob, not a number) and pasted it into the cron line,
  where the substitution ran on every run; `ssh_flags` checked only the option words, not their
  values. Now `keep` is a number or `all`; each `ssh_flags` option takes one value (a port is a
  number, other values letters, digits and `. _ / @ : = , + -`). A `%` in any generated line is
  refused: cron would cut the command there.
- **Resuming an interrupted transfer no longer rolls the target back** (A-S4, A-W2). The resume
  was received with `zfs recv -F`, past every check the normal path makes first: measured on
  ZFS 2.2.10, bytes written and a snapshot taken on the target after the interruption were
  discarded at exit code 0. A resume is now received without `-F`; an untouched target resumes as
  before, a moved one is refused by ZFS and, after the last attempt, the normal checks decide.
- **Recursive copies: "already there -- skipping" no longer hides a child that did not land**
  (A-S2, A-W2). Under `-r` a run whose descendant did not receive failed, but the next run saw
  the root up to date, skipped with exit code 0 and cleared the alarm. Both engines now prove
  the whole tree before skipping; a missing descendant keeps the run FAILED and names it.
- **Replica disk in the slot that will not import: an alarm, not "nothing is wrong"** (A-M1).
  The media gate read every failed `zpool import` as an unplugged disk (exit 1, no alarm). When
  the scan lists a pool of that name and the import still fails (a damaged pool, a missing
  vdev, newer ZFS features), the attach now fails (exit 2) and says what ZFS answered.
- **Retention: a count with a leading zero no longer destroys the whole family** (A-S1).
  `delsnaps.sh -H08` / `-D09` was read by bash as an octal number; the keep-count came out
  empty and every matching snapshot was destroyed with exit code 0 (`-H010` kept 8). A config
  `keep = 08` or `set-tiers --retain=-D08` could reach it. Counts are now decimal (08 = 8), and
  a keep-count that is not a number refuses the run before anything is deleted.
- **Restore `--from-copy --overwrite`: the live-dataset guard, every pair, and no file system left
  unmounted** (A-R6, A-R7, A-R8). The guard that refuses the running system, a busy file system
  and a running guest's disk was asked only when restoring by relation; `--from-copy --overwrite`
  now asks it for every destination before the question (a collector copy of a guest disk whose
  guest lives on another host passes; a guest running here or a pvesr replica target refuses).
  With several pairs, the first failure no longer ends the run: every pair is tried, reported
  OK/FAILED, and the keys the run loaded are unloaded. A refused local rollback (and a dry run)
  mounts again the file systems the run unmounted.
- **Engines: six smaller audit fixes** (A-M2, A-W1, A-W3, A-W4, A-S1b, A-G1). A pvesr probe that
  failed (ssh, `zfs list`) no longer reads as "not replicated": no hold is placed and the answer
  is not cached. A guest whose freeze returned an error is thawed right away. A failed job whose
  notify script is missing now logs "ALERT NOT SENT" (and to syslog) instead of only its END
  marker. The target path normalisation (`//pool/x//`) now works (`sed -E`). Monitor thresholds
  with a leading zero are decimal (`030m` was 24 minutes). `gen-cron.sh -c` with no value refuses
  instead of looping forever.

### Other


## [1.0.43] — 2026-12-03

- **A source without root SSH from the collector: the GUI and `delete-relation` say so** (lab,
  2026-12-03). Edit -> Datasets showed a bare `Permission denied (publickey)`; it now says that a
  relation's datasets are read and changed over root SSH to the source and what has to work.
  `delete-relation`, stopped at the source's half, now names `--keep-source` for a source left
  by hand (`deploy.sh --leave`) or gone -- "run it again" alone stopped there every time.
- **GUI: the retention of a "Local snapshots" relation can be changed again** (install on a fresh
  host, 2026-12-03): Edit -> Schedule -> Set manually showed every tier unticked and the method
  FLAT -- the window read the copy target, which such a relation does not have -- and saving
  ended in `set-tiers: no tier 'yearly'`, also after unticking the tier. The window now shows the
  relation's own tiers and method, titled LOCAL SNAPSHOTS. `set-tiers` on such a relation adds
  and drops tiers (`--add-tier`, `--drop-tier`) instead of refusing a tier it does not have yet.
- **New relation, "Local snapshots": no empty "Advanced" row** (owner, 2026-12-03): the summary
  showed "Advanced …", and Enter on it returned to the summary without a window -- this kind has
  nothing there. The row is shown only when it has something, and the template step no longer
  sends the admin to it for the freezing consent. The template/account mismatch message no
  longer says the account is under "Advanced" (it is a step of its own).
- **F2 Runs: queue/history is Ctrl-K, not Ctrl-W** (owner, 2026-12-03). In the Proxmox web
  console Ctrl-W closes the browser tab before the GUI sees it.
- **`install.sh --check` works on a host without git**: it fetches the package archive from
  GitHub and reports the rest, instead of stopping at "git is missing". `deploy.sh --check-only`
  on a host without the checkout no longer ends `FATAL` in Phase 6: the later phases and the
  alert-delivery verdict are reported.
- **`install.sh` no longer tells a fresh host to switch off the package's own cron lines** (the
  hourly self-update, `PATH=`): only jobs outside the package's blocks are listed as old backups.
- **`deploy.sh` names a Proxmox `zfspool` storage outside the delegated account's datasets**, with
  the `--grant-datasets` command that adds it (guests on a second pool could not be backed up by
  the account, and nothing said so).
- The public-key line of the delegated account no longer points at a "Part 6 below" that does not
  exist.

## [1.0.42] — 2026-12-02

- **`add-replica` on an existing replica keeps the options the call does not give** (owner,
  2026-12-02): before, an edit naming only `--source`/`--dst` dropped `--passive` (the replica got
  `prefix=replica_`, a new snapshot family and a full send), the exclusions, the disk's GUIDs and
  `--on-insert`; with `--config` it also moved the schedule. A field the call does not name comes
  out the same, or -- when it is tied to a named one and gen-cron would refuse it with the result --
  is dropped and named in the log; anything else refuses the edit before anything is written, and
  the install refuses when the config changed after the edit read it. `--replace` writes only what
  is given, apart from the schedule; the GUI sends it.
- **GUI and `list-jobs` run by a delegated account show its own jobs under its own name** (#69):
  before, the account's crontab was listed twice, once as "root", and F7 refused the account's own
  jobs as root's.
- **GUI F3/F4 work from a delegated account** (#70): a relation record is readable by the account it
  names, by one POSIX ACL entry on that account's UID (deploy installs the `acl` package; without
  ACL support the record stays root-only and says why; set on every write and, for older records,
  by deploy, which also drops the earlier group grant); `status`
  and `status --json` list the records the caller can read and count the others (a line; `not_readable` in JSON)
  instead of refusing the whole answer.

## [1.0.41] — 2026-12-02

- **GUI restore: what the run says about mounting is not lost.** A successful restore still returns to the GUI
  without waiting; datasets the engine left unmounted are now named in the GUI's status line
  ("NOT mounted: zfs mount <dataset>"), instead of vanishing with the run's screen.
- **GUI restore, F9 on one dataset under a copy root** selects that dataset, not the whole relation.
- **GUI restore wording**: no "other datasets" line when one dataset is restored; a local relation's
  "alongside -- where?" accepts any `<pool>/<dataset>` and no longer cites a collector's grant; restore from disk
  no longer prints the copy as "Source: original path".

## [1.0.40] — 2026-12-02

- **GUI F4 Copies lists the copies again when one relation's copy path is not a dataset name.** A local
  relation without cron lines gave `pool/base/?/...`; `zfs-tree` refused the whole call and every relation
  read "no copy datasets on this host". That path is now skipped, and a failed read says "could not read the
  datasets: ..." instead of "no copy datasets".
- **GUI F4 opened from F2 or F3 on a local copy points at the copy** (`base/source`), not at the base, and
  browse gets that dataset.
- **GUI restore from disk: no "Overwrite" for a destination that shares no snapshot with the copy** (by GUID).
  The command refuses that case; the window now says so, gives `zfs destroy -r <destination>` as the way, and
  goes back to the name. When the snapshots of the copy or of the destination cannot be read, the window says
  so and offers neither "Overwrite" nor `zfs destroy`.
- **GUI restore in place: the summary says what is lost** -- everything made on the source after the chosen
  snapshot (the whole dataset when the source shares no snapshot with the copy), and how many newer snapshots
  of the copy the relation's next run deletes; a dataset whose snapshots could not be read is shown as
  UNKNOWN, never as "nothing".

## [1.0.39] — 2026-12-01

- **Passive local copy fed by pvesr (`local-backup --passive`): the copy hour the plan announces is now the
  one in the cron.** Since 1.0.18 the hour moved behind the replica's run was written to a field no cron line
  reads: the plan said 02:10, the cron kept 01:49. An installed relation changes on its next edit, or with
  `set-tiers NAME --src-tier=weekly --send-schedule="10 4 * * 0"`.
- **`set-tiers --tier=T --send-schedule` on a local relation** moves the copy; it said rc 0 and changed nothing
  (only `--src-tier` worked).
- **`set-tiers` and `edit-relation` with a new copy hour (passive copy, hourly to weekly)**: the plan warns when
  the copy will get older than the monitor's warning before the next run, counting the snapshots' real hour
  and pvesr's runs.
- **`deploy.sh` mail probe**: an empty queue no longer reads "the message LEFT THIS MTA"; the mail log line says what happened.
- **Snapshots a change leaves without a pruner are named** (#40). `delete-relation` (plan, step 5), `set-tiers`,
  `edit-relation`, `remove-source`, `set-datasets` and a rebuilt local relation list, per dataset, the families
  no line of that config prunes any more, with their counts, and the commands that remove exactly them. Nothing is
  destroyed. A source on another host is counted only by `delete-relation --check-source`.
- **GUI F2/F6 history: "When" is the start of a run**, as for a running and an upcoming one. It was the end.
- **GUI: one look for choosing a snapshot (U121).** Restore (from a relation, from disk) and browse show "from
  when?" as the F2-style list of all snapshots (NAME, USED, REFER, CREATION) with facts and, for restore, a
  bottom tab with the snapshot each dataset gets. It was a menu, in restore of at most 50 points.
- **GUI: the dataset trees** (browse, restore, what to copy on this host) have the snapshots of the dataset
  under the cursor at the bottom, from 110 columns.
- **GUI F3: Enter on a dataset opens the snapshots of both sides**, in the F2 layout. The `m` key in the frame
  did nothing: the letter went to the command line.
- **GUI F2: the bottom of a local copy names the dataset the copy is in and shows the same data as the list**
  (it counted the shared target, 0B beside 6.1K); the panel "This run" has the run's data (U95).
- **GUI F4 at 80 columns keeps the copy's path**, cut from the left.

## [1.0.38] — 2026-12-01

- **Daily report: a copy nobody measured reads `?`, not `0B`.** Until the engine's records cover the
  window (the week after an update, a new job) the figure comes from the target's snapshots. With the
  medium's pool away, with only older snapshots on a passive copy, or with a remote end there is nothing
  to read: the row says `?`, the rate `-`, and the mail's total says `co najmniej` (at least).
- **Daily report: a run over the log rotation keeps its duration.** The rotated log is read before the
  live one, so a run begun before the rotation at midnight no longer reads `-`.
- **Daily report and F2: a run longer than a day keeps its days** (#65): `4d11h53m`, not `11h53m`.
- **Daily report: a first copy still running is said so** (#6): "trwa od ..." instead of "0 biegów, aktualne".
- **Daily report: "ostatni błąd" names the failure a job has recovered from** (#68), with its date.
- **Alert "brak świeżej migawki"** (#66): when the guest's pvesr replica lands on this node, the mail names
  the pvesr job and says when it is disabled.
- **`-e -R -m <family>`: a dataset without that family is reported** (both engines). It was skipped with
  rc 0 and no word; now the end of the run names it (`NOT COPIED: ...`), as it already did under `-E`.
  Silent as before: no snapshots at all, only Proxmox's own, excluded by `-X`, a failed run. rc unchanged.
- **A job that covers a dataset without its children no longer logs WARNING each run**: under `zfs-job.sh`
  the line is a note. A run by hand still warns.
- **GUI (F2 and the statistics, `job-stats`): rotated logs are read too**, as the daily report does. After
  the monthly rotation the window held only the hours since.
- **`set-datasets` on a local relation**: when `zfs allow` fails on a later dataset, the message names the
  datasets already granted instead of "NOTHING was changed".

## [1.0.37] — 2026-11-30

- **Vacuum replica: its own retention, three variants.** The wizard and the replica's edit offer
  10 daily, 8 weekly and 12, 36 or 60 monthly snapshots on the disk; hourly and yearly ones are not
  copied. The numbers do not come from the relation. A replica with other numbers (`--vacuum=` on the
  command line) shows them and may keep them. The proposed time is 4:00, after the source's night
  snapshots. The plan names the tiers the source does not have, the datasets that get no copy because
  they hold only skipped snapshots, and the families copied and never destroyed.

- **GFS ladder (`delsnaps.sh -G`): weeks, months and years fill up.** Buckets are now calendar hours,
  days, weeks, months and years. Counted back from "now", their edges moved with every run: with several
  rungs on one pattern (`gfs = yes`) nothing outlived the daily rung for long -- 80 daily snapshots under
  `-D5 -W4 -M2` left 6 -- and with `-M` alone (templates `*-gfs`) February's monthly snapshot was
  destroyed next to March's. A snapshot taken by another job during the run is no longer destroyed. The
  first run after the update may destroy a snapshot that shares its calendar day, week or month with a
  newer one.

- **A dataset that drops out of a passive copy is reported** (owner note #50). Under `-e -R` with `-E`, a
  dataset left with snapshots of skipped families only was skipped with rc 0 and no word, while the rest
  was copied. The run now names it (`NOT COPIED: ...`) and the daily report carries a WARNING. The run's status,
  the cron lines and the datasets with no snapshots, with Proxmox's own ones only, or excluded by `-X`,
  stay as they were.

## [1.0.36] — 2026-11-30

- **Restore from a disk** (owner note #32). A container without its own snapshot names the datasets
  below it instead of "no snapshots". A key file that does not exist here is said at once, not tried
  as a key (except on a passphrase medium). The time sent for an older restore point lies at most 15 minutes after the chosen
  snapshot, so the plan no longer names a time close to the next one. On a medium with a hex key an
  answer that is neither a file nor 64 hex digits is not tried, and the answer is not logged.
- **Replica history** (owner note #41). The documentation says that a replica's first copy starts at
  the newest snapshot and `--history` decides what later runs bring; the replica's card names the
  snapshots in between.
- **Lab scenario for a slow medium** (owner note #48): `test/slowmedium/run.sh`.

- **The automatic stop is pinned to the stalled run.** The medium monitor stops only the run it
  measured (its PID and start time); if another run holds the medium by then, nothing is
  stopped (rc 5). Every process is checked by its start time just before a signal, so a
  reused PID is not signalled. `zfs-media-gate.sh stop … --expect PID:START` is the pinned
  form; the GUI's "Przerwij bieg" and `stop-replica` stay unpinned. The stall clock is kept
  per run (PID and start time), so a new run with a reused PID starts its own clock; the
  first check after the update restarts every clock once.
- **Stopping a hung replica copy** (owner note #46b). `zfs-backup.sh stop-replica NAME --yes`
  sends TERM to the engine and every process under it (`zfs send`, `zfs recv`) and KILL after 10 s,
  and stops the further sources and datasets of the run too. The job then detaches the
  medium. In the GUI it is "Przerwij bieg" in the replica's edit window. The medium monitor
  does the same by itself at CRITICAL: 6 h with no bytes written, and the alarm line says so.
  `ZFS_STALL_STOP=0` turns that off. The source snapshot keeps its in-flight hold and the
  medium its resume point, so the next run continues where the copy stopped. A process stuck
  in the kernel (D) cannot be killed: the verb says the disk hangs and ends rc 4.
  It also ends rc 4 ("NOT proved stopped") when the run neither ends nor reaches its detach
  within 30 s after the stop.

- **Scrub of a removable replica medium.**
  - **By itself:** after a good copy, the medium gate scrubs the disk before the export when
    the disk's own last scrub is at least 30 days old. It also scrubs when there was none,
    when the last scrub was paused, after a finished resilver, or when its date cannot be read.
  - **Same disk only:** the disk's GUID is checked again after the wait. Another disk under
    the same pool name is neither paused nor exported; the medium monitor warns DO NOT UNPLUG.
  - **Time limit:** the export waits at most 60 minutes. Then the scrub is paused and the
    next good copy of that disk resumes it.
  - **Errors:** errors found, a pool not ONLINE after the scrub, or a scrub that could not
    run make the medium monitor say WARNING, which reaches the mail as [WARNING].
  - **On demand:** `zfs-backup.sh scrub-media NAME --yes`, or "Check the disk now" in the
    replica's edit window. It scrubs to the end; the GUI starts it in the background, a CLI run stays in the foreground. Its log
    (a new `<NAME>.scrub-media.<run>.log` per run in the medium state directory, made before the run starts) ends "SAFE TO UNPLUG" only when this run
    exported the disk; every other END line ends "DO NOT UNPLUG THE DISK.".
  - **Export failed:** while a disk the gate could not export is still imported, the medium
    monitor says WARNING "DO NOT UNPLUG THE DISK", also when the copy itself is current.
  - **Settings:** `MEDIA_SCRUB_DAYS` (0 = off) and `MEDIA_SCRUB_WAIT` in the environment.
- **Vacuum replica** (`vacuum = <family>:<N> ...` on a passive replica; `add-replica --passive
  --vacuum='automated_hourly:48 automated_daily:30'`; in the replica wizard the fourth answer of
  "What should be on the replica's disk?"). For a host with a small rpool and a short retention:
  the copy runs without the mirror, so what the source destroys stays on the disk. After each good
  copy the disk keeps the N newest of each named family. Families not listed are never pruned.
  The history on the disk starts at the first copy. The job must run more often than the source's
  shortest retention window, or those snapshots never reach the disk.

## [1.0.35] — 2026-11-28

- F2 shows a replica copy that has been running for longer than the runs window (#33): a first copy
  started two days ago, with the media gate skipping (rc 75) at every cron slot since, used to drop out
  of `job-stats --runs`, so F2 showed nothing running. An older open start now counts while a live
  `zfs-job.sh` carries its label.
- F2 at 80 columns keeps the "What" column; the relation gives way (its name is in the panel title).
- Row markers `►` / `▼` instead of `▸` / `▾`, which Courier New and Lucida Console (PuTTY) lack.

## [1.0.34] — 2026-11-28

- Replica from a Proxmox replication (pvesr) target (#61): pvesr renames the snapshot being sent to
  `@recv-<pid>-N` and later destroys it. The first copy used to end rc 1 ("order not provable") with no
  bookmark, and every later run refused ("full resend needs '-f'"). When the base's name is gone, the mirror
  finds it by GUID, and the bookmark and the in-flight hold follow the sent snapshot's GUID to its current name.
- `add-replica` and the replica wizard's plan say how long pvesr stops for a replica of its target
  (#62): the whole first, full copy; later copies only their increment. Not refused.
- Media monitor: the progress text names the bytes on the wire when they are ahead of the counted ones, and a
  rate under 1 MiB/s is given in K/s (#63).
- `remove-media-trigger --remove` removes the rule; `--install` still works (#57).
- Mail without `alerts.site`: the subject and sender carry the full host name alone, no "[BEZ FIRMY]"; the
  daily report's first line is "Host: ..." (#64).
- Daily report mail: the subject is written unfolded. Python 3.11 (Debian 12) folded it before an encoded
  word and left the space at the end of the line, so a mail client showed two spaces ("na  źródle").
- Crontab block writer: the counts behind its line-count checks have their own status check.
- In-flight hold and bookmark (REV-20261128-B01): the hold record is written before the hold and names
  the snapshot's GUID; a hold is released, and a bookmark replaced, only when the outcome is proved.
  Changes you can see: a run whose sent point could not be bookmarked while a hold stands (or on a
  pvesr-managed source) now ends FAILED "Unanchored" instead of a warning -- the next run bookmarks it,
  then releases. A hold whose snapshot changed name during the hold leaves the record PENDING and the
  dataset FAILED until it is reconciled by hand (the log says how). A snapshot already held by another
  job is no longer recorded as this run's hold. Released with the Owner's risk acceptance before the
  Reviewer's verdict on the last round (`61ddcbdc`).

## [1.0.33] — 2026-11-27

- GUI F2: a local relation whose one snapshot line covers two datasets ("(a+b)") shows each
  dataset's source prune again; the F3 clean-up count includes them.
- `deploy.sh` re-run: "added ... cron line" only when a line was really added ("moved" when a loose one
  was taken into the block). A line that was
  already in the block keeps its place instead of moving to the end.
- Crontab block writer (`deploy.sh`, `gen-cron.sh`): a failing or killed step while the new block or
  crontab is being staged (sed, awk, a temporary file) now stops with an error and leaves the
  crontab exactly as it was. Before, it could install an empty or cut block and report success.
- `deploy.sh --unpair`: the commands printed for the other side also include `rmdir` of the
  pair-gate state directory (only when empty).
- `deploy.sh --email=X` next to an existing alert config warns that X is not saved, says where
  alerts go and gives the `settings set alerts.email=X --yes` command.
- `deploy.sh --smtp-relay` names the host first (FQDN, addresses, firm) and asks on a terminal;
  without one, or with `--smtp-password-file`, it only prints.
- GUI F2: an idle screen re-reads the runs every minute instead of only repainting (a window left
  open showed the same "read" time for 42 minutes). Column widths follow the window: Relation and
  What grow into free room, and the lowest-priority columns drop first. Wrapping keeps phrases,
  brackets and "number unit" together. The F key bar no longer runs labels into each other at 100
  columns, and a frame footer that is too long drops whole hints.
- GUI: a prune shows its target only ("pve11:hdd/ct → pve11:hdd/ct" is gone). A snapshot-only
  job reads "Snapshots on" + the source and "Target: none -- snapshots only". Snapshot-only runs fold in the
  history like prune. The job panel says "reading the run log…" until the statistics arrive, not
  "no runs".
- GUI F6: the Data column of a replica's run list shows the bytes the run sent (from the run
  statistics; without them, the sum of the snapshots' `written`), and the column that showed
  "connected / disconnected / internal" is named Disk instead of Type.
- Replica wizard, step 3: one window "What should be on the replica's disk?" with three answers.
  The answers are the collector's copy, its snapshots since the first copy (`--passive`); the newest
  snapshot each run, no intermediates (`--passive --history=newest`; points copied earlier stay while
  the collector keeps them); or N versions back (`--keep=N`). The wizard no longer offers "own
  snapshot + mirror of the collector"; the CLI keeps it. A new replica marks the default disk
  "(selected)", not "(current)".

## [1.0.32] — 2026-11-27

- A passive replica's (mirror, `snapget.sh -e -M`) first copy starts at the NEWEST eligible
  snapshot and grows forward: the history on the disk starts at the first copy. From the change of 2026-11-07 it
  started at the oldest -- the one retention destroys next -- and a days-long first copy to a USB
  disk kept it busy: the source's Proxmox replication (pvesr) failed every run, and the
  collector's prune failed with "dataset is busy".
- Prune (`delsnaps.sh`): a snapshot that a running `zfs send` keeps busy (no hold on it, or only
  the send's own temporary `.send-*` holds) is skipped with a line and reconsidered next run
  (rc 0), not an error. Any other hold, a permission error or a clone stays an error.
- `add-replica` (and the replica wizard's plan) warns when a source holds a pvesr target and
  says how to leave it out (`--exclude-child`).
- Replica monitor: STALLED counts the bytes mbuffer moved as well, so a copy whose `zfs send`
  stopped printing its count (its snapshot renamed under it) is not reported as stalled.
- Progress of an `-I` stream counts the snapshots already sent instead of restarting at zero
  for each one; percent and ETA are right.
- The media trigger's udev rule leaves zvols (`zd*`) out; reinstall it with
  `zfs-backup.sh install-media-trigger --install` to get the new rule.
- Mail: without `alerts.site` every subject and sender says `[BEZ FIRMY] <full host>`; the daily
  report's first line is `Firma: X -- host: Y (IP)`. An alarm of no job (growth guard,
  capacity) is item 1 of DO ZROBIENIA and makes the report's subject `[ZFS][ALERT]`.
- Growth guard: the alarm and `--plan` show the pair's logical-data change and whether the
  increment is mostly new data (as an install, +40 % or more) or rewritten in place (between
  -40 % and +40 %); below -40 % no hint. The alarm rule is unchanged.

## [1.0.31] — 2026-11-25

- F2 and the relation's Tasks tab name a snapshot-only run by where the snapshot is taken:
  "remote snapshot" (`[snaponly:]`, taken on the source by the collector) and "local snapshot"
  (a `[dataset:]` section with neither source nor target), instead of "snapshot" / "only snapshot".

## [1.0.30] — 2026-11-25

- Mail identity: the daily report and the alert mails carry the installation name and the
  full host name in the sender and the subject, `[ZFS][ALERT] Site-A pve2.firma.pl: ...`.
  `deploy.sh --site=NAME` sets it (also F10, `alerts.site`); the report's footer says when it
  is missing. `--smtp-relay` warns when the sender is the alert recipient's own address.
- A run skipped because the previous one still runs (rc 75) is information: no mail of its own,
  a grey row in the report with the cause in Polish ("trwa kopia na nośnik ... od ...").
  A snapshot without freezing the guest (rc 8) is a warning, counted apart from errors.
- Daily report: one replica is one row; full dataset names; a remote source reads
  "dataset na host"; a running copy shows in NAJNOWSZA; jobs whose period is longer than the
  report window are not listed as idle.
- Replica medium age: counted from the last completed copy while a copy runs; a first copy
  reports its progress; new alarm STALLED when the copy writes nothing for 1 h (WARNING) or
  6 h (CRITICAL).
- F2 Runs: two views, queue (default) and history, both read down from the "now" line, running
  runs above it with time and data so far; Ctrl-W switches. A replica's running first copy is
  shown. While a run is in progress F2 reads the progress by itself every 5 s and the run list
  every 60 s.
- Replica wizard: the newest snapshot of the dataset under the cursor (time, USED, REFER); a
  dataset without snapshots whose descendants have them says a recursive replica copies those.
- `prepare-media` warns about an SMR disk; the replica plan gives the first copy's time at
  3 MB/s (2.5-4 MB/s measured on an SMR disk over USB).
- Fixed: the transfer rate in the progress records (F2 "· x/s", ETA) is the average since the
  start; it read 0 between `zfs send`'s byte bursts on local copies.
- Fixed: the English replica wizard said "removable disk" for a fixed disk too (step titles,
  the name step, the disk step, formatting, the replica view, the plan's monitor line); it
  now says "replica disk".
- Fixed: a `zfssnapall_inflight` hold left by a failed transfer stayed for good once its resume
  state was gone (target destroyed, `zfs receive -A`); the next transfer now releases it before
  placing its own hold. When that release fails and the hold cannot be shown gone (ssh down,
  `release` not delegated), the member fails and keeps the record, so the hold is not lost. The `-F`/root hint after a failed receive is no longer printed to root.
- Fixed: "dopisane 0B" in the daily report for a long passive replica copy, and no data per run in
  the F2 history. The engines now record each run's transferred bytes and its cron job in the stats
  log (`bytes`, `job`); the report, `job-stats --runs` (`xfers`) and F2 use them, so a job copying
  older snapshots, and a push to a remote target (which read "?"), get a real figure. The report
  switches a job to these figures once its records cover the whole window (a week after the
  update, for a new job a week after its first run); until then it keeps the old measurement.
- Fixed (F2): a replica run's lower panel said "this job has no datasets"; it lists the replica's
  source -> target. The English window wrote sizes with a decimal comma ("551,2 MiB"). A folded
  prune row that started on an earlier day said "since 18:36" without the date.
- Fixed: the Polish daily report showed engine lines in English: the quiesce DEGRADED/DEGRADING
  lines (cause and "Zdarzenia z okresu") and the media gate's "holds ... -- this run leaves it
  alone" skip and "leaving <pool> imported"; they are said in Polish. Other engine text stays verbatim.
- Fixed: the replica wizard's plan said "source is encrypted" when only a child dataset is; it
  now names the encrypted datasets (raw on an unencrypted dataset is an ordinary copy).
- Fixed: byte sums above 2 GiB were clamped to 2147483647 under mawk (progress `wire_bytes`,
  and the size of a first copy, so a source over 2 GiB was measured as 2 GiB and a too-small
  disk was not refused).

## [1.0.29] — 2026-11-22

- `deploy.sh --smtp-relay=HOST[:PORT] --smtp-user=ACCOUNT`: the host sends its mail through
  your mail provider's SMTP server, for networks that block port 25 and servers that refuse
  `root@<host>.lan`. The password is asked for on the terminal before anything changes
  (`--smtp-password-file=FILE` without one), never on the command line. postfix is installed
  on a host with no mail transport (before Phase 1, so mailutils does not pull exim4 in); a
  host whose mail goes through another MTA (exim4, msmtp) is refused before anything changes.
  `main.cf`, `sasl_passwd(.db)` and `smtp_generic` are saved first and put back on any failure
  (installed packages stay, and the run says so), the addresses of this host leave as `--smtp-from`
  (default: `--smtp-user` when it is an address), and the result is read back. Without the option the mail configuration is untouched.
- `deploy.sh`, mail stuck in the queue: the verdict and the test mail show the reason postfix
  recorded and the remedy (blocked port 25, refused sender, failed login, DMARC, TLS, DNS).
- The test mail carries its own Message-ID and reads postfix's log for that message only: a
  message the server refused (bounced) is a failure with the server's reason, and without a
  log line of that message the result is "UNKNOWN", never another message's line. An emptied queue alone (still logged as "LEFT THIS MTA") is no longer the verdict. Without
  `--email` it goes to the host's configured alert address instead of the built-in default.

## [1.0.28] — 2026-11-19

- `install.sh`: the first install in one command. It installs git when missing, clones the
  release repository into `/root/scripts/zfs-snapshot-all` and runs `deploy.sh
  --backup-user=zfsbackup` (other options go to `deploy.sh`). `--check` changes nothing: a
  temporary clone and `deploy.sh --check-only`. Old scripts without `.git` in that directory are
  refused; `--move-old` saves root's crontab, moves the directory aside and points every root
  crontab line that names the directory (`<dir>/x` or `cd <dir> && ./x`) at the moved one, so
  those jobs do not start the new package's scripts of the same name. A crontab that cannot be
  read (anything but "no crontab for root") stops it before the move; a failed install or
  read-back of the repointed crontab puts the crontab and the directory back and stops before
  the clone. At the end it lists root's
  crontab lines outside the package that mention zfs, snapsend, snapget, syncoid or zrep.
- README.md of the development repository: the clone command uses the release repository's
  address, `zfsbackup.git` (it named the development repository).

## [1.0.27] — 2026-11-18

- GUI, browsing a copy: Esc and failures go back to where the browse was started. Enter on
  a snapshot in F4 Copies returns to F4 on Esc, after a failed mount and when the snapshot
  is gone; it never opens the snapshot list or the tree of all datasets. A failed mount
  returns to the partition list when the VM disk has more than one partition. Opened for a
  given copy (F4 from Runs or a relation), Esc in the snapshot list returns to F4. The row
  "from another disk" keeps the full chain (tree, snapshot, partition), one step back at a
  time.
- GUI, F4 Copies: the row for a pool outside relations and replicas (was "other disk", the
  last row, visible only after scrolling to the end) is now `.. [browse]`, the first row,
  pinned above the list: it stays in place while the list scrolls. F4 still opens on the
  first copy; Up or Home reaches `..`. Enter, F7 and F9 on it work as before.
- GUI, F4 Copies: a reload that first showed only `..` (the two-stage read) left the cursor
  on `..`, so F9 offered the restore of a different row; the cursor now stays on its copy.
- GUI, list view keys: grouping by relation is Ctrl-G on F2 Runs and F4 Copies (was F9 on
  F2, F8 on F4), hiding past runs is Ctrl-W on F2 (was F8). Both are labelled on the list's
  bottom frame; the F-key bar keeps only windows and actions on the selected row. F8 and F9
  on F2, and F8 on F4, now do nothing.
- GUI, F4 `.. [browse]` opens about three times faster: the list of datasets with snapshots
  is read with two `zfs list -r` calls per pool instead of two calls per dataset (pve10, 115
  datasets: 12 s -> 4 s; the rest is listing the host's snapshots).
- GUI, F9 Restore opens faster for a relation with another host: `restore --plan` loads the
  connection without reading the source's signed scope (six ssh calls before; pve10 ->
  pve9b: 2.5 s -> 0.5 s, the same plan). A real restore still reads and verifies the scope.

First install from zero (a PVE 6.4 / Debian 10 host, 2026-11-18):

- `deploy.sh` checks that `awk` matches POSIX character classes and installs `gawk` when it
  does not. Debian 10's mawk 1.3.3 matched no `[[:space:]]`, and gen-cron refused every
  relation ("has no 'tiers'") while the dependency table said `[ok] awk`.
- New relation wizard: when the chosen account does not exist, it asks to create it
  (`deploy.sh --backup-user`) before the plan, instead of a rejected plan without Run.
- New relation wizard, local copy, existing copies (a reinstall, or disks brought in with
  large copies): choosing a target where the first copy would be full while copies of the
  same data with a common snapshot lie under another dataset asks "To <that one> / To
  <chosen>"; copies with a common snapshot in another layout than `<target>/<source>` are
  listed with the `zfs rename -p` that makes them usable. Before, this showed only in the
  side panel, which appears from 110 columns. The same question is asked after Ins
  (a new dataset as the target). The full-copy estimate no longer counts a child dataset twice (its parent's USED
  already holds it).
- `deploy.sh` installs `ntfs-3g` (optional): browsing a Windows guest's copy refused "no
  NTFS driver" on a kernel without `ntfs3` (PVE 6.4).
- Local copy for an account (`--local-user`, `--install`): the guest-freeze grant is added
  when the template freezes guests the account may not freeze; a mounted landing dataset
  with no snapshots and under 1 MiB of its own data is unmounted and set `canmount=noauto` (the account cannot
  unmount it for the first full receive). If any read of the landing fails, `--install`
  refuses instead of unmounting, and it reads each dataset again right before the unmount.
  The plan names both. The install-time freeze
  check now reads local copies too (it read only `snapsend.sh` and `snapget.sh -s`).
- `deploy.sh` creates the account's `cron.log` and stats log as the account's and hands a
  root-owned one back; `zfs-job.sh` says in words (stderr, syslog) when it cannot write the
  first line of its log -- before, bash printed only "Permission denied" and the GUI
  showed rc=unknown.

Clean Debian 12 from zero (2026-11-18):

- `local-backup` refuses a source with children when `--recursive` is not given. Before,
  `--source=rpool/data` copied the container alone, without its VM disks; the plan said
  nothing and every run ended rc 0 with only a warning in the log. The refusal names
  `--recursive=flat` (what the wizard uses), `atomic` (one recursive snapshot of the
  subtree) and `no` (the source alone, the old behaviour). The wizard always passes `--recursive=flat` and is not affected.
  A children listing that cannot be read is refused too; it no longer counts as "no children".
- `local-backup --install` for an account that exists but has no checkout of its own (its
  first creation died after `useradd`, e.g. at `git clone`) finishes its deployment
  (`deploy.sh --backup-user`) instead of refusing with "run deploy.sh --backup-user".
- ZFS before 2.1 (PVE 6.4, Debian 10): every job started by cron failed with
  `zfs: command not found`, because cron gives `PATH=/usr/bin:/bin` and those ZFS versions
  have `zfs` and `zpool` only in `/sbin` and `/usr/sbin` (ZFS 2.1+ adds `/usr/bin/zfs`).
  The delegated account's jobs all failed. Root's pool check sent "the pool probe failed"
  every day. A manual `run-relation` worked because it inherits the login shell's PATH.
  Each script that a crontab line starts directly now adds `/usr/local/sbin`, `/usr/sbin`
  and `/sbin` to its PATH. An installed host is repaired by its ordinary update; no crontab
  edit is needed.

## [1.0.26] — 2026-11-17

- `add-replica` refuses a source with an encrypted dataset whose key is not loaded unless
  `--raw` is given (or the dataset is left out with `--exclude-child`). A plain send of it
  fails ("dataset key must be loaded"), so such a replica failed on its first run. The GUI
  wizard already adds `--raw` for an encrypted source.
  When `zfs list` cannot answer (an error, an empty or malformed answer), `add-replica`
  refuses as well and shows the error, instead of taking it as "no locked key".
- New relation wizard: the step counter no longer jumps. Step 1 (the kind) shows no total,
  since the total depends on the kind; the window "snapshots of our family are already on
  the source" no longer counts the source-retention step before it is answered (a local copy
  showed 7, 8, 7 while the chain question was open).
- English GUI, restore window: `<pool>/restore` instead of the Polish `<pula>/restore`.

## [1.0.25] — 2026-11-16

- `deploy.sh --uninstall` refuses while a `delete-relation` is still waiting for its source
  half (it did not complete, e.g. the source was unreachable). Before, the relation record already said `removed`,
  so uninstall deleted the record the retry needs (U1). The record now says, before any
  step runs, that the source half is owed; if that cannot be written, nothing is done. A
  removed record from an older release does not say whether its source half was done, so
  it blocks `--uninstall` too: `zfs-backup.sh delete-relation NAME --yes` checks the source
  and frees the name (`--keep-source` if the source host is gone).
- Deployment guide, step 1: a host where neither default dataset (`rpool/data`,
  `rpool/ROOT/pve-1`) exists (system on ext4 or LVM, data in another pool) names its datasets with `--grant-datasets=` (D1).
- The weekly statistics attachment is named with the host's full name
  (`statystyka-pve1.example.net-<date>.html`): two sites each with a `pve1` no longer overwrite
  each other's attachment when saved.
- Statistics page: a remote-snapshot relation's jobs (`snaponly_src__<relation>__<tier>` prunes,
  `<tier> snapshot (<label>)` snapshots) sit under their relation with their tier, instead of
  one section per raw job name and a "missing" line without a tier. A passive copy shows no
  per-tier volume or rate (it takes the newest snapshot whatever its tier), only the relation's
  total. A host with no job of its own says so instead of an empty page.

## [1.0.24] — 2026-11-16

- Self-update takes a republished release history: when the release repository's `main`
  shares no commit with the host's checkout but has exactly the same files, the hourly
  update moves to it (rollback point recorded) instead of failing `--ff-only` forever.
  `deploy.sh` does the same for root's and the delegated account's checkouts. Any other
  non-fast-forward history is still refused.
- New-relation wizard: a passive copy's template list no longer marks templates `[zamraża]`
  (`[freezes]`). A passive copy creates no snapshot, so it never freezes guests (U140).

## [1.0.23] — 2026-11-15

- **A copy of a Proxmox replication target is planned again when pvesr's receive took a
  snapshot from under it.** On a dataset with `@__replicate_` snapshots (no holds there, by design), pvesr's `zfs recv -F` can
  destroy a snapshot the copy already planned. When a copy of existing snapshots (`-e`, or after a
  quiesce) fails at a step and a snapshot that step named is gone, both engines now plan the
  dataset once more, as soon as no `zfs recv` into it is running (waiting at most
  `PVESR_WAIT_MAX` s, default 900). Other failures are not retried; a second failure stands.
  `PVESR_WAIT_MAX`, `PVESR_WAIT_STEP` and `PVESR_RETRY_DELAY` are read as decimal seconds
  (0..86400); any other value takes the default.
- **ZFS's own reason is kept in the log.** The second line of "WARNING: could not send X@Y:" --
  "incremental source (...) does not exist" -- was stripped as progress; only `zfs send -v -P`
  lines (`size`/`full`/`incremental` or a time, then a tab) are progress now.
- **F6 says why a disk is the wrong one (U190).** When the connected pool of a removable
  replica has the replica's pool name but an ID that is not one of its disks (re-formatted, or
  another disk), the removable-disk line names both IDs and the way to assign the disk: change replica,
  step removable disk, the pool marked (current) -- adds its ID, no formatting. `list-replicas
  --json` carries `wrong_why` (`guid`, or `dataset` for the gate's other refusals) and
  `wrong_guid` (the pool's ID); both are empty in every other state.

## [1.0.22] — 2026-11-13

- **GUI wording, Polish and English, reviewed as an admin reads it.** Internal terms are gone
  from the windows ("czasownik"/"verb" is now "polecenie"/"command", seed, profile and engine
  names, a developer note). One name per thing: pruning is "czyszczenie", a run is "przebieg",
  the button is "Uruchom"/"Run", a failure is "BŁĄD"/"FAILED", the thresholds are "krytyczny" and
  "ostrzegawczy", child datasets are "potomne", templates are "wbudowane"/"built-in". The top bar
  reads "ochrona pojemności · monitor przyrostu". English fixes: a ZFS bookmark is no longer called
  a "tab", "medium" is now "removable disk", and labels that were left in Polish are translated.
  F6's column is "Przebieg". Keys, commands and screen layout are unchanged.

## [1.0.21] — 2026-11-13

- **Under `-R`, a quiesced dataset whose window snapshot is missing fails** (REV-20261112-197
  round 5, both engines). Before, a member left empty, fully `-E`-excluded or without the `-m`
  family was skipped as scaffolding and the run reported success without copying it. Also under
  quiesce: a snapshot that disappears after selection fails the dataset; a resumed interrupted
  transfer no longer ends the dataset before the window's snapshot is copied; `-s` checks that the
  window's snapshot exists; `snapget.sh`'s local snapshot-only mode no longer takes a second,
  unfrozen snapshot. Passive runs (no window) are unchanged.
- **A quiesced run copies the snapshot its own window made** (REV-20261112-197 round 4, both
  `snapsend.sh` and `snapget.sh`). Before, it took the newest snapshot of the `-m` family, which
  could be another job's snapshot made between the window and the copy. Such a copy made the
  target depend on a point the other job owns and, with `--source-keep`, later prunes. If the
  window's snapshot is gone before the copy, the run now refuses.

- **An active replica with `keep` keeps only its newest own snapshot on the source** (W5-1; one per medium when it has several). New
  `snapget.sh --source-keep=N`: after a successful pull of the snapshot the run made with `-m`
  (not under `-r`; under `-R` each dataset is pruned on its own), the job's own older snapshots
  (exact `-m` prefix plus the engine's timestamp, or its quiesce crash form) beyond the N newest
  are destroyed on the source, and only those a run of this same target made (the run stamps its snapshot on the source with
  the user property `zfsbackup:srckeep-owner`, naming the target and its pool GUID, so two
  rotating disks of one pool name are two owners; a successful quiesce window's snapshot is
  stamped too) and the target holds (by GUID); a snapshot without
  that stamp (older history, an `-H` seed, one made by hand) is never pruned: with two media
  of one replica, each medium's head stays on the source until that medium's own next run, so
  one medium never takes another's base, even when a bookmark could not be made
  (REV-20261112-197). Other families and other jobs' snapshots are never touched; a
  failed listing or destroy is a warning, not a failed run; `-n` destroys nothing. Refused with
  `-e`, with `-s`, without `-m`, or without `-i`; `snapsend.sh` refuses it (pull-only).
  `gen-cron.sh` passes `--source-keep=1` only to an active replica with `keep = N` that runs
  with `-i` (an explicit `history = all` or `auto:N` gets none); the mirror variant (`-m P -M`)
  does not get it, because under `-M` the medium follows the source, so the pruning would delete
  the medium's copies too.
- **A passive copy never adopts a Proxmox-reserved snapshot** (W5-2). Under `-e` both engines skip
  `__replicate_`, `vzdump` and `__migration__` as the newest/base, with or without `-E`. An `-m`
  that names one of those families (for example `-e -m __replicate_`) opts that family out. A
  dataset with only reserved snapshots now refuses under `-e` ("Every source snapshot on
  '<dataset>' matches an -E exclusion"); under `-R` it is skipped as scaffolding. Reserved
  snapshots already on a medium stay (the mirror never removes a reserved family); remove them by
  hand once.

## [1.0.20] — 2026-11-12

- **A mirror keeps a snapshot that was renamed on the source** (REV-20261112-196). `-M` (sync
  relations, removable replicas) now decides "gone from the source" by GUID. A snapshot renamed
  on either side stays. A snapshot that only shares a name with a source snapshot, with another
  GUID, is not on the source. When either side's GUID list cannot be read, or does not name
  exactly the snapshots of its name list (empty, partial, or changed while read), nothing is
  deleted.
- **The bookmark path keeps the safety checks** (REV-20261112-195):
  - A push onto a sync or exact (`-t`) path whose copy was written to after its newest snapshot
    is refused there too. Before, a bookmark-backed increment skipped that check and `zfs recv -F`
    rolled the write back.
  - When the snapshots between a bookmark and the newest one cannot be listed in full, the run refuses
    and the next run tries again. Before, it sent a single diff and those snapshots never arrived.
  - `-T` applies to an increment from a bookmark too, measured from the bookmark's creation.
- **A release refuses a change no review covers** (`release/coverage-gate.sh`). The gate compares
  the run-time package of the published release (read from the release repo's `origin/main`) with
  the candidate. Every shipped file that changed, was newly shipped or stopped being shipped must
  be reached through submitted review ranges: each response names `implementation:` and
  `<!-- base: <sha> -->`. That includes edits made inside a merge. A file's state is its mode
  and its bytes after the release scrub, so a chmod or a scrub change that rewrites a shipped
  file needs a review as well. A resubmission of the same review keeps its earlier ranges as
  `<!-- submitted: <base> <sha> -->` lines, so narrowing `base:` does not drop earlier work.
- **Attaching a removable replica medium** (REV-20261112-194):
  - A replica source whose name holds `:` (`tank/data:part`) is copied as a local dataset.
    Before, the engine read the part before the `:` as an ssh host, while the media gate
    checked the name as given.
  - A medium is refused as "a different lineage" only when no target snapshot shares a GUID
    with a source snapshot or bookmark. A snapshot renamed on either side counts. Unreadable
    evidence no longer leads to a refusal or to `zfs destroy` advice.
  - A medium imported before the run (by an interrupted run of ours or by an operator) gets
    the same lineage and free-space checks. On refusal an operator's import stays imported.
  - A source tree that cannot be listed in full no longer counts as "no new data", so the copy
    is not skipped on that basis.

## [1.0.19] — 2026-11-12

- **A copy no longer loses snapshots the source pruned while the collector was away.** When the
  target's newest snapshot was gone from the source but an older one was common to both, the
  older one became the base and `zfs recv -F` discarded the newer snapshots on the target, even
  though the source's `tgt-` bookmark still marked them. For a single dataset (not `-r`) the bookmark
  is now the base; the
  increment goes `-i` bookmark → the oldest snapshot after it not excluded by `-E`, then `-I` to
  the newest, so the snapshots made in between arrive too (with `-i`: the single diff only). Proxmox `__replicate_` snapshots are
  never the first step. A dry run (`-n`) plans the same base. The same loss was measured on a
  replica disk that keeps N versions; the same code path serves it.

## [1.0.18] — 2026-11-11

- **A replica disk that comes back after retention gets an increment again** (REV-20261111-B01):
  once the collector's retention had pruned the snapshot the disk holds, the media gate refused
  the disk as "a DIFFERENT lineage", though the source bookmark still anchors the increment.
  The gate now counts a source bookmark with the disk snapshot's GUID as the shared point.
- **A copy killed as a whole leaves no false orphan alarm** (REV-20261111-B01): on
  TERM/INT/HUP the engine closes its own progress records as interrupted (F4: PRZERWANY).
  Before, they stayed "running", and 30 minutes later the pool-capacity check reported an
  orphan.

- **Mail subjects say what kind of mail it is** (U184): `[ZFS][REPORT]` the daily summary,
  `[ZFS][WARNING]` a warning, pool capacity or data growth (formerly `[ZFS CAPACITY]`,
  `[ZFS GROWTH]`), `[ZFS][ALERT]` a failed run. Mail rules matching `[ZFS]` keep working;
  rules matching `[ZFS CAPACITY]` or `[ZFS GROWTH]` need the new subject.
- **GUI, from the lab walk:** F2 opens on the newest finished run once the run history arrives
  (it stayed on the last upcoming run); F4 shows a replica's medium in F6's words -- "WRONG
  DISK" or "CONNECTED" (pool not imported) instead of "medium not connected"; F2 shows a
  source-retention tier as "hourly", not "src_hourly".
- **A quiesced tier of a dataset that is not a guest disk no longer fails every night** (U188):
  the remote quiesce run used to check the account's privileges before looking for a guest,
  so a delegated account without `--allow-quiesce` turned every such snapshot into a `_crash_`
  set with exit 8. With no `vm-N-disk-M`/`subvol-N-disk-M` in scope it now takes a plain
  snapshot and exits 0; a scope with a guest disk is checked as before.
- **The growth guard also watches sources of "snapshots on the source only" relations**
  (U172): on the collector, `growth-guard.sh` reads the remote entries of its retention lines
  and measures the source's increments over ssh with that line's own options (key, known
  hosts, port), under the collector's `[growth]` thresholds; the alarm subject names the source,
  the dataset and the relation. A host with no config of its own has nothing to watch: exit 0,
  no mail (U173; it used to mail "the guard is not working" every hour).
- **A passive local copy fed by pvesr runs after the replica brings the snapshot** (U181):
  `local-backup --passive` moves each tier's copy time to 10 minutes after the pvesr run that
  brings that tier's snapshot (a daily copy at 01:11 behind a `*/2:00` replica runs at 02:10),
  and its monitor thresholds add the replica interval to the template's (daily 32h/50h instead
  of 30h/48h).
- **A freshly formatted replica disk is checked before it is called ready** (U185):
  `prepare-media` waits until a plain `zpool import` lists the new pool, and refuses otherwise.
  The GUI no longer drops a refresh asked for while another one is running.
- **A passive replica no longer reports "could not record what ... now holds"** after every
  good run (U187). It never skips by design, so the record was never needed.
- **A connected replica disk shows how full it is** (U186): F6 has a `Used` column and the
  medium line says `used N% (X of Y)`; `list-replicas --json` carries `medium_size` and
  `medium_alloc` in bytes while the disk's pool is imported (empty otherwise).
- **The replica wizard shows each dataset's snapshots** (U175): the dataset tree has the count
  (`list-datasets --own-snapshots` gives `snapshots`, every family) and, at zero, the note that
  a passive replica will not copy it.
- **F2 reads newest first and folds one relation's datasets** (U166, U171): upcoming runs (the
  next 6 h only) are on top, past runs below the `now` line, and the cursor starts on the latest
  finished run. Cron lines of one relation, task and tier that start at most 5 minutes apart (one
  line per dataset, spread over free minutes to spare the link; U189) are one row `N datasets` with the worst result (`FAILED 1/3`) and the longest time;
  Enter expands it to one row per dataset with its full path. Cron is unchanged.
- **F4 shows a replica copy in progress** (U170): a replica dataset with no snapshot yet says
  `copy running` while the copy runs, and `interrupted, will resume` when a cut-off receive left
  a resume token (`zfs-tree --json` carries `resume`); the pair panel shows the state and how
  full the medium is. The `other disk` row has its own name.
- **F2/F3 show every run of every job** (U176): a row finds its runs by the label of its own
  cron line. A snapshot-only relation's snapshot rows, the daily/weekly/monthly rows, and a local
  prune row made of several datasets took another line's label and showed no runs (or another
  line's runs).
- **F6 shows a running copy and the current medium state** (U174, U180): `list-replicas --json`
  has `running_since` (the gate's run record, live pid); the row and the medium line say
  `kopia trwa od ...` (`copy running since ...`) instead of the last finished run. F6 reads the
  replica list again on entry and every 15 s while it is open. A disk just inserted, its copy
  waiting (`replica.insert_wait`), reads `disk connected, copy in ~N s` instead of `disconnected`:
  `run-replicas --on-insert` records the wait per device and `list-replicas` gives `insert_in`.
- **A stopped run is shown as interrupted, not running for ever** (U167): `job-stats --runs`
  gives rc `-2` to a run with no END whose `zfs-job.sh` process is gone; F2 says `PRZERWANY`
  (`INTERRUPTED`). Where other users' processes cannot be read (hidepid), it stays running.
- **Removing a replica removes its state files** (U169, U178): `remove-replica --install`
  has the gate (new verb `forget`) delete the replica's files in `/var/lib/zfs-snapshot-all/media/`;
  a copy running at that moment is named in the plan and in the Del window (new gate verb
  `running`) and is not stopped.
- **A replica copy stopped by SIGTERM still exports its disk** (U182): the cron line runs the
  gate's `detach` even when the whole job's process group is killed.
- **A first copy that cannot fit on the disk is refused** (U183): before writing, the gate adds
  up the sources that have no copy on the medium yet, compares that with the free space, and
  exports the disk when it is short. The `add-replica` plan (and the replica wizard before
  EXECUTE) says how big the first copy is and, with the medium's pool imported, how much is
  free, with `!!!` when it cannot fit.

- **A ZFS disk whose pool name and GUID cannot be read starts no replica on insertion**
  (REV-20261109-193). In 1.0.17 such a disk ran every on-insert replica; now the insertion is
  logged and nothing runs. Runs by schedule or by hand are unchanged.

## [1.0.17] — 2026-11-09

- **The GUI title bar shows the package version** (`zfs-snapshot-all 1.0.17`), read from the first
  version heading of this file shipped next to the program; no doubt about which release is running.
- **The replica wizard recognises the broken udev rule as installed on hosts.** 1.0.16 looked for
  a backslash at the end of a line; on pve1 the rule written up to 1.0.15 was one line with the
  backslash in the middle (`... zfs_member", \  RUN+=...`). Any backslash outside a comment now marks
  the rule as old, and the plan renews it.
- **Connecting a disk starts only the replicas whose medium it is.** The on-insert run reads the
  disk's pool (name and GUID, from `blkid`) and runs a replica only when the GUID is one of its
  disks, or, for a replica without a GUID list, when the pool name matches. A disk whose name and GUID `blkid` cannot read runs every
  on-insert replica, as before. Before, any ZFS disk
  ran every on-insert replica. Measured on pve1, 2026-11-09: a benchmark disk produced a replica
  run that skipped and showed as "Last run OK"; a disk just formatted by the wizard, whose GUID
  is saved only at EXECUTE, was refused with rc 2 and an alert. A run by schedule or by hand is
  unchanged: the gate still refuses a wrong disk loudly.
- **A failed on-insert run no longer blocks the next connection.** The udev rule now calls
  `systemd-run --collect`. Without it the failed transient unit stayed loaded, and systemd-run
  refused every later connection of a disk with the same kernel name ("Unit ... already
  exists") until a reboot or `systemctl reset-failed`. Re-run `install-media-trigger --install`,
  or let the replica wizard renew the rule: it treats a rule without `--collect` as old.

## [1.0.16] — 2026-11-09

- **The udev rule from `install-media-trigger` is now valid.** It was written as two physical
  lines joined by a trailing backslash; systemd-udevd 247 (pve1, PVE 7.4) read it as one line with the
  backslash inside, logged `Invalid key/value pair, ignoring`, and dropped the rule, so
  plugging in a disk never started `run-replicas --on-insert`. The rule is one line now.
  **Re-run `install-media-trigger --install` on every host that installed the trigger:** it
  rewrites the rule file unconditionally. The replica wizard (GUI) treats such a two-line rule
  as old and renews it in its plan, as it does a rule without `--on-insert`.
- **USB disks get a deep queue at every attach.** A disk behind `usb-storage` comes up with
  `nr_requests=2`, and `zfs recv` onto it wrote 10 MB/s; with 128 it wrote 65 MB/s (WD My
  Passport 2 TB, OpenZFS 2.1.11). The setting is lost at every unplug, so the media gate raises
  `nr_requests` to 128 on every USB whole disk below that, just before `zpool import`
  (never lowered, non-USB disks untouched, silent when sysfs is read-only). `prepare-media`
  does the same before `zpool create`. One shared function in `lib-backup-common.sh`; the gate now
  sources that library from its own directory (it is deployed beside it) and exits 2 if it is missing.
- **`prepare-media` warns when a USB bridge hides the sector size.** If the kernel's
  `physical_block_size` is smaller than what `smartctl -i` (or `-d sat`) reports, the plan says so.
  The pool is created `ashift=12` regardless, as before.

## [1.0.15] — 2026-11-07

- **A passive source with no snapshot at all is no longer a failed run.** Under `-e -R` (a
  passive replica with `recursive = yes`, a passive copy with `recursive = flat`), a subtree with no snapshot anywhere has
  nothing to copy. The run now says so on stderr, which the job log keeps ("nothing to copy") and ends rc 0. Before, it
  ended rc 1, so one empty source, such as a pool's `data` dataset holding only a container
  without snapshots, failed the whole replica. A subtree whose snapshots exist but none can be
  adopted (another family, or all excluded by `-E`) still fails, as before, and so does an empty subtree under atomic `-r`. Both engines.

## [1.0.14] — 2026-11-07

- **Excluded families stay excluded under `-r` and `-H`.** 1.0.13 kept `-E` families out of an
  incremental on a single dataset. Three cases still let them through:
  - An atomic recursive job (`-e -r -E`) checked only the root's own snapshots. An excluded
    snapshot that only a child has (pvesr's `__replicate_` on a guest disk) still went in the
    single `-R -I` stream.
  - The first copy under `-r` or `-H` is one `zfs send -R` stream. It carries every snapshot before
    the one it names, children included.
  - After such a first copy under plain `-H`, the following steps went without `-R`. The children
    then stayed at the starting snapshot, and the run still reported success.

  Now, for a stream that carries children (`-r`, or the first copy under `-H`), the engines plan the interval
  over the whole subtree, by creation order. The first stream
  starts at the newest root snapshot with no excluded snapshot at or before it, and every later
  step carries `-R` when that first stream did. When no such starting snapshot exists, the run
  sends nothing and says why. The engines' `-R` option (one job per dataset) is unchanged.
- **An active replica after pvesr.** For a replica job without `-r`, on a disk that Proxmox VE
  replicates to this node, pvesr's
  receive destroys the replica's own snapshot but leaves its bookmark. The next copy continues
  from that bookmark, as one increment. This was measured with real pvesr on 2026-11-07. A test now
  reproduces the effect (the snapshot destroyed, the bookmark kept); the engine did not change.
- **Passive means the newest existing snapshot, not the current state.** The relation and replica
  wizards say so in the passive choice window and in the plan; ESENCJA/ESSENTIALS and
  JAK-TO-DZIALA/HOW-IT-WORKS say it too. A passive
  copy or replica takes no snapshot itself. The target holds the state of the source's newest
  snapshot, which may be old, and a dataset without snapshots is not copied. Only the mode with its
  own snapshots copies the current state.

## [1.0.13] — 2026-11-07

- **Which installation a mail is about.** A new setting, `alerts.site` (F10, or `zfs-backup.sh settings set
  alerts.site=Site-A --yes`), names the installation. The subject of the daily summary and of an
  alert mail (immediate mode) then reads `[ZFS] Site-A pve2 ...`; with a sendmail, the sender reads
  `zfs-backup Site-A pve2`.
  Without it the subject carries the host's full name (`pve2.example.net`) rather than the bare `pve2`,
  which several firms can have.
- **The first copy of a replica carries the history.** A new mirror replica (`snapget.sh -e -M`)
  used to start from the newest snapshot only, so the older ones never reached it. Its first copy
  now sends the oldest eligible snapshot in full and then every later one up to the newest. A
  replica made before this change keeps what it has; only "Start over on this disk" (F6, Enter, `e`) fills it in. `-i` and `-H` keep their
  own rules.
- **Excluded families stay excluded inside an incremental.** `zfs send -I` carries every snapshot
  between its two ends. With `-E` (for example a replica that excludes `__replicate_`), an
  excluded snapshot between the last common one and the newest still reached the target. This
  applied to the first copy and to every later run, in `snapget.sh` and `snapsend.sh`. When an
  excluded snapshot lies in that interval, the engines now send the same data as a chain of `-i`
  steps through the snapshots that are not excluded. Snapshots copied earlier are not removed.
- **A family name in `flags` is checked as written.** `-E a*b` in a hand-edited `flags` used to
  pass the check whenever a file matching `a*b` existed in the directory `gen-cron.sh` ran from.
- **Runs and job statistics with overlapping runs.** A second start of the same line while the
  first one still runs ends at once with rc 75; its end took the start time of the real run, so
  that run showed no duration and the skip counted as a failure. Ends now pair with the newest
  open start, and rc 75 is not a failure (job table, Runs, the digest).
- **Last run of a replica.** When a skip (rc 75) and the real run ended in the same minute, the
  skip could be shown as the last run (0 s, and "ERROR (rc=75)" in the details). The last run is
  now the one that ended later to the second; a skip does not count in the average or maximum
  time; the details say "skipped" like the list.

## [1.0.12] — 2026-11-05

- **apt 404 on a dependency** (first install on a Debian 11 source host): the 404 fallback of
  1.0.11 pinned only the package it installed, so `git` from the main archive still pulled
  `git-man` from the security archive and the wizard's source preparation failed. Every apt
  install the tool does (`deploy.sh`'s dependencies, git and sudo on the source) now also pins
  each package named in apt's 404 lines to its newest version outside the security archive, up
  to three tries.
- **Deployment guide:** the first `git` on Debian 11, before the package exists, names the same
  pinning by hand (`git` and `git-man`).
- **One replica, one run at a time.** A copy still running when the next trigger comes (schedule
  or a re-plug) is not started a second time: the new run ends with rc 75 and says since when the
  copy runs; its detach no longer exports the disk under the running copy. The age monitor reports
  a running copy as OK (WARNING past the critical age).
- **New replica on a disk already attached:** the wizard asks whether to start the first copy now
  (in the background, as F7).
- **`prepare-media` creates the pool with `ashift=12`.** USB bridges report 512-byte sectors on
  4 KiB disks; ZFS then chose `ashift=9` and every write became a read-modify-write.
- **F2 Przebiegi:** finished runs of the last 72 h (was 12 h); a running run is always listed, also
  after F8 and when it started before the window. The idle screen is redrawn whole once a minute,
  so a console broadcast no longer leaves garbage on it (Ctrl-R does the same at once).
- **F4 Kopie** of a snapshot-only relation lists the guest disks replicated by `pvesr`.
- **gen-cron:** two datasets with the same basename in one relation get distinct notify labels;
  the relation install (`zfs-backup.sh`) no longer refuses a block where only such a label changed. Commented-out
  `snapsend`/`delsnaps` lines in root's crontab no longer block the install.
- **delete-relation** also removes the relation's progress records; the capacity monitor reports a
  record whose process is gone as orphaned (and marks it dead) instead of a hung copy.
- **`deploy.sh`** ends with the next step (`zfs-backup gui`) instead of hand-written cron recipes.
- **Replica wizard:** the cron field names its five fields, minute first, with examples.
- **A long copy from a Proxmox VE replicated disk is no longer reported as failed.** Proxmox VE
  replaces its `__replicate_` snapshot every few hours and a dataset carrying them is not held, so a copy
  running longer than that found the sent snapshot gone and said `VERIFY FAILED`. The snapshot's
  GUID is recorded when it is sent and proves the copy when the source no longer has it.
- **First copy:** a target dataset that does not exist yet is no longer logged as "Could not list
  the snapshots ... failure".
- **A passive replica skips snapshot families like a relationship does.** `add-replica
  --exclude-family=A,B` (with `--passive`) gives the copy the same `-E` exclusions a relationship
  has; the replica wizard sets `__replicate_,vzdump,__migration__` for a passive replica that has none, so the
  copy stands on the tool's own snapshots instead of the ones Proxmox VE replication renames and
  replaces every few hours. `list-replicas --json` shows the list as `exclude_family`.
- **A replica run that cannot record itself does not start.** If the gate cannot create or open its
  lock, or write and read back its run record (state directory not writable, a directory where the record
  belongs), attach stops with rc 2 before any import. A detach that finds a record it cannot read
  does not export the pool (it says DO NOT UNPLUG if the pool is imported).
- **Snapshot family names are checked.** `--exclude-family` (add-replica, add-client, rux,
  local-backup), `exclude_family` and `-E` in `flags` accept letters, digits and `_ . : -` only;
  gen-cron refuses `flags` that contain `;`, `&`, `|`, `<`, `>`, a backtick, `$(` or a newline,
  because the value is copied into root's crontab line unchanged.

## [1.0.11] — 2026-11-05

- **No false "monitor BROKEN" and no failed bookmark prune from a pipe** (U149, U165). Under
  `pipefail` a reader that stops early (`grep -q`, `grep -m1`) made the writer die of SIGPIPE, and
  a root the list did contain read as missing: `check-snap-age.sh -R` paged "descendant list does
  not contain the root itself", `delsnaps.sh -R` failed the bookmark prune. The monitor and the prune
  use here-strings; 57 `| grep -q` readers in the other `pipefail` files became `grep_q` (reads to the
  end); the rest are counted with a reason by a ratchet in `test/evalfree`. `cron_block_source` reads
  the block with `awk`, so `list-jobs --json` no longer carries a `sed: ... Broken pipe` line.
- **gen-cron** warns when two tiers of one dataset share a minute and their hours meet (the shape
  that lost the lock with rc=75).
- **Quiesce whitelist preflight:** installing a `-q` line warns about a guest outside
  `/etc/zfs-quiesce-allow/<account>`; a `zfs list` that fails during that check says UNKNOWN with
  the dataset and the reason instead of reporting no gap.
- **New relation with an excluded child** (e.g. `photos` under `[-] hdd/data`): the first copy no
  longer fails with "-X needs -R" -- `-X` is written only to a section that rides `-R`.
  Pairing creates the pull root as `<target>/<landing>` (`deploy.sh --pair --landing=`), no extra
  empty `<target>/<peer address>`.
- **`deploy.sh --uninstall [--yes]`**: the inverse of a plain deploy -- the tool's cron blocks,
  accounts it created (with their delegations and quiesce grants), links, host scripts, its
  directories and the `zfsalert` group; datasets, snapshots, packages, logs and the checkout stay.
  It refuses while the host still takes part in a relationship and names the verb for each.
- **apt 404 on Debian 11:** one more try with the newest version outside the security archive, said
  in the log; `check_dep` keeps apt's last `E:` line; `--join` installs sudo before its first
  change (`--check-only` then reports `[missing] sudo` on a host without it).
- **Pairing:** `delete-relation` on one side of a two-way pair named after the hosts no longer
  removes `relationships/<name>` while the pair gate still uses it (the reverse relation stopped
  with PAIR_UNKNOWN).
- **First install** (from-zero tests on the lab): `check-source` takes a directory as the package
  only with `.git`; the first `git` in an old directory fetches before moving anything aside; the
  failure window starts with the FATAL line; `--unpair` on a join manifest points to `--leave`;
  zero delegation names the pools and `--grant-datasets=`; `delete-relation` without a peer prints
  no empty name; the deployment guide clones into `/root/scripts/zfs-snapshot-all`.
- **GUI language:** ESSENTIALS/ESENCJA say how to switch the GUI, which starts in English
  (`gui.language` = en): F10 `language` or `settings set gui.language=pl --yes`. `list-replicas` without a root config is an empty
  list, so a host whose only relation runs on a delegated account shows no "no answer" header.
- **GUI:** a failure or a rejected plan returns to the wizard summary with the answers kept; Esc in
  the name window is Back; remote-snapshot texts do not speak of copying; a dataset added to a
  remote-snapshot relation without snapshots waits for its first run instead of showing "up to
  date", and does not hold the whole tier waiting while the others have snapshots; the edit plan says the
  first snapshot/copy comes "at the next cron run"; the "already on the source" list skips excluded
  datasets; the Datasets row of a change shows the new list; a tier repeated by two monitor groups
  names its group on F3; two Polish words in the English GUI (the plan's `(^name$ ...)` hint, the
  frame's "Enter window") are translated.

## [1.0.10] — 2026-11-04

- **The daily mail is a table of relations.** Subject (Polish, like the mail): "OK, N relacji" or
  "K z N relacji wymaga uwagi", plus any pool that is not ONLINE or is at least 80% full. Body:
  every relation with its newest run and its state in the GUI's words; DO ZROBIENIA only when
  something needs action -- failed jobs with the datasets they act on and the cause, read from the
  run's own lines in cron.log (for exit 8, the first "Quiesce:" line); runs without quiescing;
  stale or unanswering monitors; pools. All pools of the host in the header; one line for the week. Removed relations are not shown. The full statistics come as an HTML attachment,
  one section per relation. Sent with `sendmail -t` as "zfs-backup <host>"; without sendmail an
  ASCII body by `mail -s`; without python3, or with `ZFS_DIGEST_LAYOUT=jobs`, the job-table mail.
- **Alerts in plain words** (immediate mode): subject "[ZFS] host: relation -- what happened (when)",
  a sentence on what it means and what to do; a monitor that measures from the dataset's creation
  (no relation start) says so. Exit 8 -- snapshots taken without quiescing the guest -- goes to the
  warning script, not the alert one; the daily mail still lists it under DO ZROBIENIA.
- **Wizard, "Where to":** opens the dataset tree directly. From 110 terminal columns every dataset
  tree window has the F2 layout (table with Used/Avail/Snapshots/Notes, a facts panel, a bottom tab).
  The facts say where the copies will land and which relation copies there; for a local copy also
  what is already there and whether the first copy is incremental (common snapshot) or full (and
  how big). On first entry the cursor starts on a target that already holds a copy of this data
  with a common snapshot, if there is one. Ins creates a new dataset under the highlighted one.
- **Passive local copy:** monitor thresholds follow the pvesr replica that feeds it (at least 2x/3x
  its interval). **Monitor** (`check-snap-age.sh` v2.9): an `-R` root holding only snapshots of
  another family, above children that hold the family, is a container, not "waiting".
- `delete-relation` refuses `--yes` while a run of the relation is in progress; the plan of
  `edit-relation` for a local relation says `--yes`; "Short source retention" replaces "Fastprune" in the GUI.
- Engines (REV-20261104-186): the protected-snapshot check before a forced full copy and the `-F`
  collision scan fail closed; remote snapshot lists run no awk on the far side; `-m` is a literal
  prefix; `delsnaps` keeps what it cannot read and lists an `-R` tree before pruning it.

## [1.0.9] — 2026-11-04

- **A local copy into an archive that keeps longer than its source installs.** The rehearsal before
  `--install` read the engine's dry-run exit code 1 as a failure, but the dry-run lists every
  snapshot the target has and the source no longer has -- an archive's older daily and weekly
  history. Such snapshots older than the common base are now history, as in activate-client; a
  target snapshot newer than the base still refuses the install.

## [1.0.8] — 2026-11-04

- **Fastprune for remote snapshots** (wizard: Advanced -> Fastprune; edit window: Fastprune row). One
  number of hours N for every tier of the chosen template: `retain = -h<N>`, pruned every hour;
  monitor thresholds stay only on tiers more frequent than N. Meant for a source with no room, whose
  history lives in a passive copy on the collector; the plan names that copy or warns there is none.
- **Update hold covers the delegated accounts.** `update-control.sh --hold-updates` (and
  `deploy.sh --hold-updates`) hold automatic updates; `--resume-updates` releases them. The hold is
  mirrored to `/etc/zfs-snapshot-all/update-hold`, and the account's hourly `git pull` line skips the
  pull while it exists. Takes effect on a host once it runs this release.
- Wizard: backup and mirror can be passive when the source has no snapshots of the family yet
  (Advanced -> Passive); the `passive-flat` template is listed for them; remote snapshots no longer
  offer GFS-ladder templates; the "another creator" answer is shown in the summary; a passive plan no
  longer says "freezes".
- GUI: a relation with one tier up to date and the rest waiting for their first run is "up to date";
  a tier without monitor thresholds no longer turns its dataset into "no monitor"; the relation panel
  counts a flat tier's own prune jobs; plan texts read as paragraphs; an edit that only adds jobs
  says so.

## [1.0.7] — 2026-11-03

- **A new copy relationship no longer mails "monitor BROKEN" before its first run.** Since 1.0.6 a
  copy relationship takes no first copy, so its target does not exist until its first cron run (a
  passive copy: until the family appears on the source). The monitor read that as UNKNOWN and its
  cron line mailed every 15 minutes. `check-snap-age.sh` v2.8: with the relationship's start (`-S`)
  a dataset that does not exist yet is WAITING, and WARNING/CRITICAL past the thresholds; without
  `-S` a missing dataset is still UNKNOWN.

## [1.0.6] — 2026-11-03

- **A new or changed relationship takes no snapshot and no first copy.** Every tier starts at its
  own cron time; a yearly tier can be months away. Until 1.0.5 activation snapshotted every tier
  at once, guest freeze included, and a change of a remote-snapshots relationship did it again.
- **The monitor counts from the relationship's start.** The config keeps `<tier>.monitor_since`
  (written once, never moved), and the age alarm is measured from the later of the newest
  snapshot and that start. Before its first run a tier is WAITING ("czeka na pierwszy termin" in
  the GUI), not stale; past its thresholds it alarms as before. With the start set, a recursive
  tree with no snapshot at all is checked too, so a relationship whose cron never runs does alarm.
  `check-snap-age.sh` v2.7: `-S EPOCH`, `-W`.
- **Remote snapshots keep the plain `automated_*` family.** The collector-stamped family
  (`<collector>_automated_*`) is now only made on request (`--stamp-family`, in the GUI: "another
  collector or a cron makes them"). When the source already has snapshots of the family, the
  relationship asks who makes them (`--own-snapshots`: leftovers, taken into its retention); the
  answer can be given on a re-run after that question, once, before activation.
- **New-relationship wizard**: the account is a step of the walk, not hidden in "Advanced". A
  local copy can be made passive before the source has snapshots of the family (Advanced →
  Passive): it only takes snapshots someone else makes (a remote-snapshots relationship plus a
  pvesr replica), including datasets created under the source later.
- **GUI**: local snapshot-only relationships say "only snapshot" in F2 (not "transfer
  lsrc_hourly") and show the minute cron really runs; the relationship panel has one line per
  tier (current / waiting with its first run / stale, with its alarm threshold).
- **Install guard**: jobs installed before the PVE guest guard (no `--pve-guests`, several guests
  on one line) no longer block adding a relationship to the same account, where the re-rendered
  lines still cover every dataset; any other difference is still refused.

## [1.0.5] — 2026-10-30

- **Security: the GUI's run-statistics cache** (`job-stats --vol-cache`, run as root) is kept only
  in the user's own runtime directory (`$XDG_RUNTIME_DIR` or `/run/user/<uid>`), and only when that
  is a real directory owned by the user and not writable by group or others. Without one there is
  no cache. It used to fall back to `/tmp` with a predictable name, so a planted symlink let root
  write the snapshot listing into another file.
- **Export and import of an encrypted (raw) relationship**: the export now carries `--raw`, so the
  import sends raw and the encrypted target accepts it. An older export file is imported with
  `--raw` when its dataset sections are raw.
- **PVE guest guard on whole trees**: a recursive snapshot or prune finds its source tree in
  every spelling: `pool/path`, `host:pool/path` and `user@host:pool/path`. A generated prune took
  its `-P __replicate_:2` value for the dataset, and `host:pool/path` (no account) was skipped. In
  both cases the tree was not checked and the prune could run over a pvesr replica disk.
- **New-relationship wizard**: with two or more datasets, the "leftovers" answer keeps
  `--own-snapshots` in the command (the summary showed it, the command lost it); a local copy
  answered "chain" keeps `--passive`.
- **Replica wizard**: "format a new medium" no longer offers another replica's disk; an own cron
  schedule is checked field by field (minute 0-59, hour 0-23, …), and a wrong one asks again
  instead of falling back to "auto".
- **One date format in the GUI**: `YYYY.MM.DD HH:MM`, with seconds where they were shown before.
  The short forms ("today" as a bare time, "tomorrow", a weekday, `DD.MM`) are gone. Snapshot
  names, `--at=` values and F4's CREATION column (`zfs list` format) are unchanged.
- **F6 Replica**: "Rekurencyjnie" (recursive) instead of "Z dziećmi"; "Na dysku" says how many
  newest `replica_` snapshots the disk keeps and about how far back, with a separate
  "Ile migawek" row; the runs tab estimates each run's data from the `written` of its `replica_`
  snapshots ("-" when there is none).
- **F4 groups** show the relationship type in the group header instead of a Rodzaj column, so
  the longer dates no longer cut copy names.
- **Fewer windows**: the "running" window is drawn once with a seconds counter in the last row
  (it flashed every 2 seconds); a successful save, wizard or identical import ends with one
  sentence on the message line instead of an Ok window; Enter in a confirmation no longer cancels
  it; the output window follows its tail until you scroll up.

## [1.0.4] — 2026-10-29

- **Browsing a copy with mc**: mc runs in its own small root. `/kopia` is the snapshot
  (read-only), `/odzysk` is the only place it can write, and the rest is the read-only system mc
  needs. Neither panel can reach the host's pools, `/root` or other copies any more.
- **Faster GUI start**: the screen comes after the quick readers (about a second on the lab host);
  the monitor and run statistics follow, and until they answer the screen says "sprawdzam…"
  (checking…) instead of "bez monitora" / "brak w dziennikach".
- **F2 cursor** stays on the same run when the run statistics arrive (at start and after every
  window); it used to jump to an older run.
- **Re-adding a source tier** of a local relationship (`set-tiers --add-src-tier`) runs that tier's
  first snapshot, as for other relationships.
- **Source-retention table**: a long note wraps inside the window instead of being cut.

## [1.0.3] — 2026-10-29

- **New-relationship wizard**: when the chosen source datasets already carry our snapshots, the
  question "chain or leftovers" comes right after the datasets, before the target, and names the
  source ("Na źródle <host> …"). It came after the target and read like a problem with the target.

## [1.0.2] — 2026-10-29

- **Faster return to the main window.** It waits only for the quick readers (status, jobs,
  progress, replicas); the monitor and run statistics follow a moment later with
  "(monitor i przebiegi: sprawdzam…)". The F4 copy tree is no longer read in the foreground after
  every window, which froze the screen for seconds. A window closed without a change, the F8 key
  window and a template or settings window re-read nothing or only what they changed.
- **One "Are you sure?" per action.** Restore asks once in its window and runs with `--yes`, so it
  no longer asks again in the terminal. Deleting a replica is one window. Deleting a relationship
  asks a second time only when its copies are deleted too. The new-relationship wizard shows one
  plan window after Create. A one-line success goes to the message line instead of a window.
- **F4 Copies in the F2 layout**: a table of copies, the snapshots in the bottom tab with the
  `zfs list` columns, F8 groups by relationship. The target browser of the wizard shows USED/AVAIL.
- **F6 Replica**: source → target in the right panel; the bottom tab lists the replica's runs,
  done and upcoming, like F2 (72 hours back).
- **F7 on a relationship** runs each dataset's lowest tier (hourly before daily before weekly …).
  A relationship without an hourly tier could run whichever line came first in cron.
- **Adding a tier** (`set-tiers --add-tier`) takes that tier's first snapshot at once, so its
  monitor does not report a missing snapshot until the first scheduled run.
- **F10 Settings**: wider gap between the columns, descriptions wrap in the third column.

## [1.0.1] — 2026-10-29

- **PVE guest guard.** Snapshots and prunes of a guest's disk run only on the node where the guest
  runs; on a pvesr replica they are skipped with an alarm (`rc=76`). Recursive trees
  (`rpool/data`, `hdd/vm-disks`) are covered too: a `-R` snapshot leaves the replica's disk out
  (`-X`) and warns, a prune does not run. Name the source node with `/etc/hosts` or `pve_node` when the
  source is given by address.
- **Host names instead of addresses** in the GUI: each side reads `host:dataset`, the direction
  `pve9 → pve10`; the ssh account and the address are in the relationship window's Config tab.
  A relationship with a second host is named after the name the host reports (the wizard asks
  only when that name is taken or invalid), and new copies land under `<target>/<host name>/…`.
- **Restore** refuses to roll the running system (`/`) or a running guest's disk back in place;
  the running system is received as a new boot environment instead (`--as-boot-env`, in the GUI
  the "new boot environment" choice). The restore wizard asks what, from when, then where.
- **F4 Copies** in two panes (the copy tree and `zfs list -t snapshot`), browsing read-only in `mc`.
- **F2 Runs**: successful prune runs of one cron line fold into one row; the cursor opens at now.
- **F3**: the relationship window has Opis/Config tabs.
- Faster GUI start: one snapshot listing per `job-stats` call; the GUI keeps it for 5 minutes
  (`--vol-cache`) unless a cron log changed since; the F4 tree is read in the background.
- Fixed: a control character in an engine's error line (ssh) no longer breaks `job-stats --json`;
  the English GUI said `lokalnie` for local copies; GFS retention refuses to prune when a
  snapshot's creation time cannot be read.
- Community files for the public release: a Polish README (`README.pl.md`), `SECURITY.md`,
  `CONTRIBUTING.md`, this changelog, issue and pull request templates, and the interactive
  tutorial (`docs/tutorial/index.html`) shipped with the package.

## [1.0] — 2026-10-25

The first public release. This repository was restarted with a clean history at 1.0.24, so the
`v1.0` tag of that time is not in it.

- **Relations**, created in a wizard (F3, Ins): backup, mirror, remote snapshots, and on the
  collector itself local copy and local snapshots.
- **Retention per tier** (hourly, daily, weekly, monthly, yearly), on the copy and on the source,
  counted flat, by age or as a GFS ladder; shipped templates and a tier table for your own.
- **Chains and Proxmox replication**: snapshots someone else makes are adopted passively
  (`--passive`); leftovers of an old relation are taken over with own snapshots (`--own-snapshots`).
- **Replicas** to USB disks or a second pool, once a night, optionally encrypted.
- **Monitoring and a daily mail digest** when a copy stops arriving; **restore** and read-only
  browsing of a snapshot from the GUI.
- **Delegated accounts** with exactly the ZFS rights the jobs need; guest quiescing through a sudo
  helper.
- **Self-update** from this repository once an hour, with a hold and a rollback.
- GUI in English by default, Polish with `--lang=pl`; command output in English.

Known limitations of 1.0: target-side GFS retention is rendered as a flat count per tier; an
automatic guard for datasets that become Proxmox replication targets while snapshotted is planned
for 1.1.
