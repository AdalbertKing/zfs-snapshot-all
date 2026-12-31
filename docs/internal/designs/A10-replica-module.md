# A10 -- a new replica module beside the old one (design, no code)

Status: accepted with changes by the Reviewer on 2026-12-30 (section 9); no code. Owner's order 2026-12-30 ("Tak, napisz"). It authorises this text only;
every step in section 8 needs its own word. Earlier discussion: issue #1809.
Facts about today's code are from `main` 2222f292, read, not run.

## 1. Goal

The replica exists for a fast copy of the data with a low risk of filling the replica disk (Owner,
2026-12-30). The module is rewritten beside the old one, tried on one host at a time, and is easy to
take back. Fewer settings and one path; no safety check is removed.

Not in scope: the copy engine (`snapget.sh`, except the tape switch of R4), restore, relations between hosts.

## 2. Decided by the Owner

| subject | decision |
|---|---|
| active replica (makes its own snapshots) | goes |
| default type | mirror of the collector, first copy = current state only; history grows from that day |
| tape, first copy | only from the newest snapshot |
| tape, full | the copy stops and alarms; nothing is deleted |
| first host | a lab host; the production one is chosen later |

## 3. Three types

| | mirror (default) | own history | tape |
|---|---|---|---|
| first copy | newest snapshot; option: with history | newest | newest |
| later copies | every snapshot since the last copy, minus the filter | same | same |
| deleted on the disk | what the collector no longer has | all but the newest N of each family | nothing, ever |
| disk full | copy fails, alarm | copy fails, alarm | copy fails, alarm; the operator starts a new disk |
| engine | today's `-e -M` | today's `-e`, then `delsnaps` per family | `-e` plus the refusals of section 6, to be built |

The default is what `passive = yes` does today without `first_copy`: no new copy behaviour.
"With history" is today's `first_copy = second-oldest`. It starts at the second-oldest snapshot
only on an empty target, when that one is weekly, monthly or yearly and at least three exist;
otherwise at the newest. It does not mean "all history", and the wizard must say so.

**Cost of the default, for the user documentation:** snapshots deleted on the collector are deleted
from a mirror at the next copy. A disk that is unplugged is out of reach until then. Own history and
tape do not repeat the deletion.

## 4. Settings: 21 keys become 8

| setting | replaces |
|---|---|
| what (sources, with children) | `source`, `recursive` |
| left out (children; snapshot families) | `-X`, `-E` in `flags` |
| where | `dst` |
| disks (list of pool GUIDs, or "fixed") | `media`, `media_guids` |
| type (and N per family, or "with history") | `passive`, `vacuum`, `first_copy`, `history` |
| when | `schedule` |
| also on insert | `on_insert` |
| swap reminder | `rotate_every`, `rotate_beep` |

- **Derived:** `raw`, only when the source's encryption was read; unknown refuses.
- **Gone:** `prefix`, `keep`; free `flags` beyond `-X` and `-E`.
- **Not shown, still honoured:** `notify`, `monitor`, `monitor_warn`, `monitor_crit`. A value set
  today keeps working; the module never loosens an alarm silently.
- `recursive = no` refuses the switch and prints the equivalent exclusion list for the operator.
- A source that Proxmox replication also synchronises follows design A1, which waits for its own
  word. Until then `history = newest` is carried as it is.

During the trial **no key is renamed in the config**. The one parser (`gen-cron.sh`) reads today's
keys and gives one record with the eight answers; the module sees only the record. New in the file
are two keys: `module = new` and, for a tape, `type = tape`. Renaming comes with the removal of the
old module, once.

## 5. One run

New file `zfs-replica.sh`, one verb: `run NAME`. The cron line is the one replicas over cron's length
limit already have, `run-replicas --name=NAME --inner`, which starts it. No new line shape: inside
today's `zfs-job` envelope and with today's `replica copy (NAME)` label, so logs, mails and the
digest keep working.

1. Read the replica's record. Unreadable, missing or refused: alarm, never OK.
2. `zfs-media-gate.sh attach` (removable). Fixed: a lock for the whole replica, which is new; today a
   fixed replica has only the engine's lock per source and target.
3. Read the record again and compare all of it. Different: nothing is copied, reported as skipped.
   The accepted record is pinned for the run.
4. For each source: `snapget.sh`. Every source is tried; the first error is the result.
5. The type's deletion step, only after that source's copy succeeded. A tape has none.
6. `detach` with the result. Only a full success moves "last good copy" and the swap date.

An edit that changes sources, target, disks or type of a running replica is refused until the run
ends. The gate's hold already refuses while a copy runs, but today only the withdrawal of a disk
takes it; other edits do not. In R1 the exclusion is a lock in `zfs-job.sh`, which every replica line
passes: a run of either module holds it shared, a switch, an edit or a removal holds it exclusive. A late
line of the old module is recognised from the installed config (`B51-one-authority.md`).

**The gate stays** (`zfs-media-gate.sh`: import, export, lock, hold, disk identity) with its state
files. Both modules then share the disk, the anchors and the state, and that is what makes the
return cheap. Whether to rewrite the gate is decided after the production pilot, on what still hurts.

**The capacity guard** keeps reading what `gen-cron.sh --replica-full` renders. For a replica on the
new module that output stays the full engine line, as it already is for lines too long for cron.
So A10 does not wait for A9 step 1b, and the guard must see the same facts before and after a switch.

## 6. Tape

**Nothing on the tape is destroyed.** The places where the engine can do that today:

| place | tape |
|---|---|
| `-M`, `delsnaps` after the copy, clean-up of `prev_` | never rendered |
| `-f` (destroys the target, then sends in full) | refused |
| `recv -F` over newer target snapshots or writes ("follows its source") | refused; the refusal exists for sync and `-t` |
| `recv -F` into an existing dataset without snapshots | no `-F`; allowed only when the whole affected tree is proved empty |
| same name, other GUID: rename to `prev_` | allowed only if the new name is free |
| `zfs receive -A` (drops an interrupted receive) | allowed: partial data only, no snapshot; to be proved in the test |

One new engine switch selects these refusals. The table comes from reading; a path map and a test on
real ZFS precede its code, with the Reviewer's cases of 2026-12-23: children with their own history,
interrupted and resumed receive, a really full disk, snapshots compared by GUID before and after.

**A tape from the drawer (Owner's question, 2026-12-30).** After each copy the collector keeps a
bookmark for that disk (`med-<pool GUID>-<tag>`), which survives the deletion of the snapshot.
When the disk returns after a month, the copy continues from it: one step from the bookmark to the
oldest snapshot made since then that the filter lets through, then all later ones without the filtered
families. This path exists for `-R`, the only recursion a replica uses
(`bookmark_bridge_snap`, `exclusion_step_plan`).

- Snapshots the collector made and deleted in the meantime are on no tape. The report names the gap:
  from which date to which date.
- Bookmark missing, dataset recreated, or collector rolled back behind it: refused, alarm, tape
  untouched. The operator starts a new disk. No automatic full copy.
- A dataset created meanwhile gets its own first copy. One deleted on the collector stays on tape.

Rules, for every type on the new module:

1. No scheduled job may delete the bookmark of a listed disk, however long it is away. `delsnaps.sh -B`
   itself keeps it, read from the configs of the host: exact by name, so it holds for a job already installed, added
   later or started by hand, and no other job is touched (B51 F2). A `-B` for another host is refused. A config with a local prune over such a replica is not refused, which would stop the
   other jobs.
2. Being away is normal for a tape: no age alarm unless the operator sets one. Status shows the date
   of the last copy; the swap reminder stays a setting.
3. A filter that leaves nothing to send is refused by the wizard, and is an alarm at run time.

**Full.** Before the copy the size estimate is compared with the free space, and a copy that cannot
fit is not started. The estimate can be wrong, so a disk filling up during the copy must also leave
every earlier snapshot intact. The capacity guard keeps protecting the base of a full tape until the
operator retires that disk, so the collector's own space can run out: the wizard says this before a
tape is created.

## 7. Switching and going back

- The switch is per replica: `module = new` in its section, set by one command that first prints the
  record under both modules and refuses on any difference or any unsupported key.
- A release carries the new file to every host, as every release does. Without that line nothing
  calls it, and the rendered crontab is byte-identical to the previous release's.
- **Back:** the same command with `old`, at any time between runs. Same disks, bookmarks and state:
  the next copy must be an increment, not a full copy.
- **A tape cannot go back:** the old module has no tape and would treat the disk as a mirror. The
  command refuses. An existing replica cannot become a tape in place either; a tape starts on an
  empty disk or an empty target.

Mapping of the five known replicas (read 2026-12-22; two hosts were not readable):

| today | becomes |
|---|---|
| passive, no `vacuum`, no `first_copy` | mirror |
| passive, `first_copy = second-oldest` | mirror with history |
| passive, `vacuum` | own history, same N |
| `prefix`, `keep`, unknown flags, `recursive = no` | refused, stays on the old module |

`vacuum` together with `second-oldest` is legal today: it stays own history with its first copy
kept as it is, not offered for new replicas.

## 8. Steps, each with its own word

| step | content | done when |
|---|---|---|
| R1 | `zfs-replica.sh` for mirror and own history; record; switch command | suites green; crontab identical without the switch; no host uses it |
| R2 | lab pilot, two disks in rotation | old and new give the same snapshots by GUID on the disk; return to old continues with an increment; faults below pass |
| R3 | one production host, chosen by the Owner | period agreed in advance, no difference, return shown in the lab on the same config |
| R4 | tape | contract of section 6 proved on real ZFS |
| R5 | remaining hosts, wizard with 8 settings, old module removed | the Owner's word; none before R3 ends |

Faults for R2: disk pulled during a copy, full disk, wrong disk, config edited during a run, config
unreadable, collector restarted, disk back after its base snapshot was deleted.

Tests go to a new small suite of their own, not into `snapsend` or `zfsbackup`. Expected result, to
be measured after R1 and not promised: line shapes 9 to 1, parser of the section 366 lines and
rendering 165 lines replaced. Until R5 the repository holds more code, not less.

## 9. Acceptance criteria (Reviewer, 2026-12-30: accepted with changes)

Full text: issue #1809, comment 8218959331. It takes precedence over this summary.

**The four answers:** the gate and today's keys stay through R3; `--replica-full` is enough for the
guard if equivalence is shown; the tape table needs a wider audit; no mass-deletion brake.

R1:

1. One parser, one record. Compared in step 3 of a run and at a switch: config and account, sources,
   target, scope, exclusions, disk identity, first copy, what stays, alarms, execution context.
2. Edits are refused during any run, scheduled or on insert, also from an old installed cron line and
   for a fixed target. A second run of the same replica is refused.
3. A stale, partial, unreadable or failed run moves no "last good copy" and no swap date. A failed
   `detach` is never an overall success.
4. Clean-up on the disk only for the source that was copied successfully, with a known scope.
5. A tape is protected at execution, not only in the switch command: a hand-edited config or an old
   command must not reach the deleting path.
6. Without `module = new` the crontab is byte-identical. Unsupported keys refuse, never fall through.
7. The mirror deletes only on a complete list from the collector. Unreachable or partial is not
   "deleted". The number of deletions goes to the log and the digest; the documentation says plainly
   that a deletion on the collector propagates.

R1 and R2, the guards: for every switched replica the line from `--replica-full` is compared with what
the run really does (sources, scope, target, bookmark names, disks, copy and clean-up), for scheduled
and on insert, fixed and removable, several sources, long lines, a renderer that fails. Unknown or
different: the capacity guard deletes nothing and alarms; the growth guard reports partial coverage.
If this cannot be shown, the pilot stops; the guards are not weakened.

R2: two rotating disks and the return on real ZFS; both first copies of a mirror; own history,
including `vacuum` with `second-oldest`.

R4, the tape: every operation that can destroy or roll back on the target is audited, with children,
exclusions, name conflicts and error handlers. A resume token must match the disk, scope and target.
A real full disk in mid-stream, an interruption, an abort and a resume leave all earlier snapshots,
compared by GUID, and a sample restores. The old bookmark is kept until the new copy is verified.
The gap report states an interval without coverage; it does not claim that particular snapshots
existed. Protection of a full tape, and its end when the disk is retired, are tested. The tape switch
is the one exception to "engine not in scope".

R5: the old module is not removed until the two unread hosts and every unsupported config are
accounted for. The reduction is measured then.

## 10. R2, measured (2026-12-30)

`test/r2pilot/run.sh` on one lab host (.95, ZFS 2.4.4), scripts of 1.0.86. Two replicas with the same
source, disks and options, one on each module; two file-backed disks with one pool name and two GUIDs,
attached in turn. After each run the two copies on the disk are compared snapshot by snapshot, by GUID.

| section | what | result |
|---|---|---|
| mirror, second, own, both | the four combinations of `first_copy` and `vacuum`; seven turns: first copies, an increment, a base left only as a bookmark, the return to the old module on both disks, the new one again | 23/0 each |
| faults | disk not on the list, no disk, a config that cannot be read, a config edited during the start, a run killed in mid-copy, a full disk | 25/0 |
| pull, after | the disk taken away in mid-copy, a hard restart, the same disk back | 4/0, 3/0 |

Seen, and the same on both modules, because it is the engine or ZFS; nothing was changed for it:

- The run that completes an interrupted copy ends rc 0 and counts the disk as fresh, while the newer
  snapshots of that dataset come with the next run (`snapget.sh`, the resume branch returns; only in a
  quiesce window, which a passive replica has not, does it go on).
- A disk pulled in mid-copy suspends the pool even with `failmode=continue`. The receive hangs, the
  run does not end, `sync` hangs too, and only a hard restart helps. The freshness monitor reports
  STALLED (by default a warning after 1 h, critical after 6 h).

Not covered on real ZFS here: a fixed replica, more than one source, a run on insert, a delegated
account. For these there are the stub cases of `test/replica` only. The disks were files behind loop
devices, not USB hardware. If R3 picks a replica of a kind listed here, that kind is shown on real ZFS
first (Reviewer, #1873).
### Before R3: a start on insertion, several sources, a late disk (2026-12-30)

The five removable replicas in production all have `on_insert = yes`, and four of them several sources,
so both were shown first; the late disk was ordered by the Owner (#M3). Same host, scripts of 1.0.87.

| section | what | result |
|---|---|---|
| insert | the seven turns with `first_copy = second-oldest`, each started by the command that the udev rule runs, under `systemd-run`; a disk taken out at once; a ZFS disk not on the list; the insertion and the schedule at the same time | 39/0 |
| multi | the seven turns with two sources and `vacuum`, started by the insertion and by the schedule in turn; one source missing: the other is copied, the run fails and alarms, the disk does not count as fresh | 38/0 |
| late | the source received as Proxmox storage replication does it (`send -RpU`, `recv -F`), a filesystem and a zvol; a disk that shares no snapshot with the source any more, all its `tgt-` bookmarks pruned, comes back with an increment on both modules; a prune aimed at `med-` leaves the anchors of the replica on the new module; with every anchor gone, both replicas switched back to the old module: it refuses, alarms and leaves the disk as it was (not shown for a run on the new module) | 36/0 |

What `late` does not show: weeks of real time (snapshots and bookmarks are deleted at once instead), a
real Proxmox cluster (its commands are repeated, its earlier `__replicate_` snapshots are kept), an
anchor lost by one replica alone: beside a second replica of the same source the old copy, its own
anchors deleted, still went on with an increment, because the other replica had bookmarks of the same
snapshots.

Seen on the old module: a disk whose anchors are gone is reported only when it is put in and the copy
is refused. Nothing says it while the disk is away (#M3, second request; not decided).

Not covered on real ZFS: a fixed replica, a delegated account; for these there are the stub cases of
`test/replica` only. The disks were files behind loop devices, which give no "add" event: the udev rule
itself was not fired here. If R3 picks a replica of a kind not covered, that kind is shown on real ZFS
first (Reviewer, #1873). The start on a real USB insertion is verified on the host chosen for R3
(Reviewer, #1879).

## 11. R5, prepared ahead (2026-12-31)

Owner, 2026-12-31: prepare the rest now, on a branch, without switching anything on. Nothing of this section reaches
`main`, a release or a host before R3 is accepted and the Owner says so. Tape (R4) is not part of it.

### Order on the hosts

1. With the release they have, every replica is switched by `replica-module NAME new` (or its shape is changed
   first), host by host, each with a copy seen after it.
2. Every host is read: no replica on the old module, no refused shape. The two hosts not read so far count too.
   So does every crontab on them (root and each account), every config they name, and the insertion job of a removable
   disk. The configs and the installed lines must agree. A host that cannot be read keeps its version: its automatic update
   is held until it has been read.
3. Kept for each host before that release: the version it had, its configs and crontabs. The release before reads a config
   without `module` as the old module, so going back means the old version **and** those configs and crontabs together.
4. Only then the release that removes the old module. After it, on each host: one copy that was an increment, compared with
   the source by GUID.

### What goes

| what | after |
|---|---|
| replicas that take their own snapshots: `prefix`, `keep`, `history = auto:N`, `recursive = no`, flags other than `-X`, `-E` | refused by the parser, with the words the switch uses today; never run in another way |
| `module` | a config without it, or with `new`, is the one module; `old` is refused; the key goes at the next save |
| `replica-module`, its comparison of the two modules, `--line-ok` | removed |
| the mark `replica-module` in the media state | stays: it says that this host has had a replica, so `-B` prunes nothing when no config can be found |
| the long engine line in the crontab | removed; `--replica-full` still renders it for the two guards (they move with A9) |
| `snapget.sh --source-keep` | nobody calls it any more; it leaves the engine in a change of its own, not here |

### What must stay true

1. **A crontab that still holds an old line** (a host not switched, an install that failed): `zfs-job.sh` runs for a replica
   only the short line; any other command under a replica's label is refused with an alarm. Today it asks whether the
   config renders that line; the answer would now always be no.
2. **Bookmarks of a disk that is away:** `delsnaps.sh -B` finds the replicas it protects by `module = new` in the configs. It
   must ask for every config that holds a replica, before the key goes. Unreadable: nothing is pruned, as now.
3. **Locks:** switches, edits and removals hold off runs on every host, not only where the mark file is. A lock that is held is
   waited for 5 s: the engine's progress helper keeps the locks of a finished run for up to 2 s (seen with a fixed target).
4. **Guards:** the capacity guard keeps getting source, target, disks and prunes for each replica. Byte-identical
   `--replica-full` output for the shapes that stay.
5. **A config with a refused shape** stops the render of that config, so its guards and installs stop with an alarm. That is why
   step 2 of the order comes first.

### Wizard and `add-replica`

One window per setting of section 4: name; what and what is left out; fixed or removable, which disk; type; when, also on
insertion; swap reminder; plan. Type is one list: mirror (default: starts with the current state), mirror with the history
that is on the collector, own history (days, weeks, months). The engine card, "N copies back" and the question about the
warning after so many days go; thresholds follow the schedule, a value set today is kept. `add-replica` without type
options makes a passive, recursive mirror; `--prefix`, `--keep` are refused with that explanation.

### Tests

`test/replica`: `switch` goes with what it tests; `same` stays and says that a run makes the calls of the line the guards read. New: each refused shape; an old
line in the crontab; a config without `module` for `-B` (the negative control is today's `delsnaps.sh`); the render for the guards
compared with the output of 1.0.88 for each shape that stays. `r2pilot` on real ZFS: the turns of section 10 on one module.

### State of the branch (2026-12-31)

The branch is `r5-prep`: product code +243/-755 lines. Compared with the 1.0.88 generator, the render for the guards, the
crontab, the job list and the run's record are identical for the five shapes that stay. Two defects were found on the way:

- **In 1.0.87 and 1.0.88 too:** an edit or a switch right after a run on a fixed target was refused, because the engine's helper
  still held the locks (up to 2 s). Now it is waited for.
- **On the branch only, found by its race test:** a run that met an edit waited without end instead of being skipped.

`flags` are now read as pairs: a stray word (`-X a b`) reached the engine as a dataset name; it is refused.

**On real ZFS (lab, `r2pilot`, one module):**

- the nine sections at 707da38e: 333 checks, 0 failed. Mirror, first copy from the older state, own history, both, insertion,
  several sources, late change, fixed target, faults (a disk not on the list, no disk, a config that cannot be read, a config
  changed at the start, a killed run, a full disk);
- a fixed target run by the account `zfsbackup` with the rights `deploy.sh` gives (243f3981): 36 checks, 0 failed. The lock files are
  made by the edit as root; the account only opens them;
- a removable disk under that account: the run ends rc 2 with an alarm, before the disk is touched: the account cannot write the record
  of the run in the media state directory, which is root's. That account is not given the right to attach pools either,
  so a removable replica belongs in root's crontab.

The Reviewer's opinion on 707da38e (#1383, 2026-12-31): the direction is accepted, no authorization to merge; his conditions
are in the order on the hosts above.

Not proved: a real insertion event (only its command was run), a disk pulled out during a copy with this branch (it needs a restart
of the lab host; done on the R2 code, section 10), a real Proxmox cluster.
