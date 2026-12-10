# Restore from a replica (removable medium)

Polish version: [ODZYSK-Z-REPLIKI.md](../pl/ODZYSK-Z-REPLIKI.md).

All commands as **root on the collector**. Examples: the medium's pool is `repl`.

The replica is a mirror of the copy tree: `repl/replica/<path of the copy on the collector>`.
No relation points to it — the disk lies in a drawer and is in nobody's records.
That is why it is addressed through `--from-copy`, which does not need a relation
record.

## 1. Look before you touch

```
zfs-media-gate.sh status repl weekly
```

`repl` is the pool name, `weekly` the job label — both from the `[replica:weekly]`
section in the config. It answers whether the medium is there and whether it may be
unplugged.

## 2. Connect

```
zfs-backup.sh media-attach weekly --yes
```

In the GUI: **F6 Replica**, select the replica, **F9** (Attach/detach). The "Restore from disk" window
(F4, F9) offers the attach by itself when a replica's medium is in the slot and its pool is not
imported, and asks at the end whether to detach it.

`media-attach` imports the medium's pool (only a disk of this replica, when its disks are listed by GUID) and loads the key of an
encrypted medium from its file on this host. From then on **the operator holds it**: the replica's
scheduled copy skips its run (copies nothing, exports nothing), F6 shows "held by operator", and the age
monitor alerts as for any medium that stopped getting copies. While a copy is running, `media-attach`
refuses -- wait for it, or stop it (`stop-replica`).

## 3. See what lies on it

```
zfs list -H -o name -r repl/replica | head -30
```

## 3a. The key of an encrypted medium

`media-attach` loads the key from the medium's key file on this host (the one `prepare-media` saved);
without that file it refuses. Then import the pool by hand (`zpool import <pool>`), and
`restore --from-copy` loads the key itself, after the confirmation (without `--yes`) and before anything else: first from the medium's key file on this host (the one
`prepare-media` saved), then from `--key-file=PATH`, and when there is none -- it asks for the key
(typed without echo) or for a file path. A key loaded by the restore is unloaded at the end.

## 4a. Restore ONTO THE COPY DATASET — the one for big data

```
zfs-backup.sh restore \
    --from-copy repl/replica/hdd/backups/<host>/<path> \
    --onto      hdd/backups/<host>/<path> \
    --overwrite --config=/etc/zfs-snapshot-all/jobs.<host>.<account>.conf
```

The target **must exist**. A delta is applied, or just a rollback — the message
`ROLLBACK ONLY, no transfer` (in the plan's Strategy line) means: the copy already had the replica's newest
point, so only the newer snapshots were removed, **zero bytes on the link**.

That is why this mode exists. Landing in free space (4b) at 10 TB needs as much
space again and moves every byte, whereas the copy dataset is already in place and
shares history with the replica.

**Without `--yes`** it shows the set of losses and asks. Answer `n` to just have a
look.
`--check` is the pre-flight of `restore RELATION`; with `--from-copy` it is refused, and the preview is a run
without `--yes` answered `n`.

With `--overwrite` the restore checks every destination, before it asks you, for something alive: a dataset
mounted at `/` is not rolled back in place but received as a new boot environment beside it; the disk of a guest
that runs on this host (or is a pvesr replica target) is refused until you stop it.

## 4b. Restore ALONGSIDE, when you want to inspect first

```
zfs-backup.sh restore \
    --from-copy repl/replica/hdd/backups/<host>/<path> \
    --onto      hdd/podglad
```

The target **must be free**; this form never overwrites. Children travel together,
each at its relative position.

By default **only the point** lands (one snapshot). `--with-history` carries all the
copy's snapshots up to that point (the oldest in full, then the increments) -- the
restored copy of the collector then has history and retention does not start from
zero.

## 4c. The same from the GUI

After the attach (section 2): **F4 Copies**, the row ".. [browse]" at the top of the list (a pool outside relations and replicas, e.g. a disk attached to this host). Enter
browses it (a snapshot mounted read-only, mc), F9 restores through the same windows as for a relation's copy
(dataset, target, snapshot, plan, Run). The row says "import the pool first" until the pool is imported.

## 5. Disconnect

```
zfs-backup.sh media-detach weekly --yes
```

In the GUI: **F6 Replica**, **F9**. It exports **only if `media-attach` imported the pool** — a pool
brought up manually will not be taken from under the operator -- and ends the hold: the next scheduled
copy runs as usual. When the export fails (a shell inside the mount point, an open browse window), the
hold stays and copies keep waiting; close what uses the pool and run it again. A pool imported by hand before `media-attach` also stays, and the hold with it: export it yourself (`zpool export <pool>`) and run `media-detach` again.

## Good to know

**How long reading takes.** Measured 2026-11-30: a 1.8 TB 2.5" USB disk, one encrypted zvol read raw
to `/dev/null`, 10 minutes: 92 MB/s on average, about 2.4 h for 800 GB. That is the reading alone;
writing to the target was not measured and can be slower.

**The config must be named** when a host has more than one. Each belongs to a
different account and carries different relations; choosing for the operator could
aim the restore by someone else's records.

**Several datasets at once** with a comma, positional pairs:
`--from-copy a,b --onto x,y`. The lists must be of equal length. A failure of one pair does not end the run: every pair is tried,
and each result (OK / FAILED) is printed at the end.

**The pause happens by itself.** The source has no relation, but **the target does**
— the collector's copy is written by pull. The run recognises the relation that owns
the target and puts its schedule on hold for the duration of the restore
(`paused 'src9'` … `resumed 'src9'`). Nothing has to be stopped manually.

**Time.** Every dataset adds its own fixed overhead, so many small ones take long: on the lab 10
datasets and 20 MB took 67 s, and one encrypted 70 MB about 4 s. The speed of a large dataset is
that of the disk; on USB it has not been measured.

**A container without a snapshot of its own** (e.g. `…/replica`) has nothing to restore: the restore
screen names the datasets below it that have snapshots. Open it with the → arrow and tick them.

**A key path that does not exist on this host** is reported at once and nothing is tried (except on
a passphrase medium, where text with a slash may be the passphrase).
On a medium with a hex key, an answer that is neither a file nor 64 hex digits is not tried either.

**Restored datasets are not mounted** — `recv -u`, deliberately. To look inside:
`zfs set mountpoint=… && zfs mount`.

## When the disk is yanked DURING a run

`prepare-media` creates the medium's pool with `failmode=continue`. Below is the ZFS
behaviour observed in tests, when a disk is lost during a write (`wait` is the ZFS
default, for a pool created otherwise than by `prepare-media`):

| | a write **already in flight** | a **new** write after the disk is lost |
|---|---|---|
| `continue` (a pool from `prepare-media`) | stuck in `D`, survives `kill -9` | `Input/output error` at once |
| `wait` (the ZFS default) | stuck in `D`, survives `kill -9` | also stuck in `D` |

**Neither kills the host.** In the tests `zpool status` kept answering and the other
pools were `ONLINE`. What kills a host is `panic` — a value we do not use here.

**Unblocking, and this is the real lever:**

```
zpool clear <pool>
```

Merely plugging the disk back in **is not enough** — the pool stays `SUSPENDED` and
the process stays stuck. Only `zpool clear` releases it, and then the queued signal
finally arrives. It works the same with both `failmode` settings.

**The medium's `failmode` is `continue`, set by `prepare-media`.** Changing it to
`wait` buys little — it does not save a process caught mid-write, and neither
setting threatens the host. The safeguard is what the gate already does: the pool is
imported **only within the run window**, and `status` says when it may be unplugged.
The exposure exists only during a run, not between runs.
