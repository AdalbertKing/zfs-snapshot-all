# Commands: the full list

Polish version: [KOMENDY.md](../pl/KOMENDY.md).

This document is an **inventory of what the package can do**, arranged the way you
use it, not alphabetically. The full set of flags of each program is given by its
own `-h`; here you will find **why** a command exists and **when** to use it.

---

## 1. Seven programs and the division of work

| program | role |
|---|---|
| `zfs-backup.sh` | **operator verbs**: relation lifecycle, control, restore. This is what a human touches |
| `deploy.sh` | **the machinery**: dependencies, delegated account, pairing, consents. Run on the host it concerns |
| `snapsend.sh` / `snapget.sh` | **transfer engines**: push and pull. Called by cron (snapsend also by restore in place), not manually. A push relation in 1.0 is a CLI mode for an existing fleet (the GUI does not create it) -- recipe in the README, snapsend.sh section |
| `delsnaps.sh` | **retention engine**: the only one that prunes snapshots according to retention. Data can still be overwritten by `-f` in the transfer engines and by `restore --overwrite` (restore onto an existing dataset, `zfs-restore.sh`) |
| `check-snap-age.sh` | **monitor**: whether the backup has gone stale |
| `gen-cron.sh` | turns a config into a block in the crontab |

The engines are **frozen** (`docs/project/ENGINE-FREEZE.md`): they change only
on an explicit order from the owner, with an entry in that file.

---

## 2. Relation lifecycle: the normal path, in order

A relation is: **collector + protected machine + a set of datasets + schedule**.
It has a name (it goes into the cron line as `-L` and into the config as `pair_label`), a record on the collector and a delegated account on the
protected machine.

```bash
# 1. one command, from scratch to a working schedule
zfs-backup.sh --source=HOST:DATASET --target=COPY --name=NAME --install --yes
```

This composite does the three steps below for you. It is **idempotent and resumable**
-- after an interruption you run exactly the same command again.

The steps separately -- call them directly **only to unblock a stuck
activation**:

```bash
zfs-backup.sh add-client NAME --host=HOST[:PORT] [--target=X] [--profile=NAME]
zfs-backup.sh seed NAME [--yes]              # first transfer, cron NOT installed
zfs-backup.sh set-endpoint NAME --host=HOST[:PORT]
zfs-backup.sh verify-endpoint NAME
zfs-backup.sh final-catchup NAME [--yes]
zfs-backup.sh activate-client NAME [--yes]   # only this installs cron
```

**Pairing has two sides.** `add-client` produces a bundle; on the protected
machine you have to accept it:

```bash
# on the protected machine, from the console:
deploy.sh --join=/root/<bundle>.tgz
```

`--join` is **interactive by design**: to accept the scope you have to
type **the number of datasets**. A consent that a reflex cannot give.

---

## 3. Controlling a relation

```bash
zfs-backup.sh status [NAME]                  # what exists, in what state
zfs-backup.sh pause-client NAME [--reason=TEXT]
zfs-backup.sh resume-client NAME
zfs-backup.sh disable-client NAME [--reason=TEXT]
zfs-backup.sh enable-client NAME
zfs-backup.sh remove-client NAME
```

**Pause versus disable: they are not the same, and the difference matters:**

- **`pause-client`**: a *logical* pause. The jobs of this relation skip themselves.
  An orchestration switch, not a security boundary: a manual invocation of an engine
  **without `-L NAME`** is not stopped.
- **`disable-client`**: the **peer refuses** this relation's commands, including those without `-L`.
  Enforced on the other side.

**What the pause covers:** pull, prune **and** monitor. It works only where the job
lines carry `-L NAME`, and that comes from `pair_label` in the config, so a config
without `pair_label` (old, hand-written) cannot be paused.

---

## 4. Restore

### Preview: nothing is touched

```bash
zfs-backup.sh restore --plan
zfs-backup.sh restore --plan --dataset=DATASET
```

Shows what can be restored, from where, and **when each snapshot was really
made**: by the ZFS `creation` property, never by name. The name and `creation`
can differ by a time zone between hosts.

### Restore onto your own machine

```bash
zfs-backup.sh restore RELATION --yes                      # the whole relation, the latest point
zfs-backup.sh restore RELATION --target DATASET --yes     # one dataset
zfs-backup.sh restore RELATION --target ds1,ds2 --yes     # selected ones
zfs-backup.sh restore RELATION --at="2026-08-10 12:00" --yes
```

`--at` is **wall-clock time**, resolved per dataset by `creation`.

The same command with `--check` instead of `--yes` runs only the checks before the run and
changes nothing. It shows, per dataset, the mode (create / rewind / replace), the older common
snapshot when the target no longer has the point, what the rollback destroys on the target, and
the datasets under the target that the copy does not have (they are left alone). With `--yes`
the same list goes to the run's log. The GUI shows it in the window before "Run".

### Restore onto a **different** machine

```bash
zfs-backup.sh restore FROM TO --yes                   # the same paths
zfs-backup.sh restore FROM TO --target ds --onto ds2 --yes   # a different path
```

The colon spelling (`RELATION:DATASET`, `FROM:ds TO:ds2`) is no longer read: a ZFS dataset name
may contain `:`, so it was retired (2026-08-30) and is now refused with the flag form above.

`TO` is a **pairing label** (the name under which the collector knows a paired machine), never an arbitrary host. That is, a machine the
collector is already paired with, has a pinned key for, and can ask for consent. You
cannot point at a machine this host has never met. The target must be
**paired**, not activated.

### Handing the copy over to a new machine

```bash
zfs-backup.sh move-to-client FROM TO [--yes]
```

For when the relation's machine has been **replaced**. The copy **does not move off the disk**:
what changes is which machine it is backed up from, so there is **no new
seed**. It refuses until the data is already on the new machine, and it **proves this
by GUID, per dataset**. It **pauses** the old relation, it does not delete it.

**The order is enforced:** pair, restore onto it, hand over. In the reverse order
the schedule aims at an empty machine.

### Three conditions that must be met

1. **Consent**: the protected machine must publish it (section 5).
2. **Pause**: restore itself suspends the relation's schedule for the duration of the restore
   and resumes it afterwards (a pause set earlier by a human
   is left untouched). If the pause cannot be set, restore **refuses**.
3. **Target unmounted** in `replace` mode: the delegated account will not unmount
   under Linux.

---

## 5. Consents: on the protected machine

Run **as root on the machine that is to be written to**. The collector cannot
grant itself anything; that is the whole value of this mechanism.

```bash
deploy.sh --allow-restore=LABEL [--replace]
deploy.sh --deny-restore=LABEL
deploy.sh --show-restore=LABEL
```

`--replace` is separate and never follows from an ordinary consent: it allows
**destroying** what the machine has now and putting an older copy in its place. Without it
the collector can write where there is free space.

A restore needs `--replace` only when the machine shares no snapshot with the copy at or before
the recovery point. If it
no longer has the recovery point but still shares an older snapshot (matched by GUID), the
restore rolls it back to that snapshot and sends the rest from the copy. The ordinary consent
covers that; the rollback destroys whatever the machine has after that snapshot.

The consent **does not expire**. It grants exactly `receive,rollback,create,canmount,mountpoint`
and on withdrawal takes away **exactly those**; the backup permissions stay.

---

## 6. Deploying a machine

```bash
deploy.sh                              # prepare the host
deploy.sh --check-only                 # audit, changes nothing
deploy.sh --backup-user=zfsbackup      # create the delegated account
deploy.sh --self-update                # update the package
deploy.sh --rollback                   # undo the update
```

Pairing and scope:

```bash
deploy.sh --pair ...                   # initiating side (collector)
deploy.sh --join=PACKAGE                  # accepting side
deploy.sh --draft-scope=LABEL       # print a proposed scope
deploy.sh --commit-scope=LABEL      # grant the scope
deploy.sh --leave=LABEL             # dismantle the relation on the peer side
deploy.sh --unpair                     # end the relation on this side
```

---

## 7. Engines: called by cron

They are not run manually in normal work. Full flag lists: `-h`.

```bash
snapsend.sh [opcje] DATASETS [BAZA_CELU]      # push
snapget.sh  [opcje] ZDALNE_DATASETY [BAZA]    # pull
delsnaps.sh [opcje] DATASETS PATTERN RETENTION # deletion
check-snap-age.sh [-R] [-L LABEL] DATASETS PATTERN WARN CRIT
```

Flag families worth knowing:

| flag | meaning |
|---|---|
| `-m PREFIX` | snapshot name prefix; with `-e` it selects an **existing** one |
| `-r` / `-R` | recursion: one atomic stream / a separate job per dataset |
| `-L LABEL` | the relation the invocation belongs to: **this is what the pause reads** |
| `-K` / `-k` / `-O` | key, pinned known_hosts, ssh options |
| `-b BYTES` | bandwidth limit (**bytes**, not bits) |
| `-z` / `-Z` / `-A` | compression / autotune |
| `-q MODE` | guest quiesce before the snapshot |
| `-f` | full send: **destroys and recreates the target**, requires root |
| `-F` | *snapget*: reconciliation on a name collision under a different GUID |
| `-t` | the target is an **exact path**, not a base (the restore path) |
| `-e` / `-E PREFIX` | take the **newest existing** snapshot and make none (passive copy); `-E` never adopts that snapshot family. Under `-e` the Proxmox-reserved `__replicate_`, `vzdump` and `__migration__` are skipped on their own |
| `-i` | skip the snapshots in between: one diff to the newest instead of every snapshot between |
| `-M` | *snapget*: mirror: after a pull, destroy on the target the snapshots the source no longer has (judged by GUID, so a renamed snapshot stays) |
| `-s` | *snapget*: snapshot-only: take the snapshot where the source lives, transfer nothing |
| `--source-keep=N` | *snapget*, an active replica: after a successful pull, destroy on the **source** this job's own older snapshots beyond the N newest (only those this target stamped; nothing under `-r`) |

An engine that finds its lock held by another run of the same job ends with **rc 75**: the run was
skipped, nothing was copied. That is information: `zfs-job.sh` sends no mail of its own for it, and
the daily report shows it as a grey row (with the cause), not as an error.

**`-H`/`-D`/`-W`/`-M`/`-Y`** in `delsnaps.sh` mean *how many to keep*; the lowercase
`-h`/`-d`/`-w`/`-m`/`-y` set an age threshold: snapshots older than the
given number of hours/days/weeks/months/years are deleted. `-G` turns on the GFS ladder.

---

## 8. Schedule

```bash
gen-cron.sh -c CONFIG              # print the block, install nothing
gen-cron.sh -c CONFIG --install    # install/replace the managed block
gen-cron.sh --uninstall            # remove the block (the config stays)
gen-cron.sh --publish-inventory    # as root: publish root's job names for delegated installs
```

Run **as the relation's account**, not as root: `REPO_DIR` comes from
where the script lies, so root will generate root's paths.

**Always take a backup copy and a diff before installing.** The hourly self-update
line (`update-control.sh --self-update` for root, `git pull` for a delegated account) sits **outside** the managed block and must survive.

---

## 9. Diagnostics

```bash
zfs-backup.sh status                 # state of all relations
zfs-backup.sh progress               # progress of running transfers
zfs-backup.sh settings               # host settings and where each value comes from
zfs-backup.sh settings set alerts.site=Site-A --yes   # name the installation in mail subjects
zfs-backup.sh test NAME             # trial pull (dry-run) of every dataset of the relation
zfs-backup.sh --version
deploy.sh --check-only               # host audit
deploy.sh --test-mail                # whether alerts get out
```

The mail subject says what kind of mail it is: `[ZFS][REPORT]` the daily summary, `[ZFS][WARNING]`
a warning, pool capacity or data growth, `[ZFS][ALERT]` a failed run. With `alerts.site` set, every
mail (the daily report and every alert) has the sender `zfs-backup <Site> <full host name>` and the subject
`[ZFS][...] <Site> <full host name> ...`, e.g. `[ZFS][ALERT] Site-A pve2.firma.pl: ...`. Without it the
sender is just `zfs-backup <full host name>` and the subject `[ZFS][...] <full host name> ...`; always the
full name (`hostname -f`), never the short one. The name is set in F10 or by `deploy.sh --site=NAME`; the
daily report's footer says so when it is missing.

---

## 10. Where things live

| path | what |
|---|---|
| `/etc/zfs-snapshot-all/jobs.<host>[.<account>].conf` | job config |
| `/etc/zfs-snapshot-all/clients/<name>.conf` | relation record (collector) |
| `/etc/zfs-snapshot-all/peers/<label>.conf` | pairing manifest |
| `/etc/zfs-snapshot-all/settings.ini` | host settings |
| `/var/lib/zfs-snapshot-all/relationships/<label>/paused` | pause marker |
| `/var/lib/zfs-snapshot-all/restore-grants/<label>` | restore consent |
| `/usr/local/sbin/zfs-pair-gate` | gate of the forced ssh command |
| `/root/scripts/cron.log`, `/root/scripts/zfs-snapshot-stats.log` | root's job logs |
| `~/cron.log`, `~/zfs-snapshot-stats.log` | delegated account's job logs (`~` = its home directory) |

---

## 11. The remaining `zfs-backup.sh` verbs, by topic

Full flags: `zfs-backup.sh --help`. Verbs without `--yes` only plan.

### Relations

| verb | what for | example |
|---|---|---|
| `edit-relation` | change an installed relation in place (sections regenerated from the template named with `--profile=`, always required); no pairing and no data movement | `zfs-backup.sh edit-relation NAME --profile=P --plan` |
| `delete-relation` | remove a relation entirely: the jobs here, the account on the source (`deploy.sh --leave`, skipped when another relation uses this host) and the record, which frees the name; copies on disk stay unless `--destroy-copies`; without `--yes` only a plan. The plan names the snapshots that stay and that no line of the config prunes after it (a source on another host is counted with `--check-source`). When the source half does not complete (the source does not answer, or its `--leave` fails), the record stays for a retry, and `deploy.sh --uninstall` refuses until this command completes (`--keep-source` when the source is gone). A removed record without that information (an older release, a bare `remove-client`) blocks the same way | `zfs-backup.sh delete-relation NAME --yes` |
| `add-source` | add one dataset to an installed relation, on both sides | `zfs-backup.sh add-source NAME hdd/db --yes` |
| `remove-source` | take one dataset out of a relation, on both sides; copies already taken stay | `zfs-backup.sh remove-source NAME hdd/db --yes` |
| `export-relation` | write the relation's declarations out as a document (with `--json`) | `zfs-backup.sh export-relation NAME --json` |
| `import-relation` | recreate a relation from such a file; without `--yes` it only prints the commands. Stopped half-way, it says which command to re-run; the file's own tiers and retention wait in `clients/NAME.import-pending.json` until that activation completes | `zfs-backup.sh import-relation plik.json --name=NOWA --yes` |
| `test NAME` | trial pull (dry-run) of every dataset of the relation | `zfs-backup.sh test NAME` |
| `set-datasets` | what a relation covers, in one call: `DS:flat` = the dataset and its children, today's and future; `DS:no` = the dataset only, its listed children are their own entries; the config is the truth (the relation's sections are rewritten to exactly this list, then the cron); without `--yes` it only plans | `zfs-backup.sh set-datasets NAME --dataset=hdd/db:flat --yes` |
| `quiesce-skip` | VMs one relation does NOT freeze, when one dataset holds several guests: `--vm=106` or `--vm=101,106`; the others are frozen as the tiers say; a skipped VM's disks are crash-consistent in the snapshots by choice (no `_crash_`, no rc 8); `--none` freezes all again, `--show` prints the list; written as `quiesce_skip` into every section of the relation; without `--yes` it only plans. In the GUI: relation change, row "VM freeze"; the list follows the VM number, so a new VM that reuses it is not frozen either | `zfs-backup.sh quiesce-skip NAME --vm=106 --yes` |
| `set-transfer` | how one relation's copies travel: `--history=all\|newest\|auto:N`, `--compression=zstd\|gzip\|none\|default`, `--cipher=`, `--autotune=yes\|no`; `default` = the factory value; without `--yes` it only plans | `zfs-backup.sh set-transfer NAME --compression=zstd --yes` |
| `set-bandwidth` | the link cap of a pair of hosts, applied to every active relation across that link as one previewed transaction; `--bandwidth=` with no value removes the cap | `zfs-backup.sh set-bandwidth --peer=HOST --bandwidth=RATE --yes` |
| `show-config` / `edit-config` | `show-config`: the config sections that belong to the relation; `edit-config`: like `crontab -e` for the config -- a copy in your editor, checked by gen-cron, a preview of how the cron block changes, installed on one confirmation (`--yes`: no question); the previous config stays as `<config>.edit-<time>`; exit status 3 = closed with no change | `zfs-backup.sh edit-config NAME` |

### Replicas (copies on removable disks)

| verb | what for | example |
|---|---|---|
| `add-replica` | add or change a replica (upsert); without `--install` only a plan; `--ask` = GUI windows | `zfs-backup.sh add-replica usb1 --source=hdd/dane --dst=usbrep1/replica --install` |
| `list-replicas` | list of replicas and medium state: here, available, away, wrong_medium | `zfs-backup.sh list-replicas` |
| `run-replicas` | run all replicas now; a missing medium is a silent skip | `zfs-backup.sh run-replicas --name=usb1` |
| `prepare-media` | prepare a disk as a replica medium (**erases it**); `--list` shows free disks | `zfs-backup.sh prepare-media usbrep1 /dev/sdX --yes` |
| `run-relation` | one copy now of every dataset of a relation, by its finest installed job; refused while the relation is paused | `zfs-backup.sh run-relation NAME` |
| `replica-restart` | a replica whose chain broke starts again on the same disk: a full copy next to the old one, destroyed only after the new one succeeded | `zfs-backup.sh replica-restart usb1 --yes` |
| `replica-module` | which module runs this replica, `new` or `old` (default); shows what both would do and refuses when they differ; without `--install` only a plan | `zfs-backup.sh replica-module usb1 new --install` |
| `replica-orphans` | copies on the replica's medium that no source of it feeds any more (size, newest snapshot); list only -- the package does not remove them, the admin does by hand | `zfs-backup.sh replica-orphans usb1` |
| `scrub-media` | scrubs the replica's removable medium now, to the end, then exports it. On its own a medium is scrubbed after a good copy when its last scrub is at least 30 days old (or after a finished resilver); the export then waits for the scrub to end, with no time limit (`MEDIA_SCRUB_WAIT=0`; a limit set there pauses it again until the next good copy). Errors, and an export that failed, are a [WARNING] from the medium monitor; each run writes its own log (`<NAME>.scrub-media.<run>.log`, made before the run starts), which ends with the outcome; it ends "SAFE TO UNPLUG" only after this run exported the disk, every other END line ends "DO NOT UNPLUG THE DISK."; a run killed on the way has no END line | `zfs-backup.sh scrub-media usb1 --yes`; the GUI: `scrub-media usb1 --new-log`, then `--yes --log=PATH` |
| `media-attach` / `media-detach` | attach a replica's medium for the operator (browse its snapshots, restore from disk) and hold it: the scheduled copy skips its run until `media-detach` detaches it; in the GUI F6 Replica, F9 | `zfs-backup.sh media-attach usb1 --yes` |
| `stop-replica` | stops the replica's running copy (a hung disk): TERM to the engine and every process under it (`zfs send`, `zfs recv`), KILL to those processes after 10 s, then up to 30 s for the engine to end (else rc 4); the further sources and datasets of the run do not start either (when the run neither ends nor reaches its detach within 30 s after the stop: rc 4, "NOT proved stopped"); the job then detaches the medium. The source snapshot keeps its hold and the medium its resume point, so the next run continues; the message says how to release the hold by hand instead. A process stuck in the kernel (D) cannot be killed: then the disk itself hangs. The medium monitor does the same by itself after 6 h with no bytes written (CRITICAL, [ALERT]); `ZFS_STALL_STOP=0` turns that off | `zfs-backup.sh stop-replica usb1 --yes` |
| `remove-replica` | stop the job and, with `--install`, drop its state files; the copy on the medium stays, a copy running at that moment is named and not stopped | `zfs-backup.sh remove-replica usb1 --install` |
| `install-media-trigger` / `remove-media-trigger` | optional udev rule that runs the replicas when a disk carrying a ZFS label appears: only the replicas whose medium it is (by pool GUID, else by pool name). Re-run `install-media-trigger --install` on a host with an older rule. To take it off: `remove-media-trigger --remove` (no flag: a plan only; the old `--install` still works) | `zfs-backup.sh install-media-trigger --install` |

`add-replica` options worth knowing: `--passive` (no snapshots of its own, it carries the existing ones;
`--exclude-family=A,B` skips families such as `__replicate_`), `--keep=N` (the medium keeps its own N
newest snapshots), `--vacuum='family:N ...'` with `--passive` (the vacuum: no mirror, what the source destroys stays on the medium, which keeps the N newest of each named family; families not listed are never pruned, unless their name starts with a listed one -- then they count with it; an old copy whose name the source reused is renamed `prev_<name>_<GUID>`, and the vacuum keeps 7 of those per dataset (`prev_:N` sets the number), pruning only those the rename marked with a local `zfsbackup:s1-prev` property (a copy that arrived with the mark is never pruned); in the GUI three variants -- 10 daily, 8 weekly and 12, 36 or 60 monthly -- or custom daily, weekly and monthly numbers (0 = that family is not copied), hourly and yearly not copied (`--exclude-family`), daily at 4:00 by default; other families only here; it must run more often than the source's shortest retention window), `--media-guid=GUID` (the disks of the replica by pool GUID, repeat for a rotation),
`--on-insert=yes` (also run when the disk is plugged in), `--schedule=auto|'30 2 * * *'|on-insert`,
`--history=all|newest|auto:N` (what the **later** runs carry: every snapshot in between -- the default --,
only the diff to the newest, or the engine's choice; it says nothing once the last common snapshot is
gone and the bookmark is left). A replica's first copy starts at the newest snapshot, so older ones
are not on the medium; later snapshots arrive with the next runs. `--first-copy=second-oldest` (with
`--passive`; in the GUI "Collector copy with full history") starts it at each dataset's second-oldest
snapshot instead, when that one is a weekly, monthly or yearly one; a second pass in the same run brings the rest, and
only the oldest is left out. The plan says where the medium's history starts.
`--rotate-every=7d|no` (removable): the disk must be swapped at least this often (h, d or w); past it the
monitor mails "disk not swapped" -- with several disks a different one, with one disk taken out and put
back. An edit without it keeps the value; `no` removes it.
`--rotate-beep=yes|HH-HH|no` (with `--rotate-every`): the disk not swapped also beeps (sound card and PC speaker) at every
monitor run (a quarter of an hour by default), Monday to Friday within the hours (`yes` = 08-16); the mail stays. A host without the
speaker: `deploy.sh --enable-beep`. An edit without it keeps the value; `no` removes it.
`migrate-nocopy [--plan]` (root; deploy runs it at every update): a snapshots-only local relationship
installed before 1.0.48 gets a blank `dst =` and a re-rendered cron, so a `[defaults] dst` cannot turn
it into a copy.
A run of one replica never overlaps another: the second ends with rc 75. A first copy that cannot fit
on the disk is refused before anything is written. An encrypted dataset without its key loaded goes
only as `--raw` (an encrypted copy); without `--raw` the command refuses at once instead of failing on
the first run -- add `--raw`, leave it out with `--exclude-child`, or load the key. The GUI wizard adds
`--raw` itself.

### Retention

| verb | what for | example |
|---|---|---|
| `show-tiers` | the retention tiers of one relation, from its block in the config | `zfs-backup.sh show-tiers NAME` |
| `set-tiers` | change the tiers in the config in one atomic swap; the relation then follows no template | `zfs-backup.sh set-tiers NAME --tier=TIER --keep=N --plan` |
| `save-profile --from-relation` | save what a relation keeps now (its config) as a new template | `zfs-backup.sh save-profile --from-relation=NAME --as=NEW` |
| `audit-source-retention` | audit: which pull sources have no bounded retention; `--apply` adds the missing ones | `zfs-backup.sh audit-source-retention` |
| `list-profiles` / `delete-profile` | templates: the list; `delete-profile` deletes an own template (factory ones are not deleted), relations created from it keep running, and the plan says how many there are | `zfs-backup.sh delete-profile NAME` |
| `migrate-templates` | (root; deploy runs it at every update) a relation that names a hidden template (`hidden = yes`) or a `relacja-*` one is shown as "no template", and the hidden files move to `<template dir>.retired-DATE`; `--plan` writes nothing | `zfs-backup.sh migrate-templates --plan` |
| `monitor` | runs every monitor line of the managed block, in every account that has one; the verdict per line and the worst for the host; exit status as the engine: 0/1/2/3 | `zfs-backup.sh monitor` |

### Restore

| verb | what for | example |
|---|---|---|
| `restore --plan` | what can be restored and from where (read only) | `zfs-backup.sh restore --plan` |
| `restore RELATION` | restore a relation from its copy (see section 4) | `zfs-backup.sh restore NAME --yes` |
| `restore --from-copy` | restore from a copy on this pool when the relation records are gone; described in [RESTORE-FROM-REPLICA.md](RESTORE-FROM-REPLICA.md) | `zfs-backup.sh restore --from-copy COPY --onto DATASET` |
| `browse` | a copy's snapshot mounted read-only in a temporary directory, copy files out, unmounted on exit (filesystems only; root) | `zfs-backup.sh browse NAME --ask` |

### GUI

| verb | what for | example |
|---|---|---|
| `gui` | the control screen (requires `python3`; F3 Relations, F6 Replica); the title bar shows the package version | `zfs-backup.sh gui` |
| `settings` | host settings (`settings.ini`): list, `get KEY`, `set KEY=VALUE... --yes`, `test-mail`, `--ask` | `zfs-backup.sh settings set alerts.site=Site-A --yes` |

---

## 12. Good to know in advance

**After a restore with a rollback, the next backup will refuse.** That is correct: the copy holds
snapshots that the source no longer has, and they are the only trace of that period.
The refusal names them and gives the way out: `zfs rollback -r <copy>@<point>`
does both at once, without root and without sending again.
