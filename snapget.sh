#!/bin/bash
set -o pipefail
# snapget.sh (run with -V for version; see git log for full changelog) - twin of snapsend.sh
# ------------------------------------------------------------------------------
# Author: Wojciech Król
# Refactored: March 17, 2026
# Description: ZFS snapshot manager with force full pull
#
# Usage: snapget.sh [options] REMOTE_DATASETS [LOCAL_BASE]
# Options:
#   -m <MESSAGE>      Use MESSAGE as prefix for snapshot name (to label snapshots)
#   -t               The second argument is the EXACT dataset to write, not a
#                    base to append the source name under.
#
#                    Default, unchanged: `snapget.sh host:A/B C/D` writes
#                    `C/D/A/B`, and an omitted base writes `A/B` itself
#                    (identity, which is what sync mode is). Both preserve the
#                    source's name, which is right for a backup: a collector
#                    holding twenty sources needs them to stay apart.
#
#                    A RESTORE is the one operation where that is wrong. The copy
#                    lives at `hdd/backups/<peer>/hdd/data` and has to land back
#                    as `hdd/data` -- neither mapping can say that, so before this
#                    flag the engine composed a path nobody asked for. Measured on
#                    the lab, 2026-08-27, which is where it was found.
#
#                    Refused with more than one dataset (one exact path cannot
#                    receive several), without a base (there would be nothing to
#                    be exact about) and with -R (flat-recursive expands into many
#                    datasets, each of which needs its own name).
#
#                    Added to BOTH engines in one commit at the owner's
#                    instruction. They are twins: a capability in one direction
#                    and not the other is how the two drift, and test/twins
#                    exists because that has happened before.
#   -e               Use existing latest snapshot on source instead of creating a new one.
#                    The Proxmox-reserved families (__replicate_, vzdump,
#                    __migration__) are never adopted under -e, with or without
#                    -E, unless -m names that family (-e -m __replicate_)
#                    (2026-11-12, W5): pvesr replaces __replicate_ every few
#                    minutes, so it was nearly always "the newest", and -M never
#                    removes a reserved family from the target.
#   --first-copy=second-oldest  With -e: the FIRST copy into a target that does not
#                    exist yet starts at the second-oldest snapshot (weekly,
#                    monthly or yearly only), not the newest; a second pass of
#                    the same run sends the rest with -I (#D11), so the target
#                    ends the run at the newest. The oldest is left out (B17
#                    #204). Not with -r or -H; -i and -f are refused. Default: newest.
#   --source-keep=N  After a SUCCESSFUL non-recursive pull of a snapshot this run
#                    made with -m, destroy on the SOURCE this job's own older
#                    snapshots (-m prefix + this engine's timestamp, or its
#                    quiesce crash form) beyond the N newest (2026-11-12, W5:
#                    an active replica's snapshots piled up on both pvesr nodes).
#                    The per-target bookmark keeps the next increment possible.
#                    Only snapshots a run of THIS target made (stamped on the
#                    source, zfsbackup:srckeep-owner, naming the target path and
#                    its pool GUID, so rotating disks differ) and the target holds
#                    (by GUID): another medium of the same family never loses
#                    its base; unstamped ones stay (REV-20261112-197).
#                    Needs -m and -i; not with -e or -s; under -r nothing is
#                    pruned (level 1).
#                    A failed listing or destroy is a warning, never a failed run.
#   -z               Compress the data stream (default compressor: zstd). Redundant
#                    against a remote source -- see "COMPRESSION DEFAULT" below,
#                    this is now ON by default there. Ignored, with a log line,
#                    when the source is local: there is no link between the
#                    compressor and the decompressor, only a pipe on this same
#                    host, so it is pure CPU cost.
#   -Z               Compress with zstd explicitly (same as -z; kept for clarity)
#   -g               Compress with pigz instead -- the escape hatch for a host
#                    where zstd is missing or unwanted
#   -N               No compression. Opts out of the default-on behaviour against
#                    a remote source (see below). No-op against a local source,
#                    which never compresses regardless of any flag. Contradicts
#                    -z/-Z/-g (pick one).
#   -l <LEVEL>        Compression level (default: 3 for zstd, 6 for pigz -- each
#                    tool's own default; ranges differ, zstd 1-19 vs pigz 1-9)
#
# The compressor flags are last-one-wins, so appending one to an existing command
# is always well-defined.
#
# COMPRESSION DEFAULT: ON (zstd -3) whenever the source is remote and neither
# -z/-Z/-g nor -N was given -- new since v2.58 (mirrors snapsend.sh v2.64). A
# plain `-N` restores the old off-by-default behaviour for one invocation. -A,
# if given, still gets the final per-dataset say over whatever this picks.
#
# WHY zstd IS THE DEFAULT (measured 2026-07-22 on pve0, Xeon E5-1620 v2, 8 cores,
# against a real 1.5 GB `zfs send` stream of a production VM disk):
#
#     compressor      ratio    MB/s      effective MB/s over a 1Gbps link
#     zstd -3 -T0     2.34x     454      292   <- best overall
#     zstd -1 -T0     2.13x     739      266
#     zstd -9 -T0     2.48x      79       79
#     pigz -6         2.19x     143      143   <- the previous default
#     pigz -1         2.05x     265      256
#     lzop -1         1.67x     351      209
#
# zstd -3 beats the old pigz -6 default on BOTH axes at once: a better ratio AND
# ~3.2x the throughput, so this is not a speed-vs-size trade. Note the effective
# column: on a fast link the LINK is the bottleneck, so the higher ratio wins and
# zstd -3 beats even the faster zstd -1. Higher zstd levels only pay off below
# ~5 Mbps, and then by ~6% for 5.7x the CPU -- not worth a default.
# Requires the chosen compressor on BOTH ends (checked before transfer).
#   -v <LEVEL>        Verbosity level for logging (0=errors only, up to 4=debug)
#   -r               Recursive mode (include child datasets in send/recv)
#   -R               Flat-recursive mode, syncoid/sanoid-compatible: expands
#                    each DATASET into itself plus every descendant of the
#                    REMOTE source (`zfs list -r`, same call syncoid's
#                    getchilddatasets makes, run over ssh when the source is
#                    remote) BEFORE the main loop runs, then pulls each one as
#                    its own independent, non-recursive job -- same walk depth
#                    as -r (unlimited, ZFS itself has no -d cap), but the unit
#                    of work is one dataset instead of the whole subtree in
#                    one stream. A failing child does not abort its siblings
#                    (it lands in the existing FAILED_DATASETS report, same as
#                    today's comma-separated DATASETS already behave) and,
#                    unlike -r, a GUID collision on one child only forces a
#                    full re-pull of THAT child -- -F is a no-op under -R
#                    because the collision -F exists for cannot arise (see -F
#                    below). Mutually exclusive with -r.
#
#   Long spellings (Stage 2.3), exactly equivalent to the short flags:
#     --recursive=atomic   = -r
#     --recursive=flat     = -R
#     --recursive=no       = neither, stated explicitly
#   Exactly ONE recursion declaration per invocation. A second is refused even
#   when it agrees, and even when the two use different spellings -- so
#   `--recursive=no -r` is an error, not a silent -r.
#   -X <REGEX>        Under -R only: drop every expanded dataset whose full name
#                    ON THE SOURCE matches REGEX -- an extended regex as
#                    `grep -E` reads it, unanchored, so anchor it yourself with
#                    ^ / $ when you mean the whole name. Repeatable; a dataset
#                    goes if ANY -X hits. This is syncoid's --exclude with the
#                    same semantics. The name tested is the full source-side
#                    path exactly as given in REMOTE_DATASETS (or discovered
#                    under -R), i.e. what `zfs list` prints on the source host
#                    -- not the local name this script writes to, so one regex
#                    reads the same here as it does in the snapsend.sh command
#                    going the other way.
#                    Excluding a dataset does NOT exclude its descendants -- but
#                    mind the anchor: unanchored, a pattern matching a parent
#                    matches its children too, since a child's full name
#                    contains the parent's. See the longer note in snapsend.sh.
#   -S               Under -R only: skip-parent -- pull the descendants of each
#                    DATASET but never the DATASET itself. syncoid's
#                    --skip-parent.
#
# Both are -R-only, and rejected otherwise rather than ignored. Under -r the
# subtree is one atomic stream with nowhere to filter, and without recursion at
# all there is nothing to exclude FROM. If the filters leave nothing to pull,
# that is an error, not a silent success.
#   -n               Dry-run mode (show conflicting snapshots without receiving)
#   -H               Full history receive when no common base exists at all.
#                    Was -I; renamed to free -i for its real zfs meaning below.
#                    Mirrors snapsend.sh's -H.
#   -i               When a common snapshot IS found, pull only the DIFF to
#                    the newest one (`zfs send -i`) instead of every
#                    intermediate snapshot in between (`-I`, the default --
#                    no flag needed for that, it already happens). Mirrors
#                    snapsend.sh's -i exactly -- see there for the full
#                    reasoning, the live-verified -r interaction, and why -R
#                    needs no special-casing. No-op (logged at level 2) when
#                    there is no common snapshot to begin with.
#   -T <N>            Catch-up threshold: auto-switch THIS dataset to -i when
#                    more than N of its OWN snapshot intervals have elapsed
#                    since the common base. Mirrors snapsend.sh's -T exactly
#                    -- see there for the full reasoning (why relative to the
#                    dataset's own cadence, not an absolute time/count) and
#                    how the interval is measured. An explicit -i still wins
#                    outright. Omitted (the default) disables the check.
#   -u               Accepted and ignored. `zfs recv -u` (do not mount what was
#                    just received) is the DEFAULT since v2.49; this flag stays
#                    so the cron lines that already pass it keep parsing. Use -U
#                    to get mounting back.
#   -U               Mount the target after receive -- the opt-out from the
#                    default above. Wanted when the target is meant to be browsed
#                    (a restore staging area, an archive somebody reads from),
#                    not when it is pure replication storage. See the long note
#                    in snapsend.sh for the full reasoning; it applies verbatim
#                    here, and doubly so, because snapget's target is ALWAYS
#                    local -- an unwanted mount lands on this machine.
#   -f               Force full pull (destroy local target data and receive full snapshot)
#   -w               Raw send (zfs send -w on the REMOTE source): pull records
#                    exactly as they sit on disk. For an ENCRYPTED source this
#                    pulls ciphertext, so this host never needs the key -- and the
#                    source does not need it loaded either (a non-raw send of an
#                    encrypted dataset refuses with "dataset key must be loaded").
#                    A raw-received target comes up keystatus=unavailable and
#                    mounted=no; no -u needed. For an UNENCRYPTED source -w is
#                    effectively a no-op: verified on zfs-2.1.9 that raw and
#                    non-raw streams interoperate freely in both directions there.
#                    Rawness must NOT change mid-stream on an encrypted target.
#   -p <PORT>         SSH port to use (default: 22)
#   -c <CIPHER_SPEC>   SSH cipher(s) to request (ssh -c), e.g. "aes128-gcm@openssh.com"
#                    for a faster/weaker cipher on a CPU-bound link. Default (omitted)
#                    is whatever ssh/sshd negotiate on their own. No-op on a local run
#                    -- ssh is never invoked there.
#   -K <FILE>         SSH private key to authenticate with (ssh -i, plus -o
#                    IdentitiesOnly=yes so an agent holding OTHER keys can't get
#                    this account locked out by a max-auth-tries limit). Not
#                    "-i" -- that means skip-intermediates here (see above).
#   -O <SSH_OPTION>    Extra "ssh -o NAME=VALUE", verbatim, e.g.
#                    -O "ProxyJump=bastion". Repeatable. Syncoid's --sshoption.
#                    Placed FIRST on the ssh command line so it can override
#                    -p/-k/-c or even turn off multiplexing with
#                    -O ControlMaster=no -- OpenSSH keeps the first value it
#                    sees for a given key. No validation.
#   -b <RATE>         Cap the transfer rate. RATE is an mbuffer rate spec: a plain
#                    number of BYTES per second, or one with a b/k/M/G suffix
#                    (1024-based, mbuffer's own parser). BYTES, not bits -- a
#                    20 Mbps link is `-b 2M`. Default (omitted) is no limit.
#
#                    Applied as `mbuffer -r` to the mbuffer that is ALREADY in
#                    every pipeline, so this adds no process and no memory. In
#                    snapget that mbuffer is always LOCAL (the target side is),
#                    sitting immediately after ssh and BEFORE any decompression
#                    -- so the bytes it limits are the bytes actually crossing
#                    the link, compressed or not. Same position relative to the
#                    stream as snapsend's, which is on the remote side there.
#
#                    The mechanism is backpressure: mbuffer drains the stream at
#                    RATE, the socket stops being read, TCP closes its window and
#                    the remote sender blocks. Buffers ahead of it mean the first
#                    moments can outrun the limit before it settles -- tens of
#                    MB, irrelevant on any transfer worth throttling.
#
#                    On a LOCAL pull there is no link, but the limit still
#                    applies and still throttles pool-to-pool I/O.
#
#                    Interacts with -A on purpose: a limit makes the link slower
#                    than the probe measured, which makes compression MORE
#                    worthwhile, so -A decides against min(measured, -b).
#   -L <LABEL>        The backup relationship (zfs-backup.sh client) this run
#                    belongs to. If that relationship is paused
#                    (zfs-backup.sh pause-client), the run exits 0 with
#                    "SKIPPED: relationship LABEL is paused" BEFORE any lock,
#                    snapshot, hold, ssh or stream work, and logs the distinct
#                    stats status skipped_paused (never a fake success).
#                    Written into generated cron lines by gen-cron.sh's
#                    pair_label field; a run that omits -L is NOT gated --
#                    logical pause is orchestration, not a security boundary.
#   -k <FILE>         Verify remote host keys against this known_hosts file instead
#                     of the default (StrictHostKeyChecking=accept-new when -k is
#                     omitted: trust-on-first-use, then refuse if the key ever
#                     changes -- only opt into -k if you've already populated
#                     FILE, e.g. via ssh-keyscan, and verified the fingerprint
#                     out of band)
#   -o "<FLAGS>"       Extra raw flags appended verbatim to `zfs send` on the
#                    REMOTE source (e.g. -o "-L -e" for large_block/embed_data).
#                    Passed through with no validation -- same trust level as
#                    every other flag here. Skipped on the resume path: `zfs
#                    send -t <token>` already fixes the stream's format.
#   -x <PROPERTY>      Exclude PROPERTY from the local receive side (`zfs recv
#                    -x`). Repeatable. Applied on BOTH the normal and the
#                    resumed receive -- unlike -o, this is receive-side state
#                    and a resume token carries no property excludes of its own.
#   -M               Mirror (sync relationships, owner 2026-10-06: "synchro
#                    jako lustro"). After a SUCCESSFUL pull, destroy on the
#                    target every snapshot the source no longer has that is
#                    OLDER than the common base -- the target then holds what
#                    the source holds. Never the base or anything newer (a
#                    newer target-only snapshot is divergence, and the PULL
#                    itself discards it with -F, saying so at level 0, when
#                    the path is no running guest's disk -- P-0, owner
#                    2026-10-08: "tak, orz gdy gość nie działa"), never a
#                    Proxmox-reserved
#                    family, and nothing at all when the source list cannot be
#                    read or comes back empty. Per dataset, so with -R every
#                    expanded child mirrors its own source. Not with -r.
#   -s               Snapshot-only, no transfer (REV-20261016-148). Takes the
#                    source snapshot(s) where the source lives -- over ssh for
#                    [user@]host:dataset, locally for a bare dataset -- and
#                    stops there: nothing is sent, received, held, bookmarked,
#                    mirrored or probed on this host, and nothing is created
#                    here. For a dataset that another mechanism already copies
#                    (pvesr inside a Proxmox cluster) and that only needs this
#                    relation's own snapshot family.
#
#                    Exactly ONE positional argument: the source list. A second
#                    (target) argument is refused, and so is every flag that
#                    only shapes a transfer: -e -t -M -f -F (contradictions),
#                    and -z -Z -g -N -l -A -b -H -i -T -w -o -x -u -U -E (they
#                    would have nothing to act on). All refused before any ssh,
#                    quiesce or snapshot. Kept as they are: -m -j -v -n -r -R
#                    -X -S -q -Q -L -p -k -K -O -c.
#
#                    Needs neither mbuffer nor a compressor. -n prints one
#                    `PLAN=SNAPSHOT-ONLY src=<dataset>` line per selected
#                    dataset after a read-only check that the source exists;
#                    it creates nothing. -q quiesces exactly as on a pull: a
#                    clean window's snapshots ARE the run's snapshots (no
#                    second one); a ,degrade fallback takes the crash-labelled
#                    set and exits 8; anything else refuses, rc 1. Stats
#                    status per dataset: snapshot_only / snapshot_only_failed,
#                    target field empty -- never "success", which means a copy.
#                    Without -r/-R only the named dataset is snapshotted; the
#                    pull's "children are not sent" warning is not printed.
#   -F               Reconcile before pulling (recursively, under -r): if a
#                    CHILD dataset has a snapshot named like the incremental
#                    base but under a DIFFERENT GUID (independently created,
#                    not the same snapshot despite the name -- the one shape
#                    of divergence that actually breaks a recursive pull),
#                    upgrade THIS run to a full re-pull of the whole subtree,
#                    same as -f. Deliberately narrower than what `-n`
#                    reports: a target-only snapshot that does NOT collide by
#                    name (e.g. older history a shorter-retention source has
#                    since pruned, common on an archive target) is normal and
#                    left alone -- flagging that too would force an expensive
#                    full re-pull on every single run against such a target.
#                    Full-tree re-pull on a real collision is not a shortcut,
#                    it's required: `zfs send -R -I` decides full-vs-
#                    incremental PER CHILD from the SOURCE's own snapshot
#                    history, not from what survives on the target, so
#                    merely destroying the colliding snapshot still leaves
#                    that child an incremental component with nothing valid
#                    to land on (probed live on snapsend.sh: recv tears the
#                    child dataset down instead of just erroring). Opt-in;
#                    combine with `-n` first, though note `-n`'s report is
#                    broader than what `-F` actually acts on.
#   -A               Auto-tune the link: measure it, then decide whether -z is
#                    worth it for THIS data. Opt-in, remote transfers only, and
#                    it can flip nothing but compression. Decided separately for
#                    EACH dataset, since the ratio is a property of the data.
#                    Cached 7 days -- link speed per host, ratio per dataset;
#                    ZFS_SNAP_RETUNE=1 forces a re-probe.
#
#                    In snapget the SOURCE is remote and its compressor runs
#                    there (see transfer_data), so the ratio is measured on the
#                    far side -- probing locally would measure the wrong
#                    machine's disk and CPU.
#   -q <MODE>        Quiesce the Proxmox guest that owns each SOURCE dataset
#                    before snapshotting it: "no" (default), "agent"
#                    (qemu-guest-agent freeze, VMs), "sync" (`pct exec <id> --
#                    sync`, containers -- a FLUSH, not a freeze) or "auto".
#                    Turns a crash-consistent backup into a filesystem- (and,
#                    with an /etc/qemu/fsfreeze-hook, application-) consistent
#                    one.
#
#                    A FAILED FREEZE STILL TAKES THE SNAPSHOT (owner direction,
#                    2026-08-27): crash-consistent, `_crash_` in the name, exit
#                    8 so cron reports it. Append `,strict` -- `-q auto,strict`
#                    -- to refuse and take nothing instead. `,degrade` is still
#                    accepted and now asks for what it would get anyway.
#
#                    THE GUEST IS ON THE FAR SIDE, so unlike snapsend.sh's -q
#                    the entire freeze -> atomic snapshot -> thaw sequence runs
#                    in ONE remote invocation, carrying its own EXIT trap and a
#                    detached deadman timer. That shape is not an optimisation:
#                    it is what makes the thaw survive a dropped connection, a
#                    killed local job or a rebooted collector. A guest left
#                    frozen is an outage, i.e. strictly worse than never having
#                    quiesced. See the REMOTE QUIESCE section in
#                    lib-zfs-snap.sh.
#
#                    NEEDS PRIVILEGE ON THE SOURCE -- measured, not assumed:
#                    `qm`/`pct` talk to the PVE cluster IPC, and a delegated
#                    pull account cannot even read
#                    /etc/pve/qemu-server/<id>.conf. Two ways to satisfy it:
#                    pair with --as=root, or -- keeping the delegated account
#                    -- run `deploy.sh --join <package> --allow-quiesce` on the
#                    SOURCE host, which installs zfs-quiesce-helper and a sudo
#                    rule for that one script. With neither, this FAILS LOUDLY
#                    rather than quietly taking the crash-consistent snapshot
#                    the flag was meant to prevent.
#
#                    Ignored with -e (nothing is being created to quiesce) and
#                    with -n. A LOCAL source (no host) freezes the guests on
#                    this host, exactly as snapsend.sh -q does (since
#                    2026-10-20, the local copy runs on this engine); with -s
#                    a local source is still refused.
#   -Q <SECONDS>     How long the remote deadman waits before thawing
#                    unconditionally (default 120, minimum 10). Only relevant
#                    with -q. Raise it for a guest whose agent is unusually slow
#                    to answer a freeze.
#
#                    Decides ONE thing on purpose: measured 2026-07-22,
#                    compress-or-not is worth ~29%, the zstd level ~2%, and
#                    mbuffer -m nothing at all. Ratio is measured on a real
#                    `zfs send` sample, never assumed (2.34x vs 1.29x on two
#                    datasets of the same host). Needs an existing snapshot to
#                    sample. Every failure path leaves your settings untouched.
#
#                    An explicit -z/-Z/-g or -N WINS: -A stands down and honours it.
#   -j <TAG>          Identifier for this job. Folds TAG into both the lock
#                    key and the per-target bookmark name, so a second,
#                    genuinely independent job aimed at the SAME src/tgt pair
#                    gets its own lock and its own bookmark instead of
#                    serializing behind, or overwriting the incremental base
#                    of, the first job. Omit it (the default) to keep today's
#                    behaviour: all jobs to a given pair share one lock and
#                    one bookmark. (Was -i; moved to free that letter for its
#                    literal zfs meaning -- see -i above.)
#   -V               Print version and exit
#
# COMPRESSED SEND is automatic (`zfs send -c`) and needs no flag: records are
# sent as they already sit on disk, instead of being decompressed to build the
# stream and recompressed on receive. Measured on real production snapshots
# 2026-07-22: streams 18-56% smaller (342 GB -> 249 GB on one VM disk). Unlike
# -z it costs no CPU -- it removes work rather than adding it -- so it applies to
# LOCAL transfers too. Skipped automatically when the target pool cannot take the
# stream (needs feature@lz4_compress at all, plus feature@zstd_compress for
# zstd-compressed records); set ZFS_SNAP_NO_COMPRESSED_SEND=1 to force plain.
#
# REMOTE_DATASETS / LOCAL_BASE (v2.61+, flipped from earlier versions -- see
# git log if you remember the old `DATASETS [REMOTE]` shape): snapget.sh
# mirrors snapsend.sh exactly, just on the opposite side. The rule is one
# sentence: whichever side is READ is given LITERALLY (with a host: prefix
# when it is not this machine); whichever side is WRITTEN gets an optional
# BASE for relocation (never a host: prefix, because it is always this
# machine). For a pull, the READ side is remote -- so REMOTE_DATASETS is a
# comma list of the REAL, existing names on the source, each written
# [user@]host:dataset_path (exactly what `zfs list` shows there, no base
# arithmetic). All entries must share the same [user@]host. LOCAL_BASE is a
# plain local path -- never a host, never a ':' -- prepended to each entry's
# dataset_path to build where it lands here.
#
#   [user@]host:dataset_path[,[user@]host:dataset_path...]   REMOTE_DATASETS,
#                              always required. A bare dataset_path with no
#                              ':' at all (no host) pulls from a LOCAL source
#                              instead -- no ssh, used for local-to-local
#                              relocation/testing.
#   LOCAL_BASE                 Optional. Omit it for SYNC mode: the local
#                              name is then IDENTICAL to the remote one.
#                              Refused if the resolved host is THIS host
#                              (validate_remote_host, same guard as
#                              snapsend.sh).
#
# Examples:
#   snapget.sh -v1 backuphost:pool/data backuppool/data_backup
#     -> creates backuppool/data_backup/pool/data here
#   snapget.sh -r sourcehost:tank/data                    # sync: identical local name
#   snapget.sh pve2:rpool/data/v1,pve2:rpool/data/v2 hdd/backups/kopia-pve1
#     -> creates hdd/backups/kopia-pve1/rpool/data/v1 and .../v2 here
#
# THE TWIN: snapget.sh (pull) and snapsend.sh (push) share TWELVE function names.
#
# Merging the two engines was considered and REJECTED on 2026-08-04. What is
# left after the easy sharing is DIVERGENCE, not duplication: pull reads
# remotely and writes locally, push does the reverse, so the safety checks sit
# on opposite sides. Eight of the twelve carry that direction with IDENTICAL
# signatures and parameter names, so a merge needs a direction argument whose
# only failure mode is silent -- and it fails OPEN on common-base detection.
# test/snapsend/run.sh (which covers both scripts) is LOCAL MODE ONLY by design,
# so with empty remote_user/remote_host both branches collapse to the same call:
# the suite that would catch a reversed direction structurally cannot.
#
# The decision was therefore DO NOT MERGE, ALARM ON DRIFT. The alarm is
# test/twins/run.sh plus the twin-functions contract in test/deps.conf, which
# pins each side's function bodies SEPARATELY -- so the two are free to differ,
# and neither is free to change unnoticed.
#
# Whatever is shared and carries no direction already lives in lib-zfs-snap.sh,
# which both scripts source. Before moving anything else there, read the
# 2026-08-04 entry in docs/PROJECT_STATUS.md: this looks like obvious
# duplication and is not.
###############################################################################
#BEGIN 1 [GLOBAL CONFIGURATION]
###############################################################################
VERSION='v2.78'
MESSAGE=""
IDENTIFIER=""
VERBOSE=0
COMPRESSION=0
# Which compressor -z/-Z/-g selected, and whether -l was given explicitly. zstd
# is the default because it measured strictly better than pigz on this hardware
# -- see the benchmark table in the header. The level default differs per tool
# (zstd 3, pigz 6 -- each tool's own), so it can only be resolved after argument
# parsing.
COMPRESSOR="zstd"
COMPRESSION_LEVEL=6
COMPRESSION_LEVEL_SET=0
BUFFER_SIZE="128k"
# 16M, not the 1G this used to be. Measured 2026-07-22 against a real `zfs recv`
# -- 14 runs of 2 GB, both transfer paths, including the slow-consumer case that
# most favours a big buffer:
#
#   remote, SSD target:  16M 109.9 | 128M 109.3 | 1G 109.8 MB/s
#   remote, HDD target:  16M 89.3/86.6          | 1G 78.3/88.8
#   local,  HDD target:  16M 119.7/108.1/107.9/87.4 | 1G 100.3/117.0/117.6/88.5
#
# A 64x change moves nothing outside run-to-run noise -- and that noise (88 to
# 120 MB/s for one unchanged setting) is far larger than any gap between
# settings. So the old 1G bought no throughput; it just reserved memory that on
# these hosts belongs to the VMs.
#
# mbuffer's job is absorbing consumer stalls (a `zfs recv` txg commit), not
# holding the TCP window -- that is the kernel's, and bandwidth-delay product
# for these links is tens of KB. Two sizing formulas built on those ideas were
# tried and both were refuted by the table above, hence a flat constant.
MEMORY="16M"
# -b: cap the transfer rate. Applied as `mbuffer -r` to the mbuffer already in
# every pipeline, so this adds no process. BWLIMIT holds the raw spec as given
# (also read by tune_apply in lib-zfs-snap.sh, which caps the probed link speed
# with it); BWLIMIT_FLAG is the ready-made " -r <rate>" fragment, empty when no
# limit was asked for. Mirrors snapsend.sh.
BWLIMIT=""
BWLIMIT_FLAG=""
# ---------------------------------------------------------------------------
# WATCHING A LONG TRANSFER (owner-authorized 2026-08-22)
#
# Steady state has nothing to watch: measured on production the same day, a
# 4.39 TB dataset's hourly incremental was 624 bytes and 532 runs averaged 0.3s.
# The case that needs an eye is the SEED -- the owner's words, "wyobraz sobie
# task inicjalny 4TB, puszczamy i nic nie widzimy" -- and it is exactly the case
# no history can help with, because a first run has nothing to compare against.
#
# mbuffer has counted bytes and rate all along; every pipeline in this file ran
# it with -q. So this is not new machinery, it is a mute being lifted -- and
# lifted ONLY where somebody is looking. From cron nobody is, and mbuffer's
# status would land in the stderr that cron appends to cron.log, turning the
# one file an operator greps into a rate meter. So: stderr on a tty means show,
# anything else means keep the mute exactly as before.
#
# There is no percentage here on purpose. mbuffer cannot be told a total (pv
# can, and syncoid uses it, but pv is installed on none of these hosts while
# mbuffer is everywhere). So the total is ANNOUNCED once, up front, from a
# `zfs send -nP` dry run, and the live counter is mbuffer's own. Two numbers,
# one line apart, no new dependency.
MBUFFER_QUIET="-q"
[ -t 2 ] && MBUFFER_QUIET=""

# What this transfer is about to move, said once before it starts. Fail-SOFT by
# construction: a size we could not measure is a line we do not print, never a
# transfer we do not run. The dry run reuses the REAL send command with -nP
# spliced in after `zfs send`, so it can never describe a different stream than
# the one that follows.
announce_transfer_size() {   # <send_cmd> <remote_host> <remote_user>
    [ -t 2 ] || return 0
    local send_cmd="$1" rhost="$2" ruser="$3" dry out size
    case "$send_cmd" in
        "zfs send "*) dry="zfs send -nP ${send_cmd#zfs send }" ;;
        *) return 0 ;;
    esac
    if [ -n "$rhost" ]; then
        out=$(ssh -n "${SSH_OPTS[@]}" "$ruser@$rhost" "$dry" 2>/dev/null) || return 0
    else
        # Split into words exactly as transfer_data splits the real send
        # (`IFS=' ' read -r -a`), never eval: the dry run then cannot run
        # anything the send itself would not, and a name that carries shell
        # syntax reaches zfs as a name (2026-09-03).
        local dry_args
        IFS=' ' read -r -a dry_args <<< "$dry"
        out=$("${dry_args[@]}" 2>/dev/null) || return 0
    fi
    size=$(printf '%s\n' "$out" | awk '$1=="size"{print $2; exit}')
    [ -n "$size" ] || return 0
    log 0 "about to move $(human_bytes "$size") -- mbuffer reports progress below"
}

# Bytes as a human reads them. Local to this file's reporting; nothing decides
# anything on it.
human_bytes() {   # <bytes>
    local b="$1"
    awk -v b="$b" 'BEGIN{
        split("B KiB MiB GiB TiB PiB", u, " ")
        i = 1
        while (b >= 1024 && i < 6) { b /= 1024; i++ }
        printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i]
    }'
}

PORT=22
TARGET_EXACT=0
USE_EXISTING_SNAPSHOT=0
declare -a EXCLUDE_SNAPS=()
SOURCE_KEEP=0      # --source-keep=N (W5, 2026-11-12); 0 = never touch the source
FIRST_COPY=newest  # --first-copy=newest|second-oldest (B17 #204, 2026-12-08)
FC_SECOND_PASS=0   # #D11: set by process_dataset when its first copy stopped at the second-oldest
# -q: quiesce the Proxmox guest that owns each SOURCE dataset before
# snapshotting it. Unlike snapsend.sh's -q, the guest is on the REMOTE host
# here, so the whole freeze/snapshot/thaw runs in one remote invocation --
# see the REMOTE QUIESCE section in lib-zfs-snap.sh for why, and for the
# measured privilege constraint (it needs root, or a sudo rule, on the source).
QUIESCE=no
# How long the remote deadman waits before thawing unconditionally. Generous
# next to a snapshot (instantaneous) but far short of any real outage: a guest
# frozen this long is already a problem, and thawing it is always the safer
# side to err on. Overridable with -Q for a source whose agent is unusually
# slow to respond.
QUIESCE_DEADMAN=120
# Set once the remote quiesce window has actually created the snapshots, so no
# later code path creates a second, unquiesced copy. Mirrors snapsend.sh.
QUIESCE_SNAPPED=0
RECURSIVE=0
FLAT_RECURSE=0
# Exactly ONE recursion declaration per invocation (Stage 2.2, REV-054 A4).
# Counted rather than inferred from the resulting flags: -r -r leaves RECURSIVE
# at 1 and is indistinguishable afterwards from a single -r, so the count has
# to be kept while parsing. RECURSION_SPELLINGS records what was actually
# written so the refusal can quote it back.
RECURSION_DECLS=0
RECURSION_SPELLINGS=""
declare_recursion() {   # <spelling>
    RECURSION_DECLS=$((RECURSION_DECLS+1))
    RECURSION_SPELLINGS="${RECURSION_SPELLINGS:+$RECURSION_SPELLINGS }$1"
}
# -X: extended regexes, matched against the full source-side dataset name; an
# expanded dataset is dropped if ANY of them matches. -S: drop the listed
# dataset itself, keep its descendants. Mirrors snapsend.sh.
declare -a EXCLUDE_PATTERNS=()
SKIP_PARENT=0
DRY_RUN=0
# -H: full history receive when no common base exists at all (was -I). Mirrors
# snapsend.sh.
FULL_HISTORY_SEND=0
# -i: when a common snapshot is found, pull only the diff to newest (real
# `zfs send -i`) instead of every intermediate (`-I`, the default). Mirrors
# snapsend.sh.
SKIP_INTERMEDIATES=0
# -T: auto-switch to skip-intermediates when more than this many of the
# dataset's own snapshot intervals have elapsed since the common base. Empty
# (the default) disables the check. Mirrors snapsend.sh.
THRESHOLD_INTERVALS=""
# `zfs recv -u`: do not mount what was just received. ON BY DEFAULT since v2.49
# -- mirrors snapsend.sh v2.54, see the long note in its header. -U turns
# mounting back on; -u is still accepted and is now a no-op, so every existing
# cron line that passes it keeps working untouched.
UNMOUNT=1
# canmount for targets this script creates -- see snapsend.sh for the full note.
# Resolved from UNMOUNT after argument parsing so -U reaches the dataset, not
# just the recv flag.
TARGET_CANMOUNT="noauto"
FORCE_FULL_SEND=0
RAW_SEND=0
# -A: measure the link and the data, then decide whether compressing is worth
# it. Opt-in, and it can only ever flip COMPRESSION.
AUTOTUNE=0
# Set by -z/-Z/-g. Lets -A tell "user said nothing about compression" apart from
# "user explicitly asked for it" -- auto-tuning may fill the first case in, but
# must never silently overrule the second.
COMPRESSION_SET=0
# -N: opt out of the on-by-default compression for a remote source (see the
# REMOTE_HOST block in section 5B). Meaningless for a local source, which never
# compresses regardless.
NO_COMPRESS=0
# -o: raw flags appended verbatim to the remote `zfs send` (e.g. "-L -e"). -x:
# local recv-side property excludes, one -x per occurrence, accumulated as
# repeated "-x PROP".
EXTRA_SEND_OPTS=""
RECV_EXCLUDE_FLAGS=""
# -c: ssh cipher spec (ssh -c), appended to SSH_OPTS once built. Empty = let
# ssh/sshd negotiate their own default.
SSH_CIPHER=""
SSH_KEY=""
declare -a EXTRA_SSH_OPTS=()
# -F: reconcile (destroy target-only snapshots) before the real pull.
RECONCILE=0
# -M: mirror the source's snapshot set after a successful pull (mirror_target).
MIRROR=0
# -s: source snapshots only, no transfer (REV-20261016-148). The letters seen
# that only shape a transfer are collected while parsing, so the refusal can
# quote what was actually typed.
SNAPSHOT_ONLY=0
declare -a SO_TRANSFER_FLAGS=()
declare -a CONFLICT_SNAPSHOTS=()
# Used only by -F -- see find_recursive_name_collisions.
declare -a NAME_COLLISIONS=()
# Default paths follow the ACCOUNT, not root. A delegated non-root run cannot
# read anything under /root (0700), so defaulting there gave it a stats log it
# could not write ("Permission denied" once per dataset), a notify script it
# could not execute, and a lock dir it could not create -- while deploy.sh had
# already provisioned $HOME/run, $HOME/zfs-snapshot-stats.log (its logrotate
# stanza rotates exactly that path) and $HOME/notify-fail.sh for it. The two
# sides now agree. An explicit environment variable still wins over both.
if [ "$(id -u)" -eq 0 ]; then
    ZFS_SNAP_DEFAULT_STATS="/root/scripts/zfs-snapshot-stats.log"
    ZFS_SNAP_DEFAULT_NOTIFY="/root/scripts/notify-fail.sh"
    ZFS_SNAP_DEFAULT_LOCKDIR="/var/run"
else
    # HOME is set by cron and by `su`, but not by `env -i` or a bare systemd
    # unit -- fall back to the passwd entry rather than resolving "$HOME/run"
    # to "/run" and failing with a message that points at the wrong thing.
    _zfs_snap_home="${HOME:-$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6)}"
    ZFS_SNAP_DEFAULT_STATS="$_zfs_snap_home/zfs-snapshot-stats.log"
    ZFS_SNAP_DEFAULT_NOTIFY="$_zfs_snap_home/notify-fail.sh"
    ZFS_SNAP_DEFAULT_LOCKDIR="$_zfs_snap_home/run"
fi
STATS_LOG="${STATS_LOG:-$ZFS_SNAP_DEFAULT_STATS}"
# Same script notify-fail.sh already is for cron-line failures (see gen-cron.sh)
# -- reused directly by check_pool_health in lib-zfs-snap.sh so a DEGRADED pool
# alerts through the existing rate-limited path instead of a new one.
NOTIFY_SCRIPT="${NOTIFY_SCRIPT:-$ZFS_SNAP_DEFAULT_NOTIFY}"
KNOWN_HOSTS_FILE=""

# Shared helpers (logging, stats, resumable-transfer bookkeeping) live in a
# sibling library so snapsend.sh and snapget.sh can't drift apart on them.
# Sourced here, right after config, so the functions exist before any call --
# they read globals (VERBOSE/STATS_LOG/LOCKDIR/SSH_OPTS) only when called, all
# of which are set by then.
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ ! -r "$LIB_DIR/lib-zfs-snap.sh" ]; then
    echo "Error: required library $LIB_DIR/lib-zfs-snap.sh not found (is the repo checkout complete?)" >&2
    exit 1
fi
# shellcheck source=lib-zfs-snap.sh
. "$LIB_DIR/lib-zfs-snap.sh"
###############################################################################
#END 1

###############################################################################
#BEGIN 2 [HELPER FUNCTIONS]
###############################################################################

###############################################################################
#BEGIN 2B [SNAPSHOT METADATA OPERATIONS]
###############################################################################
# get_snapshot_guid / get_snapshot_guids live in lib-zfs-snap.sh -- shared
# with snapsend.sh and with the bookmark-fallback code that already needed
# per-snapshot GUID lookups.
###############################################################################
#END 2B

###############################################################################
#BEGIN 2C [SNAPSHOT LIST OPERATIONS]
###############################################################################
# #S1 round 3 (REV-20261208-B17, design e84c70ba, ACCEPTED-WITH-CHANGE). A passive source
# whose own tool rotates snapshot NAMES (Proxmox "we th fr sa su mo tu", recreated weekly
# under a new GUID): the medium still holds last week's @we, and the receive of the new @we
# fails with "destination already exists". Nothing is destroyed: the old target snapshot is
# RENAMED to prev_<name>_<its own full GUID>, so it stays a recovery point and the vacuum's
# prev_ family (delsnaps -S) prunes it later by count. Called after the stream decision is
# final (base, -I/-i, -T auto, bookmark bridge), with the names that stream will carry.
#   <tgt_base_guid>  GUID of the incremental base as it sits on the target
#   <first>          "=" (the newest only: -i), "after:<guid>" (every source snapshot after
#                    that one: -I), "from:<name>" (that one and every later one: the bridge);
#                    a name the -E step plan steps over is not in the stream
# A target snapshot is renamed only when ALL hold: its name is in the stream; the name is not
# a Proxmox-reserved family; its GUID differs from the source's and the source holds its GUID
# nowhere; it is OLDER than the base on the target (a newer one is a divergent target, which
# the landing refuses -- and zfs recv -F destroys only snapshots after the base, so a renamed
# one older than the base survives both a failed and a successful receive); the new name is
# free. Every name is judged before the first rename, so a refusal changes nothing. Right
# before each rename both identities and the free name are read again; after it the GUID is
# checked at the new name and the old name must be gone. A failed or differing read there stops
# the renames (the earlier ones stay renamed, nothing is destroyed), rc 1, no transfer. Dry run
# renames nothing.
s1_rename_collisions() {   # <src> <tgt> <ruser> <rhost> <tgt_base_guid> <first> <latest>
    local src=$1 tgt=$2 ruser=$3 rhost=$4 bguid=$5 first=$6 latest=$7
    local t s n g i bpos=-1 start=-1 lpos=-1 now new
    local -a tn=() sn=() sv=() names=()
    local -A tg=() tpos=() sgv=() sbyn=()
    t=$(get_snapshot_guids "$tgt") || return 1
    s=$(get_snapshot_guids "$src" "$ruser" "$rhost") || return 1
    while IFS=$'\t' read -r n g; do
        [ -n "$n" ] && { tpos[$n]=${#tn[@]}; tn+=("$n"); tg[$n]=$g; [ "$g" = "$bguid" ] && bpos=$((${#tn[@]}-1)); }
    done <<< "$t"
    while IFS=$'\t' read -r n g; do
        [ -n "$n" ] && { sn+=("$n"); sv+=("$g"); sgv[$g]=1; sbyn[$n]=$g; }
    done <<< "$s"
    for i in "${!sn[@]}"; do
        [ "${sn[$i]}" = "$latest" ] && lpos=$i
        case "$first" in
            after:*) [ "${sv[$i]}" = "${first#after:}" ] && start=$((i+1)) ;;
            from:*)  [ "${sn[$i]}" = "${first#from:}" ] && start=$i ;;
        esac
    done
    [ "$first" = "=" ] && start=$lpos
    if [ -z "$bguid" ] || [ "$bpos" -lt 0 ] || [ "$start" -lt 0 ] || [ "$lpos" -lt "$start" ]; then
        # The stream cannot be placed on the target: say nothing unless a name collides.
        for i in "${!sn[@]}"; do
            n=${sn[$i]}
            if [ -n "${tg[$n]:-}" ] && [ "${tg[$n]}" != "${sv[$i]}" ]; then
                log 0 "#S1: '${tgt}@${n}' is another snapshot under a source name, but this run's stream could not be placed on the target (base or newest not found) -- nothing renamed; NO transfer for this dataset"
                return 1
            fi
        done
        return 0
    fi
    for ((i=start; i<=lpos; i++)); do names+=("${sn[$i]}"); done
    local xp xhit
    local -a _ren=() _reng=()
    for n in "${names[@]}"; do
        g=${tg[$n]:-}
        [ -n "$g" ] && [ "$g" != "${sbyn[$n]}" ] || continue
        # -E: the step plan steps over an excluded name; it is not received, so not renamed.
        xhit=0
        for xp in ${EXCLUDE_SNAPS[@]+"${EXCLUDE_SNAPS[@]}"}; do
            case "$n" in "$xp"*) xhit=1; break ;; esac
        done
        [ "$xhit" -eq 0 ] || [ "$n" = "$latest" ] || continue
        case "$n" in
            __replicate_*|vzdump*|__migration__*)
                log 0 "#S1: '${tgt}@${n}' is another snapshot under a Proxmox-reserved name -- not renamed; the receive decides"
                continue ;;
        esac
        if [ -n "${sgv[$g]:-}" ]; then
            log 0 "#S1: '${tgt}@${n}' holds a GUID the source still has under another name -- not renamed; NO transfer for this dataset"
            return 1
        fi
        if [ "${tpos[$n]}" -gt "$bpos" ]; then
            log 0 "#S1: '${tgt}@${n}' is newer than the base on the target -- a divergent target, not renamed; NO transfer for this dataset"
            return 1
        fi
        new="prev_${n}_${g}"
        if [ -n "${tg[$new]:-}" ]; then
            log 0 "#S1: '${tgt}@${new}' already exists (GUID ${tg[$new]}) -- '${tgt}@${n}' not renamed, nothing changed; NO transfer for this dataset"
            return 1
        fi
        _ren+=("$n"); _reng+=("$g")
    done
    # Every name is judged before the first rename: a refusal above leaves the target as it was.
    for i in "${!_ren[@]}"; do
        n=${_ren[$i]}; g=${_reng[$i]}; new="prev_${n}_${g}"
        if [ "${DRY_RUN:-0}" -eq 1 ]; then
            log 1 "#S1: would rename '${tgt}@${n}' to '@${new}' -- the source reused this name for a new snapshot"
            continue
        fi
        # Identity right before the mutation: target by name, source by name, the new name free.
        now=$(get_snapshot_guid "$tgt" "$n") && [ "$now" = "$g" ] \
            && now=$(get_snapshot_guid "$src" "$n" "$ruser" "$rhost") && [ "$now" = "${sbyn[$n]}" ] \
            && t=$(get_snapshot_guids "$tgt") && s=$(get_snapshot_guids "$src" "$ruser" "$rhost") \
            && [[ $'\n'"$t" != *$'\n'"$new"$'\t'* ]] && [[ $'\n'"$s"$'\n' != *$'\t'"$g"$'\n'* ]] || {
            log 0 "#S1: '${tgt}@${n}' changed or could not be read again before the rename -- nothing renamed; NO transfer for this dataset"
            return 1; }
        # The positive mark (round 3 repair): the vacuum's delsnaps -S prunes only a snapshot whose
        # LOCALLY set zfsbackup:s1-prev names it -- set here, before the rename, so a copy that
        # carries the property arrives "received", not "local", and is never disposable.
        if ! zfs set "zfsbackup:s1-prev=${n}" "${tgt}@${n}"; then
            log 0 "#S1: could not mark '${tgt}@${n}' with zfsbackup:s1-prev (a delegated account needs the 'userprop' permission) -- nothing renamed; NO transfer for this dataset"
            return 1
        fi
        if ! zfs rename "${tgt}@${n}" "${tgt}@${new}"; then
            log 0 "#S1: could not rename '${tgt}@${n}' to '@${new}' (a delegated account needs the 'rename' permission) -- not renamed; its zfsbackup:s1-prev mark alone makes nothing disposable; NO transfer for this dataset"
            return 1
        fi
        now=$(get_snapshot_guid "$tgt" "$new") && [ "$now" = "$g" ] && t=$(get_snapshot_guids "$tgt") \
            && [[ $'\n'"$t" != *$'\n'"$n"$'\t'* ]] || {
            log 0 "#S1: after renaming '${tgt}@${n}' to '@${new}' the target does not read back as expected -- NO transfer for this dataset"
            return 1; }
        log 1 "#S1: renamed '${tgt}@${n}' to '@${new}' -- the source reused this name for a new snapshot; the old copy stays until the vacuum's prev_ retention"
    done
    return 0
}

get_sorted_snapshots() {
    local dataset="$1"
    local remote_user="${2:-}"
    local remote_host="${3:-}"

    local depth_option="-d 1"
    [ $RECURSIVE -eq 1 ] && depth_option=""

    local snaps
    if [ -n "$remote_host" ]; then
        # Callers of this function collect its output into an array and drop the
        # status, so a failure is logged here: without it an unreachable host
        # looks exactly like a dataset with no snapshots.
        # REV-20261104-186 F5: no awk on the far side -- it used to hand back ITS status,
        # so a failed `zfs list` there arrived as an empty list. The list comes back raw,
        # its status is checked here, and the filter runs locally below. A dataset that
        # genuinely does not exist is still an empty list (asked, not assumed).
        local _out
        _out=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" \
            "zfs list -H -o name -t snapshot -s creation $depth_option '$dataset' 2>/dev/null") || {
            local _rc=$?
            if [ $_rc -ne 255 ]; then
                dataset_presence "$dataset" "$remote_user" "$remote_host"
                [ $? -eq 1 ] && return 0
            fi
            if [ $_rc -eq 255 ]; then
                log 0 "Cannot reach $remote_user@$remote_host over ssh (exit 255) while listing the snapshots of '$dataset' -- a CONNECTION-level failure (authentication, host key, network or DNS), NOT an empty dataset."
            else
                log 0 "Could not list the snapshots of '$dataset' on $remote_user@$remote_host (exit $_rc) -- treating this as a failure, not as an empty dataset."
            fi
            return 1
        }
    else
        local _out
        _out=$(zfs list -H -o name -t snapshot -s creation $depth_option "$dataset" 2>/dev/null) || {
            local _rc=$?
            # A21 (field 2026-11-06): a target that does not exist YET (the first copy) is
            # an empty list, as on the remote side above -- asked, not assumed.
            dataset_presence "$dataset"
            [ $? -eq 1 ] && return 0
            log 0 "Could not list the snapshots of '$dataset' (exit $_rc) -- treating this as a failure, not as an empty dataset."
            return 1
        }
    fi
    # The filter runs on a list whose status was already checked -- no pipe, no reliance
    # on the caller's pipefail. Every line must be a snapshot name.
    local _l _sp=""
    while IFS= read -r _l; do
        [ -z "$_l" ] && continue
        case "$_l" in
            *@*) ;;
            *) log 0 "The snapshot list of '$dataset' contains a line that is not a snapshot ('$_l') -- treating this as a failure, not as a list."; return 1 ;;
        esac
        case "${_l#*@}" in *[[:space:]]*) _sp="$_sp${_sp:+, }'${_l#*@}'" ;; esac
    done <<< "$_out"
    # M5 (audit 2026-12-04; owner 2026-12-05 "A"): ZFS accepts a space in a snapshot name, and
    # the callers word-split this list -- measured on pve10 (tmpfs pool, 2026-12-05): with
    # 'przed aktualizacja' as the newest point, -e sent '@aktualizacja' and the copy failed
    # rc 1. The package never makes such a name; a hand-made one is skipped here, once, with
    # a warning. It is not a base, a point or a prune candidate; an incremental (-I) still
    # carries it to the copy.
    # Once per dataset per run: the callers read this list several times, in subshells, so
    # what was already said is kept in the run's own file M5_WARNED, made once by mktemp at
    # the start of the run (exclusive creation, mode 0600, random name) and removed by the
    # EXIT trap. REV-20261204-B76: it was a predictable /tmp name appended to as root, and
    # stale files were removed by name pattern -- another account could plant a symlink
    # there. No file (mktemp failed, or a caller before the start): the warning is repeated.
    if [ -n "$_sp" ]; then
        if [ -z "${M5_WARNED:-}" ] || ! grep -qxF -- "$dataset" "$M5_WARNED" 2>/dev/null; then
            log 0 "WARNING: skipped snapshot(s) of '$dataset' with a space in the name: $_sp -- not used as a base or a point (an incremental still carries them)"
            [ -n "${M5_WARNED:-}" ] && printf '%s\n' "$dataset" >> "$M5_WARNED" 2>/dev/null
        fi
    fi
    # REV-20261104-186 round 3: the filter's own status counts too -- a failed awk used to
    # leave an empty or partial list behind a successful echo.
    snaps=$(awk -F '@' 'NF > 1 && $2 !~ /[ \t]/ {print $2}' <<< "$_out") || {
        log 0 "Could not filter the snapshot list of '$dataset' (exit $?) -- treating this as a failure, not as a list."
        return 1
    }
    echo "$snaps"
}
###############################################################################
#END 2C

###############################################################################
#BEGIN 2D [CONFLICT DETECTION LOGIC]
###############################################################################
find_conflicting_snapshots() {
    local src_dataset="$1"
    local tgt_dataset="$2"
    local remote_user="$3"
    local remote_host="$4"
    local parent_common="${5:-}"

    # REV-20261104-186 round 3: every list this scan decides from is checked. `local a=($(f))`
    # returns local's status, not f's, so a failed discovery used to become an empty conflict
    # set. Status 1 = the scan is incomplete (already logged); the caller must not report it.
    # Existence is asked with dataset_presence: "absent" only on zfs's own words.
    local src_snaps tgt_snaps=() _tp
    src_snaps=($(get_sorted_snapshots "$src_dataset" "$remote_user" "$remote_host")) || return 1
    dataset_presence "$tgt_dataset"; _tp=$?
    case $_tp in
        0) tgt_snaps=($(get_sorted_snapshots "$tgt_dataset")) || return 1 ;;
        1) ;;   # no target yet (first copy): nothing on it can conflict
        *) return 1 ;;
    esac

    for tgt_snap in "${tgt_snaps[@]}"; do
        if [[ ! " ${src_snaps[*]} " == *" ${tgt_snap} "* ]] || ! validate_snapshot "$src_dataset" "$tgt_dataset" "$tgt_snap" "$remote_user" "$remote_host"; then
            CONFLICT_SNAPSHOTS+=("${tgt_dataset}@${tgt_snap}")
        fi
    done

    if [ $RECURSIVE -eq 1 ] && [ $_tp -eq 0 ]; then
        local tgt_children
        tgt_children=$(zfs list -H -o name -r "$tgt_dataset") || {
            log 0 "Could not list the children of target '$tgt_dataset' -- the conflict scan is incomplete."
            return 1
        }
        tgt_children=$(printf '%s\n' "$tgt_children" | grep -v "^${tgt_dataset}$")

        for tgt_child in $tgt_children; do
            local child_name="${tgt_child##*/}"
            local src_child="${src_dataset}/${child_name}"

            # "The source child is gone" makes every snapshot on the target
            # child a conflict. An unreachable host must NOT produce that
            # verdict: it would report a whole healthy target subtree as
            # conflicting, and this list is what -n shows the operator before
            # they reach for -f. Nor may it skip the child and go on: the scan
            # would then end as a complete list with a hole in it (REV-186
            # round 3). Case 2 fails the scan, having already logged why.
            dataset_presence "$src_child" "$remote_user" "$remote_host"
            case $? in
                1)
                    local tgt_child_snaps
                    tgt_child_snaps=($(get_sorted_snapshots "$tgt_child")) || return 1
                    for snap in "${tgt_child_snaps[@]}"; do
                        CONFLICT_SNAPSHOTS+=("${tgt_child}@${snap}")
                    done
                    continue
                    ;;
                2) return 1 ;;
            esac

            local child_common
            child_common=$(find_common_snapshot "$src_child" "$tgt_child" "$remote_user" "$remote_host") || return 1

            if [[ "$child_common" == "null" ]] || [[ -n "$parent_common" && "$child_common" != "$parent_common" ]]; then
                local tgt_child_snaps
                tgt_child_snaps=($(get_sorted_snapshots "$tgt_child")) || return 1
                for snap in "${tgt_child_snaps[@]}"; do
                    CONFLICT_SNAPSHOTS+=("${tgt_child}@${snap}")
                done
            fi

            find_conflicting_snapshots "$src_child" "$tgt_child" "$remote_user" "$remote_host" "$child_common" || return 1
        done
    fi
}
###############################################################################
#END 2D
###############################################################################
###############################################################################
#BEGIN 2E [RECONCILE: NARROW CHILD COLLISION CHECK, -F ONLY]
###############################################################################
# Deliberately narrower than find_conflicting_snapshots (which also flags
# perfectly harmless target-only history from a longer local retention --
# see the pve0 archive job, where -n always "fails" for exactly that reason,
# by design: source has pruned snapshots the archive target still keeps).
# Reusing that broader scan to trigger an automatic full resend would fire
# on EVERY run against any target with different retention, defeating
# incremental sends entirely.
#
# This only flags BASE_NAME existing on a child under a DIFFERENT GUID than
# the same name on its source counterpart -- the one shape of divergence
# that actually blocks `zfs send -R -I @BASE_NAME ...`, because that
# incremental is keyed to BASE_NAME for every child that has it, regardless
# of what else the child does or doesn't have. A child simply missing
# BASE_NAME is not flagged -- zfs sends that branch in full within the same
# -R stream on its own, no help needed.
find_recursive_name_collisions() {
    local src_dataset="$1"
    local tgt_dataset="$2"
    local remote_user="$3"
    local remote_host="$4"
    local base_name="$5"

    [ -z "$base_name" ] && return 0
    [ "$base_name" = "null" ] && return 0

    # Target is always local in snapget.sh.
    local tgt_children
    tgt_children=$(zfs list -H -o name -r -- "$tgt_dataset" 2>/dev/null) || return 1
    collision_scan_pairs "$src_dataset" "$tgt_dataset" "$tgt_children" || return 1

    local tgt_child src_child tgt_guid src_guid
    while IFS=$'\t' read -r tgt_child src_child; do
        [ -n "$tgt_child" ] || continue
        tgt_guid=$(get_snapshot_guid "$tgt_child" "$base_name")
        [ -n "$tgt_guid" ] || continue
        dataset_presence "$src_child" "$remote_user" "$remote_host"
        case $? in
            0) src_guid=$(get_snapshot_guid "$src_child" "$base_name" "$remote_user" "$remote_host") ;;
            1) src_guid="" ;;
            *) return 1 ;;
        esac
        if [ -z "$src_guid" ] || [ "$src_guid" != "$tgt_guid" ]; then
            NAME_COLLISIONS+=("${tgt_child}@${base_name}")
        fi
    done <<< "$COLLISION_PAIRS"
}
###############################################################################
#END 2E
###############################################################################
###############################################################################
#BEGIN 2F [HOST VALIDATION]
###############################################################################
# validate_remote_host() now lives in lib-zfs-snap.sh (shared with snapsend.sh,
# was byte-identical here) with a per-remote cache -- see the comment there.
###############################################################################
#END 2F

#END 2

###############################################################################
#BEGIN 3 [CORE LOGIC]
###############################################################################

###############################################################################
#BEGIN 3A [SNAPSHOT VALIDATION]
###############################################################################
validate_snapshot() {
    local src_dataset="$1"
    local tgt_dataset="$2"
    local snapshot="$3"
    local remote_user="$4"
    local remote_host="$5"
    local sent_guid="${6:-}"

    # GUID, not creation timestamp: it's ZFS's own identity for a snapshot
    # (1-second creation resolution can't tell two distinct snapshots apart),
    # and it's what survives a rename on either side -- see find_common_snapshot.
    local src_guid
    src_guid=$(get_snapshot_guid "$src_dataset" "$snapshot" "$remote_user" "$remote_host")
    local tgt_guid
    tgt_guid=$(get_snapshot_guid "$tgt_dataset" "$snapshot")

    # A20 (field 2026-11-06): the snapshot can no longer be read on the source, but its
    # GUID was recorded when it was sent -- the target carrying that GUID is the same
    # proof. Proxmox VE rotates its __replicate_ snapshots every few hours and a pvesr
    # source is never held (see acquire_inflight), so a long first copy outlives the
    # snapshot it sent.
    if [ -z "$src_guid" ] && [ -n "$sent_guid" ]; then
        src_guid=$sent_guid
        log 1 "${src_dataset}@${snapshot} cannot be read on the source any more (Proxmox VE rotates its replication snapshots) -- proving it by the GUID recorded when it was sent"
    fi
    if [ -z "$src_guid" ] || [ -z "$tgt_guid" ]; then
        return 1
    fi
    [ "$src_guid" = "$tgt_guid" ] && return 0 || return 1
}

# PROVE THE WHOLE SUBTREE LANDED, not just its root.
#
# The verification below used to stop at the root under -r, on this stated
# assumption: "the descendants rode the same stream and cannot have arrived
# separately". MEASURED FALSE (2026-08-24, campaign pve1>pve9): `zfs recv`
# of a -R stream SKIPS a descendant whose local state cannot accept the
# increment, lands everything else, and exits 0. Reproduced deterministically:
# a child carrying a snapshot the rest of the tree never had (an admin's
# manual one) plus the base deleted on the source -> parent and sibling got
# the new snapshot, that child did not, and the run reported success.
#
# Cost: two `zfs list` calls (one per side), not one per dataset. Only the
# datasets that REALLY carry the snapshot on the source are required on the
# target -- a dataset created after the snapshot legitimately does not have
# it, and -X exclusions never entered the stream in the first place.
validate_subtree() {   # <src> <tgt> <snapshot> [ruser] [rhost] -> 0 ok, 1 something lagged
    local src="$1" tgt="$2" snap="$3" ruser="${4:-}" rhost="${5:-}"
    local src_have tgt_have
    # FAIL CLOSED on an inventory error. The first cut said `|| return 0`, so an
    # ssh or zfs failure SKIPPED the check and let the run keep its success --
    # a verification that disappears exactly when the link is broken is not a
    # verification. Review finding, reproduced with a mocked ssh 255.
    if [ -n "$rhost" ]; then
        src_have=$(ssh -n "${SSH_OPTS[@]}" "$ruser@$rhost"             "zfs list -H -p -o name,guid -t snapshot -r '$src' 2>/dev/null") || {
            log 0 "VERIFY FAILED (subtree): could not list the source's snapshots on $rhost to prove every descendant landed. Refusing to report success on an unasked question."
            return 1; }
    else
        src_have=$(zfs list -H -p -o name,guid -t snapshot -r "$src" 2>/dev/null) || {
            log 0 "VERIFY FAILED (subtree): could not list the source's snapshots to prove every descendant landed. Refusing to report success on an unasked question."
            return 1; }
    fi
    tgt_have=$(zfs list -H -p -o name,guid -t snapshot -r "$tgt" 2>/dev/null) || {
        log 0 "VERIFY FAILED (subtree): could not list the target's snapshots to prove every descendant landed. Refusing to report success on an unasked question."
        return 1; }

    # REV-20261204-B54: proof by GUID, not by name. Each list line is "name<TAB>guid"; a
    # descendant whose target snapshot has the same name and a different GUID is a different
    # snapshot (the skip of an already-present point called that green), and a source line
    # with no readable GUID proves nothing -- both fail, like a missing one.
    local line ds rel guid tguid missing="" diverged=""
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        ds="${line%%$'\t'*}"; guid="${line#*$'\t'}"
        case "$ds" in *"@$snap") ;; *) continue ;; esac
        ds="${ds%@*}"
        [ "$ds" = "$src" ] && continue          # the root is proven by GUID above
        rel="${ds#$src/}"
        dataset_excluded "$ds" && continue      # -X: never travelled, cannot lag
        case "$guid" in
            ""|*[!0-9]*) log 0 "VERIFY FAILED (subtree): no readable GUID for ${ds}@${snap} on the source ('$line')"; return 1 ;;
        esac
        # EXACT NAME, not substring: `pool/t/a@s3-extra` is not `pool/t/a@s3`. awk compares
        # the whole first field.
        tguid=$(printf '%s\n' "$tgt_have" | awk -F '\t' -v n="$tgt/$rel@$snap" '$1 == n { print $2; exit }')
        if [ -z "$tguid" ]; then missing="$missing $tgt/$rel"
        elif [ "$tguid" != "$guid" ]; then diverged="$diverged $tgt/$rel@$snap (guid $tguid, source $guid)"
        fi
    done <<< "$src_have"

    [ -z "$missing" ] && [ -z "$diverged" ] && return 0
    [ -n "$diverged" ] && log 0 "VERIFY FAILED (subtree): these descendants have @${snap} on the target, but a DIFFERENT snapshot (GUID):$diverged"
    [ -z "$missing" ] && return 1
    log 0 "VERIFY FAILED (subtree): these descendants do not have @${snap} on the target:$missing"
    log 0 "A recursive receive skips a descendant whose local state cannot accept the increment and still exits 0. Treating this run as FAILED rather than reporting a backup that is missing part of the tree. Reconcile the target (-F) or re-pull it (-f) once you know why it diverged."
    return 1
}
###############################################################################
#END 3A

###############################################################################
#BEGIN 3B [SNAPSHOT MANAGEMENT]
###############################################################################
find_common_snapshot() {
    local src_dataset="$1"
    local tgt_dataset="$2"
    local remote_user="$3"
    local remote_host="$4"

    local src_snaps
    src_snaps=($(get_sorted_snapshots "$src_dataset" "$remote_user" "$remote_host")) || return 1

    # A target that does not exist has no snapshots and therefore no common
    # base -- "null", not an error. This is reachable under -w, where the leaf
    # is created by recv rather than pre-created, so the first pull legitimately
    # runs against a target that is not there yet.
    # REV-186 round 3: "not there" only on zfs's own words (dataset_presence); a check
    # that fails ("permission denied", a pool error) is no common base AND no first copy.
    local tgt_snaps
    dataset_presence "$tgt_dataset"
    case $? in
        1) echo -n "null"; return 0 ;;
        2) return 1 ;;
    esac
    tgt_snaps=($(get_sorted_snapshots "$tgt_dataset")) || return 1

    for ((i=${#src_snaps[@]}-1; i>=0; i--)); do
        for ((j=${#tgt_snaps[@]}-1; j>=0; j--)); do
            if [[ "${src_snaps[$i]}" == "${tgt_snaps[$j]}" ]]; then
                validate_snapshot "$src_dataset" "$tgt_dataset" "${src_snaps[$i]}" "$remote_user" "$remote_host" && {
                    echo -n "${src_snaps[$i]}"
                    return 0
                }
            fi
        done
    done

    # Names didn't line up -- the snapshot that both sides share may have
    # been renamed on one of them since the last sync (dataset move, manual
    # tidy-up, etc). GUID is unaffected by rename, and `zfs receive` keys an
    # incremental off the stream's embedded fromguid, not off matching
    # names, so a source-side name is all `-i` needs. Scan every pair,
    # newest-target-first, for a source snapshot still carrying that GUID.
    # REV-20261104-186 round 4: a GUID list that could not be read is a failure (rc 1),
    # not an empty list -- an empty one would end in "null" and a full send.
    local tgt_names=() tgt_guids=() _tgt_gl
    _tgt_gl=$(get_snapshot_guids "$tgt_dataset") || return 1
    while IFS=$'\t' read -r _n _g; do
        [ -z "$_n" ] && continue
        tgt_names+=("$_n"); tgt_guids+=("$_g")
    done <<< "$_tgt_gl"

    # REV-20261104-186 round 4: a GUID list that could not be read is a failure (rc 1),
    # not an empty list -- an empty one would end in "null" and a full send.
    local src_names=() src_guids=() _src_gl
    _src_gl=$(get_snapshot_guids "$src_dataset" "$remote_user" "$remote_host") || return 1
    while IFS=$'\t' read -r _n _g; do
        [ -z "$_n" ] && continue
        src_names+=("$_n"); src_guids+=("$_g")
    done <<< "$_src_gl"

    for ((j=${#tgt_guids[@]}-1; j>=0; j--)); do
        [ -z "${tgt_guids[$j]}" ] && continue
        for ((i=${#src_guids[@]}-1; i>=0; i--)); do
            if [[ "${src_guids[$i]}" == "${tgt_guids[$j]}" ]]; then
                echo -n "${src_names[$i]}"
                return 0
            fi
        done
    done

    echo -n "null"
}

create_snapshot() {
    local dataset="$1"
    local remote_user="$2"
    local remote_host="$3"
    local snapshot_name="${dataset}@${SNAP_MESSAGE}${RUN_SUFFIX}"
    local recursive_flag=""
    [ $RECURSIVE -eq 1 ] && recursive_flag="-r"

    log 1 "Creating new source snapshot: $snapshot_name"
    if [ -n "$remote_host" ]; then
        ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" \
            "zfs snapshot $recursive_flag '$snapshot_name'" || return 1
    else
        zfs snapshot $recursive_flag "$snapshot_name" || return 1
    fi
    echo "$snapshot_name"
}

# -s, one selected source dataset (REV-20261016-148). Source work ONLY: the
# loopback guard, the source pool, the source probe, then the snapshot -- no
# target probe, no legacy state adoption (it is keyed on a target), no resume
# token, hold, stream, bookmark, mirror or progress watcher. Deliberately NOT a
# branch inside process_dataset: that function's first statements already
# touch target state, and a branch further down is how "returns early" turns
# into "but mirror_target still ran" (the review's observation 1).
#
# Under -n: everything up to the probe, which is read-only, then the PLAN line.
# After a clean quiesce window the snapshot already exists (QUIESCE_SNAPPED),
# so nothing is created twice.
snapshot_only_dataset() {
    local src_dataset="$1" remote_user="$2" remote_host="$3" snapshot
    validate_remote_host "$remote_user" "$remote_host" || return 1
    check_pool_health "$src_dataset" "$remote_user" "$remote_host"
    probe_dataset "$src_dataset" "$remote_user" "$remote_host" "source dataset"
    case $? in
        1) log 0 "Snapshot-only: source dataset not found on ${remote_host:-this host}: $src_dataset"; return 1 ;;
        2) return 1 ;;
    esac
    if [ $DRY_RUN -eq 1 ]; then
        printf 'PLAN=SNAPSHOT-ONLY src=%s\n' "$src_dataset"
        return 0
    fi
    if [ $QUIESCE_SNAPPED -eq 1 ]; then
        # Round 5 (F1e): report it only if it is there.
        if [ -z "$(get_snapshot_guid "$src_dataset" "${SNAP_MESSAGE}${RUN_SUFFIX}" "$remote_user" "$remote_host")" ]; then
            log 0 "Snapshot-only: ${src_dataset}@${SNAP_MESSAGE}${RUN_SUFFIX} is not on ${remote_host:-this host} after the quiesce window -- failing"
            return 1
        fi
        log 1 "Snapshot-only: ${src_dataset}@${SNAP_MESSAGE}${RUN_SUFFIX} was taken inside the quiesce window -- no second snapshot"
        return 0
    fi
    if ! snapshot=$(create_snapshot "$src_dataset" "$remote_user" "$remote_host"); then
        log 0 "Snapshot-only: FAILED to create ${src_dataset}@${SNAP_MESSAGE}${RUN_SUFFIX} on ${remote_host:-this host}"
        return 1
    fi
    log 1 "Snapshot-only: created $snapshot on ${remote_host:-this host} -- nothing transferred, no copy on this host"
    return 0
}
###############################################################################
#END 3B

###############################################################################
#BEGIN 3D [RESUMABLE TRANSFER SUPPORT]
###############################################################################
# MAX_RESUME_ATTEMPTS and the resume helpers (get_resume_token, abandon_resume,
# resume_state_file, read/increment/reset_resume_attempts) are byte-identical
# between snapsend.sh and snapget.sh, so they live in lib-zfs-snap.sh (sourced
# at the top). In snapget.sh the target is always local, so they're always
# called with an empty remote_host/user -- see the header comment there.
###############################################################################
#END 3D

###############################################################################
#BEGIN 3C [DATA TRANSFER OPERATIONS]
###############################################################################
transfer_data() {
    local send_cmd="$1"
    local recv_cmd="$2"
    local remote_host="$3"
    local remote_user="$4"

    log 3 "EXECUTING TRANSFER:"
    log 3 "SEND CMD: $send_cmd"
    log 3 "RECV CMD: $recv_cmd"

    announce_transfer_size "$send_cmd" "$remote_host" "$remote_user"

    local recv_args
    IFS=' ' read -r -a recv_args <<< "$recv_cmd"

    # LIVE PROGRESS (2026-08-23). `zfs send -v` makes the send report a total and
    # then one cumulative line per second; -P makes both machine-readable. In
    # this direction the send runs on the SOURCE, so those lines arrive on ssh's
    # stderr -- measured, they come back intact.
    #
    # The stderr is captured to a file instead of flowing straight out, a watcher
    # reads it alongside, and the progress lines are STRIPPED before the file is
    # replayed to stderr. That last step is the point: the alerting path takes
    # `tail -n 8` of this stream when a job fails, and a mail reading
    # "14:21:23 1842248" instead of the reason would be worse than no progress
    # at all.
    local _pg_snap _pg_err _pg_pid _pg_rc=0
    progress_reap
    _pg_snap=${send_cmd##* }
    local _pg_tgt=${recv_cmd##* }
    local PG_MODE PG_BASE; progress_classify "$send_cmd"
    if [ "${PROGRESS_ENABLED:-1}" = "1" ]; then
        case "$send_cmd" in
            "zfs send "*) send_cmd="zfs send -v -P ${send_cmd#zfs send }" ;;
        esac
        _pg_err=$(mktemp 2>/dev/null) || _pg_err=""
        local _pg_wire=""; [ -n "$_pg_err" ] && { _pg_wire=$(mktemp 2>/dev/null) || _pg_wire=""; }
    fi

    if [ -n "$remote_host" ]; then
        if [ $COMPRESSION -eq 1 ]; then
            if [ "$(remote_has_compressor "$remote_user" "$remote_host" "$COMPRESSOR")" != "yes" ]; then
                log 0 "Compression requested but $COMPRESSOR is not installed on remote host $remote_host"
                return 1
            fi
            # This is the branch that actually runs for a remote pull -- remote
            # transfers compress by default. The first wiring of live progress
            # covered only the uncompressed branch below and a live demo showed
            # nothing at all; the send's -v output was going straight to stderr,
            # which is also where the alerting path reads a failure reason from.
            [ -n "$_pg_err" ] && _pg_pid=$(progress_watch "$_pg_err" "$_pg_snap" "$_pg_tgt" "$remote_host" pull "$PG_MODE" "$PG_BASE" "$_pg_wire")
            if ! ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" "$send_cmd | $COMPRESS_PIPE" 2>${_pg_err:-/dev/stderr} | mbuffer $MBUFFER_QUIET ${_pg_wire:+-l "$_pg_wire"} -s $BUFFER_SIZE -m $MEMORY$BWLIMIT_FLAG | $DECOMPRESS_PIPE | "${recv_args[@]}"; then
                _pg_rc=1
            fi
            if [ -n "$_pg_err" ]; then
                progress_done "$_pg_pid" "$_pg_snap" "$_pg_tgt" "$([ $_pg_rc -eq 0 ] && echo ok || echo failed)" "$_pg_err"
                progress_strip "$_pg_err"
                [ -s "$_pg_err" ] && cat "$_pg_err" >&2
                rm -f "$_pg_err" ${_pg_wire:+"$_pg_wire"}
            fi
            if [ $_pg_rc -ne 0 ]; then PD_FAILED_SEND=$send_cmd; return 1; fi
        else
            [ -n "$_pg_err" ] && _pg_pid=$(progress_watch "$_pg_err" "$_pg_snap" "$_pg_tgt" "$remote_host" pull "$PG_MODE" "$PG_BASE" "$_pg_wire")
            if ! ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" "$send_cmd" 2>${_pg_err:-/dev/stderr} | mbuffer $MBUFFER_QUIET ${_pg_wire:+-l "$_pg_wire"} -s $BUFFER_SIZE -m $MEMORY$BWLIMIT_FLAG | "${recv_args[@]}"; then
                _pg_rc=1
            fi
            if [ -n "$_pg_err" ]; then
                progress_done "$_pg_pid" "$_pg_snap" "$_pg_tgt" "$([ $_pg_rc -eq 0 ] && echo ok || echo failed)" "$_pg_err"
                progress_strip "$_pg_err"
                [ -s "$_pg_err" ] && cat "$_pg_err" >&2
                rm -f "$_pg_err" ${_pg_wire:+"$_pg_wire"}
            fi
            if [ $_pg_rc -ne 0 ]; then PD_FAILED_SEND=$send_cmd; return 1; fi
        fi
    else
        local send_args
        IFS=' ' read -r -a send_args <<< "$send_cmd"
        # COMPRESSION is forced to 0 for a local source in section 5B, so this
        # branch is not reachable in normal operation. Kept because it is the
        # correct pipeline if compression is ever wanted here; the policy of not
        # wanting it lives in one place, not spread into the transport layer.
        if [ $COMPRESSION -eq 1 ]; then
            [ -n "$_pg_err" ] && _pg_pid=$(progress_watch "$_pg_err" "$_pg_snap" "$_pg_tgt" local pull "$PG_MODE" "$PG_BASE" "$_pg_wire")
            if ! "${send_args[@]}" 2>${_pg_err:-/dev/stderr} | $COMPRESS_PIPE | mbuffer $MBUFFER_QUIET ${_pg_wire:+-l "$_pg_wire"} -s $BUFFER_SIZE -m $MEMORY$BWLIMIT_FLAG | $DECOMPRESS_PIPE | "${recv_args[@]}"; then
                _pg_rc=1
            fi
            if [ -n "$_pg_err" ]; then
                progress_done "$_pg_pid" "$_pg_snap" "$_pg_tgt" "$([ $_pg_rc -eq 0 ] && echo ok || echo failed)" "$_pg_err"
                progress_strip "$_pg_err"
                [ -s "$_pg_err" ] && cat "$_pg_err" >&2
                rm -f "$_pg_err" ${_pg_wire:+"$_pg_wire"}
            fi
            if [ $_pg_rc -ne 0 ]; then PD_FAILED_SEND=$send_cmd; return 1; fi
        else
            [ -n "$_pg_err" ] && _pg_pid=$(progress_watch "$_pg_err" "$_pg_snap" "$_pg_tgt" local pull "$PG_MODE" "$PG_BASE" "$_pg_wire")
            if ! "${send_args[@]}" 2>${_pg_err:-/dev/stderr} | mbuffer $MBUFFER_QUIET ${_pg_wire:+-l "$_pg_wire"} -s $BUFFER_SIZE -m $MEMORY$BWLIMIT_FLAG | "${recv_args[@]}"; then
                _pg_rc=1
            fi
            if [ -n "$_pg_err" ]; then
                progress_done "$_pg_pid" "$_pg_snap" "$_pg_tgt" "$([ $_pg_rc -eq 0 ] && echo ok || echo failed)" "$_pg_err"
                progress_strip "$_pg_err"
                [ -s "$_pg_err" ] && cat "$_pg_err" >&2
                rm -f "$_pg_err" ${_pg_wire:+"$_pg_wire"}
            fi
            if [ $_pg_rc -ne 0 ]; then PD_FAILED_SEND=$send_cmd; return 1; fi
        fi
    fi
}
###############################################################################
#END 3C
###############################################################################
#END 3

###############################################################################
#BEGIN 4 [MAIN PROCESSING]
###############################################################################
# REV-20260802-033 slice 8 / ENROLMENT-AGREED-2026-08-02 U7-U8: "target is a
# live guest's disk" is checked separately from, and BEFORE, the written@
# divergence test below -- a live guest keeps writing, so a written@=0 read
# taken a moment earlier proves nothing about the instant `zfs recv -F`
# actually runs (the measured SQL Server guest case in that document is
# exactly this race, currently caught only by ZFS's own "dataset is busy" on
# an open zvol, which is not a safety property -- it disappears the moment
# the guest is stopped, the target is a container subvol instead of a zvol,
# or the guest lives on another cluster node).
#
# Reuses quiesce_guest_id/quiesce_guest_status (lib-zfs-snap.sh) exactly as
# the quiesce path does -- same dataset-name convention, same local-node-only
# reach (a guest whose config lives on another cluster node reads as
# kind=absent here, same as it does for quiesce; cluster-membership of the
# PEER is a separate, enrolment-time check in the wrapper, not this one).
# Deliberately fail-closed: if QUIESCE_VIA was never initialised (no -q on
# this run) and this account is not root, `qm`/`pct status` fails with a
# permission error and quiesce_guest_status returns non-zero -- treated here
# as "cannot prove it is safe", not as "must be stopped".
guest_disk_is_live() {   # <dataset> -> 0 if it IS a live guest disk, 1 otherwise
    local ds="$1" id status running
    id=$(quiesce_guest_id "$ds") || return 1
    if ! status=$(quiesce_guest_status "$id"); then
        log 0 "Refusing '$ds': it names guest $id, but this account could not determine whether that guest is running (no root, and no quiesce-helper access). Not assuming it is safe. Grant with: deploy.sh --backup-user=\$(id -un) --allow-quiesce, or run as root."
        return 0
    fi
    running=$(quiesce_field "$status" running)
    if [ "$running" = yes ]; then
        log 0 "Refusing '$ds': it is the disk of guest $id, which is currently RUNNING. An incremental receive here would discard whatever it has written since the last snapshot this pull knows about -- always true for a live dataset, not just on a bad day (see U7 in ENROLMENT-AGREED-2026-08-02.md)."
        return 0
    fi
    return 1
}

# mirror_target <src> <tgt> <remote user> <remote host> -> 0 done, 1 refused/partial
# (-M, owner 2026-10-06: a sync relationship is a MIRROR of its source.)
#
# Runs only after a successful pull, under this run's own lock, from the same
# listing and the same common-base finder the pull itself used -- so it cannot
# race a transfer and cannot disagree with it about what "common" means.
#
# Deletes on the TARGET exactly the snapshots that are (a) absent from the
# source -- no source snapshot carries their GUID, under any name
# (REV-20261112-196) -- and (b) strictly OLDER than the common base, in the
# target's own creation order. Refuses -- deleting nothing -- when the source
# list or either GUID list cannot be read or names a snapshot without a numeric GUID, when it is EMPTY (an empty answer is never evidence that
# everything was pruned: a wrong path, a wiped pool and a broken channel all
# look like that), when there is no common base, or when the base is not found
# by name on the target (a renamed base, matched by GUID: the order on the
# target is then not provable). Proxmox-reserved families are never touched.
# A snapshot that will not die (held, busy) is reported and left; the run
# still fails so somebody looks.
# --source-keep=N (W5, 2026-11-12). An active replica (-m P, keep on the medium) made a
# snapshot on the SOURCE every run and nothing ever removed it there: on a guest that
# pvesr replicates, every one of them also went to the other node. After a successful
# pull this destroys the job's OWN older snapshots on the source beyond the N newest.
#   own = <MESSAGE><timestamp> or <crash form of MESSAGE><timestamp>, the two names this
#         engine gives (create_snapshot, quiesce_crash_message) -- exact, so another
#         job's "replica_usb2_<ts>" is not "replica_<ts>";
#   only snapshots at or before the one just sent, in createtxg order -- a newer one
#         (made concurrently) is never in the set;
#   nothing when the listing fails or the sent snapshot is not in it;
#   only snapshots THIS target holds, by GUID (REV-20261112-197). Two media of one
#   replica share the family (same -m): B's run must never take the base of A, whose
#   bookmark refresh may have failed or not happened yet -- record_send_bookmark is
#   best-effort and runs after the hold is released. Holding is not enough, see
#   round 2 below: only snapshots stamped as THIS target's own count. A prunes A's
#   stamped snapshots itself, on A's run, and never its own head; B never touches
#   them. Correctness does not depend on any bookmark.
#
# Round 2 (REV-20261112-197 re-review): a GUID on this target is NOT proof that the
# snapshot is this target's own -- history copied before (a history-all run, an -H
# seed, an import) can put A's base on B as well. So ownership is recorded where it
# is created: the run that makes the snapshot for a --source-keep job stamps it on
# the source with SOURCE_OWNER_PROP = this target's tag (source_owner_tag: the
# target, -j and, since round 3, the target pool's GUID). Only snapshots carrying THIS target's stamp AND held by this
# target are prunable. An unstamped snapshot (made before, by hand, by another job,
# or when the stamp could not be set) is ambiguous and stays on the source.
SOURCE_OWNER_PROP="zfsbackup:srckeep-owner"

# Round 3 (F1c): two rotating disks share the target path (same pool name and base,
# different pool GUIDs admitted by media_guids), so the path alone names both. The
# owner is the target path, -j AND the GUID of the pool that holds the target -- the
# physical medium. An unreadable pool GUID gives no owner: nothing stamped, nothing
# pruned.
source_owner_tag() {   # <tgt_dataset> -> tag on stdout, rc 1 when the pool GUID is unreadable
    local pg
    pg=$(zpool get -H -o value guid "${1%%/*}" 2>/dev/null) || return 1
    [[ "$pg" =~ ^[0-9]+$ ]] || return 1
    bookmark_target_tag "$1" "${IDENTIFIER}:pool-guid:$pg"
}

mark_source_owner() {   # <src_dataset@snap> <tgt_dataset> [remote_user remote_host]
    local snap="$1" tag ruser="${3:-}" rhost="${4:-}"
    if ! tag=$(source_owner_tag "$2"); then
        log 1 "Warning: --source-keep: cannot read the pool GUID of '$2' -- '$snap' is not marked and will never be pruned by --source-keep"
        return 0
    fi
    if [ -n "$rhost" ]; then
        ssh -n "${SSH_OPTS[@]}" "$ruser@$rhost" "zfs set $SOURCE_OWNER_PROP=$tag '$snap'"
    else
        zfs set "$SOURCE_OWNER_PROP=$tag" "$snap"
    fi || log 1 "Warning: --source-keep: cannot mark '$snap' as this target's own -- it will never be pruned by --source-keep"
    return 0
}

prune_source_family() {   # <src_dataset> <sent_snap> <tgt_dataset> [remote_user remote_host]
    local src="$1" sent="$2" tgt="$3" ruser="${4:-}" rhost="${5:-}" list rc crash s n g o i idx=-1
    local ts='[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]_[0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
    local own=() doomed=() gone=0 stuck=0 d tguids mytag
    if ! mytag=$(source_owner_tag "$tgt"); then
        log 1 "Warning: --source-keep: cannot read the pool GUID of '$tgt' -- nothing pruned"
        return 0
    fi
    if [ "${DRY_RUN:-0}" -eq 1 ]; then
        log 1 "--source-keep=$SOURCE_KEEP: dry run -- the job's own snapshots on '$src' that '$tgt' holds, beyond the $SOURCE_KEEP newest, would be destroyed"
        return 0
    fi
    crash="$(quiesce_crash_message "$MESSAGE")"
    # The target is local in snapget.sh. An unreadable or empty answer is never "this
    # medium holds nothing": nothing is pruned.
    tguids=$(zfs list -H -o guid -t snapshot -d 1 "$tgt" 2>/dev/null); rc=$?
    if [ $rc -ne 0 ] || [ -z "$tguids" ]; then
        log 1 "Warning: --source-keep: cannot list the snapshots of the target '$tgt' -- nothing pruned"
        return 0
    fi
    if [ -n "$rhost" ]; then
        list=$(ssh -n "${SSH_OPTS[@]}" "$ruser@$rhost" "zfs list -H -o name,guid,$SOURCE_OWNER_PROP -s createtxg -t snapshot -d 1 '$src'"); rc=$?
    else
        list=$(zfs list -H -o "name,guid,$SOURCE_OWNER_PROP" -s createtxg -t snapshot -d 1 "$src"); rc=$?
    fi
    if [ $rc -ne 0 ]; then
        log 1 "Warning: --source-keep: cannot list the snapshots of '$src'${rhost:+ on $rhost} -- nothing pruned"
        return 0
    fi
    while IFS=$'\t' read -r s g o; do
        n="${s#"$src"@}"
        [ -n "$s" ] && [ "$n" != "$s" ] || continue
        [[ "$g" =~ ^[0-9]+$ ]] || continue
        case "$n" in
            "$MESSAGE"$ts|"$crash"$ts)
                [ "$o" = "$mytag" ] && grep -qxF -- "$g" <<< "$tguids" && own+=("$n") ;;
        esac
    done <<< "$list"
    for i in "${!own[@]}"; do [ "${own[$i]}" = "$sent" ] && idx=$i; done
    if [ $idx -lt 0 ]; then
        log 1 "Warning: --source-keep: '$src@$sent' is not among the snapshots marked as this target's own that both the source and '$tgt' hold -- nothing pruned"
        return 0
    fi
    for (( i = 0; i <= idx - SOURCE_KEEP; i++ )); do doomed+=("${own[$i]}"); done
    if [ ${#doomed[@]} -eq 0 ]; then
        log 2 "--source-keep=$SOURCE_KEEP: nothing to prune on '$src'"
        return 0
    fi
    for d in "${doomed[@]}"; do
        case "$d" in
            *[!A-Za-z0-9_.:-]*)
                log 1 "Warning: --source-keep: '$src@$d' carries an unexpected character -- left alone"
                stuck=$((stuck + 1)); continue ;;
        esac
        if [ -n "$rhost" ]; then
            ssh -n "${SSH_OPTS[@]}" "$ruser@$rhost" "zfs destroy '$src@$d'" && gone=$((gone + 1)) || stuck=$((stuck + 1))
        else
            zfs destroy "$src@$d" && gone=$((gone + 1)) || stuck=$((stuck + 1))
        fi
    done
    log 1 "--source-keep=$SOURCE_KEEP on '$src'${rhost:+ ($rhost)}: $gone of the job's older snapshots destroyed, $stuck left (kept: the $SOURCE_KEEP newest up to '$sent')"
    [ $stuck -eq 0 ] || log 1 "Warning: --source-keep: $stuck older snapshot(s) of the job stay on '$src' (held, no 'destroy' delegation, or an unexpected name)"
    return 0
}

mirror_target() {
    local src="$1" tgt="$2" ruser="$3" rhost="$4"
    local src_list tgt_list base s
    # The live-guest gate, HERE, before anything can be destroyed
    # (REV-20261017-150 F1, P0). The caller reaches this function after ANY
    # successful process_dataset, and process_dataset returns success early
    # when the newest source snapshot is already on the target -- before its
    # own guest_disk_is_live call. So "the guard runs first in process_dataset"
    # was false for that path: a retry with -M destroyed target-only snapshots
    # under a RUNNING guest, rc 0. Checked again here rather than moved, so
    # every route into the mirror passes it: running or unknown status
    # refuses (guest_disk_is_live says why), a stopped guest and a dataset
    # that names no guest go on as before.
    # U60: only a target that IS the source's own path can be a guest's disk on this host
    # (sync); a target nested under a base (a replica on a medium, a backup copy) is not.
    if [ "$tgt" = "$src" ] && guest_disk_is_live "$tgt"; then
        log 0 "Mirror (-M) on '$tgt': refused -- the live-guest check did not clear this target (its reason is the log line before this one), NOTHING deleted"
        return 1
    fi
    src_list=$(get_sorted_snapshots "$src" "$ruser" "$rhost") || {
        log 0 "Mirror (-M) on '$tgt': the source list of '$src' could not be read -- NOTHING deleted"
        return 1
    }
    tgt_list=$(get_sorted_snapshots "$tgt") || {
        # H-4b (campaign pve10 2026-10-22): a whole-tree replica reaches a container that
        # landed under the base only in this run, or not yet (hdd/backups/<host> of a new
        # relationship, created later with its first child). A target that does not EXIST
        # has an empty list, not an unreadable one -- the rules below then decide (empty on
        # both sides: nothing to mirror; snapshots at the source: no common base, refused).
        # Every first run after a new relationship ended rc 1 here.
        if ! zfs list -H -o name -- "$tgt" >/dev/null 2>&1; then
            tgt_list=""
        else
            log 0 "Mirror (-M) on '$tgt': its own snapshot list could not be read -- NOTHING deleted"
            return 1
        fi
    }
    # H-4 (live GUI campaign, pve10 2026-10-21): a replica of a whole tree reaches
    # container datasets that never had a snapshot (hdd/backups, hdd/backups/<host>).
    # Empty on BOTH sides there is nothing to mirror and nothing to delete -- not a
    # failure; every run of such a replica ended rc 1. An empty source with snapshots
    # on the target is still refused: then the empty answer would decide a destroy.
    [ -n "$src_list" ] || {
        if [ -z "$tgt_list" ]; then
            log 2 "Mirror (-M) on '$tgt': no snapshots on '$src' or here -- nothing to mirror"
            return 0
        fi
        log 0 "Mirror (-M) on '$tgt': '$src' lists NO snapshots -- an empty answer is not proof of anything; NOTHING deleted"
        return 1
    }
    base=$(find_common_snapshot "$src" "$tgt" "$ruser" "$rhost") || base=""
    if [ -z "$base" ] || [ "$base" = null ]; then
        log 0 "Mirror (-M) on '$tgt': no common base with '$src' -- NOTHING deleted"
        return 1
    fi
    # REV-20261112-196 F1: "ON THE SOURCE" MEANS THE SAME GUID, the identity the transfer
    # itself uses (find_common_snapshot). This used to compare NAMES: a snapshot renamed on
    # the source was "no longer on the source" and its only copy here was destroyed, rc 0,
    # though the source still held that recovery point (live, pve9 2026-11-12). Now a target
    # snapshot stays when any source snapshot carries its GUID, whatever either side calls
    # it; one with the source's NAME but another GUID is a different point and is not on
    # the source. Every doubt deletes nothing: a GUID list that cannot be read, a GUID that
    # is not a number, a target snapshot the GUID list does not name. The whole decision
    # is made before the first destroy.
    local src_gl tgt_gl _n _g
    src_gl=$(get_snapshot_guids "$src" "$ruser" "$rhost") || {
        log 0 "Mirror (-M) on '$tgt': the snapshot GUIDs of '$src' could not be read -- presence on the source is unknown, NOTHING deleted"
        return 1
    }
    tgt_gl=$(get_snapshot_guids "$tgt") || {
        log 0 "Mirror (-M) on '$tgt': its own snapshot GUIDs could not be read -- NOTHING deleted"
        return 1
    }
    # M5 (owner 2026-12-05 "A"): a snapshot name with a space is left out of both GUID lists,
    # as get_sorted_snapshots leaves it out of the name lists -- the counts below compare like
    # with like, and such a snapshot on the target is never a mirror deletion.
    src_gl=$(awk -F'\t' '$1 !~ /[ \t]/' <<< "$src_gl"); tgt_gl=$(awk -F'\t' '$1 !~ /[ \t]/' <<< "$tgt_gl")
    local -A src_by_guid=() tgt_guid=()
    while IFS=$'\t' read -r _n _g; do
        [ -n "$_n" ] || continue
        case "$_g" in ''|*[!0-9]*)
            log 0 "Mirror (-M) on '$tgt': '$src@$_n' is listed with no valid GUID ('$_g') -- presence on the source is unknown, NOTHING deleted"
            return 1 ;;
        esac
        src_by_guid["$_g"]="$_n"
    done <<< "$src_gl"
    while IFS=$'\t' read -r _n _g; do
        [ -n "$_n" ] || continue
        case "$_g" in ''|*[!0-9]*)
            log 0 "Mirror (-M) on '$tgt': '$tgt@$_n' is listed with no valid GUID ('$_g') -- NOTHING deleted"
            return 1 ;;
        esac
        tgt_guid["$_n"]="$_g"
    done <<< "$tgt_gl"
    # REV-20261112-196 round 2: the GUID lists are evidence only when they are COMPLETE. An
    # empty or partial answer with rc 0 (after a non-empty name list) used to leave GUIDs out,
    # and a GUID left out read as "not on the source" -- a destroy. Each side's GUID list must
    # name exactly the snapshots of its name list; anything else means the lists disagree or
    # changed between the two reads, and nothing is deleted.
    local -A src_named=()
    local _cnt=0
    for _g in "${!src_by_guid[@]}"; do src_named["${src_by_guid[$_g]}"]=1; done
    while IFS=$'\t' read -r _n _g; do [ -n "$_n" ] && _cnt=$((_cnt + 1)); done <<< "$src_gl"
    local _ns=0
    while IFS= read -r _n; do
        [ -n "$_n" ] || continue
        _ns=$((_ns + 1))
        [ -n "${src_named[$_n]:-}" ] || {
            log 0 "Mirror (-M) on '$tgt': '$src@$_n' is in the snapshot list of '$src' but not in its GUID list -- the GUID evidence is incomplete, NOTHING deleted"
            return 1
        }
    done <<< "$src_list"
    if [ "$_cnt" -ne "$_ns" ] || [ "${#src_by_guid[@]}" -ne "$_ns" ]; then
        log 0 "Mirror (-M) on '$tgt': '$src' lists $_ns snapshot(s) by name but $_cnt row(s) / ${#src_by_guid[@]} GUID(s) by GUID -- the lists disagree or changed while read, NOTHING deleted"
        return 1
    fi
    _cnt=0; _ns=0
    while IFS=$'\t' read -r _n _g; do [ -n "$_n" ] && _cnt=$((_cnt + 1)); done <<< "$tgt_gl"
    while IFS= read -r _n; do
        [ -n "$_n" ] || continue
        _ns=$((_ns + 1))
        [ -n "${tgt_guid[$_n]:-}" ] || {
            log 0 "Mirror (-M) on '$tgt': '$tgt@$_n' is not in the target's GUID list (changed while it was read?) -- NOTHING deleted"
            return 1
        }
    done <<< "$tgt_list"
    if [ "$_cnt" -ne "$_ns" ] || [ "${#tgt_guid[@]}" -ne "$_ns" ]; then
        log 0 "Mirror (-M) on '$tgt': the target lists $_ns snapshot(s) by name but $_cnt row(s) by GUID -- the lists disagree or changed while read, NOTHING deleted"
        return 1
    fi
    # #61 (lab pve9b 2026-11-27): the common base is found by GUID, and its NAME may differ
    # between the sides -- pvesr renames the snapshot it is receiving to @recv-<pid>-N while
    # a replica sends it. Its place in the target's list is then taken by GUID too (the
    # decision below is GUID-based already, REV-20261112-196). It used to need the source's
    # name on the target: "order not provable", rc 1, on every first copy from a pvesr target.
    # Still refused: a base whose GUID the target does not hold at all.
    # REV-20261128-B01 F1: the GUID decides even when the name is there -- a name on the
    # target may belong to ANOTHER snapshot (same name, different GUID), and the list
    # below it would be read as older than the base. Exactly one target snapshot must
    # carry the base's GUID (bash string comparison: exact, no 2^53 rounding).
    local tbase="" _bg="" _tn _hits=0
    while IFS=$'\t' read -r _n _g; do [ "$_n" = "$base" ] && _bg="$_g"; done <<< "$src_gl"
    if [ -z "$_bg" ]; then
        log 0 "Mirror (-M) on '$tgt': the common base '$base' has no GUID in the source's list -- order not provable, NOTHING deleted"
        return 1
    fi
    while IFS= read -r _tn; do
        [ -n "$_tn" ] && [ "${tgt_guid[$_tn]:-}" = "$_bg" ] && { tbase="$_tn"; _hits=$((_hits + 1)); }
    done <<< "$tgt_list"
    if [ "$_hits" -ne 1 ]; then
        if [ "$_hits" -eq 0 ]; then
            log 0 "Mirror (-M) on '$tgt': no snapshot on the target carries the common base's GUID $_bg (@$base on the source)$(printf '%s\n' "$tgt_list" | grep_q -xF -- "$base" && echo " -- '@$base' there is ANOTHER snapshot") -- order not provable, NOTHING deleted"
        else
            log 0 "Mirror (-M) on '$tgt': $_hits snapshots on the target carry the common base's GUID $_bg -- ambiguous, NOTHING deleted"
        fi
        return 1
    fi
    [ "$tbase" != "$base" ] && log 1 "Mirror (-M) on '$tgt': the common base is @$tbase here and @$base on the source (same GUID $_bg)"
    local doomed=() kept=0 gone=0 stuck=0 reserved=0
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        [ "$s" = "$tbase" ] && break
        _g="${tgt_guid[$s]:-}"
        if [ -z "$_g" ]; then
            log 0 "Mirror (-M) on '$tgt': '$tgt@$s' is not in the target's GUID list (changed while it was read?) -- NOTHING deleted"
            return 1
        fi
        if [ -n "${src_by_guid[$_g]:-}" ]; then
            if [ "${src_by_guid[$_g]}" != "$s" ]; then
                kept=$((kept + 1))
                log 1 "Mirror (-M): kept $tgt@$s -- the source still holds it as @${src_by_guid[$_g]} (same GUID $_g)"
            fi
            continue
        fi
        case "$s" in __replicate_*|vzdump*|__migration__*) reserved=$((reserved + 1)); continue ;; esac
        doomed+=("$s")
    done <<< "$tgt_list"
    for s in ${doomed[@]+"${doomed[@]}"}; do
        if zfs destroy "$tgt@$s" 2>/dev/null; then
            gone=$((gone + 1))
            log 1 "Mirror (-M): destroyed $tgt@$s -- no snapshot on the source carries its GUID ${tgt_guid[$s]}"
        else
            stuck=$((stuck + 1))
            log 0 "Mirror (-M): could not destroy $tgt@$s (held or busy?) -- left in place"
        fi
    done
    # Level 0 whenever the mirror DID something: a deletion is history leaving
    # the target, and the cron log is where an operator looks for why it is
    # gone. At level 1 the first live run removed 163 snapshots from one
    # dataset on pve10 and cron.log said nothing (2026-10-06).
    local _lvl=1
    [ $((gone + stuck)) -gt 0 ] && _lvl=0
    log "$_lvl" "Mirror (-M) on '$tgt': $gone removed (gone from the source, older than '$base'), $stuck could not be removed, $reserved reserved left alone, $kept kept (on the source under another name)"
    [ "$stuck" -eq 0 ]
}

process_dataset() {
    local src_dataset="$1"
    local tgt_dataset="$2"
    local remote_user="$3"
    local remote_host="$4"
    STATS_RESUMED="no"
    # Local shadow: -F reconciliation below may escalate THIS run to a full
    # pull by flipping this, same as -f, without touching the global (which
    # would leak into other datasets in a multi-dataset invocation).
    local FORCE_FULL_SEND=$FORCE_FULL_SEND
    # Remembers whether -f itself was passed, before -F below can flip the
    # shadow above -- used only to keep the "(-f)" log message honest.
    local user_requested_full=$FORCE_FULL_SEND
    # One-time handover of state files written under the pre-v3 naming, before
    # anything reads them. See adopt_legacy_state in lib-zfs-snap.sh.
    adopt_legacy_state "$tgt_dataset" "$src_dataset"
    # Local shadow: -T's auto-check below may flip THIS dataset to
    # skip-intermediates without touching the global. Mirrors snapsend.sh.
    local SKIP_INTERMEDIATES=$SKIP_INTERMEDIATES
    validate_remote_host "$remote_user" "$remote_host" || return 1
    [ -n "$remote_host" ] && check_pool_health "$src_dataset" "$remote_user" "$remote_host"
    check_pool_health "$tgt_dataset" "" ""
    log 3 "================================================"
    log 3 "PROCESSING DATASET:"
    log 3 "SRC: $src_dataset"
    log 3 "TGT: $tgt_dataset"
    log 3 "REMOTE: $remote_user@$remote_host"
    log 3 "================================================"

    if [ $DRY_RUN -eq 1 ]; then
        local common_snapshot
        # REV-20261104-186 round 3: a discovery failure is reported as one, never as
        # "no conflicts" or as a PLAN line.
        common_snapshot=$(find_common_snapshot "$src_dataset" "$tgt_dataset" "$remote_user" "$remote_host") \
            && find_conflicting_snapshots "$src_dataset" "$tgt_dataset" "$remote_user" "$remote_host" "$common_snapshot" || {
            log 0 "-n: the snapshots of '$src_dataset' -> '$tgt_dataset' could not be listed -- no plan and no conflict list for this dataset (a failure, not an empty set)."
            return 1
        }
        # A machine-readable verdict for callers that must know whether the
        # next real run would be incremental WITHOUT parsing prose
        # (REV-20260730-005 F2). zfs-backup.sh's verify-endpoint used to infer
        # it from the ABSENCE of the words "full send", which is a negative
        # heuristic over a log message: a reworded log line, a new planner
        # branch or any other rc=0 path with no such phrase would have been
        # read as "incremental confirmed". This is the positive form of the
        # same question, and it is the very fact the transfer itself branches
        # on -- $common_snapshot is what decides `zfs send -I base` versus a
        # full stream, so nothing can drift between the plan and the run.
        # Always exactly one line per dataset, on stdout, prefixed so it can
        # never be confused with logging (which goes to stderr).
        # U43 (owner 2026-10-20, frozen-engine change authorised: "robimy"): the real
        # run below falls back to a BOOKMARK when no common snapshot survives; the plan
        # did not, so verify-endpoint announced a full copy where the run would send an
        # increment. Same lookup as the run (find_bookmark_base on the target head GUID),
        # same contract: base=null still means full.
        if [[ "$common_snapshot" == "null" || -z "$common_snapshot" ]] && [ $RECURSIVE -ne 1 ]; then
            local _dry_tgt_snaps=() _dry_head="" _dry_bm=""
            dataset_presence "$tgt_dataset"
            case $? in
                0) _dry_tgt_snaps=($(get_sorted_snapshots "$tgt_dataset")) || {
                       log 0 "-n: the snapshots of '$src_dataset' -> '$tgt_dataset' could not be listed -- no plan and no conflict list for this dataset (a failure, not an empty set)."
                       return 1
                   } ;;
                1) ;;   # no target: no head, no bookmark base
                *) log 0 "-n: could not tell whether target '$tgt_dataset' exists -- no plan for this dataset (a failure, not a full copy)."
                   return 1 ;;
            esac
            [ ${#_dry_tgt_snaps[@]} -gt 0 ] && _dry_head=$(get_snapshot_guid "$tgt_dataset" "${_dry_tgt_snaps[-1]}")
            [ -n "$_dry_head" ] && _dry_bm=$(find_bookmark_base "$src_dataset" "$_dry_head" "$remote_user" "$remote_host")
            [ -n "$_dry_bm" ] && common_snapshot="$_dry_bm"
        elif [ $RECURSIVE -ne 1 ]; then
            # The run's bookmark-wins rule (2026-11-11), planned the same way.
            local _dry_ts=() _dry_bw=""
            _dry_ts=($(get_sorted_snapshots "$tgt_dataset" 2>/dev/null))
            if [ ${#_dry_ts[@]} -gt 0 ] && [ "${_dry_ts[-1]}" != "$common_snapshot" ]; then
                _dry_bw=$(bookmark_beats_common "$src_dataset" "$common_snapshot" \
                    "$(get_snapshot_guid "$tgt_dataset" "${_dry_ts[-1]}")" "$remote_user" "$remote_host")
                [ -n "$_dry_bw" ] && common_snapshot="$_dry_bw"
            fi
        fi
        if [ -n "$common_snapshot" ]; then
            printf 'PLAN=INCREMENTAL base=%s src=%s tgt=%s\n' "$common_snapshot" "$src_dataset" "$tgt_dataset"
        else
            printf 'PLAN=FULL base=- src=%s tgt=%s\n' "$src_dataset" "$tgt_dataset"
        fi
        return 0
    fi

    if [[ "$src_dataset" == "$tgt_dataset" && -z "$remote_host" ]]; then
        log 1 "Running in local snapshot-only mode"
        # Round 5 (adversarial pass), the snapsend.sh twin: the quiesce window
        # already took this member's snapshot; a second one would be unfrozen.
        if [ "${QUIESCE_SNAPPED:-0}" -eq 1 ]; then
            if [ -z "$(get_snapshot_guid "$src_dataset" "${SNAP_MESSAGE}${RUN_SUFFIX}")" ]; then
                log 0 "Quiesce: this run's snapshot '${src_dataset}@${SNAP_MESSAGE}${RUN_SUFFIX}' is not on the source -- snapshot-only fails"
                return 1
            fi
            log 1 "Snapshot for $src_dataset was already taken inside the quiesce window -- not creating a second, unquiesced one"
            return 0
        fi
        snapshot=$(create_snapshot "$src_dataset" "$remote_user" "$remote_host") || return 1
        log 1 "Successfully created local snapshot: $snapshot"
        return 0
    fi

    # 1 = the peer answered and the dataset is not there; 2 = we never got an
    # answer (probe_dataset has already said why, in those words). Reporting a
    # connection failure as a missing dataset is the bug this shape exists to
    # prevent -- see the SSH FAILURE DISCRIMINATION block in lib-zfs-snap.sh.
    probe_dataset "$src_dataset" "$remote_user" "$remote_host" "source dataset"
    case $? in
        1)
            if [ -n "$remote_host" ]; then
                log 0 "Source dataset not found on remote host: $src_dataset"
            else
                log 0 "Source dataset not found: $src_dataset"
            fi
            return 1
            ;;
        2) return 1 ;;
    esac

    # Checked here, before anything is created, snapshotted or (under -f)
    # destroyed: a rawness mismatch can never succeed, so a doomed run must not
    # leave side effects behind. Skipped under -f, which destroys the target and
    # so has no seeding left to conflict with. Orientation is mirrored vs
    # snapsend.sh: here the SOURCE may be remote and the target is always local.
    if [ $FORCE_FULL_SEND -ne 1 ]; then
        check_raw_compatibility "$src_dataset" "$remote_user" "$remote_host" \
                                "$tgt_dataset" "" "" \
                                "$RAW_SEND" || return 1
    fi

    if [ $FORCE_FULL_SEND -ne 1 ]; then
        # target is always local in snapget.sh -- pass empty remote_user/host
        local resume_token
        resume_token=$(get_resume_token "$tgt_dataset" "" "")
        if [ -n "$resume_token" ]; then
            local attempts
            attempts=$(read_resume_attempts "$tgt_dataset" "$src_dataset")
            if [ "$attempts" -ge "$MAX_RESUME_ATTEMPTS" ]; then
                log 1 "Resume failed $attempts times for $tgt_dataset - abandoning stuck state"
                abandon_resume "$tgt_dataset" "" ""
                reset_resume_attempts "$tgt_dataset" "$src_dataset"
                # Giving up on this snapshot -- release whatever the original
                # failed attempt held on the (possibly remote) source, so it
                # can be pruned like normal again. A fresh $snapshot is about
                # to be resolved below.
                # REV-20261128-B01 F2: by the recorded GUID; a hold not proved gone
                # keeps its record and fails this member (round 3, W6 design 7).
                release_inflight "$tgt_dataset" "$src_dataset" "$remote_user" "$remote_host" || return 1
                log 1 "Abandoned - falling through to normal transfer logic"
            else
                increment_resume_attempts "$tgt_dataset" "$src_dataset"
                log 1 "Found resume token for $tgt_dataset - resuming interrupted transfer (attempt $((attempts + 1))/$MAX_RESUME_ATTEMPTS)"
                # A-S4/A-W2 (audit 2026-12-04): no -F here. Measured on
                # pve10 (zfs-2.2.10): a resumed receive with -F rolls the
                # target back over bytes written after the interruption and
                # destroys a snapshot taken there since -- at rc=0, past every
                # check the normal path makes before its -F (P-0: written@,
                # snapshots after the base). Without -F an untouched target
                # resumes the same; a moved one is refused by ZFS, and after
                # MAX_RESUME_ATTEMPTS the partial state is abandoned and the
                # normal path's checks decide.
                local resume_recv_flags="-s"
                [ $UNMOUNT -eq 1 ] && resume_recv_flags="$resume_recv_flags -u"
                [ -n "$RECV_EXCLUDE_FLAGS" ] && resume_recv_flags="$resume_recv_flags$RECV_EXCLUDE_FLAGS"
                local resume_send_cmd="zfs send -t $resume_token"
                local resume_recv_cmd="zfs recv $resume_recv_flags $tgt_dataset"
                log 4 "RAW RESUME SEND COMMAND: $resume_send_cmd"
                log 4 "RAW RESUME RECV COMMAND: $resume_recv_cmd"
                if transfer_data "$resume_send_cmd" "$resume_recv_cmd" "$remote_host" "$remote_user"; then
                    reset_resume_attempts "$tgt_dataset" "$src_dataset"
                    STATS_RESUMED="yes"
                    # Resumed stream landed -- release the hold placed on the
                    # original attempt (this run never recomputes $snapshot).
                    # REV-20261128-B01 F2: by the recorded GUID; not proved -> the
                    # record stays for the next run. The bookmark first, as on the
                    # normal path (source remote, target local here).
                    # Round 3 (W6 design 9): the hold goes only after the anchor is verified.
                    if ! bookmark_resumed "$src_dataset" "$tgt_dataset" "$remote_user" "$remote_host" "" ""; then
                        unanchored "$tgt_dataset" "$src_dataset" "$remote_user" "$remote_host" || return 1
                    fi
                    release_inflight "$tgt_dataset" "$src_dataset" "$remote_user" "$remote_host" || return 1
                    log 1 "Resumed transfer completed successfully"
                    # Round 5 (adversarial pass): the resumed stream is an
                    # older run's point. Inside a quiesce window this member
                    # still owes its own snapshot -- go on and copy it, the
                    # way the abandon branch above falls through.
                    if [ "${QUIESCE_SNAPPED:-0}" -ne 1 ]; then
                        return 0
                    fi
                    log 1 "Quiesce: continuing to this run's snapshot '${SNAP_MESSAGE}${RUN_SUFFIX}'"
                else
                    log 0 "Resume attempt failed (attempt $((attempts + 1))/$MAX_RESUME_ATTEMPTS). A resume is received without -F: if the target was written to or snapshotted since the interruption, ZFS refuses it; after the last attempt the partial transfer is abandoned and the normal checks decide."
                    # Still under MAX_RESUME_ATTEMPTS -- leave the hold in
                    # place for the next attempt.
                    return 1
                fi
            fi
        fi
    fi

    # -F: if any child (recursively) has a snapshot named like the resolved
    # top-level common snapshot but under a MISMATCHED GUID, this run's
    # `zfs send -R -I` would ship an incremental keyed to that name for
    # every child that has it -- fails hard for this one, and destroying its
    # snapshot doesn't help either (source still offers that name, so the
    # stream still tries an incremental against a target with nothing left
    # to receive onto; probed live on snapsend.sh: recv tears the child down
    # instead of just erroring). The only fix ZFS actually supports in one
    # command is upgrading this whole run to what -f already does: destroy
    # everything on target, recreate, full re-pull -- so that's what this
    # does, via the local FORCE_FULL_SEND shadow declared at the top of this
    # function, reusing -f's existing (already-guarded, already-tested)
    # machinery rather than half-reimplementing it. Target is always local
    # in snapget.sh, so the collision scan never needs ssh.
    #
    # Deliberately narrower than find_conflicting_snapshots/-n: a target-only
    # snapshot that does NOT collide by name is normal and harmless (longer
    # local retention -- see the pve0 archive job, where -n always "fails"
    # for exactly that reason, by design). Triggering on that broader
    # definition would force an expensive full re-pull on EVERY run against
    # any target with different retention.
    if [ $RECONCILE -eq 1 ] && [ $RECURSIVE -eq 1 ] && [ $FORCE_FULL_SEND -ne 1 ]; then
        local reconcile_common
        reconcile_common=$(find_common_snapshot "$src_dataset" "$tgt_dataset" "$remote_user" "$remote_host") || reconcile_common=""
        NAME_COLLISIONS=()
        # An unanswered common-snapshot question leaves the scan incomplete, as below.
        if [ -z "$reconcile_common" ] || ! find_recursive_name_collisions "$src_dataset" "$tgt_dataset" "$remote_user" "$remote_host" "$reconcile_common"; then
            # REV-20261104-186 F4: an incomplete scan proves nothing -- never upgrade on it.
            log 1 "Reconciling (-F): the collision scan of '$tgt_dataset' could not complete -- NOT upgrading to a full re-pull; the incremental path stays"
            NAME_COLLISIONS=()
        fi
        if [ ${#NAME_COLLISIONS[@]} -gt 0 ]; then
            log 1 "Reconciling (-F): name collision(s) with a mismatched GUID would block the incremental pull:"
            printf '%s\n' "${NAME_COLLISIONS[@]}" | sort -u | while IFS= read -r collision; do log 1 "  $collision"; done
            log 1 "Upgrading this run to a full re-pull of the whole subtree (same as -f)"
            FORCE_FULL_SEND=1
        fi
        NAME_COLLISIONS=()
    fi

    # Work out WHAT is going to be pulled before touching the target in any
    # way. This ordering is load-bearing, not cosmetic: everything below either
    # creates the target dataset or, under -f, destroys it outright. Resolving
    # the source snapshot afterwards meant a run that could never succeed still
    # got that far -- `-f -e -m <prefix that matches nothing>` destroyed every
    # snapshot and all data on the local target and only THEN reported "no
    # source snapshots matching message". Same fix as snapsend.sh; keep the two
    # in step.
    local src_all=()
    if [ "$USE_EXISTING_SNAPSHOT" -eq 1 ]; then
        local src_snaps
        src_snaps=($(get_sorted_snapshots "$src_dataset" "$remote_user" "$remote_host")) || return 1
        # REV-20261112-197 round 5 (F1e, the W6 design): a successful quiesce window
        # made THIS member's snapshot. That obligation comes before every generic
        # return below -- empty inventory, all excluded, no family -- which exist for
        # passive -e and would otherwise report a vanished member as scaffolding.
        # Own point present and not excluded: the returns below cannot fire (the
        # list is not empty, the own name survives -E and starts with -m). Absent or
        # explicitly excluded: this member fails, and so does the aggregate.
        if [ "$QUIESCE_SNAPPED" -eq 1 ]; then
            local _qown="${SNAP_MESSAGE}${RUN_SUFFIX}" _qhit=0 _qs _qx
            for _qs in "${src_snaps[@]}"; do
                [ "$_qs" = "$_qown" ] && { _qhit=1; break; }
            done
            if [ $_qhit -eq 0 ]; then
                log 0 "Quiesce: this run's snapshot '${src_dataset}@${_qown}' is not on the source -- this member fails, it is not scaffolding"
                return 1
            fi
            for _qx in ${EXCLUDE_SNAPS[@]+"${EXCLUDE_SNAPS[@]}"}; do
                case "$_qown" in "$_qx"*)
                    log 0 "Quiesce: this run's snapshot '${src_dataset}@${_qown}' matches the -E exclusion '$_qx' -- refusing, the window's own point cannot be excluded"
                    return 1 ;;
                esac
            done
        fi
        if [ ${#src_snaps[@]} -eq 0 ]; then
            if [ $FLAT_RECURSE -eq 1 ]; then
                # Under -R the request is a SUBTREE and -e's family defines
                # membership in it: a member with no family -- the empty path
                # containers recv -p creates, and equally a bare root whose
                # family lives only in its descendants -- is scaffolding, not
                # a failure. The aggregate guard below still fails the run
                # when NOTHING in the whole expansion had a family.
                log 1 "No family on '$src_dataset' -- scaffolding under -R -e, skipped"
                ADOPT_SKIPPED=$((ADOPT_SKIPPED+1))
                # Owner 2026-11-07: a member with NO snapshot at all is counted apart.
                # When every skipped member is like that, the subtree has nothing to
                # copy -- not a misconfigured family -- and the run is not a failure.
                ADOPT_EMPTY=$((ADOPT_EMPTY+1))
                return 0
            fi
            log 0 "No source snapshots found"
            return 1
        fi

        # -E exclusions (declared-passive, 2026-08-23): the owner's model for
        # passive is "take the NEWEST, whatever it is called, minus the
        # excluded families". Names are data from a foreign system, so this is
        # a prefix skip-list, not a recogniser -- an excluded name can never be
        # adopted as the base, and the newest NON-excluded snapshot wins even
        # when an excluded one is newer.
        # REV-20261107-191: the unfiltered, creation-ordered list is kept -- the
        # send below needs to know whether an excluded snapshot lies INSIDE the
        # interval it is about to send.
        src_all=(${src_snaps[@]+"${src_snaps[@]}"})
        if [ ${#EXCLUDE_SNAPS[@]} -gt 0 ]; then
            local _xs=() _sn _xp _hit
            for _sn in "${src_snaps[@]}"; do
                _hit=0
                for _xp in "${EXCLUDE_SNAPS[@]}"; do
                    case "$_sn" in "$_xp"*) _hit=1; break ;; esac
                done
                [ "$_hit" -eq 0 ] && _xs+=("$_sn")
            done
            src_snaps=(${_xs[@]+"${_xs[@]}"})
            if [ ${#src_snaps[@]} -eq 0 ]; then
                if [ $FLAT_RECURSE -eq 1 ]; then
                    log 1 "Only excluded families on '$src_dataset' -- scaffolding under -R -e, skipped"
                    # #50 (2026-11-30): its data is in no copy of this run, and the run is
                    # still a success. Named at the end of the run -- unless every snapshot
                    # is Proxmox's own: a pvesr target's guest is copied where it runs.
                    for _sn in "${src_all[@]}"; do
                        case "$_sn" in __replicate_*|vzdump*|__migration__*) ;; *) NOT_COPIED+=("$src_dataset -- it holds only snapshots of skipped families (-E)"); break ;; esac
                    done
                    ADOPT_SKIPPED=$((ADOPT_SKIPPED+1))
                    ADOPT_XONLY=$((ADOPT_XONLY+1))
                    return 0
                fi
                log 0 "Every source snapshot on '$src_dataset' matches an -E exclusion -- nothing eligible to adopt"
                return 1
            fi
        fi

        if [ -n "$MESSAGE" ]; then
            # REV-20261104-186 F6: -m is a LITERAL prefix. `grep "^$MESSAGE"` read it as a
            # regular expression ("daily.2026" also took "dailyX2026..."); a quoted right
            # side of [[ == ]] is literal, no locale, no option parsing.
            local _fam=() _s
            for _s in "${src_snaps[@]}"; do
                [[ "$_s" == "$MESSAGE"* ]] && _fam+=("$_s")
            done
            src_snaps=(${_fam[@]+"${_fam[@]}"})
            if [ ${#src_snaps[@]} -eq 0 ]; then
                if [ $FLAT_RECURSE -eq 1 ]; then
                    log 1 "No '$MESSAGE*' family on '$src_dataset' -- scaffolding under -R -e, skipped"
                    # The same silence as #50, with -m (owner 2026-12-01): it has snapshots, none
                    # of this family, so this job copies nothing of it. Proxmox's own do not count.
                    for _s in "${src_all[@]}"; do
                        case "$_s" in __replicate_*|vzdump*|__migration__*) ;; *) NOT_COPIED+=("$src_dataset -- it holds no snapshot of the family '$MESSAGE'"); break ;; esac
                    done
                    ADOPT_SKIPPED=$((ADOPT_SKIPPED+1))
                    return 0
                fi
                log 0 "No source snapshots matching message: $MESSAGE"
                return 1
            fi
        fi

        local latest_snap="${src_snaps[-1]}"
        # B17 (#204, owner 2026-12-08: "sta� nas na kompromisy"): a replica "with full
        # history" starts its FIRST copy at the second-oldest snapshot instead of the
        # newest; the next run carries everything after it with -I. The oldest is left
        # out on purpose: it is the one retention destroys next, and a days-long full
        # send of it is what broke pvesr on pve0 (#46/#47, comment at the full send
        # below). Only a weekly, monthly or yearly snapshot is taken as the start --
        # it lives weeks, the first copy takes days; otherwise the newest, as before.
        # Per-dataset pulls only: not with -r (one atomic stream) or -H (send -R).
        if [ "$FIRST_COPY" = second-oldest ] && [ "$QUIESCE_SNAPPED" -eq 0 ] \
           && [ "$RECURSIVE" -eq 0 ] && [ "$FULL_HISTORY_SEND" -eq 0 ] && [ "${#src_snaps[@]}" -ge 3 ] \
           && [ -z "$(zfs list -H -t snapshot -o name -d 1 "$tgt_dataset" 2>/dev/null | sed -n 1p)" ]; then
            case "${src_snaps[1]}" in
                *_weekly_*|*_monthly_*|*_yearly_*)
                    log 1 "First copy from the second-oldest snapshot @${src_snaps[1]} -- the oldest, @${src_snaps[0]}, is left out; the $(( ${#src_snaps[@]} - 2 )) snapshot(s) after it follow with -I in a second pass of this run"
                    FC_SECOND_PASS=1
                    latest_snap="${src_snaps[1]}" ;;
                *)  log 1 "First copy from the newest snapshot: the second-oldest, @${src_snaps[1]}, is not a weekly, monthly or yearly one" ;;
            esac
        fi
        # REV-20261112-197 round 4 (F1d): a successful quiesce window made this run's
        # snapshot, always named ${SNAP_MESSAGE}${RUN_SUFFIX}. Copy exactly that one.
        # The newest of the family may belong to another job that ran meanwhile, and
        # copying it makes this target depend on a point the other job owns and
        # prunes. If this run's snapshot is not there, refuse; do not substitute.
        if [ "$QUIESCE_SNAPPED" -eq 1 ]; then
            local _own="${SNAP_MESSAGE}${RUN_SUFFIX}" _found=0 _s
            for _s in "${src_snaps[@]}"; do
                [ "$_s" = "$_own" ] && { _found=1; break; }
            done
            if [ $_found -eq 0 ]; then
                log 0 "Quiesce: this run's snapshot '${src_dataset}@${_own}' is not on the source -- refusing to copy another snapshot in its place"
                return 1
            fi
            [ "$latest_snap" = "$_own" ] \
                || log 1 "Quiesce: '${src_dataset}@${latest_snap}' is newer than this run's snapshot -- copying this run's '${_own}', not it"
            latest_snap="$_own"
        fi
        snapshot="${src_dataset}@${latest_snap}"
        # Round 3 (F2): stamp only this run's own quiesced snapshot. --source-keep
        # refuses -e, so in this branch it is always the quiesce path.
        if [ "$SOURCE_KEEP" -gt 0 ] && [ "$QUIESCE_SNAPPED" -eq 1 ]; then
            mark_source_owner "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
        fi
    else
        snapshot=$(create_snapshot "$src_dataset" "$remote_user" "$remote_host") || return 1
        latest_snap="${snapshot##*@}"
        [ "$SOURCE_KEEP" -gt 0 ] && mark_source_owner "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
    fi

    # A20: the identity of what is sent, recorded before the send -- the proof below
    # falls back to it when the source rotated the snapshot away meanwhile.
    local sent_guid
    sent_guid=$(get_snapshot_guid "$src_dataset" "$latest_snap" "$remote_user" "$remote_host")
    # Round 5 (F1e, path map item 7): the window's own point vanished after its
    # selection. Fail the member here, before the target is touched.
    if [ "$QUIESCE_SNAPPED" -eq 1 ] && [ -z "$sent_guid" ]; then
        log 0 "Quiesce: this run's snapshot '${snapshot}' is gone or unreadable after selection -- this member fails"
        return 1
    fi

    # Hold it for the whole transfer window, including across a resume that
    # spans later cron runs -- see HOLD-BASED PROTECTION in lib-zfs-snap.sh.
    # Source may be remote here. Released on the success path below and in
    # the resume branch above; deliberately left held on failure so a stuck
    # resume keeps its source snapshot until it either succeeds or is
    # abandoned.
    # Round 3 (W6 design 2, 6, 9): an earlier run's point is anchored before its hold is
    # released; the new record is durable before the new hold.
    anchor_stale_inflight "$src_dataset" "$tgt_dataset" "$remote_user" "$remote_host" "" "" || return 1
    release_stale_inflight "$tgt_dataset" "$src_dataset" "$snapshot" "$remote_user" "$remote_host" "$sent_guid" || return 1
    acquire_inflight "$tgt_dataset" "$src_dataset" "$snapshot" "$sent_guid" "$remote_user" "$remote_host" || return 1

    # THE LEAF IS LEFT TO RECV under -w AND under an encrypted parent (W19, see
    # target_parent_encrypted in lib-zfs-snap.sh): a pre-created leaf would carry
    # the parent's encryption and the first full receive could not replace it.
    local leaf_by_recv=$RAW_SEND
    if [ $leaf_by_recv -eq 0 ] && target_parent_encrypted "$tgt_dataset"; then
        leaf_by_recv=1
        log 2 "Target $tgt_dataset sits under an encrypted dataset -- the receive creates it (it inherits that key)"
    fi
    if [ $FORCE_FULL_SEND -ne 1 ]; then
        # SAY WHAT HAPPENED, NOT WHAT MIGHT. This used to log "Creating target
        # dataset: $tgt_dataset" here, unconditionally, and it was wrong three
        # ways at once: the creation below is guarded by `zfs list || zfs
        # create`, so on every incremental run it announced a creation that did
        # not happen; with -w the dataset actually created is the PARENT
        # ($create_target), not $tgt_dataset; and the line ran before
        # $create_target was even computed. Reported from the media lab
        # 2026-08-29 and fixed on the owner's explicit direction -- see
        # docs/internal/ENGINE-FREEZE.md.
        #
        # An operator watching a nightly job saw "Creating target dataset" every
        # single night and had no way to tell a first seed from an increment,
        # which is the one thing that line could usefully have told them.
        # canmount=noauto: a freshly created target starts unmounted and stays
        # that way across zfs receive's own mount/unmount cycles. On Linux,
        # unprivileged users can't mount/unmount at all (unlike illumos), so
        # this is what makes non-root incremental receive into this dataset
        # possible afterward. Only applies to this leaf -- any -p-created
        # ancestor still needs to already exist for a non-root run to succeed.
        # Setting canmount here needs its own delegated 'canmount' property
        # permission (zfs allow) in addition to create/mount/receive -- it is
        # NOT bundled into the 'create' permission despite being set at
        # create time. Confirmed live: "permission denied" without it.
        #
        # EXCEPTION for -w: a raw stream carries the source dataset's own
        # properties, encryption included, so `zfs recv` has to CREATE the leaf
        # itself. Pre-creating it here makes it a plain unencrypted dataset and
        # ZFS then refuses the stream outright:
        #   "zfs receive -F cannot be used to destroy an encrypted filesystem
        #    or overwrite an unencrypted one with an encrypted one"
        # So under -w only the PARENT is ensured (ancestors must exist for a
        # non-root receive) and the leaf is left to recv. canmount=noauto is
        # reapplied after a successful transfer instead of at create time.
        local create_target="$tgt_dataset"
        [ $leaf_by_recv -eq 1 ] && create_target="${tgt_dataset%/*}"
        # Ancestors first, each explicitly canmount=noauto -- `zfs create -p`
        # would give them canmount=on and a non-root receive dies mounting them.
        # The target is always local here, so this never goes over ssh.
        ensure_target_ancestors "$create_target" "" "" || {
            log 0 "Failed to create the ancestor path of $create_target"
            abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
            return 1
        }
        if zfs list "$create_target" >/dev/null 2>&1; then
            log 2 "Target dataset already exists: $create_target"
        elif zfs create -o canmount=$TARGET_CANMOUNT "$create_target"; then
            log 2 "Created target dataset: $create_target"
        else
            abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"; return 1
        fi
    fi

    if [ $FORCE_FULL_SEND -eq 1 ]; then
        if [ $user_requested_full -eq 1 ]; then
            log 1 "Force full pull activated (-f)"
        else
            log 1 "Full re-pull activated (-F reconciliation)"
        fi

        # REV-20261104-186 F1: fail-closed -- an unanswered listing stops here, before any destroy.
        local protected_snaps
        if ! list_protected_snaps "$tgt_dataset"; then
            abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
            return 1
        fi
        protected_snaps="$PROTECTED_SNAPS"
        if [ -n "$protected_snaps" ]; then
            log 0 "Refusing force full pull: $tgt_dataset (or a descendant) holds snapshot(s) reserved by Proxmox VE (replication/migration/vzdump):"
            log 0 "$protected_snaps"
            log 0 "This target looks like it's managed by Proxmox VE outside this tool -- force full pull would destroy that state and break replication/migration/backup. Remove the conflicting job/snapshots yourself first if this is intentional."
            abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
            return 1
        fi

        log 2 "Destroying all snapshots and data on local target dataset"

        log 4 "EXECUTING DESTROY LOCALLY"
        zfs list -H -o name -r "$tgt_dataset" 2>/dev/null | tac | xargs -I{} sh -c 'zfs destroy -R "$@" 2>/dev/null || true' -- {} || true

        # Under -w the leaf must be left for recv to create from the raw stream
        # (see the creation block above) -- recreating it plain here would put
        # back exactly the unencrypted dataset the raw stream cannot land on,
        # turning every -f -w run into a guaranteed failure. The destroy above
        # already removed the leaf; ancestors survive it, so recv has what it
        # needs.
        if [ $leaf_by_recv -eq 1 ]; then
            log 2 "Not recreating target dataset (-w or an encrypted parent: the receive creates it)"
        else
        log 2 "Recreating target dataset"
        ensure_target_ancestors "$tgt_dataset" "" "" || {
            log 0 "Failed to create the ancestor path of $tgt_dataset"
            abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
            return 1
        }
        zfs create -o canmount=$TARGET_CANMOUNT "$tgt_dataset" || {
            log 0 "Hint: -f destroys and recreates the target, which needs to mount it. On Linux, non-root users cannot mount/unmount even with full 'zfs allow' delegation -- -f requires root."
            abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
            return 1
        }
        fi
    fi

    # Under -w the leaf target is deliberately NOT pre-created (recv builds it
    # from the raw stream), so on a first pull it does not exist yet and
    # get_sorted_snapshots fails -- `zfs list` on a missing dataset exits 1 and
    # pipefail propagates it. That is not an error here, it is the first-pull
    # case: a target that does not exist simply has no snapshots. Every other
    # mode still pre-creates the target, so a failure there remains a real one
    # and is still reported. Target is always local in snapget.sh.
    local tgt_snaps
    if [ $leaf_by_recv -eq 1 ] && ! target_exists "$tgt_dataset"; then
        log 2 "Target does not exist yet -- the receive will create it"
        tgt_snaps=()
    else
        tgt_snaps=($(get_sorted_snapshots "$tgt_dataset")) || {
            abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"; return 1; }
    fi

    log 3 "LATEST SOURCE SNAPSHOT: ${snapshot}"
    log 3 "EXISTING TARGET SNAPSHOTS:"
    for snap in "${tgt_snaps[@]}"; do
        log 3 "  ${tgt_dataset}@${snap}"
    done

    if [ $FORCE_FULL_SEND -eq 1 ]; then
        local common_snapshot="null"
    else
        if [[ " ${tgt_snaps[*]} " == *" ${latest_snap} "* ]]; then
            if validate_snapshot "$src_dataset" "$tgt_dataset" "$latest_snap" "$remote_user" "$remote_host"; then
                # A-S2/A-W2 (audit 2026-12-04): under -r the root having the
                # newest snapshot says nothing about the descendants. A run
                # whose child did not land failed at validate_subtree after
                # the transfer; the next run found the root up to date and
                # skipped here with rc=0, and the alarm went out. Prove the
                # tree before calling it "already there".
                if [ $RECURSIVE -eq 1 ] && ! validate_subtree "$src_dataset" "$tgt_dataset" "$latest_snap" "$remote_user" "$remote_host"; then
                    log 0 "Not skipping: '${tgt_dataset}@${latest_snap}' is already on the target, but part of the tree is not -- an earlier transfer left a descendant behind. Reporting FAILED until the tree is complete."
                    release_inflight "$tgt_dataset" "$src_dataset" "$remote_user" "$remote_host" || return 1
                    return 1
                fi
                log 1 "Snapshot already exists in target - skipping"
                release_inflight "$tgt_dataset" "$src_dataset" "$remote_user" "$remote_host" || return 1
                return 0
            else
                if [ "$USE_EXISTING_SNAPSHOT" -eq 1 ] && [ $RECURSIVE -ne 1 ]; then
                    # #S1 round 3: the newest source name is on the target under another GUID
                    # (a rotated name). Under -e that is an old copy to rename, not a reason
                    # for a full pull: find the base as usual; s1_rename_collisions decides.
                    log 1 "'${tgt_dataset}@${latest_snap}' is another snapshot under the newest source name -- looking for the common base"
                    local common_snapshot
                    common_snapshot=$(find_common_snapshot "$src_dataset" "$tgt_dataset" "$remote_user" "$remote_host") || {
                        log 0 "The snapshots of '$src_dataset' and '$tgt_dataset' could not be compared -- NO transfer for this dataset (a failure, not a first copy)."
                        abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
                        return 1
                    }
                else
                    log 1 "Snapshot exists but timestamps differ - forcing full pull"
                    local common_snapshot="null"
                fi
            fi
        else
            local common_snapshot
            # REV-186 round 3: a target that cannot be asked is no base and no first copy.
            common_snapshot=$(find_common_snapshot "$src_dataset" "$tgt_dataset" "$remote_user" "$remote_host") || {
                log 0 "The snapshots of '$src_dataset' and '$tgt_dataset' could not be compared -- NO transfer for this dataset (a failure, not a first copy)."
                return 1
            }
        fi
    fi

    local send_cmd
    local recursive_send_flag=""
    [ $RECURSIVE -eq 1 ] && recursive_send_flag="-R"

    # -w rides along on every send path below EXCEPT the resume path above:
    # `zfs send -t <token>` already encodes rawness in the token, and passing -w
    # on top of it does not just error, it aborts (SIGABRT / rc=134,
    # "internal error: Invalid argument" on zfs-2.1.9). Verified, not assumed.
    #
    # send_cmd is interpolated into the remote ssh command string (and only
    # word-split locally), so an empty flag var collapses harmlessly either way --
    # same reason recursive_send_flag can be empty.
    local raw_send_flag=""
    [ $RAW_SEND -eq 1 ] && raw_send_flag="-w"

    # Mirrors snapsend.sh, with the sides swapped: here the SOURCE is remote and
    # the TARGET pool is local, so the arguments are the other way round. Getting
    # them backwards would ask the wrong machine about its pool and show up only
    # as an unexplained fallback to plain sends.
    local comp_send_flag
    comp_send_flag=$(compressed_send_flag "$src_dataset" "$tgt_dataset" ""                         "${remote_host:+${remote_user}@${remote_host}}")
    [ -n "$comp_send_flag" ] && log 3 "Compressed send: using zfs send -c"

    local bookmark_base="" _bm_shadow=0
    if [[ "$common_snapshot" == "null" ]] && [ $RECURSIVE -ne 1 ]; then
        # No common snapshot survives on either end -- before giving up to a
        # FULL pull, check for a bookmark left by a prior run (see
        # lib-zfs-snap.sh). Target is always local in snapget.sh, so the head
        # GUID lookup gets no remote args; the source (where bookmarks live)
        # may be remote, mirrored the same way find_common_snapshot already is.
        local tgt_head_guid=""
        if [ ${#tgt_snaps[@]} -gt 0 ]; then
            tgt_head_guid=$(get_snapshot_guid "$tgt_dataset" "${tgt_snaps[-1]}")
        fi
        bookmark_base=$(find_bookmark_base "$src_dataset" "$tgt_head_guid" "$remote_user" "$remote_host")
    elif [[ "$common_snapshot" != "null" ]] && [ $RECURSIVE -ne 1 ] \
         && [ ${#tgt_snaps[@]} -gt 0 ] && [ "${tgt_snaps[-1]}" != "$common_snapshot" ]; then
        # A BOOKMARK NEWER THAN THE COMMON SNAPSHOT WINS (2026-11-11).
        #
        # The target's newest snapshot is not the common one: the source no
        # longer has it, but an OLDER snapshot survives on both ends. The
        # bookmark used to be looked for only when no common snapshot existed
        # at all, so that older one became the base and the landing below
        # discarded every newer snapshot on the target with recv -F. Measured
        # twice that day: a copy lost two hourlies the source's retention had
        # pruned during a collector outage (pve9, a daily survived), and a
        # replica disk in keep mode lost its newest version (CT 990, a foreign
        # snapshot was common) -- while a bookmark on the source carried the
        # GUID of exactly that target head. If it does, the increment starts
        # there and nothing on the target is discarded. A source rolled back
        # with `zfs rollback -r` has no such bookmark: that destroys the
        # bookmarks newer than the rollback point, so the D3 landing below
        # still follows a source that went backwards.
        local tgt_head_guid
        tgt_head_guid=$(get_snapshot_guid "$tgt_dataset" "${tgt_snaps[-1]}")
        bookmark_base=$(bookmark_beats_common "$src_dataset" "$common_snapshot" "$tgt_head_guid" "$remote_user" "$remote_host")
        if [ -n "$bookmark_base" ]; then
            _bm_shadow=1
            log 1 "The target's newest snapshot @${tgt_snaps[-1]} is gone from the source, but bookmark $bookmark_base still marks it -- continuing from the bookmark, not from the older common snapshot @${common_snapshot} (that would discard the target's newer snapshot(s))"
            common_snapshot="null"
        fi
    fi

    # REV-20260802-033 slice 8 / U7: -F used to be unconditional below,
    # regardless of whether this run created "$tgt_dataset" or found it
    # already there. Fine for continuing this tool's OWN copy -- nothing
    # else ever writes into a path this pull created -- but sync mode
    # addresses the source's own path directly, so "already there" can mean
    # a pre-existing, independently-live dataset. Skipped entirely when
    # FORCE_FULL_SEND is already 1: that branch already destroyed and
    # recreated the target above, an explicit human decision (-f), and -F on
    # a freshly emptied target is a no-op.
    local recv_force_flag="-F"
    if [ $FORCE_FULL_SEND -ne 1 ] && target_exists "$tgt_dataset"; then
        # Remote source only (2026-10-20). The guard reads the guest from the
        # target's NAME, which is right where the target is the source's own
        # path on this host (sync) -- but a LOCAL source's target is a copy
        # nested under the target base, never the disk the guest runs on (that
        # is the source itself, and src == tgt is refused above). Measured on
        # pve10: a local copy of running CT 950 was refused here as "the disk
        # of guest 950" -- every local copy of a running guest would be.
        # U60 (owner's GUI campaign, pve10 2026-10-21): the same holds for a REMOTE source
        # whose target is nested under a base (backup: hdd/backups/<host>/<path>): that
        # target is a copy, never the disk a guest of THIS host runs on. pve10 refused
        # hdd/backups/192.168.28.99/hdd/lab/subvol-901-disk-0 because CT 901 happens to
        # exist on pve10 and the delegated account could not ask its state. The guard
        # stays where it is meant: the target IS the source's own path (sync / lustro).
        if [ -n "$remote_host" ] && [ "$tgt_dataset" = "$src_dataset" ] && guest_disk_is_live "$tgt_dataset"; then
            abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
            return 1
        fi
        # REV-20260804-037/038 campaign: found live -- target_exists() alone
        # was treated as "has history that -F might silently roll back", but
        # the non-raw path above ALWAYS pre-creates $tgt_dataset (canmount=
        # noauto, empty, zero snapshots) specifically so a non-root receive
        # has somewhere to write into. That pre-created leaf made
        # target_exists() true on every first-ever seed, which then found no
        # recv_base (nothing to be common WITH yet) and refused outright --
        # the tool's own preparation step defeating its next one.
        #
        # `-F` stays SET here (recv_force_flag keeps its "-F" default from
        # above), not cleared: `zfs receive` itself refuses to write a new
        # filesystem stream into an already-existing destination without
        # -F, even one that is completely empty -- confirmed live ("cannot
        # receive new filesystem stream: ... exists / must specify -F to
        # overwrite it") clearing it produced exactly that error. The
        # distinction this whole gate exists for is not "-F yes or no", it
        # is "is -F safe here" -- and with zero snapshots there is nothing
        # for -F to roll back, so it is. A target WITH actual snapshots
        # still needs the recv_base/written@ reasoning below; guest_disk_is_live
        # above already covers the other danger this guard exists for (a
        # live, unsnapshotted guest disk occupying the same path in sync
        # mode) regardless of snapshot count.
        if [ ${#tgt_snaps[@]} -eq 0 ]; then
            :
        else
            # The snapshot this receive would resume from: the common one if a
            # real name/GUID match was found, else the target's own current head
            # if a bookmark rescued the incremental (same snapshot the bookmark
            # search matched by GUID) -- either way, the point after which
            # anything written to the target is about to be silently rolled back
            # by -F.
            local recv_base=""
            if [[ "$common_snapshot" != "null" ]]; then
                # REV-20260804-037/038 campaign: found live -- find_common_snapshot
                # returns the SOURCE-side name (what `zfs send -i` needs), but a
                # name-mismatched GUID match (the target's snapshot was renamed
                # since the last sync -- exactly the case that fallback exists
                # for) means the TARGET has no snapshot by that name at all.
                # written@ below is a TARGET-side query, so querying
                # written@$common_snapshot against a name the target does not
                # have returned "-" (property not applicable), which is neither
                # "0" nor empty and so read as "diverged, refuse" every time.
                # If the name matches on the target directly, use it as before;
                # otherwise re-resolve the TARGET's own name for that same GUID.
                if printf '%s\n' "${tgt_snaps[@]}" | grep_q -Fx -- "$common_snapshot"; then
                    recv_base="$common_snapshot"
                else
                    local common_guid
                    common_guid=$(get_snapshot_guid "$src_dataset" "$common_snapshot" "$remote_user" "$remote_host")
                    if [ -n "$common_guid" ]; then
                        local tname
                        for tname in "${tgt_snaps[@]}"; do
                            [ "$(get_snapshot_guid "$tgt_dataset" "$tname")" = "$common_guid" ] && { recv_base="$tname"; break; }
                        done
                    fi
                fi
            elif [ -n "$bookmark_base" ] && [ ${#tgt_snaps[@]} -gt 0 ]; then
                recv_base="${tgt_snaps[-1]}"
            fi
            if [ -z "$recv_base" ]; then
                log 0 "Refusing: '$tgt_dataset' already exists and shares no common snapshot (by GUID) with '$src_dataset' -- a full resend needs '-f', which destroys and recreates the target. That is a decision for a human to make explicitly, not this run's default."
                abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
                return 1
            fi
            # REV-20260804-037/038 campaign: found live -- `zfs get` without
            # -p human-formats size properties ("0B", "1.5K"), but this
            # compares against the plain string "0". A genuinely undiverged
            # target ("0B") therefore never matched "0" and was refused
            # anyway -- the exact false-positive shape of the bug this whole
            # gate exists to avoid, just triggered by string formatting
            # instead of a real divergence. -p forces raw, parsable bytes.
            local written; written=$(zfs get -Hp -o value "written@${recv_base}" "$tgt_dataset" 2>/dev/null)
            # P-0 (owner, 2026-10-08, "odmrazam", variant D3): A BACKUP COPY
            # FOLLOWS ITS SOURCE. On a landing under a base (not sync, not -t)
            # whatever sits on the copy after the common snapshot -- a manual
            # snapshot, a write, snapshots of our own family the source no longer
            # has after an admin rolled it back -- is surplus, and the copy is
            # brought up to date over it, with -F, saying what was discarded.
            # The refusal below stays for sync and -t, where the path may hold
            # a live system. Stopping a backup over surplus, with a FULL resend
            # (-f) as the only way out, fills disks and blocks a collector for
            # days on large data -- the owner's reason for D3 over the
            # set-aside variant.
            # Moved = snapshots after the base (an empty one adds no bytes, so
            # written@ alone misses it) or bytes written after it.
            local p0_ahead; p0_ahead=$(snaps_after "$recv_base" "${tgt_snaps[@]}")
            if [ "${BACKUP_LANDING:-0}" -eq 1 ] && { [ -n "$p0_ahead" ] || { [ -n "$written" ] && [ "$written" != "0" ]; }; }; then
                # A mirror reaches here only when guest_disk_is_live (above) let
                # it through: the path is no running guest's disk.
                local p0_what="Backup copy"
                [ "$MIRROR" -eq 1 ] && p0_what="Mirror copy (no running guest on that path)"
                # shellcheck disable=SC2086
                if only_replica_snaps "$written" $p0_ahead; then
                    log 2 "$p0_what '$tgt_dataset' follows its source -- discarding only a replica's own snapshot(s):$(printf ' %s' $p0_ahead) (zfs recv -F; the replica continues from its bookmark)"
                else
                    log 0 "$p0_what '$tgt_dataset' follows its source -- discarding $(divergence_summary "$recv_base" "$written" "${tgt_snaps[@]}") (zfs recv -F)"
                fi
            elif [ "$written" != "0" ]; then
                if [ -z "$written" ]; then
                    log 0 "Refusing: could not determine how much '$tgt_dataset' has diverged from '@${recv_base}' (written@ query failed) -- not assuming it is safe for -F to roll back."
                elif [ "${#tgt_snaps[@]}" -gt 0 ] && [ "${tgt_snaps[-1]}" != "$recv_base" ]; then
                    # THE COPY IS AHEAD, AND NOTHING WROTE TO IT.
                    #
                    # `written@<common>` counts everything after the common
                    # point, and a SNAPSHOT taken after it counts the same as a
                    # rogue writer. The two have opposite causes and opposite
                    # remedies, and until this branch existed both got the
                    # sentence below -- which sends the operator hunting for a
                    # live guest that is not there.
                    #
                    # Measured on the lab, 2026-08-27: after a restore rolled
                    # the SOURCE back to an earlier point, this copy still held
                    # the snapshot of the damaged period. The dataset's own
                    # `written` was 0 -- its filesystem was byte-identical to
                    # its newest snapshot -- while `written@common` was 14.5K.
                    # Nothing had written to it. The source had gone backwards.
                    #
                    # Discriminated from data already in hand: if the common
                    # point is not the target's LAST snapshot, the excess is
                    # snapshots, not writes. Naming them matters because they
                    # are what -f destroys, and after a restore they are the
                    # only remaining copy of the period that was rolled away.
                    local _ahead="" _n=0 _t _seen=0
                    for _t in "${tgt_snaps[@]}"; do
                        if [ "$_seen" -eq 1 ]; then _ahead="$_ahead$_t "; _n=$((_n+1)); fi
                        [ "$_t" = "$recv_base" ] && _seen=1
                    done
                    log 0 "Refusing: '$tgt_dataset' holds $_n snapshot(s) NEWER than the common snapshot '@${recv_base}', which the source no longer has: $_ahead-- so this pull cannot continue from that point without destroying them. Nothing wrote to this copy (its own written=0); the SOURCE went backwards, which is what a restore to an earlier point does. Those snapshots may be the only remaining copy of the period the source rolled away. One command clears it, and the account that owns this relationship can run it -- no root, and nothing re-sent: zfs rollback -r '${tgt_dataset}@${recv_base}'. That destroys those snapshots AND returns this copy's filesystem to the common point, which is what the next pull needs. Destroying the snapshots alone is NOT enough: the copy's live filesystem stays where they left it and the pull refuses again, on divergence instead of on snapshots. -f also clears it, by destroying and recreating the whole copy and re-sending every byte, and -f needs root. -F does NOT help here: it acts only on a name collision under a different GUID, which this is not. BEFORE YOU RUN IT: zfs rollback destroys BOOKMARKS on that dataset too, not just snapshots -- measured 2026-08-28, and it is the one way they die (zfs recv -F leaves them alone). A bookmark here is the anchor a replica onto removable media returns to; lose it and the next time that disk comes back it needs a full re-seed instead of an increment. Look first: zfs list -t bookmark -d 1 '${tgt_dataset}'."
                else
                    log 0 "Refusing: '$tgt_dataset' has $written written since the common snapshot '@${recv_base}' -- something wrote to this target after the point this pull would resume from, and -F would silently discard it. If this is a live guest disk or otherwise not exclusively owned by this pull, investigate. If the divergence IS expected and safe to lose, one command discards it and needs no root: zfs rollback -r '${tgt_dataset}@${recv_base}'. (-f also works, by destroying and recreating the whole copy and re-sending every byte, and it does need root.) BEFORE YOU RUN IT: zfs rollback destroys BOOKMARKS on that dataset too, not just snapshots -- measured 2026-08-28, and it is the one way they die (zfs recv -F leaves them alone). A bookmark here is the anchor a replica onto removable media returns to; lose it and the next time that disk comes back it needs a full re-seed instead of an increment. Look first: zfs list -t bookmark -d 1 '${tgt_dataset}'."
                fi
                abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
                return 1
            else
                recv_force_flag=""
            fi
        fi
    elif [ $FORCE_FULL_SEND -ne 1 ]; then
        # target does not exist yet: nothing to roll back, -F would be a
        # harmless no-op here -- dropped anyway so this run never carries a
        # flag it does not need.
        recv_force_flag=""
    fi

    # #D6c (2026-12-09): the completion line names what kind of stream this was and how
    # much it carried; a replica run's log said only "Transfer completed successfully", and
    # a 3 h dataset could not be told from a full re-copy (field, a rotating medium).
    local xfer_kind="full"
    if [[ "$common_snapshot" != "null" ]]; then
        log 1 "Found valid common snapshot: ${src_dataset}@${common_snapshot}"
        # -T: mirrors snapsend.sh exactly, source may be remote here so both
        # remote args are passed through (empty for a local source).
        if [ $SKIP_INTERMEDIATES -eq 0 ] && [ -n "$THRESHOLD_INTERVALS" ]; then
            if [ "$(auto_skip_intermediates "$src_dataset" "$MESSAGE" "$common_snapshot" "$THRESHOLD_INTERVALS" "$remote_user" "$remote_host")" = "yes" ]; then
                log 1 "Catch-up (-T $THRESHOLD_INTERVALS): more than $THRESHOLD_INTERVALS of this dataset's own snapshot intervals have elapsed since the common base -- pulling only the diff to newest"
                SKIP_INTERMEDIATES=1
            fi
        fi
        # -i (SKIP_INTERMEDIATES): the diff to newest only -- literal
        # `zfs send -i` in place of the default `-I`. Mirrors snapsend.sh
        # exactly -- see there for the live-verified -r/-R reasoning.
        local incr_flag="-I"
        [ $SKIP_INTERMEDIATES -eq 1 ] && incr_flag="-i"
        send_cmd="zfs send $raw_send_flag $comp_send_flag $recursive_send_flag $EXTRA_SEND_OPTS $incr_flag ${src_dataset}@${common_snapshot} $snapshot"
        xfer_kind="incremental from ${common_snapshot}"
    elif [ -n "$bookmark_base" ]; then
        [ "$_bm_shadow" -eq 1 ] || log 1 "No common snapshot, but a bookmark still anchors an incremental: $bookmark_base"
        # REV-20261112-195 F3: -T measures the bookmark-backed interval too, from
        # the bookmark's own creation time; over the threshold, the single diff.
        if [ $SKIP_INTERMEDIATES -eq 0 ] && [ -n "$THRESHOLD_INTERVALS" ] \
           && [ "$(auto_skip_intermediates "$src_dataset" "$MESSAGE" "$bookmark_base" "$THRESHOLD_INTERVALS" "$remote_user" "$remote_host")" = "yes" ]; then
            log 1 "Catch-up (-T $THRESHOLD_INTERVALS): more than $THRESHOLD_INTERVALS of this dataset's own snapshot intervals have elapsed since bookmark $bookmark_base -- sending only the diff to newest"
            SKIP_INTERMEDIATES=1
        fi
        [ $SKIP_INTERMEDIATES -eq 1 ] && log 2 "-i: a single diff from the bookmark, none of the snapshots in between"
        send_cmd="zfs send $raw_send_flag $comp_send_flag $EXTRA_SEND_OPTS -i $bookmark_base $snapshot"
        xfer_kind="incremental from bookmark ${bookmark_base#*#}"
    else
        if [ $FULL_HISTORY_SEND -eq 1 ]; then
            log 1 "Performing full history pull"
            send_cmd="zfs send $raw_send_flag $comp_send_flag $recursive_send_flag $EXTRA_SEND_OPTS -R $snapshot"
            xfer_kind="full with history"
        else
            log 1 "Performing standard full pull"
            send_cmd="zfs send $raw_send_flag $comp_send_flag $recursive_send_flag $EXTRA_SEND_OPTS $snapshot"
        fi
        [ $SKIP_INTERMEDIATES -eq 1 ] && log 2 "-i requested but there is no common snapshot to diff against -- nothing to skip"
    fi

    # -s makes ZFS SAVE partial receive state on interruption (and expose a
    # receive_resume_token) instead of rolling it back -- this is the
    # precondition for the resumable-transfer logic above to ever fire.
    # $recv_force_flag (computed above) is "-F" only when continuing this
    # pull's own prior work on an unwritten target, or after an explicit -f.
    local recv_flags="$recv_force_flag -s"
    [ $UNMOUNT -eq 1 ] && recv_flags="$recv_flags -u"
    [ -n "$RECV_EXCLUDE_FLAGS" ] && recv_flags="$recv_flags$RECV_EXCLUDE_FLAGS"
    local recv_cmd="zfs recv $recv_flags $tgt_dataset"

    log 4 "RAW REMOTE ZFS SEND COMMAND: $send_cmd"
    log 4 "RAW LOCAL ZFS RECV COMMAND: $recv_cmd"

    # #S1 round 3: the stream is final here (base, -I/-i after -T auto, bookmark bridge);
    # rename the old target snapshots whose names it will carry. See s1_rename_collisions.
    if [ "$USE_EXISTING_SNAPSHOT" -eq 1 ] && [ $FORCE_FULL_SEND -ne 1 ] && [ $RECURSIVE -ne 1 ] \
       && [ ${#tgt_snaps[@]} -gt 0 ]; then
        local _s1_b="" _s1_f=""
        if [[ "$common_snapshot" != "null" ]]; then
            _s1_b=$(get_snapshot_guid "$src_dataset" "$common_snapshot" "$remote_user" "$remote_host") || _s1_b=""
            _s1_f="after:$_s1_b"; [ $SKIP_INTERMEDIATES -eq 1 ] && _s1_f="="
        elif [ -n "$bookmark_base" ]; then
            _s1_b=${tgt_head_guid:-}; _s1_f="="
            if [ $SKIP_INTERMEDIATES -eq 0 ]; then
                local _s1_br
                _s1_br=$(bookmark_bridge_snap "$src_dataset" "$bookmark_base" "$latest_snap" "$remote_user" "$remote_host") || _s1_br=""
                [ -n "$_s1_br" ] && _s1_f="from:$_s1_br"
            fi
        fi
        if [ -n "$_s1_f" ]; then
            s1_rename_collisions "$src_dataset" "$tgt_dataset" "$remote_user" "$remote_host" "$_s1_b" "$_s1_f" "$latest_snap" || {
                abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"; return 1; }
            tgt_snaps=($(get_sorted_snapshots "$tgt_dataset")) || {
                abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"; return 1; }
        fi
    fi

    # THE FIRST COPY OF A MIRROR STARTS AT THE NEWEST SNAPSHOT (#46/#47, 2026-11-27).
    #
    # From 2026-11-07 the first copy of -e -M sent the OLDEST eligible snapshot in
    # full and then -I up to the newest, so the medium carried the collector's
    # whole history. The oldest is exactly the snapshot retention destroys next,
    # and a full send of a large dataset to a USB disk takes days: on pve0 the
    # source's pvesr `recv -F` could not destroy it (busy), renamed it to
    # @recv-<pid>-N and failed every run from then on; our own delsnaps failed rc 1
    # on it the same way (lab pve9b). The newest lives longest and is held
    # in-flight, so the first copy is the plain full send of the newest above;
    # the history on the medium starts at the first copy and grows forward.

    # A BOOKMARK INCREMENT CARRIES THE SNAPSHOTS IN BETWEEN TOO (2026-11-11).
    # `-I` cannot start at a bookmark, so the bookmark path above sends one
    # -i diff, and every snapshot the source made after the bookmark was
    # skipped. Two steps instead: -i from the bookmark to the oldest snapshot
    # after it (bookmark_bridge_snap), then the ordinary -I from there, which
    # the -E step plan below may still split. -i (history = newest) keeps the
    # single diff. A failure between the steps leaves the bridge on the target
    # as the next run's common snapshot.
    if [[ "$common_snapshot" == "null" ]] && [ -n "$bookmark_base" ] && [ "$SKIP_INTERMEDIATES" -eq 0 ]; then
        local _bridge
        if _bridge=$(bookmark_bridge_snap "$src_dataset" "$bookmark_base" "$latest_snap" "$remote_user" "$remote_host"); then
            if [ -n "$_bridge" ]; then
                log 1 "Bookmark increment in two steps: $bookmark_base -> @${_bridge}, then every snapshot up to @${latest_snap} (-I cannot start at a bookmark)"
                transfer_data "zfs send $raw_send_flag $comp_send_flag $EXTRA_SEND_OPTS -i $bookmark_base ${src_dataset}@${_bridge}" "$recv_cmd" "$remote_host" "$remote_user" || {
                    log 0 "Transfer failed (bookmark step $bookmark_base -> @${_bridge})"
                    abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
                    return 1
                }
                common_snapshot="$_bridge"
                send_cmd="zfs send $raw_send_flag $comp_send_flag $EXTRA_SEND_OPTS -I ${src_dataset}@${_bridge} $snapshot"
            fi
        else
            # REV-20261112-195 F2: unknown is not "none in between". A single
            # diff would move the bookmark past those snapshots for good.
            log 0 "Refusing: could not tell which snapshots lie between bookmark $bookmark_base and @${latest_snap} -- a single diff would skip them for good (the next run starts after @${latest_snap}). Nothing was sent; the next run tries again."
            abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
            return 1
        fi
    fi

    # -E AND A FIRST FULL -R STREAM (REV-20261107-191, round 4). Under atomic -r
    # (and under -H) the first copy is `zfs send -R root@latest`, which carries
    # every snapshot before @latest in the root AND in every descendant -- a
    # child-only __replicate_ included. The stream may only name a root snapshot
    # with no excluded snapshot at or before it in the subtree
    # (exclusion_full_base); the step plan below then carries the rest. No such
    # snapshot: refuse before any transfer -- never a stream that breaks -E.
    if [[ "$common_snapshot" == "null" ]] && [ -z "$bookmark_base" ] \
       && [ ${#EXCLUDE_SNAPS[@]} -gt 0 ] && [ ${#src_all[@]} -gt 0 ] \
       && { [ "$RECURSIVE" -eq 1 ] || [ "$FULL_HISTORY_SEND" -eq 1 ]; }; then
        # Round 5: the stream was -R (-H included), so every follow-up step is -R
        # too -- a root-only -I would leave the descendants at the base.
        local _base _brc _rflag="$recursive_send_flag"
        [ "$FULL_HISTORY_SEND" -eq 1 ] && _rflag="-R"
        _base=$(exclusion_full_base "$src_dataset" "$latest_snap" "$remote_user" "$remote_host"); _brc=$?
        if [ $_brc -ne 0 ]; then
            if [ $_brc -eq 1 ]; then
                log 0 "Could not list the snapshots under '$src_dataset' to place the -E exclusions -- not sending, rather than carrying an excluded snapshot"
            else
                log 0 "-E: the first copy is one -R stream, which carries every snapshot before the one it names, in '$src_dataset' and every descendant. Every eligible snapshot of '$src_dataset' has an excluded one at or before it there, so any such stream would carry it. Not sending. Remove the excluded snapshots older than the oldest eligible one, or send without -r/-H (-R flat steps each dataset on its own)."
            fi
            abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
            return 1
        fi
        if [ "$_base" != "$latest_snap" ]; then
            log 1 "-E: first full stream from @${_base} (no excluded snapshot at or before it), then steps to @${latest_snap}"
            transfer_data "${send_cmd% "$snapshot"} ${src_dataset}@${_base}" "$recv_cmd" "$remote_host" "$remote_user" || {
                log 0 "Transfer failed (first copy, @${_base})"
                abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
                return 1
            }
            common_snapshot="$_base"
            send_cmd="zfs send $raw_send_flag $comp_send_flag $_rflag $EXTRA_SEND_OPTS -I ${src_dataset}@${_base} $snapshot"
        fi
    fi

    # -E AND -I (REV-20261107-191). `zfs send -I a b` carries EVERY snapshot
    # between a and b; filtering the list only chose the two ends, so an
    # excluded family (pvesr's __replicate_) inside the interval still reached
    # the target -- on the first copy of a mirror and on every later run alike.
    # When an excluded snapshot lies inside the interval, the same send is made
    # as a chain of -i steps through the snapshots that are NOT excluded (other
    # families included, exactly what -I would have carried minus the excluded
    # ones). No excluded snapshot inside: the single -I stream stays. A failed
    # step leaves the last good one on the target as the next run's common
    # snapshot. src_all is filled only under -e; without -e, -E has no effect.
    local _iend=" -I ${src_dataset}@${common_snapshot} $snapshot"
    if [ ${#EXCLUDE_SNAPS[@]} -gt 0 ] && [ ${#src_all[@]} -gt 0 ] \
       && [[ "$common_snapshot" != "null" ]] && [[ "$send_cmd" == *"$_iend" ]]; then
        # Round 3: the step ENDPOINTS are the root's own snapshots, and under -r
        # the descendants' excluded snapshots count too -- exclusion_step_plan
        # in lib-zfs-snap.sh. A clean step stays -I, a step over an excluded
        # snapshot is -i.
        local _pre="${send_cmd%"$_iend"}" _plan _steps=() _fl _sn
        # an -R step (atomic -r, or the -H first copy above) carries the descendants:
        # their excluded snapshots count too
        local _prec="$RECURSIVE"; [[ " $_pre " == *" -R "* ]] && _prec=1
        _plan=$(exclusion_step_plan "$src_dataset" "$common_snapshot" "$latest_snap" "$_prec" "$remote_user" "$remote_host") || {
            log 0 "Could not list the snapshots of '$src_dataset' to place the -E exclusions -- not sending, rather than carrying an excluded snapshot"
            abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
            return 1
        }
        if [ -n "$_plan" ]; then
            mapfile -t _steps <<< "$_plan"
            log 1 "-E: excluded snapshot(s) lie between @${common_snapshot} and @${latest_snap} -- -I would carry them; sending ${#_steps[@]} step(s) instead"
            local _prev="$common_snapshot" _i
            for ((_i = 0; _i < ${#_steps[@]} - 1; _i++)); do
                _fl="${_steps[_i]%% *}"; _sn="${_steps[_i]#* }"
                transfer_data "$_pre $_fl ${src_dataset}@${_prev} ${src_dataset}@${_sn}" "$recv_cmd" "$remote_host" "$remote_user" || {
                    log 0 "Transfer failed (step $_fl @${_prev} -> @${_sn})"
                    abort_held_snapshot "$snapshot" "$tgt_dataset" "$remote_user" "$remote_host"
                    return 1
                }
                _prev="$_sn"
            done
            _fl="${_steps[-1]%% *}"
            send_cmd="$_pre $_fl ${src_dataset}@${_prev} $snapshot"
        fi
    fi

    log 1 "Starting transfer..."
    transfer_data "$send_cmd" "$recv_cmd" "$remote_host" "$remote_user" || {
        log 0 "Transfer failed"
        # THE HINT USED TO REQUIRE -f, AND THE CAUSE DOES NOT.
        #
        # Any receive carrying -F does a forced rollback, and rolling back a
        # MOUNTED dataset unmounts it first -- which a delegated account cannot
        # do on Linux, with or without `zfs allow`. -f is only one of the ways
        # to arrive at -F: the ordinary reconcile path (-F) gets there too, and
        # so does resuming this pull's own prior work.
        #
        # Measured on the lab, 2026-08-27: reconciling a copy after a restore
        # failed with a bare "cannot unmount [...] permission denied / Transfer
        # failed" and no hint at all, because FORCE_FULL_SEND was 0. The
        # sibling dataset, which was not mounted, went through in the same run
        # -- so the output showed one success and one unexplained failure over
        # a difference the message never mentioned.
        if [ -n "$recv_force_flag" ]; then
            local _mnt; _mnt=$(zfs get -H -o value mounted "$tgt_dataset" 2>/dev/null)
            if [ "$_mnt" = "yes" ] && [ "$(id -u)" -ne 0 ]; then
                log 0 "Hint: this receive carries -F (a forced rollback) and '$tgt_dataset' is MOUNTED. Rolling back a mounted dataset unmounts it first, and on Linux a non-root user cannot unmount even with full 'zfs allow' delegation -- so this run could not have succeeded whatever else is true. A collector's copies are not meant to be mounted; that is what canmount=noauto is for. Unmount it once as root: zfs unmount '$tgt_dataset' -- then this pull goes through as the delegated account, with no further root involvement."
            elif [ "$(id -u)" -ne 0 ]; then
                # Lab L9: as root this hint cannot apply (and it was printed under an
                # unrelated "out of space").
                log 0 "Hint: this receive carries -F (a forced rollback), which needs to mount/unmount the (local) target. On Linux, non-root users cannot do that even with full 'zfs allow' delegation -- if this failed on a mount/unmount permission error, this run needed root."
            fi
        fi
        # Only keep the hold if it is actually still useful: a
        # receive_resume_token means the resume branch above will need this
        # exact source snapshot on a later run. Without one (e.g. zfs recv
        # refused outright, before writing anything -- "destination has
        # snapshots" and similar), nothing will ever come back to release it,
        # so release now instead of stranding it un-prunable forever. Target
        # is always local in snapget.sh.
        if [ -z "$(get_resume_token "$tgt_dataset" "" "")" ]; then
            release_inflight "$tgt_dataset" "$src_dataset" "$remote_user" "$remote_host" || return 1
        fi
        return 1
    }

    # PROVE IT LANDED (owner-directed 2026-08-22). Until now the ONLY evidence
    # a transfer worked was that the pipeline exited 0 -- which says the
    # processes did not crash, not that the data is on the target. Every live
    # campaign in this project has been verified by a human comparing GUIDs by
    # hand afterwards, precisely because the tool could not say it. A backup
    # tool whose success means "nothing threw an error" is the wrong instrument
    # for the one question it exists to answer.
    #
    # validate_snapshot is not new: it already compares ZFS's own identity for
    # a snapshot on both sides, and this file already trusts it to decide
    # whether an existing target snapshot is the same one. Reusing it here
    # rather than writing a second comparator keeps one definition of "the same
    # snapshot" -- two would drift, and this project has spent the day paying
    # for exactly that kind of duplication.
    #
    #
    # AND IT SITS HERE, BEFORE THE DURABLE YES. Caught in review: the first cut
    # of this check ran AFTER release_snapshot, clear_inflight_snap and
    # record_send_bookmark. So a failed verification returned 1 while the hold
    # protecting the snapshot was already gone, the in-flight marker was already
    # cleared, and the bookmark already pointed at a target nobody had
    # confirmed -- durable state saying "done" about a transfer the function was
    # in the middle of calling failed. The retry would then find its base
    # unprotected and prunable. A proof that runs after the thing it is meant to
    # gate is decoration.
    # Under -r this proves the ROOT landed; validate_subtree right below proves
    # every descendant did too. The boundary noted here until 2026-08-24 --
    # "the descendants rode the same stream and cannot have arrived
    # separately" -- was measured FALSE and is now checked, not assumed.
    # Under -R each dataset is its own job and each is proven on its own pass.
    if ! validate_snapshot "$src_dataset" "$tgt_dataset" "$latest_snap" "$remote_user" "$remote_host" "$sent_guid"; then
        progress_mark_verified "$tgt_dataset" verify_failed
        log 0 "VERIFY FAILED: ${tgt_dataset}@${latest_snap} is not on the target with the source's GUID -- the transfer reported success but the snapshot cannot be confirmed. Treating this dataset as FAILED rather than reporting a backup that may not exist."
        return 1
    fi
    # Under -r the descendants are NOT individually proven by the check above
    # -- and they cannot be assumed, see validate_subtree.
    if [ $RECURSIVE -eq 1 ] && ! validate_subtree "$src_dataset" "$tgt_dataset" "$latest_snap" "$remote_user" "$remote_host"; then
        progress_mark_verified "$tgt_dataset" verify_failed
        return 1
    fi
    log 2 "Verified: ${tgt_dataset}@${latest_snap} carries the source's GUID"
    progress_mark_verified "$tgt_dataset" verified

    # Transfer landed. The hold is released further down, AFTER the bookmark
    # (REV-20261128-B01 F1): released first, pvesr could destroy the snapshot
    # before the bookmark that anchors the next increment was made from it.

    # Under -w the leaf was created by recv, not by us, so it never got
    # canmount=noauto at create time. Reapply it now: it is what keeps the
    # target unmounted across future receives and makes non-root incremental
    # receive possible. Best-effort -- an encrypted target is already unmounted
    # (keystatus=unavailable), so failing here costs nothing immediate. Target
    # is always local in snapget.sh.
    if [ $leaf_by_recv -eq 1 ]; then
        zfs set canmount=$TARGET_CANMOUNT "$tgt_dataset" 2>/dev/null \
            || log 2 "Could not set canmount=$TARGET_CANMOUNT on $tgt_dataset (needs delegated 'canmount')"
    fi

    # Same as snapsend.sh: under -r the descendants come out of the recursive
    # stream carrying the SOURCE's canmount, so the no-mount default would stop
    # at the leaf. Whole received subtree, filesystems only, skipped under -U.
    if [ $RECURSIVE -eq 1 ] && [ "$TARGET_CANMOUNT" = "noauto" ]; then
        zfs list -H -o name -t filesystem -r "$tgt_dataset" 2>/dev/null | while IFS= read -r d; do
            zfs set canmount=noauto "$d" 2>/dev/null
        done || log 2 "Could not set canmount=noauto across $tgt_dataset (needs delegated 'canmount')"
    fi

    # Refresh the per-target bookmark to what was just sent, regardless of
    # which path got us here (common-base incremental, bookmark incremental,
    # or FULL) -- see record_send_bookmark in lib-zfs-snap.sh. Source may be
    # remote here.
    # Round 3 (W6 design 9): without a verified anchor the hold is kept (unanchored).
    local anchored=1
    if [ $RECURSIVE -ne 1 ] && ! record_send_bookmark "$src_dataset" "$latest_snap" "$tgt_dataset" "$remote_user" "$remote_host" "$IDENTIFIER" "$sent_guid"; then
        unanchored "$tgt_dataset" "$src_dataset" "$remote_user" "$remote_host" || anchored=0
    fi

    # Now this snapshot is no longer "in flight", safe to prune like any other.
    # REV-20261128-B01 F2: a hold not proved gone keeps its record (the next run
    # retries the release before its own hold) and this member reports failure.
    local held_left=0
    if [ $anchored -eq 1 ]; then
        release_inflight "$tgt_dataset" "$src_dataset" "$remote_user" "$remote_host" || held_left=1
    fi

    if [ "$SOURCE_KEEP" -gt 0 ]; then
        if [ $RECURSIVE -eq 1 ]; then
            log 1 "--source-keep: nothing pruned on '$src_dataset' under -r (one atomic stream, no per-dataset bookmark)"
        else
            prune_source_family "$src_dataset" "$latest_snap" "$tgt_dataset" "$remote_user" "$remote_host"
        fi
    fi

    if [ $held_left -eq 1 ]; then
        log 0 "The transfer landed and is verified, but the in-flight hold '$HOLD_TAG' on the source is not proved released -- reported as FAILED so it is seen; the next run retries the release"
        return 1
    fi
    [ $anchored -eq 1 ] || return 1
    local _xb="size not measured"
    case "${STATS_BYTES:-}" in ''|*[!0-9]*) ;; *) _xb="$(human_bytes "$STATS_BYTES")" ;; esac
    log 1 "Transfer completed successfully ($xfer_kind, $_xb)"
    return 0
}
###############################################################################
#END 4

###############################################################################
#BEGIN 5 [ENTRY POINT]
###############################################################################

###############################################################################
#BEGIN 5A [ARGUMENT PARSING]
###############################################################################
PAIR_LABEL=""
# --- long options (Stage 2.3) ------------------------------------------------
#
# getopts has no long options, so the only place to handle them is a pre-pass
# over "$@". It must be getopts-EQUIVALENT or it becomes the very bug REV-054
# fixed in the generator: walking flags without knowing which letters take an
# argument, so `-m --recursive=flat` -- a MESSAGE that happens to look like a
# flag -- gets rewritten as a declaration.
#
# Two rules it copies from getopts, deliberately:
#   * `--` ends option processing;
#   * the first non-option argument ends it too.
# Anything after either point is data and is passed through untouched.
#
# The letters that take an argument are read FROM THE OPTSTRING, not from a
# second list. A hand-kept list is a list that drifts, and a drift here is
# silent: it mis-parses one specific invocation and looks fine everywhere else.
#
# AND IT DRIFTED, for as long as -E existed. This string was a SECOND list --
# the one `getopts` actually parses with was a separate literal below, and when
# -E (the excluded snapshot family) was added there it was not added here. So
# the pre-pass did not know -E takes an argument, read the family NAME as the
# first non-option argument, and stopped processing options at it:
#
#   $ snapget.sh -E foo --recursive=flat u@h:tank/a tank/b
#   snapget.sh: illegal option -- -
#
# with `-X foo --recursive=flat` -- the same shape, a letter this string did
# carry -- parsing fine. Measured both ways, both engines, 2026-08-31.
#
# The fix is not "add E: here", which would leave two literals to keep in step
# for the next letter. `getopts` below consumes THIS variable, so there is one
# string and the drift is not expressible. Owner direction, 2026-08-31:
# "napraw silniki, masz zgode".
#
# The recursion long forms set the variables DIRECTLY and emit nothing, rather
# than being rewritten to -r/-R. If they emitted short flags, getopts would
# count a second declaration for the same one the user wrote, and the refusal
# would quote a spelling that never appeared on the command line.
OPTSTRING="m:ezZgNl:v:rRtniHj:uUfwVp:k:AT:o:x:c:b:FMX:SK:O:q:Q:L:E:s"

opt_takes_arg() {   # <letter>
    case "$OPTSTRING" in *"$1:"*) return 0 ;; *) return 1 ;; esac
}

# Does this short-option token take its value from the NEXT argv?
#
# Yes only when some letter in the cluster takes an argument AND nothing
# follows it inside the token. `-m` yes; `-em` yes (e takes none, m does, and
# the token ends); `-mfoo` no, foo IS the value; `-ez` no.
cluster_needs_next() {   # <token beginning with a single dash>
    local t="${1#-}" i c
    for (( i=0; i<${#t}; i++ )); do
        c="${t:i:1}"
        if opt_takes_arg "$c"; then
            [ $(( i + 1 )) -eq ${#t} ] && return 0
            return 1        # the remainder of the token is the value
        fi
    done
    return 1
}

translate_long_options() {
    local -a out=()
    local a mode last
    while [ $# -gt 0 ]; do
        a="$1"
        case "$a" in
            --)  out+=("$@"); break ;;
            --recursive=*)
                mode="${a#--recursive=}"
                case "$mode" in
                    atomic) RECURSIVE=1;    declare_recursion "$a" ;;
                    flat)   FLAT_RECURSE=1; declare_recursion "$a" ;;
                    # A full declaration, not the absence of one: it says "do
                    # not recurse", and a second declaration after it is still
                    # one too many. Emitting nothing here is what makes
                    # `--recursive=no -r` refuse instead of collapsing to -r
                    # (REV-20260807-060 A4, on my own first design).
                    no)     declare_recursion "$a" ;;
                    *) echo "Error: --recursive= takes atomic, flat or no (got '$mode')" >&2; exit 1 ;;
                esac
                shift ;;
            --recursive)
                echo "Error: --recursive needs a mode: --recursive=atomic|flat|no" >&2; exit 1 ;;
            --first-copy=*)
                FIRST_COPY="${a#--first-copy=}"
                case "$FIRST_COPY" in
                    newest|second-oldest) ;;
                    *) echo "Error: --first-copy= takes newest or second-oldest (got '$FIRST_COPY')" >&2; exit 1 ;;
                esac
                shift ;;
            --source-keep=*)
                SOURCE_KEEP="${a#--source-keep=}"
                case "$SOURCE_KEEP" in
                    ''|*[!0-9]*|0*) echo "Error: --source-keep= takes a whole number of at least 1 (got '${a#--source-keep=}')" >&2; exit 1 ;;
                esac
                shift ;;
            --*)
                echo "Error: unknown option $a" >&2; exit 1 ;;
            -?*)
                out+=("$a"); shift
                # Walk the cluster the way getopts does, left to right. The
                # FIRST letter that takes an argument consumes the rest of the
                # token as its value; if there is no rest, it consumes the NEXT
                # argv, which must then not be inspected as an option.
                #
                # REV-20260808-069 F1: this used to fire only when the token was
                # exactly two characters, so `-m --recursive=flat` was handled
                # and the legal clustered form `-em --recursive=flat` was not --
                # the message was read as a recursion declaration. "The last
                # letter of a two-character token" is not the getopts grammar,
                # it is one case of it.
                cluster_needs_next "$a" && [ $# -gt 0 ] && { out+=("$1"); shift; } ;;
            *)
                # First non-option argument: getopts stops here, so do we.
                out+=("$@"); break ;;
        esac
    done
    TRANSLATED_ARGS=("${out[@]+"${out[@]}"}")
}

# Assigned through a GLOBAL array, not printed and re-read. A process
# substitution would put the whole walk in a SUBSHELL, so RECURSIVE,
# FLAT_RECURSE and the declaration counter would be set in a child that then
# exits -- the same subshell trap that made the first run-suffix test pass
# against unchanged code. It also keeps arguments containing whitespace or
# newlines intact, with no delimiter to choose.
TRANSLATED_ARGS=()
if [ $# -gt 0 ]; then
    translate_long_options "$@"
    set -- "${TRANSLATED_ARGS[@]+"${TRANSLATED_ARGS[@]}"}"
fi

# $OPTSTRING, not a literal: this used to be the second copy, and the copies
# disagreed about -E and -t. See the comment above the assignment.
while getopts "$OPTSTRING" opt; do
    case $opt in
        e|t|M|f|F|z|Z|g|N|l|A|b|H|i|T|w|o|x|u|U|E) SO_TRANSFER_FLAGS+=("-$opt");;
    esac
    case $opt in
        s) SNAPSHOT_ONLY=1;;
        m) MESSAGE="$OPTARG";;
        j) IDENTIFIER="$OPTARG";;
        A) AUTOTUNE=1;;
        q) QUIESCE="$OPTARG";;
        Q) QUIESCE_DEADMAN="$OPTARG";;
        t) TARGET_EXACT=1;;
        e) USE_EXISTING_SNAPSHOT=1;;
        E) EXCLUDE_SNAPS+=("$OPTARG");;
        z) COMPRESSION=1; COMPRESSOR="zstd"; COMPRESSION_SET=1;;
        Z) COMPRESSION=1; COMPRESSOR="zstd"; COMPRESSION_SET=1;;
        g) COMPRESSION=1; COMPRESSOR="pigz"; COMPRESSION_SET=1;;
        N) NO_COMPRESS=1;;
        l) COMPRESSION_LEVEL="$OPTARG"; COMPRESSION_LEVEL_SET=1;;
        v) VERBOSE="$OPTARG";;
        r) RECURSIVE=1; declare_recursion -r;;
        R) FLAT_RECURSE=1; declare_recursion -R;;
        X) EXCLUDE_PATTERNS+=("$OPTARG");;
        S) SKIP_PARENT=1;;
        n) DRY_RUN=1;;
        H) FULL_HISTORY_SEND=1;;
        i) SKIP_INTERMEDIATES=1;;
        T) THRESHOLD_INTERVALS="$OPTARG";;
        u) UNMOUNT=1;;   # no-op since v2.49 (this is the default); kept so existing cron lines keep parsing
        U) UNMOUNT=0;;
        f) FORCE_FULL_SEND=1;;
        w) RAW_SEND=1;;
        p) PORT="$OPTARG";;
        k) KNOWN_HOSTS_FILE="$OPTARG";;
        o) EXTRA_SEND_OPTS="$OPTARG";;
        x) RECV_EXCLUDE_FLAGS="$RECV_EXCLUDE_FLAGS -x $OPTARG";;
        c) SSH_CIPHER="$OPTARG";;
        K) SSH_KEY="$OPTARG";;
        O) EXTRA_SSH_OPTS+=("$OPTARG");;
        b) BWLIMIT="$OPTARG";;
        F) RECONCILE=1;;
        M) MIRROR=1;;
        L) PAIR_LABEL="$OPTARG";;
        V) echo "$VERSION"; exit 0;;
        *)
            echo "Błąd: Nieznana opcja -$OPTARG" >&2
            echo "Dozwolone opcje: -m -e -z -Z -g -N -l -v -r -R -X -S -n -H -i -T -u -f -w -p -k -A -j -o -x -c -b -K -O -U -F -M -L -s -V" >&2
            exit 1
            ;;
    esac
done
shift $((OPTIND-1))

if [ $NO_COMPRESS -eq 1 ] && [ $COMPRESSION_SET -eq 1 ]; then
    echo "Error: -N (no compression) contradicts -z/-Z/-g (compress with...) -- pick one." >&2
    exit 1
fi

# Two different modes keep their own message: it is the mistake people actually
# make, and the useful answer is what the two modes MEAN, not how many were
# given.
# -M decides per dataset, from that dataset's own listing. Under -r one
# atomic stream covers a whole subtree whose children are never listed one by
# one here, so a mirror would either skip them silently or guess -- refused.
if [ $MIRROR -eq 1 ] && [ $RECURSIVE -eq 1 ]; then
    echo "Error: -M (mirror) is per dataset and is not available with -r (one atomic stream); use -R" >&2
    exit 1
fi
if [ $FLAT_RECURSE -eq 1 ] && [ $RECURSIVE -eq 1 ]; then
    echo "Error: -r and -R are mutually exclusive (-r = one atomic zfs recv -R stream, -R = independent per-dataset pulls)" >&2
    exit 1
fi
# W5 (2026-11-12): --source-keep prunes the job's OWN snapshots, which exist only when
# this run makes them (-m, no -e) and sends (no -s: nothing is sent, so the prune never runs).
if [ "$SOURCE_KEEP" -gt 0 ] && { [ $USE_EXISTING_SNAPSHOT -eq 1 ] || [ -z "$MESSAGE" ] || [ $SNAPSHOT_ONLY -eq 1 ]; }; then
    echo "Error: --source-keep needs -m and no -e and no -s: it prunes only the snapshots this job makes and sends" >&2
    exit 1
fi
# REV-20261112-197: and -i, so each run adds one snapshot to each medium. Safety does NOT
# rest on -i (round 2: earlier history or an -H seed can still put another medium's base on
# this target); it rests on the owner stamp, see prune_source_family.
if [ "$SOURCE_KEEP" -gt 0 ] && [ $SKIP_INTERMEDIATES -ne 1 ]; then
    echo "Error: --source-keep needs -i (one new snapshot per run on each medium)" >&2
    exit 1
fi
# #D11 round 2 (fresh-context check, 2026-12-12): --first-copy=second-oldest promises the
# history from the second-oldest to the newest. -i sends only the newest (what lies between
# never arrives, rc 0); -f destroys the target the first pass just filled and resends the
# newest alone. Refused rather than half-honoured.
if [ "$FIRST_COPY" = second-oldest ] && { [ $SKIP_INTERMEDIATES -eq 1 ] || [ $FORCE_FULL_SEND -eq 1 ]; }; then
    echo "Error: --first-copy=second-oldest carries the history from the second-oldest to the newest; it takes neither -i (newest only) nor -f (full resend)" >&2
    exit 1
fi
# W5 (2026-11-12): under a DECLARED -e the Proxmox-reserved families are never adopted.
# Added here, before the quiesce paths below switch USE_EXISTING_SNAPSHOT on for their
# own snapshots, so only the operator's -e gets it. An -m that itself names a reserved
# family (`-e -m __replicate_`) is the explicit opt-out for that family.
if [ $USE_EXISTING_SNAPSHOT -eq 1 ]; then
    for _rf in __replicate_ vzdump __migration__; do
        case "$MESSAGE" in "$_rf"*) continue ;; esac
        _have=0
        for _xp in ${EXCLUDE_SNAPS[@]+"${EXCLUDE_SNAPS[@]}"}; do [ "$_xp" = "$_rf" ] && _have=1; done
        [ $_have -eq 1 ] || EXCLUDE_SNAPS+=("$_rf")
    done
    unset _rf _have _xp
fi
# A repeat of the SAME mode is refused too. It is harmless today -- but the
# rule is about the declaration, not its effect, and once --recursive=<mode>
# exists a spelling that "collapses harmlessly" is exactly how
# `--recursive=no -r` would quietly become -r.
if [ $RECURSION_DECLS -gt 1 ]; then
    echo "Error: recursion declared more than once ($RECURSION_SPELLINGS). Exactly one declaration per invocation, even when they agree." >&2
    exit 1
fi

# Rejected rather than ignored -- mirrors snapsend.sh: a filter that silently
# does nothing is worse than one that refuses, because it looks like it worked.
if [ $FLAT_RECURSE -eq 0 ]; then
    if [ ${#EXCLUDE_PATTERNS[@]} -gt 0 ]; then
        echo "Error: -X needs -R. Under -r the subtree is one atomic stream with nowhere to filter; without recursion, just do not list the dataset." >&2
        exit 1
    fi
    if [ $SKIP_PARENT -eq 1 ]; then
        echo "Error: -S needs -R. There is no parent to skip unless -R is expanding one." >&2
        exit 1
    fi
fi

# grep exits 2 on a malformed pattern, 1 on "no match" -- empty input can only
# produce the latter, so >=2 is unambiguously a bad -X. Checked before any work.
for _pat in "${EXCLUDE_PATTERNS[@]}"; do
    printf '' | grep -E -- "$_pat" >/dev/null 2>&1
    if [ $? -ge 2 ]; then
        echo "Error: -X '$_pat' is not a valid extended regex (grep -E rejects it)." >&2
        exit 1
    fi
done

# -U has to reach the dataset, not just the recv flag: a target created with
# canmount=noauto stays unmounted no matter how it is received, so flipping only
# the recv side would have made -U look supported while doing nothing.
[ $UNMOUNT -eq 0 ] && TARGET_CANMOUNT="on"

# Validated here rather than left to mbuffer: a typo would otherwise surface as
# a dead pipeline mid-transfer, after the source snapshot has already been taken.
if [ -n "$BWLIMIT" ]; then
    if [[ ! "$BWLIMIT" =~ ^[0-9]+[bkKmMgG]?$ ]]; then
        echo "Error: -b '$BWLIMIT' -- expected an mbuffer rate: a plain number of BYTES per second, or one with a b/k/M/G suffix (e.g. 2M, 500k). Note BYTES, not bits: a 20 Mbps link is -b 2M." >&2
        exit 1
    fi
    BWLIMIT_FLAG=" -r $BWLIMIT"
fi

# Validated here for the same reason as -b. Mirrors snapsend.sh.
if [ -n "$THRESHOLD_INTERVALS" ]; then
    if [[ ! "$THRESHOLD_INTERVALS" =~ ^[1-9][0-9]*$ ]]; then
        echo "Error: -T '$THRESHOLD_INTERVALS' -- expected a positive integer: how many of a dataset's OWN snapshot intervals to tolerate before auto-switching that dataset to -i." >&2
        exit 1
    fi
fi

# Checked here, not left for ssh to report mid-transfer. Readable rather than
# just present: a world-readable key file makes ssh silently refuse it with
# "bad permissions", which an earlier check here would otherwise explain.
if [ -n "$SSH_KEY" ] && [ ! -r "$SSH_KEY" ]; then
    echo "Error: -K '$SSH_KEY' is not a readable file." >&2
    exit 1
fi

# Warned, not rejected -- see the identical block in snapsend.sh for the full
# reasoning. Under -e nothing is created here at all: the newest existing
# snapshot on the source is pulled in as-is, even one made by something else
# entirely, and that flexibility stays untouched.
if [ -z "$MESSAGE" ] && [ $USE_EXISTING_SNAPSHOT -ne 1 ]; then
    log 0 "WARNING: no -m given -- the new snapshot will be named with a bare timestamp, no prefix. No pattern-based delsnaps.sh retention job will ever match it, so it accumulates forever unless something specifically targets it."
fi

# `-q <mode>[,strict|,degrade]`. The same parser snapsend.sh uses, so a qualifier
# cannot come to mean two things depending on which direction a relationship
# runs; it prints its own message on `no,<qual>`, on a misspelled qualifier and
# on a repeated one. QUIESCE afterwards holds the BARE mode, which is what the
# remote script's own `case "$mode/$kind"` expects to receive over ssh.
quiesce_parse_mode "$QUIESCE" || exit 1
QUIESCE="$QUIESCE_MODE"
case "$QUIESCE_DEADMAN" in
    ''|*[!0-9]*) echo "Error: -Q '$QUIESCE_DEADMAN' -- expected a positive integer (seconds before the remote deadman thaws unconditionally)." >&2; exit 1 ;;
    *) [ "$QUIESCE_DEADMAN" -ge 10 ] || { echo "Error: -Q '$QUIESCE_DEADMAN' -- must be at least 10 seconds; a deadman shorter than the freeze itself would thaw mid-window." >&2; exit 1; } ;;
esac

[ $# -ge 1 ] || { echo "Użycie: $0 [opcje] REMOTE_DATASETS [LOCAL_BASE]" >&2; exit 1; }

# -s takes the source and nothing else (REV-20261016-148). Refused here, before
# -L, the lock, ssh, quiesce or any snapshot: a contradictory command must fail
# the same way whether or not its relationship happens to be paused.
if [ $SNAPSHOT_ONLY -eq 1 ]; then
    if [ $# -gt 1 ]; then
        echo "Error: -s (snapshot-only) takes exactly one argument, the source -- got a second one ('$2'). Nothing is written on this host, so there is no target to name." >&2
        exit 1
    fi
    if [ ${#SO_TRANSFER_FLAGS[@]} -gt 0 ]; then
        echo "Error: -s (snapshot-only) transfers nothing, so ${SO_TRANSFER_FLAGS[*]} cannot apply -- refused rather than ignored. -s keeps only -m -j -v -n -r -R -X -S -q -Q -L -p -k -K -O -c." >&2
        exit 1
    fi
fi

# REV-20260804-045 (logical pause): -L names the backup relationship this
# invocation belongs to (the zfs-backup.sh client). If that relationship is
# paused (pause-client wrote the marker), exit HERE -- before the lock, any
# snapshot, hold, ssh or stream work -- with exit 0 so cron stays quiet, and
# a stats status of its own so a paused run can never be read back as a
# fresh successful backup (same pattern as skipped_lock below). A run that
# OMITS -L is deliberately not gated: logical pause is an orchestration
# switch, not a security boundary, and this file does not pretend otherwise.
RELATIONSHIPS_DIR="${RELATIONSHIPS_DIR:-/var/lib/zfs-snapshot-all/relationships}"
if [ -n "$PAIR_LABEL" ]; then
    case "$PAIR_LABEL" in
        *[!A-Za-z0-9._-]*)
            echo "Error: -L '$PAIR_LABEL' -- a relationship label is letters, digits, dot, dash, underscore only." >&2
            exit 1 ;;
    esac
    if [ -f "$RELATIONSHIPS_DIR/$PAIR_LABEL/paused" ]; then
        log 0 "SKIPPED: relationship $PAIR_LABEL is paused (resume: zfs-backup.sh resume-client $PAIR_LABEL)"
        emit_stats "${1:-}" "${2:-}" "skipped_paused" "0"
        exit 0
    fi
fi
###############################################################################
#END 5A

# Resolve the compression level default now that the compressor and -l are both
# known: each tool keeps its OWN default (zstd 3, pigz 6) rather than sharing one
# number, because the scales are not comparable -- zstd 6 measured 4x slower than
# zstd 3 for 4% more ratio, so silently carrying pigz's 6 over to zstd would have
# made the new default look like a regression.
if [ "$COMPRESSOR" = "zstd" ] && [ $COMPRESSION_LEVEL_SET -eq 0 ]; then
    COMPRESSION_LEVEL=3
fi

# Built once, used by both pipeline branches. -T0 lets zstd use every core (pigz
# is already multi-threaded by default); -c forces stdout so neither tool can
# decide to write a file. COMPRESS_PIPE runs on the REMOTE source side here.
if [ "$COMPRESSOR" = "zstd" ]; then
    COMPRESS_PIPE="zstd -T0 -$COMPRESSION_LEVEL -c"
    DECOMPRESS_PIPE="zstd -d -c"
else
    COMPRESS_PIPE="pigz -$COMPRESSION_LEVEL"
    DECOMPRESS_PIPE="pigz -d"
fi

# Reported where the compressor is CHOSEN, not where it is used. COMPRESS_PIPE
# is invariant across datasets, so this belongs here rather than once per
# transfer -- and it keeps the flag-to-compressor mapping observable even for a
# local run, which no longer reaches the compressed pipeline at all.
[ $COMPRESSION -eq 1 ] && log 3 "COMPRESSOR: $COMPRESS_PIPE"

if [ $COMPRESSION -eq 1 ] && ! command -v "$COMPRESSOR" >/dev/null; then
    log 0 "Compression requested but $COMPRESSOR is not installed."
    exit 1
fi
# Not under -s: no stream, so nothing to buffer (REV-20261016-148).
if [ $SNAPSHOT_ONLY -eq 0 ] && ! command -v mbuffer >/dev/null; then
    log 0 "Required command 'mbuffer' not found. Install mbuffer to proceed."
    exit 1
fi

command -v zfs >/dev/null || { echo "Error: zfs command not found." >&2; exit 1; }
command -v flock >/dev/null || { echo "Error: flock command not found." >&2; exit 1; }

# Built once, used by every ssh invocation below. Default (-k omitted) is
# StrictHostKeyChecking=accept-new: the FIRST connection to a given host trusts
# and records its key (same as "no" ever did), but every connection AFTER that
# is checked against what got recorded -- a host key that changes later (a
# swapped/MITM'd box, a reused IP pointing somewhere else) is refused instead of
# silently trusted again. Only opt into -k on a host where KNOWN_HOSTS_FILE has
# already been populated (e.g. ssh-keyscan) and the fingerprint verified out of
# band -- e.g. a backup host reaching across an untrusted network, unlike the
# trusted-LAN default use case here.
if [ -n "$KNOWN_HOSTS_FILE" ]; then
    SSH_OPTS=(-o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$KNOWN_HOSTS_FILE" -p "$PORT")
else
    SSH_OPTS=(-o StrictHostKeyChecking=accept-new -p "$PORT")
fi

# Fail fast instead of hanging forever. Without these there is NO timeout of any
# kind on the ssh side, and the worst case is not a broken backup -- it is a
# silent one: a VPN that stops passing packets without closing the connection
# leaves ssh waiting indefinitely, so the cron job never exits, never returns
# non-zero, and never fires notify-fail.sh. Every later run then hits the flock
# and skips, so backups stop while everything still looks healthy.
#
# ConnectTimeout covers a dead peer at connect time; ServerAlive* covers one that
# dies mid-transfer (4 x 15s = ~60s). Together they turn that hang into an
# ordinary failure -- which alerts AND leaves a resume token for the next run.
#
# These do NOT fire on a merely slow link: sshd answers keepalives at the
# protocol level regardless of what the payload is doing.
SSH_OPTS+=(-o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

# -c: request a specific cipher (e.g. a faster/weaker one on a CPU-bound link).
# Omitted by default -- let ssh/sshd negotiate. No-op on a local run, since
# SSH_OPTS is built either way but ssh is never actually invoked there.
[ -n "$SSH_CIPHER" ] && SSH_OPTS+=(-c "$SSH_CIPHER")

# -K/-O go at the FRONT of the option list, so nothing appended above (base
# StrictHostKeyChecking/UserKnownHostsFile/-p, -c) can out-rank them: OpenSSH
# keeps the FIRST value it sees for a given key. Anything appended BELOW this
# point (tune_ssh_enable's ControlMaster trio) is therefore also out-ranked,
# which is the intended precedence -- an explicit -O ControlMaster=no must win.
#
# This block used to sit much further down, next to tune_ssh_enable. That was
# fine while every remote call happened after it, but the -R expansion below
# reads the REMOTE source over ssh (v2.61 moved it to the source side), and it
# ran with an SSH_OPTS that had no -i in it yet. Symptom: "Permission denied
# (publickey)" followed by "Source dataset not found on remote host", with a
# perfectly good key passed in -K. Invisible whenever the running account's
# DEFAULT ssh identity happens to be authorized on the peer -- i.e. invisible
# to root on a trusted cluster, and to the remote suite, which authenticates
# with each account's own key rather than a dedicated one. Found 2026-07-29 by
# running a pairing-key job as a delegated account.
if [ -n "$SSH_KEY" ] || [ ${#EXTRA_SSH_OPTS[@]} -gt 0 ]; then
    declare -a _front_ssh_opts=()
    [ -n "$SSH_KEY" ] && _front_ssh_opts+=(-o IdentitiesOnly=yes -i "$SSH_KEY")
    for _o in "${EXTRA_SSH_OPTS[@]}"; do _front_ssh_opts+=(-o "$_o"); done
    SSH_OPTS=("${_front_ssh_opts[@]}" "${SSH_OPTS[@]}")
fi

###############################################################################
#BEGIN 5A2 [SINGLE-INSTANCE LOCK]
###############################################################################
# Prevent two invocations that target the SAME datasets+remote from racing to
# send/recv into the same target dataset (e.g. a manual run overlapping with a
# scheduled cron run). The lock is keyed on the operation target (datasets +
# remote), NOT just the script name, so unrelated jobs (different datasets) run
# concurrently instead of blocking each other. Options (-v, -z, ...) are
# deliberately excluded from the key, so a manual run and a cron run of the same
# target still serialize even if their option formatting differs (-v3 vs -v 3).
# -j/IDENTIFIER is the one deliberate exception: it exists precisely to let a
# second, independent job aimed at the same pair opt OUT of this serialization.
LOCK_KEY=$(printf '%s\0%s\0%s' "$1" "${2:-}" "$IDENTIFIER" | md5sum | cut -d' ' -f1)
# One suffix per RUN, not per dataset (Etap 2.1).
#
# create_snapshot() used to call date(1) itself, so a flat-recursive run over a
# subtree that crossed a second boundary produced DIFFERENT snapshot names for
# datasets belonging to the same run -- and a run that cannot be correlated
# cannot be restored as a coherent set. `atomic` was never affected (one
# `zfs snapshot -r` call) and neither was -q (which already computed one suffix
# before freezing); this closes the remaining case.
#
# Computed once here so there is exactly one definition. The quiesce path below
# consumes this same value rather than deriving its own.
#
# What this does NOT claim: a shared suffix proves a shared RUN, not a shared
# point in time. Under plain flat the snapshots are still taken one after
# another. Restore must report which of the three guarantees applies.
RUN_SUFFIX="$(date '+%Y-%m-%d_%H-%M-%S')"
# The prefix this run WRITES, which is not always the family it MATCHES -- see
# the identical note in snapsend.sh. They differ only for a degraded quiesce.
SNAP_MESSAGE="$MESSAGE"
LOCKDIR="${LOCKDIR:-$ZFS_SNAP_DEFAULT_LOCKDIR}"
[ -d "$LOCKDIR" ] && [ -w "$LOCKDIR" ] || { echo "Error: LOCKDIR '$LOCKDIR' is not a writable directory (create it or point LOCKDIR at one, e.g. LOCKDIR=~/run for a non-root run)." >&2; exit 1; }
LOCKFILE="$LOCKDIR/$(basename "$0").${LOCK_KEY}.lock"
exec 200>"$LOCKFILE"
if ! flock -n 200; then
    log 0 "Another instance targeting the same datasets is already running (lock: $LOCKFILE) - skipping this run"
    emit_stats "$1" "${2:-}" "skipped_lock" "0"
    # 75 (EX_TEMPFAIL), not 0 (owner, 2026-10-06: "report it as a warning").
    # A skipped run copied NOTHING, and exit 0 told every caller it had: the
    # cron envelope stayed silent and a seed reported success. Measured on
    # pve10 2026-09-22..25: pve9b's daily pull lost the lock to the hourly one
    # three nights running (23-25.09), rc=0, and only the staleness monitor noticed (71 h).
    # zfs-job.sh turns 75 into a WARNING (notify-warn.sh), not a failure mail;
    # every other caller already reads nonzero as "not done", which is true.
    exit 75
fi
###############################################################################
#END 5A2

###############################################################################
#BEGIN 5B [MAIN LOGIC]
###############################################################################
# Flipped in v2.61: the READ side (remote) is always given literally, the
# WRITE side (local) gets the optional base. See the header doc above.
RAW_DATASETS=$1
LOCAL_BASE=${2:-}
IFS=',' read -ra RAW_DATASETS <<< "$RAW_DATASETS"

REMOTE_USER="root"
REMOTE_HOST=""
declare -a DATASETS=()
_first_item=1
for _item in "${RAW_DATASETS[@]}"; do
    _item_user="root"
    _item_host=""
    _item_path="$_item"
    if [[ "$_item" == *":"* ]]; then
        IFS=':' read -r _host_part _item_path <<< "$_item"
        if [[ "$_host_part" == *"@"* ]]; then
            IFS='@' read -r _item_user _item_host <<< "$_host_part"
        else
            _item_host="$_host_part"
        fi
    fi
    # A bare entry with no ':' at all (no host) is a LOCAL source -- no ssh,
    # used for local-to-local relocation/testing. Every entry must agree on
    # the same [user@]host: one ssh connection per run, and a silent partial
    # read from the wrong host is worse than refusing outright.
    if [ $_first_item -eq 1 ]; then
        REMOTE_USER="$_item_user"
        REMOTE_HOST="$_item_host"
        _first_item=0
    elif [ "$_item_host" != "$REMOTE_HOST" ] || [ "$_item_user" != "$REMOTE_USER" ]; then
        log 0 "All comma-separated REMOTE_DATASETS entries must share the same [user@]host -- got '${REMOTE_USER}@${REMOTE_HOST}' and '${_item_user}@${_item_host}'"
        exit 1
    fi
    DATASETS+=("$_item_path")
done

# LOCAL_BASE is always a plain local path, never a host. A leftover ':' or
# '@' here is almost certainly muscle memory from the pre-v2.61 argument
# order, where this position used to carry the remote host -- refuse instead
# of silently misreading it as a very strange literal local dataset name.
if [[ "$LOCAL_BASE" == *":"* ]] || [[ "$LOCAL_BASE" == *"@"* ]]; then
    log 0 "Second argument must be a plain local path, no host -- remote source(s) go in the FIRST argument as [user@]host:dataset now (v2.61+). Got: $LOCAL_BASE"
    exit 1
fi
LOCAL_BASE=$(echo "$LOCAL_BASE" | sed -E 's:^/+::; s:/+$::')   # A-W4: -E, in basic sed '+' is a literal

if [ $FLAT_RECURSE -eq 1 ]; then
    declare -a EXPANDED_DATASETS=()
    for ds in "${DATASETS[@]}"; do
        if [ -n "$REMOTE_HOST" ]; then
            # Both halves of this must tell a connection failure apart from a
            # real answer, and for opposite reasons. The probe used to report
            # ANY ssh failure as "Source dataset not found on remote host" --
            # verified live on 2026-07-29 with a wrong host key in a -k file:
            # ssh said "Host key verification failed" and this line still
            # blamed the dataset. The listing was worse in a quieter way: its
            # exit status was discarded entirely, so an unreachable host became
            # an empty child list, i.e. a silently narrowed set of datasets to
            # pull. See lib-zfs-snap.sh's SSH FAILURE DISCRIMINATION block.
            probe_dataset "$ds" "$REMOTE_USER" "$REMOTE_HOST" "source dataset"
            case $? in
                1) log 0 "Source dataset not found on remote host: $ds"; exit 1 ;;
                2) exit 1 ;;
            esac
            children=$(remote_list "$REMOTE_USER" "$REMOTE_HOST" \
                "expanding -R over the descendants of '$ds'" \
                "zfs list -H -o name -t filesystem,volume -r '$ds' 2>/dev/null") || exit 1
        else
            if ! zfs list -H "$ds" &>/dev/null; then
                log 0 "Source dataset not found: $ds"
                exit 1
            fi
            children=$(zfs list -H -o name -t filesystem,volume -r "$ds" 2>/dev/null)
        fi
        while IFS= read -r child; do
            [ -z "$child" ] && continue
            if [ $SKIP_PARENT -eq 1 ] && [ "$child" = "$ds" ]; then
                log 2 "Skip-parent (-S): not pulling $child itself"
                continue
            fi
            if dataset_excluded "$child"; then
                log 2 "Excluded (-X): $child"
                continue
            fi
            EXPANDED_DATASETS+=("$child")
        done <<< "$children"
    done
    # Every candidate filtered out is an error, not a quiet success -- see the
    # same block in snapsend.sh.
    if [ ${#EXPANDED_DATASETS[@]} -eq 0 ]; then
        log 0 "Flat-recursive (-R): nothing left to pull -- -X/-S filtered out every dataset under: ${DATASETS[*]}"
        exit 1
    fi
    mapfile -t DATASETS < <(printf '%s\n' "${EXPANDED_DATASETS[@]}" | sort -u)
    log 1 "Flat-recursive (-R): expanded to ${#DATASETS[@]} dataset(s): ${DATASETS[*]}"
fi

# Compress by default when the source is remote and the caller said nothing
# about it -- mirrors snapsend.sh section 5B (same reasoning: a plain
# invocation over ssh is the common case this most helps). An explicit
# -z/-Z/-g still wins outright; -N opts back out to the old default.
if [ $SNAPSHOT_ONLY -eq 0 ] && [ -n "$REMOTE_HOST" ] && [ $COMPRESSION_SET -eq 0 ] && [ $NO_COMPRESS -eq 0 ]; then
    COMPRESSION=1
    log 1 "Compression: zstd -$COMPRESSION_LEVEL (default for a remote source -- pass -N to disable, -g for pigz, -A to auto-decide per dataset)"
fi

# A local pull has no link to save bytes on. The pipeline would be
#   zfs send | zstd -c | mbuffer | zstd -d -c | zfs recv
# i.e. compress and immediately decompress on the same machine, paying for both
# and gaining nothing -- there is no network between the two halves, only a pipe
# in memory. So -z/-Z/-g are dropped here rather than honoured, even though an
# explicit flag normally wins: this is not a preference we are overriding, it is
# an operation with no possible benefit. Mirrors snapsend.sh section 5B.
if [ $COMPRESSION -eq 1 ] && [ -z "$REMOTE_HOST" ]; then
    COMPRESSION=0
    [ $COMPRESSION_SET -eq 1 ] && \
        log 1 "Compression ignored: source is local, so compressing and decompressing on this same host would only cost CPU"
fi

# Connection reuse for every ssh call below. No-ops for a local run, and
# ControlMaster=auto falls back to an ordinary connection on failure.
tune_ssh_enable "$REMOTE_HOST"
# B76: the run's own warning file for get_sorted_snapshots (M5), made here, before any
# subshell reads the snapshot lists, and removed with the run.
M5_WARNED=$(mktemp "${TMPDIR:-/tmp}/zfs-snapshot-all-m5.XXXXXXXX" 2>/dev/null) || M5_WARNED=""
trap 'rm -f -- "${M5_WARNED:-}"; tune_ssh_close "$REMOTE_USER@$REMOTE_HOST"' EXIT
# REV-20261111-B01 F1: killed as a whole, close this run's progress records as
# "interrupted". The exit then runs the EXIT trap (thaw, ssh close) as before.
# _pg_pid is the active transfer's watcher; bash resolves it in the function that is
# running when the signal arrives.
trap 'progress_interrupt_own "${_pg_pid:-}"; exit 143' TERM INT HUP

# -K/-O were already prepended in section 5A above, before the -R expansion --
# see the note there. snapsend.sh still does it at this point because its own
# -R expansion reads the LOCAL source and needs no ssh at all.

# Catch the container-parent mistake before any work starts -- see the same
# block in snapsend.sh. One difference here, for the same reason snapget's -R
# expansion differs: the source may be REMOTE, so the check gets the remote
# args and rides the multiplexer opened just above (hence the placement after
# tune_ssh_enable, not next to the -R block). No re-prefixing needed any
# more -- $ds IS the full source-side name now.
# Not under -s: the warning says the children are "not sent", and -s sends
# nothing at all, so its wording would claim a transfer (REV-20261016-148
# requirement 7, found on the live proof). -s without -r/-R snapshots the named
# dataset only, as the header says.
if [ $SNAPSHOT_ONLY -eq 0 ] && [ $RECURSIVE -eq 0 ] && [ $FLAT_RECURSE -eq 0 ]; then
    for ds in "${DATASETS[@]}"; do
        warn_if_unrecursed_children "$ds" "$REMOTE_USER" "$REMOTE_HOST"
    done
fi

# -A decides compress-or-not from a measurement, PER DATASET -- taken inside the
# loop below, not here, because the compression ratio is a property of the data
# and one dataset's ratio must not decide for the rest. Mirrors snapsend.sh
# section 5B; see the longer note there.
AUTOTUNE_ACTIVE=0
if [ $AUTOTUNE -eq 1 ] && [ -n "$REMOTE_HOST" ] && [ $DRY_RUN -ne 1 ]; then
    if [ $COMPRESSION_SET -eq 1 ]; then
        log 1 "Link tuning: -A ignored, compression was requested explicitly (-z/-Z/-g) -- honouring your flag"
    elif [ $NO_COMPRESS -eq 1 ]; then
        # -N is just as explicit a request as -z, in the other direction -- see
        # the longer note in snapsend.sh. Without this, gen-cron.sh's automatic
        # -A on every remote dst would silently re-enable compression a config
        # explicitly turned off.
        log 1 "Link tuning: -A ignored, compression was explicitly disabled (-N) -- honouring your flag"
    else
        AUTOTUNE_ACTIVE=1
        COMPRESSION_BASE=$COMPRESSION
    fi
fi

# ---- remote quiesce window -------------------------------------------------
# The pull twin of snapsend.sh's quiesce block. Same contract -- freeze, take
# every snapshot in one atomic call per pool, thaw, and only then transfer --
# except that all three happen on the SOURCE host inside a single ssh
# invocation, because that is the only shape in which the thaw survives losing
# the connection. See the REMOTE QUIESCE section in lib-zfs-snap.sh.
#
# Afterwards the normal loop runs with USE_EXISTING_SNAPSHOT=1: the snapshots
# already exist, and -e picks the newest matching -m, which is the one just
# made.
#
# ---- local quiesce window (2026-10-20) ---------------------------------------
# A LOCAL source -- the local copy, moved onto this engine by the owner
# ("Przenies do snapget. Odmroz", 2026-10-20) -- freezes the guests on THIS
# host. Ported 1:1 from snapsend.sh's quiesce block, which it twins: the same
# library calls in the same order, the same exit codes (3 = refused, 8 =
# degraded via the checks further down), the same EXIT trap that thaws on an
# interrupt. Until this date the flag was refused here for a local source.
if [ "$QUIESCE" != "no" ] && [ $DRY_RUN -ne 1 ] && [ $USE_EXISTING_SNAPSHOT -ne 1 ] && [ -z "$REMOTE_HOST" ]; then
    # -s with a local source stays refused, and BEFORE any freeze: the
    # snapshot-only branch below has no local quiesce handling.
    if [ $SNAPSHOT_ONLY -eq 1 ]; then
        log 0 "Quiesce: -q with -s needs a REMOTE source. For local snapshots only use snapsend.sh -q."
        exit 1
    fi
    trap 'quiesce_thaw_all || :; rm -f -- "${M5_WARNED:-}"; tune_ssh_close "$REMOTE_USER@$REMOTE_HOST"' EXIT
    quiesce_init "$QUIESCE" || :

    quiesce_snap_suffix="$RUN_SUFFIX"
    declare -A QUIESCE_SNAPS_BY_POOL=()
    quiesce_snap_total=0
    for dataset in "${DATASETS[@]}"; do
        [ "$QUIESCE_DEGRADED" -eq 1 ] && break
        if ! quiesce_list=$(quiesce_scope "$dataset" "$RECURSIVE"); then
            log 0 "Quiesce: the guests under '$dataset' could not be listed on this host (zfs list -r failed) -- refusing: no snapshot taken, nothing sent."
            exit 3
        fi
        if [ -z "$quiesce_list" ]; then
            log 0 "Quiesce: listing '$dataset' on this host returned nothing (not even the dataset itself) -- refusing: no snapshot taken, nothing sent."
            exit 3
        fi
        while IFS= read -r quiesce_ds; do
            [ -n "$quiesce_ds" ] && quiesce_prepare "$quiesce_ds" "$QUIESCE"
            [ "$QUIESCE_DEGRADED" -eq 1 ] && break
        done <<< "$quiesce_list"
        [ "$QUIESCE_DEGRADED" -eq 1 ] && break
        quiesce_pool="${dataset%%/*}"
        QUIESCE_SNAPS_BY_POOL[$quiesce_pool]+=" ${dataset}@${SNAP_MESSAGE}${quiesce_snap_suffix}"
        quiesce_snap_total=$((quiesce_snap_total + 1))
    done

    quiesce_recursive_flag=""
    [ $RECURSIVE -eq 1 ] && quiesce_recursive_flag="-r"
    [ "$QUIESCE_DEGRADED" -eq 1 ] || quiesce_freeze_pending || :

    quiesce_snap_failed=0
    if [ "$QUIESCE_DEGRADED" -eq 0 ]; then
        log 1 "Quiesce: taking ${#QUIESCE_SNAPS_BY_POOL[@]} atomic snapshot(s), one per pool, covering $quiesce_snap_total dataset(s)"
        for quiesce_pool in "${!QUIESCE_SNAPS_BY_POOL[@]}"; do
            if ! quiesce_still_frozen "pool '$quiesce_pool'"; then
                log 0 "Quiesce: refusing to snapshot pool '$quiesce_pool' -- the freeze it was supposed to happen inside is not there (reason above)"
                quiesce_degrade_gate "$quiesce_recursive_flag" "the freeze was already gone at the boundary before pool '$quiesce_pool'" && break
                quiesce_abandon_set "$quiesce_recursive_flag" 3
            fi
            # shellcheck disable=SC2086
            if ! zfs snapshot $quiesce_recursive_flag ${QUIESCE_SNAPS_BY_POOL[$quiesce_pool]}; then
                log 0 "Quiesce: the atomic snapshot of pool '$quiesce_pool' failed"
                quiesce_snap_failed=1
                break
            fi
            # shellcheck disable=SC2206
            QUIESCE_CREATED+=(${QUIESCE_SNAPS_BY_POOL[$quiesce_pool]})
        done
    fi

    if [ "$QUIESCE_DEGRADED" -eq 1 ]; then
        SNAP_MESSAGE="$(quiesce_crash_message "$MESSAGE")"
        log 0 "Quiesce: continuing WITHOUT quiesce -- the default since 2026-08-27; name ',strict' on this tier to refuse instead. This run's snapshots will be named '${SNAP_MESSAGE}${RUN_SUFFIX}' -- crash-consistent, still part of the '${MESSAGE}' family for retention and monitoring -- and the run will exit 8 so cron reports it instead of calling it a clean backup."
    elif [ $quiesce_snap_failed -eq 0 ]; then
        USE_EXISTING_SNAPSHOT=1
        QUIESCE_SNAPPED=1
    else
        log 0 "Quiesce: the atomic snapshot failed -- refusing to fall back to unquiesced per-dataset snapshots"
        quiesce_abandon_set "$quiesce_recursive_flag" 1
    fi
    if ! quiesce_thaw_all; then
        log 0 "Quiesce: at least one guest could not be thawed (named above) -- failing the run so this is not reported as a clean backup"
        exit 3
    fi
fi
if [ "$QUIESCE" != "no" ] && [ $DRY_RUN -ne 1 ] && [ $USE_EXISTING_SNAPSHOT -ne 1 ] && [ -n "$REMOTE_HOST" ]; then
    # RUN_SUFFIX, not a second date(1) call. The note above its definition has
    # always said the quiesce path consumes that value; snapsend.sh did and this
    # did not, so a pull run's quiesced snapshots carried a timestamp seconds
    # away from everything else the same run produced -- correlatable only by
    # eye. Harmless while nothing compared them; not harmless now that a
    # degraded pull falls through to create_snapshot(), which uses RUN_SUFFIX,
    # and PUSH and PULL are required to produce the same name.
    quiesce_suffix="$RUN_SUFFIX"
    declare -a QSCOPE=() QSNAPS=()
    for src_path in "${DATASETS[@]}"; do
        # Under -r the guests live in the CHILDREN of the named parent, so the
        # scope is expanded remotely; the snapshot list still names the parent,
        # because `zfs snapshot -r parent@snap` covers the tree atomically by
        # itself. Mirrors quiesce_scope()'s local reasoning.
        if [ $RECURSIVE -eq 1 ]; then
            # The listing's status is KEPT (REV-20261016-148 F2). This used to
            # be `done < <(remote_list ...)`, and a process substitution drops
            # its exit status: a failed listing became an EMPTY scope, the
            # remote window then froze nothing and still took
            # `zfs snapshot -r parent@...` under the normal name, rc 0 -- an
            # unquiesced set reported as quiesced, even under ,strict. A
            # failure (also one after partial output) and an empty answer
            # (a recursive listing always names the root itself) both refuse
            # here, before the window and before any snapshot. Applies to the
            # ordinary pull as well as to -s: same block, same lie.
            _qlist=$(remote_list "$REMOTE_USER" "$REMOTE_HOST" \
                        "expanding '$src_path' to find the guests to quiesce" \
                        "zfs list -H -o name -r '$src_path'") || {
                log 0 "Quiesce: the guests under '$src_path' could not be listed on $REMOTE_HOST (reason above) -- refusing: nothing frozen, no snapshot taken."
                exit 1
            }
            _qn=0
            while IFS= read -r _qds; do
                [ -n "$_qds" ] && { QSCOPE+=("$_qds"); _qn=$((_qn + 1)); }
            done <<< "$_qlist"
            if [ "$_qn" -eq 0 ]; then
                log 0 "Quiesce: listing '$src_path' on $REMOTE_HOST returned nothing (not even the dataset itself) -- refusing: nothing frozen, no snapshot taken."
                exit 1
            fi
        else
            QSCOPE+=("$src_path")
        fi
        QSNAPS+=("${src_path}@${SNAP_MESSAGE}${quiesce_suffix}")
    done
    quiesce_rflag=""
    [ $RECURSIVE -eq 1 ] && quiesce_rflag="-r"
    log 1 "Quiesce: freezing on $REMOTE_HOST, then ${#QSNAPS[@]} atomic snapshot(s), then thawing -- all in one remote window"
    quiesce_remote_run "$REMOTE_USER" "$REMOTE_HOST" "$QUIESCE" "$quiesce_rflag" "$QUIESCE_DEADMAN" \
        "${QSCOPE[@]}" -- "${QSNAPS[@]}"
    case $? in
        0) USE_EXISTING_SNAPSHOT=1
           QUIESCE_SNAPPED=1 ;;
        8) # `,degrade`, and only from the two remote codes that prove the source
           # host is back in the state it was in before we asked -- see the
           # reasoning in quiesce_remote_run. USE_EXISTING_SNAPSHOT stays 0, so
           # the ordinary loop below creates the whole set again over ssh,
           # unquiesced, through create_snapshot() -- which uses RUN_SUFFIX, the
           # same suffix the push path uses, under the same crash marker.
           SNAP_MESSAGE="$(quiesce_crash_message "$MESSAGE")"
           log 0 "Quiesce: continuing WITHOUT quiesce -- the default since 2026-08-27; name ',strict' on this tier to refuse instead. This run's source snapshots will be named '${SNAP_MESSAGE}${RUN_SUFFIX}' -- crash-consistent, still part of the '${MESSAGE}' family for retention and monitoring -- and the run will exit 8 so cron reports it instead of calling it a clean backup." ;;
        *) # Same refusal as the local path: someone who asked for -q must
           # never silently receive a crash-consistent snapshot instead.
           log 0 "Quiesce: refusing to continue with unquiesced snapshots"
           exit 1 ;;
    esac
fi

# -s ends here, before the -t checks, the target mapping and the pull loop
# (REV-20261016-148). Its own loop, its own stats status, its own verdict: the
# pull loop's "success" would claim a copy and would still reach mirror_target.
if [ $SNAPSHOT_ONLY -eq 1 ]; then
    # The quiesce block above refuses a local source only on a real run; a
    # dry run must not plan what the real one would refuse.
    if [ "$QUIESCE" != "no" ] && [ -z "$REMOTE_HOST" ]; then
        log 0 "Quiesce: -q with -s needs a REMOTE source. For local snapshots only use snapsend.sh -q."
        exit 1
    fi
    declare -a FAILED_DATASETS=()
    for src_path in "${DATASETS[@]}"; do
        log 1 "Snapshot-only: ${REMOTE_HOST:-local}:$src_path"
        if [ $DRY_RUN -eq 1 ]; then
            snapshot_only_dataset "$src_path" "$REMOTE_USER" "$REMOTE_HOST" || FAILED_DATASETS+=("$src_path")
            continue
        fi
        stats_start=$(date +%s); STATS_BYTES=""
        if snapshot_only_dataset "$src_path" "$REMOTE_USER" "$REMOTE_HOST"; then
            emit_stats "$src_path" "" "snapshot_only" "$(( $(date +%s) - stats_start ))"
        else
            emit_stats "$src_path" "" "snapshot_only_failed" "$(( $(date +%s) - stats_start ))"
            FAILED_DATASETS+=("$src_path")
        fi
    done
    if [ ${#FAILED_DATASETS[@]} -gt 0 ]; then
        printf "%s\n" "${FAILED_DATASETS[@]}" >&2
        exit 1
    fi
    [ $DRY_RUN -eq 1 ] && exit 0
    echo "Snapshot-only: ${#DATASETS[@]} source dataset(s) snapshotted on ${REMOTE_HOST:-this host}, nothing transferred" >&2
    if [ "${QUIESCE_DEGRADED:-0}" -eq 1 ]; then
        log 0 "Quiesce: the snapshots were taken, but this run was DEGRADED -- they are crash-consistent, not application-consistent, and are named '${SNAP_MESSAGE}${RUN_SUFFIX}'. Exiting 8 so this is reported rather than filed as clean."
        exit 8
    fi
    exit 0
fi

# -t REFUSES what it cannot mean. All three are decided before anything is sent,
# because each of them would otherwise produce a target path nobody asked for --
# and on a restore that path is a real dataset on a machine in trouble.
if [ "$TARGET_EXACT" -eq 1 ]; then
    if [ -z "$LOCAL_BASE" ]; then
        echo "Error: -t says the second argument is the exact target, and there is no second argument. Give the dataset to write, or drop -t." >&2
        exit 1
    fi
    if [ "${#DATASETS[@]}" -ne 1 ]; then
        echo "Error: -t names ONE exact target and ${#DATASETS[@]} datasets were given. One path cannot receive several; run them one at a time." >&2
        exit 1
    fi
    if [ "$FLAT_RECURSE" -eq 1 ]; then
        echo "Error: -t and -R together. -R expands into many independent datasets and each needs its own name, which is the mapping -t exists to switch off. Use -r for one atomic recursive stream under the exact target, or drop -t." >&2
        exit 1
    fi
fi

# P-0: a BACKUP LANDING is a copy under a base, written by name mapping -- not
# the source's own path (sync) and not an exact path (-t, a restore).
BACKUP_LANDING=0
[ -n "$LOCAL_BASE" ] && [ "$TARGET_EXACT" -eq 0 ] && BACKUP_LANDING=1
# The MIRROR (-M, the GUI's "lustro") follows its source the same way, at the
# source's own path (owner, 2026-10-08: "tak, orz gdy gość nie działa"). Safe to
# do here because guest_disk_is_live refuses -- in process_dataset before a
# receive, and again at the top of mirror_target before any destroy, since an
# already-present snapshot returns from process_dataset before its check
# (REV-20261017-150) -- when that path is the disk of a guest RUNNING on this node, or when this
# account cannot query the guest's state. A guest configured on another node
# counts as not running here -- correct for a node-local ZFS disk, which only a
# guest on this node can use. Not with -t.
[ "$MIRROR" -eq 1 ] && [ "$TARGET_EXACT" -eq 0 ] && BACKUP_LANDING=1
declare -a FAILED_DATASETS=()
ADOPT_SKIPPED=0
ADOPT_EMPTY=0
# #179: members skipped because every snapshot on them is of an -E family.
ADOPT_XONLY=0
declare -a NOT_COPIED=()
for src_path in "${DATASETS[@]}"; do
    if [ "$TARGET_EXACT" -eq 1 ]; then
        # -t: the base IS the target. Same flag, same meaning, same commit as
        # snapsend.sh -- see the note on the flag above.
        dataset="$LOCAL_BASE"
    elif [ -n "$LOCAL_BASE" ]; then
        dataset="${LOCAL_BASE}/${src_path}"
    else
        dataset="$src_path"
    fi
    dataset=$(echo "$dataset" | sed 's:///*:/:g; s:^/::')

    # "remote": snapget's source lives on the far side, so the ratio must be
    # measured there -- that is also where its compressor runs. src_path is
    # already the literal source-side name now, no prefixing needed.
    if [ $AUTOTUNE_ACTIVE -eq 1 ]; then
        COMPRESSION=$COMPRESSION_BASE
        tune_apply "$REMOTE_USER@$REMOTE_HOST" "$src_path" remote
    fi

    log 1 "Processing: ${REMOTE_HOST:-local}:$src_path => $dataset"

    if [ $DRY_RUN -eq 1 ]; then
        # A failed -n dataset contributes no conflict lines: a -r scan that failed half-way
        # leaves only part of its list behind, and a partial list is not an answer (REV-186 r3).
        _nconf=${#CONFLICT_SNAPSHOTS[@]}
        process_dataset "$src_path" "$dataset" "$REMOTE_USER" "$REMOTE_HOST" || {
            CONFLICT_SNAPSHOTS=("${CONFLICT_SNAPSHOTS[@]:0:_nconf}")
            FAILED_DATASETS+=("$dataset")
        }
    else
        stats_start=$(date +%s); STATS_BYTES=""
        _pd_ok=0; PD_FAILED_SEND=""; _xonly_before=$ADOPT_XONLY; FC_SECOND_PASS=0
        process_dataset "$src_path" "$dataset" "$REMOTE_USER" "$REMOTE_HOST" && _pd_ok=1
        # -e on a pvesr target whose failed step sent a snapshot that is now gone from it:
        # pvesr's forced receive destroyed it. Planned again once, after that receive ends
        # (lib-zfs-snap.sh). Not after a planning refusal (W5-2), nor after a failure whose
        # snapshots are all still there; not when this run makes its own snapshot (USE_EXISTING_SNAPSHOT
        # is 1 under -e and after a quiesce), whose name would be made a second time (code review 2026-11-15).
        if [ $_pd_ok -eq 0 ] && [ "$USE_EXISTING_SNAPSHOT" -eq 1 ] && [ -n "$PD_FAILED_SEND" ] \
           && is_pvesr_managed "$src_path" "$REMOTE_USER" "$REMOTE_HOST" \
           && pvesr_planned_gone "$PD_FAILED_SEND" "$REMOTE_USER" "$REMOTE_HOST"; then
            log 0 "'$src_path' is a Proxmox replication (pvesr) target and a snapshot this run planned is gone from it -- pvesr's receive destroys what its own source pruned, and none are held there (a hold wedges pvesr). Planning it again once, after that receive ends."
            pvesr_retry_wait "$src_path" "$REMOTE_USER" "$REMOTE_HOST"
            FC_SECOND_PASS=0
            process_dataset "$src_path" "$dataset" "$REMOTE_USER" "$REMOTE_HOST" && _pd_ok=1
        fi
        # #D11 (owner 2026-12-12: "dwa przebiegi jeden po drugim"): a first copy that
        # stopped at the second-oldest snapshot is followed at once, in this run, by a
        # second pass that carries the rest with -I. The target ends the job at the
        # source's newest snapshot, so a replica that reports OK after it is current; a
        # failed second pass fails the member, and the job's rc says so.
        if [ $_pd_ok -eq 1 ] && [ "$FC_SECOND_PASS" -eq 1 ]; then
            FC_SECOND_PASS=0
            log 1 "'$src_path': first copy done at the second-oldest snapshot -- second pass: the rest with -I up to the newest"
            process_dataset "$src_path" "$dataset" "$REMOTE_USER" "$REMOTE_HOST" || _pd_ok=0
        fi
        if [ $_pd_ok -eq 1 ]; then
            emit_stats "$dataset" "$src_path" "success" "$(( $(date +%s) - stats_start ))" "$STATS_RESUMED" "$STATS_BYTES"
            # The copy is done and recorded as done; a mirror that then
            # refuses or leaves something behind fails the run on its own
            # account, so the cron envelope says so.
            # #179: a member skipped because it holds only -E families copied nothing; its
            # target may not exist yet ("no common base" failed the run). Nothing is mirrored
            # there -- nothing is deleted either way.
            if [ $MIRROR -eq 1 ] && [ "$ADOPT_XONLY" -eq "$_xonly_before" ] && ! mirror_target "$src_path" "$dataset" "$REMOTE_USER" "$REMOTE_HOST"; then
                FAILED_DATASETS+=("$dataset (mirror)")
            fi
        else
            emit_stats "$dataset" "$src_path" "failed" "$(( $(date +%s) - stats_start ))" "$STATS_RESUMED" "$STATS_BYTES"
            FAILED_DATASETS+=("$dataset")
        fi
    fi
done

if [ $DRY_RUN -eq 1 ]; then
    # REV-20261104-186 round 3: a dataset whose scan failed makes the report incomplete.
    # Exit 2 (not 1, which means "here is the conflict list"); stdout keeps only what was
    # found, the failed datasets go to stderr.
    if [ ${#FAILED_DATASETS[@]} -gt 0 ]; then
        [ ${#CONFLICT_SNAPSHOTS[@]} -gt 0 ] && printf "%s\n" "${CONFLICT_SNAPSHOTS[@]}" | sort -u
        printf 'INCOMPLETE: %s\n' "${FAILED_DATASETS[@]}" >&2
        exit 2
    elif [ ${#CONFLICT_SNAPSHOTS[@]} -gt 0 ]; then
        printf "%s\n" "${CONFLICT_SNAPSHOTS[@]}" | sort -u
        exit 1
    else
        exit 0
    fi
else
    if [ ${#FAILED_DATASETS[@]} -gt 0 ]; then
        printf "%s\n" "${FAILED_DATASETS[@]}" >&2
        exit 1
    elif [ $USE_EXISTING_SNAPSHOT -eq 1 ] && [ $FLAT_RECURSE -eq 1 ] && [ "$ADOPT_SKIPPED" -ge ${#DATASETS[@]} ] \
         && [ $(( ADOPT_EMPTY + ADOPT_XONLY )) -lt "$ADOPT_SKIPPED" ]; then
        # Owner 2026-11-07: this refusal is for snapshots that exist but none of
        # them is the family (a wrong -m prefix). A subtree with no snapshot at all
        # has nothing to copy; it takes the branch below.
        # #179 (owner, pve1 2026-12-06): "everything excluded" left this refusal. A replica
        # with vacuum excludes the hourly family; six minutes after the install the source
        # had only hourly snapshots, and the first run was ERROR rc=1 -- "waiting for the
        # first snapshot of the family, not an error (an empty source gives rc=0, #99)".
        # A subtree whose members are empty or hold only -E families takes the branch below.
        # -e over -R skipped EVERY member as scaffolding: the requested subtree
        # carries no matching family anywhere, so "success" would report an
        # adoption that never happened. The per-member skip is not an error;
        # all of them together is the request not being satisfiable.
        echo "No matching family anywhere under the requested root(s) -- nothing was adopted (-e -R found only scaffolding)" >&2
        exit 1
    else
        if [ $USE_EXISTING_SNAPSHOT -eq 1 ] && [ $FLAT_RECURSE -eq 1 ] && [ "$ADOPT_EMPTY" -ge ${#DATASETS[@]} ]; then
            echo "No snapshots anywhere under the requested root(s) -- nothing to copy (-e -R); not a failure" >&2
        fi
        # #179: every member empty or holding only -E families -- nothing to copy YET. One line,
        # not a NOT COPIED warning per member each run until the family appears; a copy that
        # never comes is what the age monitor of the copy or the medium reports.
        if [ $USE_EXISTING_SNAPSHOT -eq 1 ] && [ $FLAT_RECURSE -eq 1 ] && [ "$ADOPT_XONLY" -gt 0 ] \
           && [ "$ADOPT_SKIPPED" -ge ${#DATASETS[@]} ] && [ $(( ADOPT_EMPTY + ADOPT_XONLY )) -ge "$ADOPT_SKIPPED" ]; then
            echo "Nothing to copy yet under the requested root(s) -- only snapshots of skipped families (-E) there; not a failure" >&2
            NOT_COPIED=()
        fi
        # zfs-job.sh reads this line and queues a WARNING (not a failure: rc stays).
        # On a failed run it would push the cause out of the alert's last lines.
        for _sn in ${NOT_COPIED[@]+"${NOT_COPIED[@]}"}; do
            echo "NOT COPIED: $_sn" >&2
        done
        echo "All datasets processed successfully" >&2
        # Reviewer contract condition 6, identical to snapsend.sh: a real
        # transfer error OUTRANKS the degradation, so this is decided last and
        # only on the otherwise-clean path.
        if [ "${QUIESCE_DEGRADED:-0}" -eq 1 ]; then
            log 0 "Quiesce: the transfer completed, but this run was DEGRADED -- the snapshots it pulled are crash-consistent, not application-consistent, and are named '${SNAP_MESSAGE}${RUN_SUFFIX}'. Exiting 8 so this is reported rather than filed as a clean backup."
            exit 8
        fi
        exit 0
    fi
fi
###############################################################################
#END 5B
###############################################################################
#END 5
