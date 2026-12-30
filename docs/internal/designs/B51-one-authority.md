# B51 F1 + F2: the installed config is the only authority, read under a lock (A10 R1, round 3)

**Invariant 1 (F1).** An inline line of the old module copies only if this exact command is what the account's config renders now (`--replica-full`), checked while holding its label's lock; every switch, edit, removal and rollback holds the locks of the label before and after it.
**Invariant 2 (F2).** `-B` destroys a bookmark only while holding the host's config lock shared, against the anchors the configs give at that moment; a change of a config holds that lock exclusive from before the commit until the end of its rollback.
**Removed:** the state file `<name>.module` with its label, note and drop, and all its shortcuts. **Added:** `media/configs`, one path per account, written by an account's first switch before anything else and never taken away; `gen-cron.sh --replica-anchors` (target, sources, disks of the replicas on the new module; no new parser). No `media/configs`: everything runs as today.

| path | outcome |
|---|---|
| old line, label, host_label, source, target or module changed since; replica removed or put back with other settings | its text is not in the rendering: rc 1, alert, no engine call |
| old line put back unchanged; replica on such a host never switched; F7, `--inner`, restart | text matches, or rendered under the lock: runs as today |
| copy running, then any change by our commands; two changes at once | label lock busy: refused, nothing changed |
| lock not openable, config unreadable or refused by the generator, empty answer | with `media/configs`: nothing copied, no bookmark destroyed, rc 2; without: as today; the first switch is refused if it cannot open the locks or finds a copy that holds none |
| prune first, then a switch or edit | the change waits up to 60 s for the lock, else is refused; then it names every listed disk that has no bookmark (next copy full) |
| switch or edit first, then a prune | the prune reads the new config; a new source or disk is covered from the commit, a withdrawn one no longer |
| crash or failed install | config and crontab roll back under the same lock; there is no third record to disagree |
| `-B` for another host over ssh | **the option goes** (Owner, 2026-12-30): `delsnaps.sh -B` refuses a `host:` entry, rc 1, before any ssh; `gen-cron.sh` refuses it in a `[prune-bookmarks:]` scope, and `ssh_flags` there. Bookmarks are pruned on their own host; `-B` never leaves it, so invariant 2 needs no second host |
| other deletions of anchors | the engine after its own good copy, a disk's withdrawal: under the label lock, as today |

Limits: until an update has refreshed the crontab, a line it rewrites is refused loudly; a plain editor on the config takes no lock (the next job is judged by the edited file); a collector older than this release can still send a remote `-B`. Cost: one rendering per old line or `-B` run, 0.6 and 2.7 s measured on two lab hosts, only where `media/configs` exists.

**As built** (after the Reviewer's four criteria; it replaces what is said above about `media/configs`). No `media/configs`: the configs are found by the glob the capacity guard already uses, `/etc/zfs-snapshot-all/jobs.*.conf`; a config that this list, expanded, does not hold cannot be switched or installed; one that cannot be read, or a missing directory on a host that has used the new module, is "not known", never "none". The empty file `media/replica-module`, made by the first switch, only says that this host has used the new module, so that a stale line stays refused after a rollback or a removal. An old line passes only if the line it equals belongs to one replica and that replica is on the old module. `gen-cron.sh --install` by hand refuses a config with such a replica. A missing bookmark is named as missing; a full copy follows only if there is no common snapshot either.
