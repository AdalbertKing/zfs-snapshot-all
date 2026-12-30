#!/bin/bash
set -o pipefail
# gen-cron.sh (run with -V for version; see git log for full changelog)
# ------------------------------------------------------------------------------
# Description: generates a crontab block for snapsend.sh/delsnaps.sh from a
# host-local INI config file, instead of hand-editing scattered cron lines.
#
# Usage: gen-cron.sh [-c CONFIG] [--install] [-V]
# Options:
#   -c <FILE>   Config file to read (default: jobs.<hostname -s>.conf next to this script)
#   --install   Install the generated block into this user's crontab (idempotent:
#               replaces the existing managed block instead of appending). Without
#               this flag, the block is only printed to stdout for review.
#   -V          Print version and exit
#
# CONFIG FORMAT v4 -- typed sections. Every section header (except [defaults])
# carries an explicit TYPE prefix, split on the first ':'. The type declares
# WHICH operations that section runs; the name after ':' is a literal ZFS path
# or a tier name. There is NO magic: a target is always a path you wrote down.
# The script never infers "same VM, two copies" -- rpool/data/vm1 and
# hdd/backups/pve1/rpool/data/vm1 are two different, unrelated objects.
#
#   [defaults]
#       host_label = pve2                 # used to auto-build notify text
#       dst        = hdd/backups/pve2     # optional -- omit for local-only (no send target)
#     The five paths that end up inside every generated line. All optional, all
#     absolute, all overridden by the environment variable of the same name in
#     upper case (env > config > default). Set them when the jobs do NOT run as
#     root: the defaults live under /root/scripts, which a delegated account can
#     neither read nor write, and the result is a working backup whose alerting
#     silently goes nowhere.
#       repo_dir      = /home/zfsbackup/zfs-snapshot-all   # default: this script's dir
#       notify_script = /home/zfsbackup/notify-fail.sh     # default: /root/scripts/notify-fail.sh
#       warn_script   = /home/zfsbackup/notify-warn.sh     # default: /root/scripts/notify-warn.sh
#       digest_script = /home/zfsbackup/alert-digest.sh    # default: /root/scripts/alert-digest.sh
#                       'none' emits NO digest line. There is one digest per
#                       host by design; a delegated account's block opts out
#                       this way, since deploy.sh gives such an account its own
#                       notify-fail/notify-warn but deliberately not the digest.
#       cron_log      = /home/zfsbackup/cron.log           # default: /root/scripts/cron.log
#     Beyond those, [defaults] carries only the policy fields whose lookup
#     actually reaches it: send_schedule, prune_schedule, prefix, pattern, dst,
#     src, autotune, quiesce, monitor_schedule and gfs_pattern. Retention
#     (keep/retain), the staleness thresholds (monitor_warn/monitor_crit), the
#     notify wording fields and 'flags' are per-tier and stop at the template --
#     writing them here is refused rather than silently ignored (2026-08-20).
#
#   Every schedule field (send_schedule, prune_schedule, monitor_schedule and
#   [prune-bookmarks:]'s 'schedule') must be exactly 5 crontab fields, with each
#   field in range. Nothing checked this until 2026-08-20: "0 2 *" generated
#   cleanly and shifted the command into the time fields, and the only thing
#   that ever objected was crontab(1) at --install time -- which rejects the
#   whole crontab, so one bad line takes the good ones with it. The @daily-style
#   shorthands are not accepted: cron2conf.sh and job_identity both read the
#   generated line assuming a five-field prefix.
#
#   Unknown field names are REJECTED, in every section type. Until 2026-07-29
#   they were stored and never looked at, so a typo -- or a field that never
#   existed, as deploy.sh's --draft-config emitted for months -- produced a
#   config that generated cleanly and did not do what it said.
#
#   [template:<tier>]                     # a tier's full lifecycle (cadence + retention)
#       send_schedule    = <5-field cron>  # omit if this tier never sends
#       prefix           = <snapshot name prefix passed to snapsend.sh -m>
#       notify_word      = backup          # default "backup"; e.g. "snapshot" for local jobs
#       tier_label       = <word>          # display name for the tier in notify text
#                                          # (default: the tier itself; e.g. store_hourly -> hourly)
#       notify_raw       = <literal notify-fail.sh text, bypasses auto-synthesis>
#       prune_schedule   = <5-field cron>  # omit if this tier never prunes
#       pattern          = <snapshot name prefix delsnaps.sh matches>
#       keep             = <N>             # count-based retention -> -<TIER_LETTER><N>
#       retain           = <raw delsnaps.sh flags>  # e.g. "-H24"; mutually exclusive with keep
#       notify_raw_prune = <literal notify-fail.sh text for the prune line>
#       monitor_warn     = <duration>      # e.g. 90m/3h/9d -- age of the newest snapshot
#       monitor_crit     = <duration>      # matching 'pattern' that trips WARN/CRIT. Both
#                                          # must be set together, or neither. Omit both to
#                                          # not monitor this tier. Requires 'pattern' too.
#                                          # Where the SAME tier also sends,
#                                          # monitor_warn must be LONGER than
#                                          # that tier's own longest gap
#                                          # between runs -- gen-cron walks a
#                                          # real calendar over send_schedule
#                                          # to find it, so weekly is 7 days,
#                                          # monthly is 31 and Mon-Fri is 72
#                                          # hours. A threshold at or below
#                                          # that alarms on a healthy job every
#                                          # cycle and never on a fault; it is
#                                          # refused. Not checked where the
#                                          # cadence is not in this file (a
#                                          # [prune:] scope, or a dataset tier
#                                          # that only receives).
#       monitor_schedule = <5-field cron>  # default: */15 * * * * if monitor_warn/crit are set
#
#   [dataset:<zfs/path>]                  # a dataset you own end-to-end
#       use_template = <tier>[,<tier>...]  # comma list -- one dataset can span several tiers
#       notify       = <short label>
#       flags        = <snapsend.sh flags, or snapget.sh flags when 'src' is set>
#                                          # IDENTITY ONLY now: -K/-k/-O/-p. The
#                                          # link and scope options below used to
#                                          # ride in here and have their own
#                                          # fields as of 2026-08-24/2026-08-31.
#       flags_<tier> = <per-tier flags override>
#       send_schedule_<tier>  = <per-tier send cadence override>
#       prune_schedule_<tier> = <per-tier prune cadence override>
#       bandwidth    = <mbuffer rate>      # LINK fields: what the transfer does
#       compression  = zstd|gzip|none|default  # to the WIRE, named instead of
#       cipher       = <ssh -c argument>   # hand-written into 'flags'. Section
#                                          # only -- no template/defaults layer,
#                                          # and profile-forbidden: a policy
#                                          # carrier is shared by datasets that
#                                          # do not share a destination.
#       passive      = yes|no              # SCOPE fields: what this relationship
#                                          # TAKES from its source. 'passive'
#                                          # renders -e -- adopt the newest
#                                          # existing snapshot instead of
#                                          # stamping one of our own.
#       exclude_family = <fam>[,<fam>]  # -E per entry: families this pickup
#                                          # refuses to adopt. Comma-separated,
#                                          # like monitor_exclude, and safe
#                                          # because a snapshot name cannot
#                                          # contain a comma.
#       exclude_child_<n>  = <regex>             # -X per field: children left behind.
#                                          # NUMBERED from 1 with no gaps, not
#                                          # comma-separated -- the value is a
#                                          # regex and may contain any separator
#                                          # a list would have used.
#                                          # Section only and profile-forbidden,
#                                          # same as the link fields; see
#                                          # add_scope_flags for why that is
#                                          # deliberately narrower than these
#                                          # fields will eventually want.
#       autotune     = yes|no              # default yes; 'no' suppresses the
#                                          # automatic -A described below
#       pve_guest_guard = yes|no           # default yes ([defaults], [dataset:],
#                                          # [snaponly:]). A guest disk's lines run
#                                          # only where the guest runs (zfs-job.sh
#                                          # --pve-guests, see job_cron_line); no
#                                          # turns the check off for this section.
#       pve_node     = <name>              # [dataset:] pull / [snaponly:]: the PVE
#                                          # node name of a source host given by
#                                          # address (the guard cannot map it).
#       prune_foreign = yes|no             # default no. yes: FOREIGN snapshots on
#                                          # this path (any family no prune line
#                                          # here names -- a manual one, another
#                                          # tool's) are pruned like this host's
#                                          # own: they count in the FINEST tier
#                                          # (see apply_foreign_prune). Written
#                                          # by zfs-backup.sh on a backup landing.
#       pair_label   = <name>              # REV-045: the zfs-backup.sh client
#                                          # this dataset's jobs belong to.
#                                          # Becomes -L on the transfer line
#                                          # and on this dataset's monitor, so
#                                          # pause-client skips both. Dataset/
#                                          # prune-section scope only (never
#                                          # inherited); on a [prune:] it
#                                          # reaches ONLY the monitor -- prune
#                                          # itself keeps running while paused.
#       quiesce      = no|agent|sync|auto[,strict|,degrade]  # default no; quiesce
#                                          # the Proxmox guest. A failed freeze
#                                          # degrades to a crash-consistent
#                                          # snapshot unless ',strict' is named.
#                    [,degrade]            # that owns this dataset before
#                                          # snapshotting it (snapsend.sh -q).
#                                          # ',degrade' says what to do when the
#                                          # freeze cannot happen: take the set
#                                          # anyway, crash-consistent, named
#                                          # <family>_crash_<timestamp>, and exit
#                                          # 8 so cron reports it. Without it a
#                                          # failed freeze means NO snapshot.
#                                          # A failed thaw stays fatal either way.
#       dst          = <target>            # PUSH: <zfs/path> is the local SOURCE,
#                                          # snapsend.sh sends TO dst (remote if it
#                                          # contains ':', else local-to-local).
#                                          # A local snapshot only: write it BLANK
#                                          # ('dst ='). Omitted, it is taken from
#                                          # [defaults] if that has one (E170).
#       src          = <[user@]host:path>  # PULL: 'path' is the LITERAL,
#                                          # real name on the remote host --
#                                          # exactly what `zfs list` shows
#                                          # there, not a base (snapget.sh
#                                          # v2.61+: whichever side is READ is
#                                          # given literally; whichever side
#                                          # is WRITTEN gets an optional base.
#                                          # For a pull the remote is READ, so
#                                          # it is given literally here). The
#                                          # section's own <zfs/path> is the
#                                          # local DESTINATION as always, and
#                                          # MUST end with 'path' verbatim
#                                          # (e.g. local dataset:<zfs/path> =
#                                          # hdd/backups/x/pool/data, src =
#                                          # host:pool/data) -- generation
#                                          # dies with a clear message if it
#                                          # does not, since there is no base
#                                          # that could reconcile an
#                                          # unrelated local name with a
#                                          # fixed remote one. If <zfs/path>
#                                          # equals 'path' exactly, the
#                                          # generated call omits the local
#                                          # base entirely (sync mode).
#                                          # Setting both dst and src on the
#                                          # same section is rejected -- one
#                                          # section is one direction. A
#                                          # [defaults] 'dst' that other push
#                                          # datasets rely on is NOT
#                                          # automatically blank here: a pull
#                                          # dataset in a config that also has
#                                          # a global default dst MUST
#                                          # override it explicitly ('dst = ',
#                                          # blank) or generation refuses
#                                          # (looks ambiguous: both a resolved
#                                          # dst AND a resolved src).
#                                          # Pull datasets never group: each
#                                          # has its own literal remote name,
#                                          # so merging into one snapget.sh
#                                          # call never makes sense the way it
#                                          # does for push.
#       recursive    = no | flat | atomic  # default no; SCOPE of every line this
#                                          # section generates -- see below.
#                                          # Section-scope only: never inherited
#                                          # from a template or [defaults].
#       ...any template field can be overridden here (dst, send_schedule,
#          prune_schedule, keep, retain, notify_raw) EXCEPT the two the
#          synthesized text takes from the tier itself: notify_word and
#          notify_raw_prune are read from the [template:] only, so setting them
#          on a dataset is refused rather than quietly doing nothing.
#     A dataset section runs scoped to ITS OWN path, or -- if 'recursive' says
#     so -- to its whole subtree:
#       create(+send)  if its tiers resolve send_schedule
#       self-prune     if its tiers resolve prune_schedule (retention defined
#                      right here, at the dataset, independent of every other)
#
#     'recursive' drives ALL THREE generated lines from one declaration
#     (REV-20260807-054). It has to: the old shape could only make the
#     TRANSFER recursive, by hiding -r/-R in free-form 'flags', while the
#     inline prune and the monitor stayed on the named dataset -- so a newly
#     created child was replicated forever, never pruned, never watched, and
#     every run reported success. -r/-R in 'flags' is now a hard error.
#
#       value    transfer              inline prune       monitor
#       no       this dataset          this dataset       this dataset
#       flat     snapsend/snapget -R   delsnaps -R        check-snap-age -R
#       atomic   snapsend/snapget -r   delsnaps -R        check-snap-age -R
#
#     flat = each descendant is its own job (one child failing does not stop
#     its siblings; -X/-S filters apply; per-dataset bookmarks). atomic = the
#     subtree in ONE stream at ONE point in time, failing as a unit. delsnaps
#     and check-snap-age have no atomic mode and need none -- retention and
#     staleness are per-dataset questions either way.
#
#     Datasets sharing a resolved (send_schedule,dst,prefix,flags) merge into one
#     send line; datasets sharing a resolved
#     (prune_schedule,pattern,keep/retain,recursive) merge into one prune line
#     that lists them BY FULL PATH. Recursion is never INFERRED from a shared
#     parent: a list of separately named datasets stays a list, because
#     collapsing it to a sweep would prune snapshots nobody named.
#
#   [prune:<scope>]                       # standalone, additive prune of a scope
#       use_template = <tier>[,<tier>...]  # borrows each tier's prune policy
#       recursive    = yes|no              # default no; yes -> delsnaps.sh -R (subtree)
#       clear_cut    = yes|no              # default no; yes -> delsnaps.sh -F (destroy -R clones)
#       prune        = yes|no              # default yes; no -> emit NO delsnaps line,
#                                          # making this section a monitor carrier only.
#                                          # Use for a leaf already covered by a recursive
#                                          # [prune:<parent>]: repeating the rule here would
#                                          # emit a second delsnaps line on the same schedule,
#                                          # pattern and snapshots, and the two RACE -- the
#                                          # loser reports "could not find any snapshots to
#                                          # destroy" and alerts. Requires monitor_warn/crit,
#                                          # or the section would emit nothing at all.
#       ssh_flags    = <-p/-k/-c/-K/-O only>  # SSH connection options for a REMOTE
#                                          # scope (host:dataset) -- port, known_hosts,
#                                          # cipher, private key, extra -o. See
#                                          # delsnaps.sh -c/-K/-O. Warned about (not
#                                          # rejected) on a local scope, same treatment
#                                          # as flags="-z" on a local send dst.
#       gfs          = yes|no              # default no; yes -> ONE combined
#                                          # delsnaps.sh -G line covering every
#                                          # tier in use_template at once
#                                          # (cascading GFS ladder) instead of
#                                          # one flat-count line per tier. Each
#                                          # tier's retain/keep must resolve to
#                                          # a single count flag (-H/-D/-W/-M/-Y
#                                          # <N>); age-based retain= or a mixed
#                                          # multi-flag string is rejected. Runs
#                                          # on the FIRST tier's own
#                                          # prune_schedule (list use_template
#                                          # finest-first). Each tier's own
#                                          # 'pattern' still drives ITS OWN
#                                          # monitor untouched -- gfs does not
#                                          # change monitoring, only how
#                                          # retention is grouped.
#       gfs_pattern  = <shared prefix>     # REQUIRED when gfs=yes. The ONE
#                                          # prefix the combined ladder matches
#                                          # against -- deliberately separate
#                                          # from each tier's own 'pattern',
#                                          # since the ladder has to see every
#                                          # contributing tier's snapshots to
#                                          # bucket them by elapsed time. That
#                                          # requirement is ENFORCED: every
#                                          # contributing tier's 'pattern' must
#                                          # start with gfs_pattern, or
#                                          # generation refuses. Omitting the
#                                          # field is the prefixless ladder ("",
#                                          # matches everything) and always
#                                          # satisfies it. See delsnaps.sh's own
#                                          # header ("GFS LADDER") for the full
#                                          # mechanism.
#                                          # Inheritable from [defaults], so a
#                                          # host running one ladder prefix
#                                          # across several [prune:] sections
#                                          # writes it once.
#       notify       = <short label>
#     For scopes you do NOT create locally: a backup store receiving pushes from
#     other hosts, foreign/received subtrees. Emits one delsnaps line per tier.
#     A [prune:] never sends, so the transfer-side fields are refused here
#     (2026-08-20): send_schedule, prefix, dst, src, autotune, quiesce, flags
#     and notify_raw belong to a [dataset:]/[template:], and 'ssh_flags' -- not
#     'flags' -- is how a remote scope's connection is configured.
#     The yes/no fields here and on [prune-bookmarks:] (recursive, clear_cut,
#     gfs, prune) accept ONLY 'yes' or 'no', any case. Until 2026-08-20 they
#     were compared against the literal "yes", so 'ture' -- or a blank value --
#     silently meant no: a declared subtree sweep became a single dataset, and a
#     declared cascading ladder became flat per-tier lines, both at rc=0.
#     monitor_warn/monitor_crit on a remote (host:dataset) scope are monitored
#     OVER SSH since REV-20261017-152 (round 2): check-snap-age.sh reads a
#     "[user@]host:dataset" entry on that host, with this section's ssh_flags --
#     the same five options and the same pinned identity as its prune line. A
#     read that fails (link, key, disabled pair gate) is the monitor's UNKNOWN
#     ("monitor BROKEN"), never a quiet OK.
#
#   [prune-bookmarks:<scope>]             # standalone prune of ORPHANED bookmarks
#       schedule     = <5-field cron>      # required
#       age          = <raw delsnaps.sh age flags>  # e.g. "-d30"; required, age-only
#                                          # (count-based makes no sense for bookmarks)
#       pattern      = <bookmark name prefix>  # default "tgt-" -- what
#                                          # record_send_bookmark (lib-zfs-snap.sh) names
#                                          # its own bookmarks; override only if you know why
#       recursive    = yes|no              # default no; yes -> delsnaps.sh -B -R
#                                          # A scope of this host only: another host cannot know
#                                          # which bookmarks the replicas there need.
#       notify       = <short label>
#     snapsend.sh/snapget.sh refresh a per-target bookmark on every successful
#     transfer, but nothing removes one for a target that stops being used --
#     this is that cleanup. No tiers/templates: bookmark pruning is a single
#     age-threshold operation on SOURCE datasets, unrelated to any send/prune
#     tier's own schedule. Pick 'age' well past the longest real backup gap you
#     expect, or an offline/paused job's still-live bookmark gets pruned too
#     early. Not monitored by check-snap-age.sh (that tool watches snapshot
#     staleness, not bookmarks) and not cross-checked against snapshot prune
#     patterns (different ZFS object type, same-scope overlap is not a hazard
#     the way it is between two snapshot-prune rules).
#
#   [excluded:<prefix>]                   # how much of a RESERVED prefix to protect
#       keep         = <N> | all           # required. How many of the NEWEST
#                                          # snapshots carrying <prefix> delsnaps.sh
#                                          # must leave alone, PER DATASET.
#     Proxmox owns __replicate_/__migration__/vzdump snapshots, and pruning one out
#     from under pvesr breaks the replication chain irreparably -- so all three
#     default to "all" (absolute protection) and stay that way unless a section
#     here says otherwise. Emits `delsnaps.sh -P "<prefix>:<keep>"` onto every
#     snapshot-prune line the config produces (never onto the -B bookmark line:
#     the guard never applied to bookmarks).
#
#     Why a count rather than a boolean: on a SOURCE, pvesr keeps exactly one of
#     its own snapshots per dataset and deletes the rest itself, so the question
#     never arises. On a BACKUP TARGET that received a replication stream (-r/-I
#     carry every snapshot the source has, not just the ones this tool made)
#     nothing prunes them and they accumulate forever, while only the newest has
#     any value for a future incremental. Absolute protection made that garbage
#     immortal.
#
#     Global, not per-scope: protection is a property of the snapshot NAME, not
#     of where it lives, and a per-scope version would let the same reserved
#     prefix be protected on one dataset and prunable on another -- exactly the
#     kind of split that goes wrong quietly.
#
#     This only RELAXES a guard; it never widens a match. An older reserved
#     snapshot still has to match the run's own 'pattern' to be deleted, so a
#     routine automated_hourly_ job cannot touch one even at keep = 0.
#
# There is no separate [monitor:] section. A staleness check (check-snap-age.sh)
# is derived AUTOMATICALLY, per tier, wherever a 'pattern' already resolves for
# pruning -- i.e. every inline [dataset:] self-prune and every [prune:<scope>]
# tier -- as long as that tier's template also sets monitor_warn/monitor_crit.
# No new syntax: monitor just rides the same (scope,pattern) pair prune already
# needed, scoped and recursive the same way that prune operation is.
#
# flags="-f" (force full send) and flags="-n" (dry-run) are rejected at generate
# time: -f in a standing cron job means destroy-and-reseed the target every run,
# -n never actually sends anything -- neither makes sense as a recurring job.
#
# flags="-z"/"-Z"/"-g" on a LOCAL dst produce a WARNING on stderr (never fatal).
# snapsend v2.32+ drops compression when both ends are the same host, so the flag
# is dead weight that misdescribes the job. stdout stays clean either way.
#
# quiesce is NOT inferred, unlike -A. Whether a guest can be frozen depends on
# what runs inside it and how much a brief write stall costs there, and neither is
# visible from a dataset name -- so it is opt-in per dataset and simply becomes
# `-q <mode>`. Warned about when combined with -e, which reuses an existing
# snapshot and so has nothing for a freeze to make consistent.
#
# -A (link auto-tuning) is ADDED automatically to every send whose resolved 'dst'
# is remote, i.e. contains ':' -- the same test snapsend.sh itself uses to decide
# whether to open an ssh connection. It measures the link and the data, then
# decides whether compressing is worth it; over a real link that is worth ~29%,
# and on a local target it can measure nothing at all, so the flag is added
# exactly where it can pay off. Not added if 'flags' already has -A, nor if it
# names a compressor explicitly (-z/-Z/-g), because an explicit flag beats -A
# inside snapsend and the line would otherwise announce a no-op every run.
# Suppress with autotune=no on the dataset, template or [defaults].
#
# Every resolved prune operation is validated against every other operation on
# the SAME literal scope: since delsnaps.sh matches by literal string prefix, a
# pattern that is a prefix of (or equal to) another pattern on that scope would
# let one tier's snapshots leak into another tier's retention run. Rejected.
#
# prune-vs-inline overlap ("B" semantics): if a recursive [prune:S] and an inline
# [dataset:X] both cover the same snapshots, BOTH lines are emitted and both run;
# net effect is the strictest keep wins. The generator does NOT guard this --
# prune priority is deliberate user discipline, not enforced magic.
###############################################################################
#BEGIN 1 [GLOBAL CONFIGURATION]
###############################################################################
VERSION='v4.30'

# Legacy-render mode, used ONLY by --migrate-recursion to produce the
# before-migration baseline it compares against. Assigned unconditionally here
# so an inherited environment variable of the same name cannot preset it, and
# reachable only via an undocumented argument that is refused together with
# --install -- so it can render to stdout and can never write a crontab. It
# does not weaken the v4.27 rejection for any normal run.
MIGRATE_LEGACY=0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The single crontab writer. Sourced from beside this script, not from
# $REPO_DIR: REPO_DIR names where the JOBS live (it can be overridden to point
# at an account's checkout), while the library must be the one that came with
# this copy of gen-cron.sh.
[ -r "$SCRIPT_DIR/lib-cron.sh" ] || { echo "gen-cron.sh: cannot read $SCRIPT_DIR/lib-cron.sh -- the checkout is incomplete" >&2; exit 1; }
# shellcheck disable=SC1090
source "$SCRIPT_DIR/lib-cron.sh"

# Captured BEFORE defaulting, because "was this given?" cannot be recovered
# afterwards -- once REPO_DIR holds SCRIPT_DIR there is no telling whether the
# environment said so or the default did.
REPO_DIR_ENV="${REPO_DIR:-}"
NOTIFY_SCRIPT_ENV="${NOTIFY_SCRIPT:-}"
WARN_SCRIPT_ENV="${WARN_SCRIPT:-}"
DIGEST_SCRIPT_ENV="${DIGEST_SCRIPT:-}"
CRON_LOG_ENV="${CRON_LOG:-}"

REPO_DIR="${REPO_DIR:-$SCRIPT_DIR}"
NOTIFY_SCRIPT="${NOTIFY_SCRIPT:-/root/scripts/notify-fail.sh}"
WARN_SCRIPT="${WARN_SCRIPT:-/root/scripts/notify-warn.sh}"
DIGEST_SCRIPT="${DIGEST_SCRIPT:-/root/scripts/alert-digest.sh}"
# [alerts] digest_time in the host settings file (F10 in the GUI) -- the env still wins.
_st_dig="$(settings_time_to_cron "$(settings_get alerts.digest_time 07:00)" 2>/dev/null)" || _st_dig=""
DIGEST_SCHEDULE="${DIGEST_SCHEDULE:-${_st_dig:-0 7 * * *}}"
# D6 (audit 2026-12-04): root's log is the default only for root. Run as another account
# (the delegated one, with no CRON_LOG= and no [defaults] cron_log), the jobs log to that
# account's home -- /root/scripts is not writable there, and every job line would name it.
if [ -z "${CRON_LOG:-}" ] && [ "$(id -u)" -ne 0 ] && [ -n "${HOME:-}" ]; then
    CRON_LOG="$HOME/cron.log"
fi
# The same for the alert scripts (lab 2026-12-06): a manual --install as the delegated
# account wrote --notify=/root/scripts/notify-fail.sh into its own crontab. These are the
# values zfs-backup.sh passes for that account (its home's scripts, no digest of its own).
if [ "$(id -u)" -ne 0 ] && [ -n "${HOME:-}" ]; then
    [ -n "$NOTIFY_SCRIPT_ENV" ] || NOTIFY_SCRIPT="$HOME/notify-fail.sh"
    [ -n "$WARN_SCRIPT_ENV" ]   || WARN_SCRIPT="$HOME/notify-warn.sh"
    [ -n "$DIGEST_SCRIPT_ENV" ] || DIGEST_SCRIPT=none
fi
CRON_LOG="${CRON_LOG:-/root/scripts/cron.log}"
# The install lock lives in the project's SHARED lock directory, not /var/run.
#
# /var/run is root-only, and the managed block belongs to the DELEGATED
# ACCOUNT -- so the default path made `gen-cron.sh --install` unusable by the
# very identity that owns what it installs. Worse, a single earlier root-side
# run left a root-owned 0644 file there that the account could not open even
# once, permanently. Hit live on pve0 2026-08-07 while covering its uncovered
# guests, and the same shape lib-cron.sh already documents from site-a
# pve1 2026-08-06.
#
# No fallback to the old path if the shared directory is missing: lib-cron.sh
# refuses in that case anyway (cron_lock_acquire), so --install already fails
# there -- this only moves the failure earlier, with a message that names the
# fix. A silent fallback would split the lock namespace, which is exactly what
# a lock exists to prevent.
LOCKFILE="${GEN_CRON_LOCKFILE:-$CRON_LOCK_DIR/gen-cron.install.lock}"
# How many trailing lines of a failed job's output travel into the alert. Enough
# for a ZFS error plus the line that provoked it, short enough that a mail stays
# a mail even when eight datasets fail in one run.
_st_det="$(settings_get alerts.output_lines 8)"
case "$_st_det" in ''|*[!0-9]*) _st_det=8 ;; esac
DETAIL_LINES="${DETAIL_LINES:-$_st_det}"
MARKER_NAME="zfs-backup-managed"
MARKER_TAIL="(generated by gen-cron.sh -- do not hand-edit, re-run gen-cron.sh instead)"
MARKER_BEGIN="# BEGIN $MARKER_NAME $MARKER_TAIL"
MARKER_END="# END $MARKER_NAME"

RECONCILE=0
declare -a JOB_LINES=()
declare -a RETAIN_LINES=()
declare -a MONITOR_LINES=()
declare -A MON_STAGGER=()   # #224: peer -> remote monitor lines emitted so far (minute offset)
# Global -P fragment built from [excluded:] sections; empty means "defaults".
PROTECT_FLAGS=""

SEP=$'\x1c'   # field separator inside one encoded entity string
LSEP=$'\x1e'  # entity separator inside one group's member list

declare -A INI=()
declare -a SECTION_ORDER=()
declare -A SECTION_KIND=()    # header -> defaults|template|dataset|prune
declare -A SECTION_NAME=()    # header -> the name after ':' (path/tier/scope); "" for defaults
declare -A SEEN_SECTION=()
CUR_SECTION=""

declare -A TIER_LETTER=( [hourly]=H [daily]=D [weekly]=W [monthly]=M [yearly]=Y [annual]=Y )
###############################################################################
#END 1

###############################################################################
#BEGIN 2 [HELPERS]
###############################################################################
die() { echo "gen-cron.sh: error: $*" >&2; exit 1; }
# stderr, never stdout: stdout IS the crontab block, and `gen-cron.sh > file` or
# --install must not have a diagnostic land inside it.
warn() { echo "gen-cron.sh: warning: $*" >&2; }

usage() {
    cat <<'EOF'
gen-cron.sh -- generate a crontab block for snapsend.sh/delsnaps.sh from an
INI config of typed sections (config format v4).

Usage: gen-cron.sh [-c CONFIG] [--install] [-V]
  -c <FILE>   Config file (default: jobs.<hostname -s>.conf next to this script)
  --install   Install/replace the managed block in this user's crontab
              (idempotent). Without it, the block is printed to stdout.
  --uninstall Remove the managed block from this user's crontab and stop.
              Needs no -c: the usual reason to want this is that the config
              is gone or wrong. Removes the SCHEDULE only -- the config file
              and the datasets are named and left alone.
  -V          Print version and exit
  -h          Print this help

  --reconcile          READ-ONLY: compare what the config backs up against what
                       actually exists on this host, and exit non-zero if a
                       dataset has no SEND job. "Covered" means a send job
                       exists -- a dataset with only a prune rule is being
                       trimmed, not backed up. Answers a real failure: a guest
                       created after the config was written ran with zero
                       automated snapshots because nothing ever compared those
                       two facts. Needs zfs on this host. Edits nothing.
  --migrate-recursion  Rewrite a pre-v4.27 config that spelled recursion as
                       -r/-R inside a free-form `flags` into the section's own
                       `recursive =`, and show the before/after crontab so the
                       result can be diffed before it is installed. One-off
                       migration, not a routine mode.
  --job-list=FILE      Also write what each job line does, as data, into FILE; the
                       block is unchanged. Read by the guards' --compare only.

Section types (header split on first ':'):
  [defaults]              host_label, optional dst
  [template:<tier>]       a tier's cadence + retention policy
  [relation:<name>]       ONE relationship's whole policy (tiers, target_/source_
                          numbers); its sections say `relation = <name>` instead
                          of use_template. See expand_relations.
  [dataset:<path>]        owned dataset: create+send/pull (dst=push, src=pull)
                          + inline self-prune (own path)
  [prune:<scope>]         standalone additive prune (recursive=/clear_cut= opt-in)
  [prune-bookmarks:<scope>]  age-based cleanup of orphaned snapsend/snapget bookmarks

Staleness monitoring (check-snap-age.sh) is NOT a section type -- set
monitor_warn/monitor_crit on a [template:] and it rides every [dataset:]/
[prune:] tier that already resolves that template's 'pattern'.

See the comment header of this script for the full field reference.
EOF
}

# -A only ever pays off over a real link, and gen-cron already knows whether
# there is one -- it just resolved 'dst'. So it adds the flag itself instead of
# leaving it to be remembered per dataset: forgetting it is silent, and the whole
# point of -A is to make a decision nobody remembers to make.
#
# "Remote" is decided by the SAME test snapsend.sh/snapget.sh use: a ':' in the
# target (see their section 5B). ZFS does allow ':' inside a dataset name, so
# this is not a bulletproof reading of the string -- it is deliberately the
# CONSUMER's reading, because what decides whether -A can measure anything is
# whether the script receiving this line opens an ssh connection, not what is
# theoretically nameable.
#
# 'autotune = no' opts out. 'yes' is not the opposite of that: it means "where it
# applies", so a [defaults] covering both local and remote datasets stays valid
# instead of failing on the local ones.
#
# Validation lives in lint_autotune, NOT here: this function is called inside a
# command substitution, where die() would exit the subshell and leave the script
# running with rc=0 and the flag quietly dropped. Caught by
# negative/autotune-bad-value, which is why it is a separate call.
lint_autotune() {
    local want="$1" ctx="$2"
    case "$want" in
        ""|yes|on|1|auto|no|off|0) return 0 ;;
        *) die "$ctx: autotune='$want' -- expected yes or no" ;;
    esac
}

maybe_add_autotune() {
    local flags="$1" dst="$2" want="$3" tok
    case "$want" in
        no|off|0) printf '%s' "$flags"; return 0 ;;
    esac
    # Local target: nothing to measure, and snapsend would drop compression
    # anyway (v2.32+). '@' with no ':' is snapsend/snapget's SYNC mode (bare
    # user@host, mirrors to the identical path) -- just as remote as host:base,
    # so it must not be misread as local here.
    case "$dst" in
        *:*|*@*) ;;
        *)   printf '%s' "$flags"; return 0 ;;
    esac
    for tok in $flags; do
        case "$tok" in
            -A) printf '%s' "$flags"; return 0 ;;
            # An explicit compressor beats -A inside snapsend, which then logs
            # that it stood down. Adding -A here would emit a cron line that
            # announces a no-op on every run, so honour the flag and say nothing.
            -z|-Z|-g) printf '%s' "$flags"; return 0 ;;
        esac
    done
    if [ -n "$flags" ]; then printf '%s -A' "$flags"; else printf -- '-A'; fi
}

# quiesce = agent|sync|auto|no, each optionally with ',degrade'. Unlike -A this
# is NOT inferred: whether a guest can
# be frozen depends on what runs inside it and how much a brief write stall costs
# there, and neither is visible from a dataset name. So it is opt-in per dataset.
#
# Validated outside the command substitution that uses it -- see lint_autotune for
# why that separation is not optional.
#
# A pull dataset's snapshot is created on the REMOTE host (snapget.sh ssh's over
# and runs `zfs snapshot` there), so quiescing it means freezing across that same
# ssh hop and thawing reliably even if the connection drops mid-run. That used to
# be rejected outright, because snapget.sh had no -q at all and generating the
# flag anyway would only have produced a cron line it could not parse.
#
# snapget.sh v2.65 implements it (see the REMOTE QUIESCE section in
# lib-zfs-snap.sh): the whole freeze/snapshot/thaw runs in ONE remote invocation
# carrying its own EXIT trap and a detached deadman, which is what makes the thaw
# survive a lost connection. So pull is allowed now -- with one caveat this
# generator CAN check and one it cannot:
#
#   can  -- `sync` on a pull dataset is still refused below: the container
#           fallback is a `pct exec` flush, and there is no reason to schedule
#           one across an ssh hop when the same host could push instead.
#   cannot -- whether the SOURCE account is privileged enough. `qm`/`pct` need
#           root there (measured: a delegated account cannot even read
#           /etc/pve/qemu-server/<id>.conf), and this generator has no way to
#           know which account the job will authenticate as, let alone what it
#           may run. snapget.sh checks it at RUN time and fails loudly rather
#           than silently taking a crash-consistent snapshot -- which is the
#           right place for it, but means a config can generate cleanly here and
#           still need `--as=root` (or a sudo rule) on the peer to work.
lint_quiesce() {
    local want="$1" ctx="$2" direction="$3" mode="$1" qual=""
    # `<mode>[,strict|,degrade]` (docs/design/quiesce-degrade.md). The qualifier
    # is split off HERE so every rule below keeps reading a bare mode -- in
    # particular the pull/sync rule, which must reject `sync,degrade` on a pull
    # for exactly the reason it rejects `sync`. The engines parse the same
    # grammar with quiesce_parse_mode (lib-zfs-snap.sh); this is the config-time
    # half, and the two must accept the same set or a config would generate
    # cleanly and fail at run time.
    #
    # Since the owner's 2026-08-27 direction the DEFAULT is to degrade -- a
    # failed freeze still produces a snapshot, named `_crash_` and exiting 8 --
    # so `,degrade` is accepted and redundant, and `,strict` is the field that
    # actually changes anything: it restores the old refusal.
    case "$want" in
        *,*)
            mode="${want%%,*}"
            qual="${want#*,}"
            case "$qual" in
                degrade|strict) ;;
                *) die "$ctx: quiesce='$want' -- ',$qual' is not a qualifier. There are two, and each may appear at most once: ',strict' takes NO snapshot when the freeze fails, and ',degrade' takes a crash-consistent one -- which is the default since 2026-08-27, so writing it changes nothing." ;;
            esac
            case "$mode" in
                no) die "$ctx: quiesce='no,$qual' -- ',$qual' says what to do when a freeze FAILS, and 'no' never freezes, so the pair asks for nothing. Either name the mode you want quiesced, or drop the field." ;;
            esac ;;
    esac
    # `want` stays the RAW field from here on, so every message below quotes what
    # the operator actually wrote; the rules read `mode`, which is the same thing
    # with any qualifier removed.
    case "$mode" in
        ""|no) return 0 ;;
        agent|auto)
            return 0
            ;;
        sync)
            [ "$direction" = "pull" ] && die "$ctx: quiesce='$want' on a pull dataset -- sync is the CONTAINER fallback (a 'pct exec <id> -- sync' flush, not a freeze), and running it across an ssh hop buys nothing a push job on that host would not do better. Use quiesce=agent/auto for VMs, or run this dataset as a push job."
            return 0
            ;;
        fs) die "$ctx: quiesce=fs is gone -- ZFS does not implement FIFREEZE, so no ZFS mountpoint can be frozen from the host. Use quiesce=sync for containers (a flush, not a freeze)" ;;
        *) die "$ctx: quiesce='$want' -- expected no, agent, sync or auto, each optionally with ',strict' or ',degrade'" ;;
    esac
}

# -e means "use the snapshot that is already there", so there is nothing being
# created for a freeze to make consistent. Emitting -q anyway would put a promise
# in the crontab that the run cannot keep.
# #P11/#D13 (2026-12-20): quiesce_skip = guest numbers of this section's tree that are NOT frozen
# ("106" or "101 106" or "101,106"). It rides on the -q value as ',skip=101:106', so the engine
# reads it with the mode; without a freezing mode it asks for nothing and is left out.
quiesce_skip_norm() {   # <quiesce_skip value> <context> -> "101 106" (canonical numbers, once each)
    local s="$1" id out=""
    # B38 F6: the raw value is checked before it is split -- an unquoted '*' or '10?' would
    # otherwise expand against the files of the working directory (a file '106' -> VM 106).
    [[ "$s" =~ ^[0-9,[:space:]]*$ ]] || die "$2: quiesce_skip='$s' -- Proxmox guest numbers only, e.g. 'quiesce_skip = 106' or '101 106'"
    for id in ${s//,/ }; do
        case "$id" in
            *[!0-9]*) die "$2: quiesce_skip='$s' -- Proxmox guest numbers only, e.g. 'quiesce_skip = 106' or '101 106'" ;;
        esac
        # '0106' is VM 106. B38 F4: zeros go as text, never by arithmetic (it wraps at 2^64
        # onto another guest); the rest must be a Proxmox VMID (pve_verify_vmid).
        id="${id#"${id%%[!0]*}"}"
        [[ "$id" =~ ^[1-9][0-9]{2,8}$ ]] || die "$2: quiesce_skip='$s' -- Proxmox guest numbers only (100..999999999), e.g. 'quiesce_skip = 106' or '101 106'"
        case " $out " in *" $id "*) ;; *) out="${out:+$out }$id" ;; esac
    done
    printf '%s' "$out"
}
quiesce_with_skip() {   # <quiesce value> <quiesce_skip value> <context> -> the -q value
    local q="$1" out
    out="$(quiesce_skip_norm "$2" "$3")" || exit 1
    [ -n "$out" ] || { printf '%s' "$q"; return 0; }
    case "$q" in ""|no) printf '%s' "$q"; return 0 ;; esac
    printf '%s,skip=%s' "$q" "${out// /:}"
}
# REV-20261220-B38 F2: a -q written in 'flags' wins over the 'quiesce' field (maybe_add_quiesce
# keeps it as it is), so a skip list next to it would be shown and checked but never reach the
# engine -- the VM would be frozen after all. Such a section is refused at render, nothing is
# installed; the explicit flag's own strict/degrade is not rewritten behind its back.
quiesce_skip_flags_conflict() {   # <raw flags> <quiesce_skip value> <context>
    [ -n "${2//[ ,]/}" ] || return 0
    local pairs
    pairs="$(flags_opt_pairs "$1")" || die "$3: could not read flags='$1' to check it against quiesce_skip"
    local letters; letters=$'\n'"$(printf '%s\n' "$pairs" | cut -f1)"$'\n'
    if [[ "$letters" == *$'\n'q$'\n'* ]]; then
        die "$3: quiesce_skip = $2 next to a -q in flags='$1' -- that -q would still freeze VM $2. Put the mode in 'quiesce =' (auto, auto,strict, auto,degrade) and take -q out of flags"
    fi
}

maybe_add_quiesce() {
    local flags="$1" want="$2" tok
    case "$want" in
        ""|no) printf '%s' "$flags"; return 0 ;;
    esac
    for tok in $flags; do
        case "$tok" in
            -q) printf '%s' "$flags"; return 0 ;;
        esac
    done
    if [ -n "$flags" ]; then printf '%s -q %s' "$flags" "$want"; else printf -- '-q %s' "$want"; fi
}

# The OPTION LETTERS in a free-form flags string, one per line, read the way
# the engine's own `getopts` reads them (REV-20260807-054 acceptance
# condition 1).
#
# Scanning for a whole token like "-R" is not equivalent and never was: getopts
# accepts bundled short options, so `-Rv 3` means -R -v 3, and a check that
# only ever compares complete tokens lets the exact same policy back in under
# a different spelling. It is also wrong in the other direction -- an option
# ARGUMENT is not an option, and `-m -R-daily_` carries no -R at all.
#
# So this walks characters and consults the engine's own optstrings for which
# letters take an argument. The two engines differ (snapget has -Q, snapsend
# has neither), and the union is used deliberately: a letter that takes an
# argument in EITHER engine must consume one here, or a pull-side flags string
# would be mis-scanned by a push-side reading of it. Being too eager to treat
# something as an argument can only ever make this MISS a letter, so the
# recursion check that depends on it is written to fail closed separately.
#
# THE LIST DRIFTED ONCE, WHICH IS WHY IT IS TRANSCRIBED IN FULL HERE. -E (the
# excluded snapshot family) takes an argument in both engines' `while getopts`
# lines and was missing from this union until 2026-08-31. The consequence was
# not a missed letter but INVENTED ones: `-Erepl_` is the bundled spelling both
# engines accept for `-E repl_`, and walking it with E as a boolean read the
# family name itself as options -- E, r, e, p and an argument `l_`. The phantom
# `r` then hit lint_flags, so a config excluding a family whose name begins
# with `r` was refused for declaring recursion it never declared. Measured
# both ways: `flags = "-Erepl_"` was refused, `flags = "-E repl_"` -- the same
# invocation, spaced -- rendered.
#
# Transcribe from the `while getopts` line, NOT from the OPTSTRING variable
# above it: those two have themselves drifted apart in both engines (the
# variable is missing E: and t), and the getopts line is the one that parses.
#
#   arg-taking (union): m l v j p k q Q T o x c b X K O L E
#   boolean    (union): e z Z g N r R t n i H u U f w V A F S
FLAGS_ARG_LETTERS='mlvjpkqQToxcbXKOLE'
# One grammar, two views. flags_opt_pairs does the getopts-equivalent walk and
# yields "<letter><TAB><argument>"; flags_opt_letters is the letters-only view of
# the SAME walk, so there is no second implementation to keep in step.
#
# REV-20260808-074 follow-up: --reconcile had grown its own token walker that
# recognised only `-S`, `-X` and `-Xpat` as whole tokens. Legal clustered
# spellings the engine accepts -- `-eS`, `-SX drop$` -- were misread, and the
# skipped parent or excluded child came back COVERED. That is the same defect
# REV-20260808-069 fixed in the engines' own pre-pass, rewritten by hand a
# second time. Hence: extract, do not re-implement.
flags_opt_pairs() {   # <flags string> -> "<letter>	<argument>" per option
    local tok rest c want_arg=0 pending="" toks=()
    # REV-20261106-190 r2: split on IFS but never expand a token as a pathname.
    # 'for tok in $1' globbed, so '-E a*b' became '-E axb' whenever a file named
    # axb sat in the working directory, and the family check passed on a name
    # the config does not hold. read -a splits the same way and does not glob.
    read -r -d '' -a toks <<< "$1" || true
    for tok in "${toks[@]}"; do
        if [ "$want_arg" -eq 1 ]; then
            printf '%s	%s
' "$pending" "$tok"; want_arg=0; pending=""; continue
        fi
        case "$tok" in
            --) break ;;          # end of options, same as getopts
            -?*) rest="${tok#-}" ;;
            *) continue ;;        # a positional, or an argument we did not consume
        esac
        while [ -n "$rest" ]; do
            c="${rest%"${rest#?}"}"
            rest="${rest#?}"
            case "$FLAGS_ARG_LETTERS" in
                *"$c"*)
                    # The argument is the remainder of this token if there is
                    # one, otherwise the next token. Either way nothing left in
                    # this token is an option letter.
                    if [ -n "$rest" ]; then
                        printf '%s	%s
' "$c" "$rest"; rest=""
                    else
                        pending="$c"; want_arg=1
                    fi
                    ;;
                *) printf '%s	
' "$c" ;;
            esac
        done
    done
}

flags_opt_letters() {   # <flags string> -> option letters, one per line
    flags_opt_pairs "$1" | cut -f1
}

# ------------------------------------------------------------------------------
# LINK FIELDS -- bandwidth, compression, cipher.
# ------------------------------------------------------------------------------
# These three describe the LINK a dataset flies over. They are not the policy it
# obeys (retention, schedules, prefixes) and not the identity it connects with
# (keys, pinned host key, port), and until now they had no field of their own:
# the only way to express any of them was to hand-write the engine letter inside
# the free-form 'flags' string -- the same string that carries the pairing key
# and the host-key alias. That single sack is why 'flags' is relationship-owned
# and profile-forbidden, and therefore why no layer above a hand edit could say
# "cap this peer at 2 MB/s" at all.
#
# Naming them does not move the decision, it just gives it a home: each field
# renders exactly the token an operator would have typed, so a section carrying
# `bandwidth = 2500k` produces the same engine invocation as one carrying
# flags="... -b 2500k".
#
# [dataset:] ONLY, deliberately. A [template:]/[defaults] is a policy carrier
# shared by every dataset that names it, and those datasets do not share a
# destination -- the same retention serves a gigabit LAN and a 20 Mbit VPN. A
# link value inherited from a policy layer would be applied to links nobody
# looked at, which is the opposite of what naming the field is for.
#
# ONE OPTION, ONE HOME. If 'flags' already carries the letter one of these
# fields renders, that is REFUSED rather than merged, deduplicated or silently
# preferred. Two sources of truth for one engine option is precisely the
# condition this split exists to end, and picking a winner would hide it.
#
# Sets LINK_CONFLICT to the offending letter when it returns 0.
link_flag_letter_present() {   # <flags> <letters, as one string> -> 0 when present
    LINK_CONFLICT=""
    local have
    for have in $(flags_opt_letters "$1"); do
        case "$2" in *"$have"*) LINK_CONFLICT="$have"; return 0 ;; esac
    done
    return 1
}

# Validated OUTSIDE the command substitution that renders -- see lint_autotune
# for why that separation is not optional (a die() inside $( ) exits the
# subshell and leaves the run going with the flag quietly dropped).
#
# The accepted rate spec is snapsend.sh's own (its -b validation, "expected an
# mbuffer rate"): digits with an optional b/k/M/G suffix, BYTES per second.
# Refusing the same strings here means a typo is caught while generating rather
# than mid-transfer on the first run, after the snapshot has been taken.
lint_link_bandwidth() {   # <value> <flags> <ctx>
    local val="$1" flags="$2" ctx="$3"
    [ -z "$val" ] && die "$ctx: 'bandwidth' is present but blank -- give it an mbuffer rate (e.g. 2500k), or remove the line to keep the link uncapped"
    case "$val" in
        -*) die "$ctx: bandwidth='$val' -- give the RATE only; the '-b' is what this field renders for you" ;;
    esac
    [[ "$val" =~ ^[0-9]+[bkKmMgG]?$ ]] \
        || die "$ctx: bandwidth='$val' -- expected an mbuffer rate: a plain number of BYTES per second, or one with a b/k/M/G suffix (e.g. 2M, 500k). Note BYTES, not bits: a 20 Mbps link is 2M."
    link_flag_letter_present "$flags" b \
        && die "$ctx: 'bandwidth' is set and 'flags' already carries -b -- one option, one home. Drop the -b from 'flags' and keep the field."
    return 0
}

# zstd/gzip/none, spelled as compressors rather than as letters. 'default' and
# an omitted field are the same thing: whatever the engine decides for this
# destination (compression is on by default over a remote link, off locally).
#
# A local destination is NOT warned about here, deliberately: this field renders
# -Z/-g into the flags string, and lint_flags -- which runs after the render --
# already says exactly that about a compressor on a local dst. Saying it twice
# for one condition trains an operator to skim warnings, and the field's job is
# to be indistinguishable from the hand-written letter it replaces.
lint_link_compression() {   # <value> <flags> <ctx>
    local val="$1" flags="$2" ctx="$3"
    case "$val" in
        zstd|gzip|none|default) ;;
        "") die "$ctx: 'compression' is present but blank -- expected zstd, gzip, none or default, or remove the line" ;;
        *) die "$ctx: compression='$val' -- expected zstd, gzip, none or default" ;;
    esac
    link_flag_letter_present "$flags" zZgN \
        && die "$ctx: 'compression' is set and 'flags' already carries -$LINK_CONFLICT -- one option, one home. Drop the compressor letter from 'flags' and keep the field."
    return 0
}

# The ssh cipher list, passed straight through to ssh -c. Not enumerated here:
# which ciphers exist is the local OpenSSH build's answer, not this generator's,
# and an allow-list would go stale against a host we cannot see. Only the shape
# is checked -- one token, no spaces, no leading dash -- so a mistyped field
# cannot smuggle a second ssh option in behind the -c.
lint_link_cipher() {   # <value> <flags> <ctx> <dst-or-src spec>
    local val="$1" flags="$2" ctx="$3" spec="$4"
    [ -z "$val" ] && die "$ctx: 'cipher' is present but blank -- name a cipher (e.g. aes128-gcm@openssh.com), or remove the line"
    case "$val" in
        -*) die "$ctx: cipher='$val' -- give the cipher only; the '-c' is what this field renders for you" ;;
        *[[:space:]]*) die "$ctx: cipher='$val' -- one ssh -c argument, no spaces (a comma-separated list is one argument: 'a,b')" ;;
        *[!A-Za-z0-9,@.=_-]*) die "$ctx: cipher='$val' -- expected an ssh cipher name or comma-separated list" ;;
    esac
    link_flag_letter_present "$flags" c \
        && die "$ctx: 'cipher' is set and 'flags' already carries -c -- one option, one home. Drop the -c from 'flags' and keep the field."
    case "$spec" in
        *:*|*@*) ;;
        *) warn "$ctx: cipher=$val on a LOCAL destination -- no ssh connection is opened for a local send, so this has no effect" ;;
    esac
    return 0
}

# The renderers. Deliberately dumb: every decision was made in the lint above,
# so these cannot fail and are safe inside a command substitution.
add_link_flags() {   # <flags> <bandwidth> <compression> <cipher> -> flags
    local flags="$1" bw="$2" comp="$3" ciph="$4"
    case "$comp" in
        zstd) flags="${flags:+$flags }-Z" ;;
        gzip) flags="${flags:+$flags }-g" ;;
        none) flags="${flags:+$flags }-N" ;;
    esac
    [ -n "$ciph" ] && flags="${flags:+$flags }-c $ciph"
    [ -n "$bw" ] && flags="${flags:+$flags }-b $bw"
    printf '%s' "$flags"
}

# ------------------------------------------------------------------------------
# SCOPE FIELDS -- passive, exclude_family, exclude_child_<n>.
# ------------------------------------------------------------------------------
# The second half of the split the link fields started. What was left in 'flags'
# after 2026-08-24 was two unrelated things wearing one name:
#
#   IDENTITY   -K -k -O -p    the key, the pinned host key, the port. Genuinely
#                             the relationship's, and the reason 'flags' is
#                             profile-forbidden.
#   DECISIONS  -e -E -X       what this relationship TAKES: whether it authors
#                             snapshots or adopts somebody else's family, which
#                             families it refuses to adopt, which children it
#                             leaves behind.
#
# The three decisions are not identity and not policy. They describe the data:
# whether the source is somebody else's to stamp, and which parts of it are ours
# to carry. Naming them takes them out of the identity sack, which is the whole
# point -- with them gone, 'flags' is identity and nothing else, and stays
# profile-forbidden for a reason rather than for a mechanism.
#
# [dataset:] ONLY, and profile-forbidden for now. This is a narrower rule than
# these fields will eventually want: docs/project/PROFILE-VARIABLE-INVENTORY.md
# argues they are the natural place for a profile DEFAULT ("the archival profile
# is flat and passive"), overridden per relationship. That needs two things this
# change does not have -- a template layer to inherit from, and a CLI that can
# tell "the operator said no" from "the operator said nothing", which today's
# boolean --passive cannot. Forbidding is the reversible direction: widening
# later is a line, narrowing later breaks profiles people wrote.
#
# ONE OPTION, ONE HOME, exactly as for the link fields: the same option arriving
# from both 'flags' and a field is refused rather than merged. The check reads
# 'flags' with the getopts-equivalent walk, so a bundled -eS is caught and an
# argument that merely looks like a letter (-m e-daily_) is not.

# Sets LINK_CONFLICT via link_flag_letter_present, whose message wording differs
# per field; the letters are e (passive), E (excluded family), X (excluded child).
lint_scope_passive() {   # <value> <flags> <ctx>
    local val="$1" flags="$2" ctx="$3"
    case "$val" in
        yes|no) ;;
        "") die "$ctx: 'passive' is present but blank -- expected yes or no, or remove the line" ;;
        *) die "$ctx: passive='$val' -- expected yes or no" ;;
    esac
    # Checked for `no` as well as for `yes`, unlike the link fields, because
    # `no` renders NOTHING: a section saying `passive = no` next to a hand
    # written -e produces a passive job while its own field denies it. That is
    # worse than a duplicated token -- there is no duplicate to trip over, just
    # a config that reads the opposite of what it does.
    link_flag_letter_present "$flags" e \
        && die "$ctx: 'passive = $val' and 'flags' already carries -e -- one option, one home. Drop the -e from 'flags' and keep the field$([ "$val" = no ] && printf ', which is what makes this section non-passive; today it says no and sends -e anyway')."
    return 0
}

# A comma-separated list, the same spelling monitor_exclude already uses for the
# same values -- and safe for the same reason: a snapshot name cannot contain a
# comma, so the separator can never appear inside an entry. (The child excludes
# below are REGULAR EXPRESSIONS and get no such guarantee, which is why they are
# numbered rather than listed.)
# A snapshot FAMILY name (a prefix such as autosnap_, __replicate_, vzdump):
# characters ZFS allows in a snapshot name, minus the space, not starting with
# '-'. One grammar for exclude_family and for -E in 'flags' (REV-20261106-190);
# zfs-backup.sh add-replica holds the same pattern.
family_name_ok() {
    case "$1" in ''|-*|*[!A-Za-z0-9_.:-]*) return 1 ;; esac
    return 0
}

lint_scope_exclude_family() {   # <value> <flags> <ctx>
    local val="$1" flags="$2" ctx="$3"
    [ -z "$val" ] && die "$ctx: 'exclude_family' is present but blank -- name at least one snapshot family, or remove the line"
    # IFS is restored before the collision check below, and that is not tidiness.
    # link_flag_letter_present splits flags_opt_letters' NEWLINE-separated output
    # with `for`, so leaving IFS=, in place made the whole letter list one word
    # and the check silently found nothing -- measured: `flags = "-K /k -E fam"`
    # plus `exclude_family = other` rendered a line carrying both -E options
    # instead of being refused.
    local one oldifs="$IFS"
    IFS=,
    for one in $val; do
        [ -n "$one" ] || { IFS="$oldifs"; die "$ctx: exclude_family='$val' has an empty entry -- a stray comma, most likely"; }
        case "$one" in
            -*) IFS="$oldifs"; die "$ctx: exclude_family='$val' -- give the family NAME only; the '-E' is what this field renders for you" ;;
            *[[:space:]]*) IFS="$oldifs"; die "$ctx: exclude_family='$val' -- one family per comma-separated entry, no spaces" ;;
        esac
        family_name_ok "$one" || { IFS="$oldifs"; die "$ctx: exclude_family='$val' -- '$one' is not a snapshot family name (letters, digits, _ . : -)"; }
    done
    IFS="$oldifs"
    link_flag_letter_present "$flags" E \
        && die "$ctx: 'exclude_family' is set and 'flags' already carries -E -- one option, one home. Drop the -E from 'flags' and keep the field."
    return 0
}

# One child exclusion. NUMBERED, not comma-separated, because the value is a
# regular expression and a regex may legally contain any separator anyone would
# pick -- `automated_(a|b)` has the pipe, `x{2,3}` has the comma. The client
# record numbers them (EXCLUDE_1..n) for exactly this reason; the config now
# spells it the same way.
lint_scope_exclude() {   # <value> <n> <flags> <ctx>
    local val="$1" n="$2" flags="$3" ctx="$4"
    [ -z "$val" ] && die "$ctx: 'exclude_child_$n' is present but blank -- give it a pattern, or remove the line"
    # Only `-X` is refused, NOT every leading dash: unlike a rate or a cipher, a
    # regular expression may legitimately start with one (`-swap$` matches a
    # child whose name ends in -swap). Refusing those would make the field
    # unable to express the exclusions the CLI already accepts.
    case "$val" in
        -X*) die "$ctx: exclude_child_$n='$val' -- give the pattern only; the '-X' is what this field renders for you" ;;
    esac
    # Only the first one checks 'flags': the message is about the string as a
    # whole and saying it once per numbered field would be three copies of one
    # complaint.
    [ "$n" = 1 ] || return 0
    link_flag_letter_present "$flags" X \
        && die "$ctx: 'exclude_child_1' is set and 'flags' already carries -X -- one option, one home. Drop the -X from 'flags' and keep the fields."
    return 0
}

# VALIDATION AND COLLECTION ARE TWO FUNCTIONS, and that separation is not a
# style choice -- it is the rule stated above lint_link_bandwidth, learned again
# here. The first cut did both in one function that the renderer called inside
# `$( )`. Its `die` killed the SUBSHELL, printed the refusal to stderr, and left
# the run going with whatever had been collected before it: measured, a config
# with exclude_child_1 and exclude_child_3 printed
#
#   error: 'exclude_child_2' is missing but 'exclude_child_3' is present
#
# and then emitted a cron line carrying `-X a`, exit 0. A refusal that renders
# the job anyway is worse than no refusal -- the operator's third exclusion was
# gone and the generator said so in a message it did not act on.
#
# So: this half runs OUTSIDE any substitution and may die; the collector below
# is dumb and safe inside one.
#
# The GAP is what makes the numbering a contract rather than a convention.
# exclude_child_1 + exclude_child_3 with no exclude_child_2 would otherwise stop at the gap and
# drop the third silently, which is the failure mode a numbered grammar exists
# to avoid: the operator wrote an exclusion and the job does not carry it.
lint_scope_excludes() {   # <section header> <flags> <ctx>
    local sec="$1" flags="$2" ctx="$3" n=1 highest=0 key
    for key in "${!INI[@]}"; do
        case "$key" in "${sec}${SEP}exclude_child_"[0-9]*)
            key="${key##*"$SEP"exclude_child_}"
            case "$key" in *[!0-9]*) continue ;; esac
            [ "$key" -gt "$highest" ] && highest="$key" ;;
        esac
    done
    [ "$highest" -eq 0 ] && return 0
    # The key is built into a VARIABLE before the lookup, and that is for the
    # allow-list test in test/run.sh rather than for readability: it scrapes
    # `ini_has "$sec" <word>` out of this file and checks the word against
    # --dump-fields. A literal "exclude_child_$n" is scraped as the field `exclude_child_`,
    # which is not a field and never can be -- the numbered family cannot appear
    # in --dump-fields, which enumerates static names. Coverage for these fields
    # comes from test/scopefields instead, which asserts the allow-list arm
    # directly (`exclude_child_x` is refused, `exclude_child_2` is not).
    local fld
    while [ "$n" -le "$highest" ]; do
        fld="exclude_child_$n"
        ini_has "$sec" "$fld" \
            || die "$ctx: 'exclude_child_$n' is missing but 'exclude_child_$highest' is present -- number the exclusions from 1 with no gaps, or the ones above the gap are silently dropped"
        lint_scope_exclude "$(ini_get "$sec" "$fld")" "$n" "$flags" "$ctx"
        n=$((n + 1))
    done
}

# Every decision was made in the lint above, so this cannot fail.
#
# ini_get prints WITHOUT a trailing newline (every other caller wants it that
# way, inside a command substitution). One line per value is this function's
# whole contract, so the newline is added here -- without it `-swap$` and `/tmp`
# ran together and arrived at the engine as one pattern.
scope_exclude_values() {   # <section header> -> one pattern per line
    local sec="$1" n=1 fld
    while fld="exclude_child_$n"; ini_has "$sec" "$fld"; do
        printf '%s\n' "$(ini_get "$sec" "$fld")"
        n=$((n + 1))
    done
}

# Deliberately dumb, same contract as add_link_flags: every decision was made in
# the lint above, so this cannot fail and is safe inside a command substitution.
#
# ORDER MATTERS ONLY FOR THE DIFF, not for the engines: getopts does not care,
# but a re-activated relationship whose cron line reorders its own flags shows up
# as churn in every crontab diff on the estate. So this renders in the order
# zfs-backup.sh's string always had -- child excludes, then passivity, then the
# families it excludes -- and a section that names the fields produces the same
# line as one that hand-wrote them.
add_scope_flags() {   # <flags> <passive> <exclude_family> <excludes, NL-separated> -> flags
    local flags="$1" passive="$2" exsnap="$3" excl="$4" one
    if [ -n "$excl" ]; then
        while IFS= read -r one; do
            [ -n "$one" ] || continue
            flags="${flags:+$flags }-X $one"
        done <<< "$excl"
    fi
    [ "$passive" = yes ] && flags="${flags:+$flags }-e"
    if [ -n "$exsnap" ]; then
        local IFS=,
        for one in $exsnap; do
            [ -n "$one" ] || continue
            flags="${flags:+$flags }-E $one"
        done
    fi
    printf '%s' "$flags"
}

# Splits legacy recursion OUT of a flags string, using the same option walk as
# flags_opt_letters (REV-20260807-057 contract 1: detection must not be a
# substring rule that mistakes `-m R-daily_` for recursion).
#
# Sets SR_REC to atomic|flat|"" and SR_REST to what remains. When no recursion
# is present SR_REST is the INPUT, byte for byte -- reconstructing an unchanged
# string would let whitespace drift in, and this function's output is written
# back into a live config file.
#
# Bundled forms are split rather than refused (`-Rv 3` -> flat + `-v 3`,
# `-rZ` -> atomic + `-Z`), because refusing them would leave a legal config
# with no migration path.
split_recursion_flags() {   # <flags>  -> 0 ok / 1 refused (SR_ERR set)
    SR_REC=""; SR_REST=""; SR_ERR=""
    local tok rest c kept want_arg=0 found=0 no_more_opts=0 want
    local -a out=()
    for tok in $1; do
        if [ "$want_arg" -eq 1 ] || [ "$no_more_opts" -eq 1 ]; then
            want_arg=0; out+=("$tok"); continue
        fi
        case "$tok" in
            --)  no_more_opts=1; out+=("$tok"); continue ;;
            -?*) ;;
            *)   out+=("$tok"); continue ;;
        esac
        rest="${tok#-}"; kept=""
        while [ -n "$rest" ]; do
            c="${rest%"${rest#?}"}"; rest="${rest#?}"
            case "$c" in
                r|R)
                    [ "$c" = r ] && want=atomic || want=flat
                    if [ -n "$SR_REC" ] && [ "$SR_REC" != "$want" ]; then
                        SR_ERR="both -r and -R appear in the same flags string ('$1') -- these are different modes and guessing which was meant is not migration"
                        return 1
                    fi
                    SR_REC="$want"; found=1; continue ;;
            esac
            kept="$kept$c"
            case "$FLAGS_ARG_LETTERS" in
                *"$c"*)
                    # The remainder of this token is that option's argument.
                    kept="$kept$rest"
                    [ -n "$rest" ] || want_arg=1
                    rest=""
                    ;;
            esac
        done
        [ -n "$kept" ] && out+=("-$kept")
    done
    if [ "$found" -eq 0 ]; then SR_REST="$1"; return 0; fi
    SR_REST="${out[*]}"
    return 0
}

# Rejects flags that never make sense in a standing/recurring cron job, and
# warns about ones that are merely dead.
#
# -z/-Z/-g on a LOCAL target is a warning, not an error: since snapsend v2.32 the
# script drops compression there anyway (the pipeline would be
# `zfs send | zstd -c | mbuffer | zstd -d -c | zfs recv` -- both ends paid for,
# with only an in-memory pipe between them), so the flag costs nothing but says
# something untrue about the job. Deliberately NOT fatal: it is harmless at
# runtime, and a regeneration that suddenly refuses to produce a crontab is worse
# than one that produces a correct crontab and tells you to tidy the config.
# REV-20261204-B56: a config may pass ssh options with -O (in 'flags' and in 'ssh_flags'),
# and the engines put them FIRST on the ssh line -- OpenSSH keeps the first value of a key.
# So -O StrictHostKeyChecking=no in a config switched off the pinned host-key check (S1),
# and ProxyCommand/LocalCommand ran a command. The character check (A-S5) does not see
# that. A config may set only these keys (any letter case, as ssh reads them): the ones
# the package writes itself (HostKeyAlias, GlobalKnownHostsFile=/dev/null, CheckHostIP)
# and connection tuning that cannot touch host keys or run anything. The engines' own -O
# on the command line is unchanged (an admin tool, documented there).
ssh_cfg_opt_ok() {   # <NAME=VALUE> -> 0, or the reason on stdout and rc 1
    local o="$1" k v
    case "$o" in '"'*'"') o="${o#'"'}"; o="${o%'"'}" ;; "'"*"'") o="${o#"'"}"; o="${o%"'"}" ;; esac
    case "$o" in ?*=*) ;; *) echo "'$o' -- write NAME=VALUE"; return 1 ;; esac
    k="${o%%=*}"; v="${o#*=}"
    # #168 (lab 2026-12-06): only the NAME was checked, so "CheckHostIP=no,StrictHostKeyChecking=no"
    # passed as CheckHostIP and was installed; ssh refused it on every run ("unsupported
    # option"). Each key's VALUE is now checked too -- the form ssh accepts for it.
    local _bad="'$o' -- ssh does not accept this value for $k"
    case "${k,,}" in
        checkhostip|compression)
            case "${v,,}" in yes|no) return 0 ;; esac; echo "$_bad (yes or no)"; return 1 ;;
        connecttimeout|connectionattempts|serveraliveinterval|serveralivecountmax|port)
            case "$v" in ''|*[!0-9]*) echo "$_bad (a number)"; return 1 ;; esac; return 0 ;;
        controlmaster)
            case "${v,,}" in yes|no|ask|auto|autoask) return 0 ;; esac; echo "$_bad (yes, no, ask, auto or autoask)"; return 1 ;;
        controlpersist)
            case "${v,,}" in yes|no) return 0 ;; esac
            case "$v" in [0-9]*) case "${v%[smhdwSMHDW]}" in *[!0-9]*) ;; *) return 0 ;; esac ;; esac
            echo "$_bad (yes, no or a time such as 10m)"; return 1 ;;
        addressfamily)
            case "${v,,}" in any|inet|inet6) return 0 ;; esac; echo "$_bad (any, inet or inet6)"; return 1 ;;
        ipqos|hostkeyalias)
            case "$v" in ''|*[!A-Za-z0-9._-]*) echo "$_bad (one name: letters, digits, . _ -)"; return 1 ;; esac; return 0 ;;
        globalknownhostsfile)
            [ "$v" = /dev/null ] && return 0
            echo "'$o' -- GlobalKnownHostsFile may only be /dev/null here (the package pins host keys with -k)"; return 1 ;;
    esac
    echo "'$k' is not an ssh option a config may set -- allowed: HostKeyAlias, GlobalKnownHostsFile=/dev/null, CheckHostIP, ConnectTimeout, ConnectionAttempts, ServerAliveInterval, ServerAliveCountMax, ControlMaster, ControlPersist, IPQoS, AddressFamily, Port, Compression. Others could switch off the host-key check or run a command."
    return 1
}

# THE CHECKED WORDS ARE THE EXECUTED WORDS (REV-20261204-B56, design 64ffdbc3 accepted
# with change). A flags string is kept as the engine's argv, one word per blank-separated
# token: everything in this file -- flags_opt_pairs, the -O allowlist, the -E family
# check, --reconcile -- reads it with read -a. The cron line is read by /bin/sh, which
# also removes quotes, expands $ and backslashes, and globs. Round 2's reproducer:
# flags="'-O' StrictHostKeyChecking=no" -- read -a sees no -O, sh hands the engine one.
# So, two halves:
#   flags_words_ok  every word outside an -X pattern uses only letters, digits and
#                   . _ / @ : = , + - (the ssh_flags set), so sh changes nothing in it
#                   and splits where read -a splits; anything else is refused by name.
#                   An -X pattern is a regular expression (`-swap$`, `^rpool/z.*`,
#                   `x{2,3}`) and keeps its characters, except a single quote (it could
#                   not be carried inside the replica's sh -c '...') and % (cron turns
#                   it into a newline).
#   flags_sh        when the string reaches a cron line, a word outside that set (by now
#                   only an -X pattern) is double-quoted with \ " $ ` escaped, so sh
#                   gives the engine exactly that word. It works one level down too,
#                   inside the single-quoted sh -c of a replica, which has no ' to break.
# A string made only of plain words is pasted unchanged: no line on the estate moves.
flags_plain_word() {   # <word> <ctx> -> die unless sh leaves the word as it is
    case "$1" in
        *[!A-Za-z0-9._/@:=,+-]*)
            die "$2: flags word '$1' -- outside an -X pattern a word may use letters, digits and . _ / @ : = , + - only. A quote, backslash, \$, \`, * ? [, ~, #, % or blank there is read by the shell that runs the cron line, so the engine would get other words than the ones checked here." ;;
    esac
}
flags_xpat_ok() {   # <pattern> <ctx>
    case "$1" in
        *"'"*) die "$2: -X pattern '$1' has a single quote -- it cannot be carried into the cron line (a replica runs inside sh -c '...'). Write the pattern without it." ;;
        *%*)   die "$2: -X pattern '$1' has a % -- cron turns % into a newline. Write the pattern without it." ;;
    esac
}
flags_words_ok() {   # <flags> <ctx> -> die on a word the cron line's shell would change
    local t rest c pre i=0 n want="" opts=1
    local -a toks=()
    read -r -d '' -a toks <<< "$1" || true
    n=${#toks[@]}
    while [ "$i" -lt "$n" ]; do
        t="${toks[$i]}"; i=$((i + 1))
        if [ -n "$want" ]; then
            if [ "$want" = X ]; then flags_xpat_ok "$t" "$2"; else flags_plain_word "$t" "$2"; fi
            want=""; continue
        fi
        if [ "$opts" -eq 0 ]; then flags_plain_word "$t" "$2"; continue; fi
        case "$t" in
            --) opts=0; continue ;;
            -?*) ;;
            *) flags_plain_word "$t" "$2"; continue ;;
        esac
        # An option cluster, walked as flags_opt_pairs walks it: the word up to an
        # argument letter is plain; an argument attached to X is a pattern.
        rest="${t#-}"; pre="-"
        while [ -n "$rest" ]; do
            c="${rest%"${rest#?}"}"; rest="${rest#?}"; pre="$pre$c"
            case "$FLAGS_ARG_LETTERS" in
                *"$c"*)
                    if [ -z "$rest" ]; then want="$c"
                    elif [ "$c" = X ]; then flags_plain_word "$pre" "$2"; flags_xpat_ok "$rest" "$2"; pre=""
                    fi
                    break ;;
            esac
        done
        [ -z "$pre" ] || flags_plain_word "$t" "$2"
    done
}
flags_sh() {   # <flags, argv words> -> the same words as /bin/sh text
    case "$1" in *[!A-Za-z0-9._/@:=,+\ -]*) ;; *) printf '%s' "$1"; return 0 ;; esac
    local t q out=""
    local -a toks=()
    read -r -d '' -a toks <<< "$1" || true
    for t in "${toks[@]}"; do
        case "$t" in
            *[!A-Za-z0-9._/@:=,+-]*)
                q="${t//\\/\\\\}"; q="${q//\"/\\\"}"; q="${q//\$/\\\$}"; q="${q//\`/\\\`}"
                t="\"$q\"" ;;
        esac
        out="${out:+$out }$t"
    done
    printf '%s' "$out"
}

lint_flags() {
    local flags="$1" ctx="$2" dst="${3:-}" tok letters _l _a
    # REV-20261106-190: 'flags' is pasted into a root crontab line as it stands.
    # It stays the admin's free-form engine options, but never shell syntax: a
    # command separator, pipe, redirection or substitution in it would run as
    # root on every firing. And an -E value is a snapshot FAMILY, held to the
    # same grammar as every other family field (family_name_ok).
    case "$flags" in
        *[\;\&\|\<\>\`]*|*'$('*|*$'\n'*)
            die "$ctx: flags='$flags' -- carries shell syntax (; & | < > \` \$( or a newline). 'flags' is engine options only; it is pasted into the cron line as written." ;;
    esac
    while IFS=$'\t' read -r _l _a; do
        [ "$_l" = E ] || continue
        family_name_ok "$_a" || die "$ctx: flags carries -E '$_a' -- not a snapshot family name (letters, digits, _ . : -, not starting with -)"
    done < <(flags_opt_pairs "$flags")
    while IFS=$'\t' read -r _l _a; do
        [ "$_l" = O ] || continue
        _a=$(ssh_cfg_opt_ok "$_a") || die "$ctx: flags -O $_a"
    done < <(flags_opt_pairs "$flags")
    # After the -E and -O checks, so their own messages stay what they were; a word the
    # cron line's shell would change is refused here whatever those walks saw in it.
    flags_words_ok "$flags" "$ctx"
    letters="$(flags_opt_letters "$flags")"
    for tok in $letters; do
        case "$tok" in
            r|R)
                # REV-20260807-054: recursion is 'recursive =' and nothing else.
                # Accepting it here as well would leave two ways to say the same
                # thing, free to disagree -- and they DID disagree: this flag
                # only ever reached the transfer, while the inline prune and the
                # monitor generated from the same section stayed non-recursive,
                # so a new child was copied forever and never pruned or watched.
                local want=flat
                [ "$tok" = r ] && want=atomic
                die "$ctx: flag -$tok in 'flags' -- recursion is no longer expressed as a transfer flag. Use this section's own 'recursive = $want' instead, which also makes the prune and the monitor recursive. See docs/design/recursion-model.md"
                ;;
            f) die "$ctx: flag -f (force full send) not allowed in a recurring job -- it would destroy and re-seed the target every run" ;;
            n) die "$ctx: flag -n (dry-run) not allowed in a recurring job -- it never actually sends anything" ;;
            q)
                case "$letters" in
                    *e*) warn "$ctx: -q has no effect together with -e -- -e reuses an existing snapshot, so there is nothing being created for a freeze to make consistent" ;;
                esac
                ;;
            z|Z|g)
                tok="-$tok"
                # Three cases, not two. An EMPTY dst is not "a local target" --
                # it means no target at all: snapsend gets one argument, creates
                # a snapshot and transfers nothing. Saying "dst '' is local"
                # there would be literally untrue and would send someone looking
                # for a target that was never configured.
                case "$dst" in
                    *:*|*@*) ;;   # remote (host:base, or bare user@host sync mode) -- compression is real work there
                    "")  warn "$ctx: flag $tok has no effect -- this job has no 'dst', so it only creates a snapshot and never transfers anything. Drop it." ;;
                    *)   warn "$ctx: flag $tok has no effect -- dst '$dst' is local, and a local copy skips compression when both ends are the same host. Drop it, or point dst at a remote target." ;;
                esac
                ;;
        esac
    done
}

# Validates ssh_flags on a [prune:] section. Deliberately
# NARROW -- only -p/-k/-c/-K/-O are accepted, because everything else delsnaps.sh
# takes either has its own dedicated field already (-R -> recursive=, -F ->
# clear_cut=, -B is the section TYPE, retention -> retain=/age=) or never makes
# sense in a standing job (-n). Allowing them through ssh_flags too would be a
# second way to say the same thing, or a way to silently override what the
# dedicated field already decided -- rejected, not warned, because there is no
# legitimate reason to reach for it.
#
# On a LOCAL scope this is a WARNING, not a rejection, mirroring flags="-z" on a
# local send dst: harmless at runtime (delsnaps.sh only opens ssh for entries
# that actually look remote), but almost certainly a sign the scope itself is
# wrong -- an operator who typed ssh_flags meant to reach a host.
lint_ssh_flags() {
    local flags="$1" ctx="$2" scope="$3" tok
    [ -z "$flags" ] && return 0
    case "$scope" in
        *:*) ;;
        *) warn "$ctx: ssh_flags is set but scope '$scope' has no ':' -- delsnaps.sh only opens ssh for entries that look remote, so this has no effect unless the scope itself is missing a host prefix" ;;
    esac
    # A-S5 (audit 2026-12-04): only words starting with '-' used to be checked,
    # so any VALUE passed -- and the whole string is pasted into the cron line,
    # where a shell runs it on every run (`$(...)`, `;`, quotes; `%` cuts a cron
    # line). Now each option takes exactly one value; a port is a number, any
    # other value uses a plain set of characters (paths, host aliases,
    # cipher names, Key=Value). read -a, not `for in $flags`: no globbing.
    local -a _toks; local _want=""
    read -r -a _toks <<< "$flags"
    for tok in "${_toks[@]}"; do
        if [ -n "$_want" ]; then
            if [ "$_want" = -p ]; then
                case "$tok" in
                    [1-9]|[1-9][0-9]|[1-9][0-9][0-9]|[1-9][0-9][0-9][0-9]|[1-9][0-9][0-9][0-9][0-9]) ;;
                    *) die "$ctx: ssh_flags -p '$tok' -- a port number" ;;
                esac
            else
                case "$tok" in
                    -*|*[!A-Za-z0-9._/@:=,+-]*) die "$ctx: ssh_flags $_want '$tok' -- the value may use letters, digits and . _ / @ : = , + - only, and must not start with '-' (it is written into a cron line)" ;;
                esac
                if [ "$_want" = -O ]; then
                    local _why
                    _why=$(ssh_cfg_opt_ok "$tok") || die "$ctx: ssh_flags -O $_why"
                fi
            fi
            _want=""; continue
        fi
        case "$tok" in
            -p|-k|-c|-K|-O) _want="$tok" ;;
            -R) die "$ctx: ssh_flags has -R -- use this section's own 'recursive = yes' instead" ;;
            -F) die "$ctx: ssh_flags has -F -- use this section's own 'clear_cut = yes' instead" ;;
            -B) die "$ctx: ssh_flags has -B -- bookmark mode is [prune-bookmarks:], not a flag to add here" ;;
            -n) die "$ctx: ssh_flags has -n (dry-run) -- never actually prunes anything as a recurring job" ;;
            -*) die "$ctx: ssh_flags has '$tok' -- only -p/-k/-c/-K/-O are accepted here (SSH connection options); retention and recursion have their own fields" ;;
            *) die "$ctx: ssh_flags has '$tok' where an option was expected -- -p/-k/-c/-K/-O, each followed by one value" ;;
        esac
    done
    [ -z "$_want" ] || die "$ctx: ssh_flags ends with $_want and no value"
}

# cron2conf.sh carries a byte-identical copy of this, deliberately -- it is
# deployed standalone and sources nothing. It reads back what this script
# emits, so the two must agree on what "trimmed" means or the round-trip stops
# round-tripping. Its copy carries the full reasoning; this note exists so the
# pair is visible from BOTH ends rather than only one.
trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}
# trim_v VAR STR -- the same trim into VAR, without the $(...) subshell: parse_ini ran three
# per config line, ~1000 forks on a 300-line config (#97, lab 2026-12-09).
trim_v() {
    local s="$2"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf -v "$1" '%s' "$s"
}
###############################################################################
#END 2

###############################################################################
#BEGIN 3 [INI PARSING + FIELD RESOLUTION]
###############################################################################
# Parses typed sections. The raw header string (e.g. "template:hourly",
# "dataset:rpool/data/vm-106-disk-0", or "defaults") is used verbatim as the
# INI key prefix and the section's identity -- kind+name together, so a
# [dataset:X] and a [prune:X] never collide.
parse_ini() {
    local file="$1" line trimmed key val hdr kind name
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"
        trim_v trimmed "$line"
        [ -z "$trimmed" ] && continue
        if [[ "$trimmed" =~ ^\[(.+)\]$ ]]; then
            trim_v hdr "${BASH_REMATCH[1]}"
            if [ "$hdr" = "defaults" ]; then
                kind="defaults"; name=""
            else
                case "$hdr" in
                    *:*) : ;;
                    *) die "section '[$hdr]' has no type prefix (expected defaults, or template:/dataset:/prune: followed by a name)" ;;
                esac
                trim_v kind "${hdr%%:*}"
                trim_v name "${hdr#*:}"
                case "$kind" in
                    template|dataset|prune|prune-bookmarks|replica|excluded|relation|snaponly) : ;;
                    *) die "unknown section type '$kind' in '[$hdr]' (expected template/dataset/prune/prune-bookmarks/excluded/relation/snaponly)" ;;
                esac
                [ -n "$name" ] || die "section '[$hdr]' has an empty name after '$kind:'"
            fi
            [ -z "${SEEN_SECTION[$hdr]+x}" ] || die "duplicate section '[$hdr]' in $file"
            SEEN_SECTION["$hdr"]=1
            CUR_SECTION="$hdr"
            SECTION_ORDER+=("$hdr")
            SECTION_KIND["$hdr"]="$kind"
            SECTION_NAME["$hdr"]="$name"
            continue
        fi
        if [[ "$trimmed" == *"="* ]] && [ -n "$CUR_SECTION" ]; then
            trim_v key "${trimmed%%=*}"
            trim_v val "${trimmed#*=}"
            [ -z "${INI[${CUR_SECTION}${SEP}${key}]+x}" ] || die "duplicate field '$key' in section '[$CUR_SECTION]' in $file -- the first value would be silently overwritten"
            INI["${CUR_SECTION}${SEP}${key}"]="$val"
        fi
    done < "$file"
}

ini_has() { [ -n "${INI[$1${SEP}$2]+x}" ]; }
ini_get() { printf '%s' "${INI[$1${SEP}$2]}"; }

# [relation:<name>] -- ONE RELATIONSHIP'S POLICY, IN ONE BLOCK (X27, owner 2026-10-14:
# "Z szablonow powstaja configi -- jedyne zrodlo prawdy ... Posrednicy to proszenie
# sie o klopoty"). The relationship's [dataset:]/[prune:] sections say
# `relation = <name>` instead of use_template, and this block holds every number:
#
#   [relation:<name>]
#       tiers = hourly, daily                # the tiers, finest first
#       gfs   = yes                          # optional: every tier feeds a GFS ladder
#       hourly.send_schedule  = 1 * * * *    # <tier>.<field>: BOTH sides
#       hourly.target_retain  = -H24         # <tier>.target_<field>: the target side
#       hourly.source_retain  = -H12         # <tier>.source_<field>: the source side
#       hourly.monitor        = 90m 150m     # = monitor_warn + monitor_crit
#
# <field> is any [template:] field (send_schedule prune_schedule prefix pattern
# keep retain quiesce notify_word tier_label monitor_warn monitor_crit
# monitor_schedule gfs ...), plus `monitor`. A side-specific spelling wins.
#
# WHICH SIDE a section is, it SAYS: `side = target` (the copies) or `side = source`
# (the originals). Never guessed from the shape: a local relationship's source
# retention is a [prune:<source path>] -- no '@', and still the source.
#
# Expanded HERE into ordinary in-memory templates, named exactly as the
# relationship's own templates were (profile__relacja-<name>__<tier>, __src_<tier> for
# a remote source, __lsrc_<tier> for a local one), so every rule below -- tiers,
# GFS ladder, monitors, schedules, per-section overrides <field>_<tier> -- runs
# unchanged and a migrated config renders the SAME crontab. Nothing is written.
# Refused: a block nothing points at, a section pointing at a block it does not
# belong to (pair_label), a section with both `relation` and use_template.
RELATION_SIDE_FIELDS=""
expand_relations() {
    local hdr kind name sec rel side stem t f key val tl gfs n
    local -A used=()
    for sec in "${SECTION_ORDER[@]}"; do
        kind="${SECTION_KIND[$sec]}"
        { [ "$kind" = dataset ] || [ "$kind" = prune ]; } || continue
        ini_has "$sec" relation || continue
        rel="$(ini_get "$sec" relation)"
        [ -n "$rel" ] || die "[$sec]: 'relation' is blank -- name the [relation:...] block this section belongs to"
        [ "${SECTION_KIND[relation:$rel]:-}" = relation ] || die "[$sec]: relation = '$rel', but there is no [relation:$rel] block in $CONFIG"
        ini_has "$sec" use_template && die "[$sec]: has BOTH 'relation = $rel' and 'use_template' -- a section takes its tiers from one place"
        if ini_has "$sec" pair_label; then
            [ "$(ini_get "$sec" pair_label)" = "$rel" ] || die "[$sec]: relation = '$rel' but pair_label = '$(ini_get "$sec" pair_label)' -- a relationship's block is read only by its own sections"
        else
            INI["${sec}${SEP}pair_label"]="$rel"
        fi
        # THE SIDE IS SAID, never guessed (owner 2026-10-14): a local relationship's
        # source retention is a [prune:<source>] with no '@' -- the shape rule took it
        # for the target and mixed the two sides (CI, X27 B).
        ini_has "$sec" side || die "[$sec]: relation = '$rel' but no 'side' -- say side = target (the copies) or side = source (the originals)"
        side="$(ini_get "$sec" side)"
        case "$side" in
            target) stem="" ;;
            source) if [ "$kind" = prune ]; then case "${SECTION_NAME[$sec]}" in *@*:*) stem=src_ ;; *) stem=lsrc_ ;; esac; else stem=lsrc_; fi ;;
            *) die "[$sec]: side = '$side' -- target (the copies) or source (the originals)" ;;
        esac
        tl=""; ini_has "relation:$rel" tiers && tl="$(ini_get "relation:$rel" tiers)"
        [ -n "$tl" ] || die "[relation:$rel] has no 'tiers' -- list the tiers it runs (e.g. tiers = hourly, daily)"
        local list="" one
        local -a ts=(); IFS=',' read -ra ts <<< "$tl"
        for one in "${ts[@]}"; do
            one="$(trim "$one")"; [ -n "$one" ] || continue
            # <tier>.<side> = no -- the tier does not run on that side at all.
            if ini_has "relation:$rel" "${one}.${side}"; then
                case "$(ini_get "relation:$rel" "${one}.${side}")" in
                    no) continue ;; yes) ;;
                    *) die "[relation:$rel] ${one}.${side} = '$(ini_get "relation:$rel" "${one}.${side}")' -- yes or no" ;;
                esac
            fi
            local tpl="profile__relacja-${rel}__${stem}${one}"
            # A per-section override names the tier as the block does (prune_schedule_hourly);
            # the rules below look it up under the in-memory name.
            local ovf
            for ovf in send_schedule prune_schedule flags; do
                ini_has "$sec" "${ovf}_${one}" && INI["${sec}${SEP}${ovf}_${tpl}"]="$(ini_get "$sec" "${ovf}_${one}")"
            done
            if [ -z "${used[$tpl]+x}" ]; then
                [ -z "${SEEN_SECTION[template:$tpl]+x}" ] || die "[relation:$rel] would define the tier '$tpl', but the config already has a [template:$tpl] section -- one of the two has to go"
                used[$tpl]=1
                SEEN_SECTION["template:$tpl"]=1
                SECTION_ORDER+=("template:$tpl")
                SECTION_KIND["template:$tpl"]=template
                SECTION_NAME["template:$tpl"]="$tpl"
                gfs=""; ini_has "relation:$rel" gfs && gfs="$(ini_get "relation:$rel" gfs)"
                [ -n "$gfs" ] && INI["template:${tpl}${SEP}gfs"]="$gfs"
                # common fields first, then the side's own -- the side wins
                local pass pre
                for pass in common "$side"; do
                    pre="${one}."; [ "$pass" = common ] || pre="${one}.${pass}_"
                    for key in "${!INI[@]}"; do
                        [ "${key%%${SEP}*}" = "relation:$rel" ] || continue
                        f="${key#*${SEP}}"
                        case "$f" in "$pre"*) ;; *) continue ;; esac
                        f="${f#"$pre"}"
                        case "$f" in target|source) continue ;; target_*|source_*) [ "$pass" = common ] && continue ;; esac
                        val="${INI[$key]}"
                        if [ "$f" = monitor ]; then
                            read -r n val <<< "$val"
                            [ -n "$n" ] && [ -n "$val" ] || die "[relation:$rel] ${key#*${SEP}} = '${INI[$key]}' -- two durations, warn then crit (e.g. 90m 150m)"
                            INI["template:${tpl}${SEP}monitor_warn"]="$n"; INI["template:${tpl}${SEP}monitor_crit"]="$val"
                            continue
                        fi
                        INI["template:${tpl}${SEP}${f}"]="$val"
                    done
                done
            fi
            list="${list:+$list,}$tpl"
        done
        INI["${sec}${SEP}use_template"]="$list"
        if [ "$kind" = dataset ]; then
            for f in $RELATION_ENGINE_FIELDS; do
                ini_has "relation:$rel" "$f" || continue
                ini_has "$sec" "$f" && die "[$sec]: '$f' is set here AND in [relation:$rel] -- an engine setting lives in the block only"
                INI["${sec}${SEP}${f}"]="$(ini_get "relation:$rel" "$f")"
            done
        fi
        used["block:$rel"]=1
    done
    # The block itself: every key is a known shape, every tier named is listed,
    # and something points at it.
    for hdr in "${SECTION_ORDER[@]}"; do
        [ "${SECTION_KIND[$hdr]}" = relation ] || continue
        rel="${SECTION_NAME[$hdr]}"
        [ -n "${used[block:$rel]+x}" ] || die "[relation:$rel] -- no [dataset:]/[prune:] section says 'relation = $rel'. Delete the block, or point the relationship's sections at it"
        tl=" $(ini_get "$hdr" tiers | tr ',' ' ' | tr -s ' ') "
        for key in "${!INI[@]}"; do
            [ "${key%%${SEP}*}" = "$hdr" ] || continue
            f="${key#*${SEP}}"
            case " tiers gfs $RELATION_ENGINE_FIELDS " in *" $f "*) continue ;; esac
            t="${f%%.*}"; [ "$t" != "$f" ] || die "[$hdr] field '$f' -- expected tiers, gfs or <tier>.<field> (e.g. hourly.target_retain)"
            case "$tl" in *" $t "*) ;; *) die "[$hdr] field '$f' names the tier '$t', which is not in tiers =$tl" ;; esac
            f="${f#*.}"
            case "$f" in target|source) continue ;; esac     # yes/no, checked where it is read
            f="${f#target_}"; f="${f#source_}"
            [ "$f" = monitor ] && continue
            [ -n "${FIELD_OK[template${SEP}${f}]+x}" ] || die "[$hdr] field '${key#*${SEP}}' -- '$f' is not a tier field (see [template:] in the header of gen-cron.sh)"
        done
    done
}

# ---------------------------------------------------------------------------
# Which field names each section kind actually READS.
#
# The parser has always stored every key it saw and only ever asked for the ones
# it knows, so a name it does not know disappeared without a word. That is not a
# theoretical tidiness problem: deploy.sh's --draft-config spent its whole life
# emitting `tiers = ...`, a field that exists nowhere in this script, and the
# only symptom was gen-cron dying with "has no use_template" -- naming a field
# the admin had never been told to write, on a line they had never typed.
#
# The lists mirror the resolve_field/require_field/ini_has call sites; a field
# is listed for a kind when that kind's section is one of the places the lookup
# for it looks. Verified against every live v4 config and every fixture before
# it was turned on -- see PROJECT notes; the v3 files (prune_root) are not live
# and are not expected to pass.
#
# That mirroring was stated here from the start but was not actually true, in
# BOTH directions, until 2026-08-20:
#
#   granted but never read -- the whole of POLICY_FIELDS was handed to every
#   kind wholesale, while the real lookups are narrower. `monitor_warn` and
#   `monitor_crit` in [defaults] generated rc=0 and produced ZERO monitor
#   lines: resolve_monitor reads ds->tmpl and stops. `flags` in [defaults] was
#   dropped the same way, so `flags = -w` at the top of a file silently changed
#   nothing about what went over the wire. This is the exact failure the
#   paragraph above describes -- config that generates cleanly and does not do
#   what it says -- except reached with a KNOWN field in a position nobody
#   reads, which the unknown-field guard by definition cannot catch.
#
#   read but never granted -- build_prune_section resolves `gfs_pattern` with
#   `defaults` as its last layer, but the allow-list refused the field there,
#   so that layer was unreachable code.
#
# The lists below are therefore split per kind rather than sharing one blanket
# set. They remain HAND-maintained: scraping the layer dimension out of the
# call sites means knowing which builder function each call sits in, and a
# scraper that guessed wrong would produce a FALSE rejection of a working
# config -- the one failure mode this file cannot trade for tidiness. Adding a
# lookup at a new layer means adding the field to that kind's list here.
declare -A FIELD_OK=()
_allow_fields() {
    local kind="$1"; shift
    local f; for f in "$@"; do FIELD_OK["${kind}${SEP}${f}"]=1; done
}
# Everything a [template:] can carry. A template is a pure policy carrier and
# every one of these is read from the template layer, so this list and the
# template allow-list are the same set by construction.
POLICY_FIELDS="send_schedule prune_schedule prefix pattern keep retain
               tier_label notify notify_raw notify_raw_prune notify_word
               monitor_warn monitor_crit monitor_schedule monitor_exclude monitor_since
               dst src autotune quiesce flags passive exclude_family gfs"
# The subset whose lookup actually reaches [defaults] as its last layer.
# Deliberately absent: keep/retain and monitor_warn/monitor_crit (per-tier by
# nature -- resolve_keep_retain and resolve_monitor stop at the template), the
# notify_* wording fields and tier_label (per-tier display text), and flags
# (its tiered lookup stops at the template too -- naming that helper in prose
# here would be read as a field by the allow-list test in test/run.sh, which
# scrapes "<helper> <word>" out of this file and does not know comments from
# code). gfs_pattern is here and NOT in POLICY_FIELDS: only [prune:] reads it,
# but it does read it from defaults.
DEFAULTS_POLICY_FIELDS="send_schedule prune_schedule prefix pattern
                        dst src autotune quiesce monitor_schedule gfs_pattern"
# shellcheck disable=SC2086
_allow_fields defaults  host_label repo_dir notify_script warn_script \
                        digest_script cron_log pve_guest_guard $DEFAULTS_POLICY_FIELDS
# shellcheck disable=SC2086
_allow_fields template  $POLICY_FIELDS
# media = removable  -- THIS TARGET IS A DISK THAT GETS UNPLUGGED.
#
# Owner's shape, 2026-08-28, modelled on FerroBackup's replica: a source may
# have several replica targets and some of them are pools on disks carried away
# to a safe. For those, the transfer is bracketed --
#
#     zfs-media-gate.sh attach  ->  the engine  ->  zfs-media-gate.sh detach
#
# -- so the pool is imported before the write and exported after it, and the
# disk can be pulled the moment the run ends.
#
# THE POINT OF THE FIELD IS THE ABSENT CASE. Without it, a target that is not
# there is a failed job and an alert; with it, it is a disk in a safe. The gate
# exits 1, the generated line reads that and skips, and nothing alarms. One
# replica being away must not affect the other two.
#
# Anything other than `removable` is refused rather than ignored: a typo here
# would silently produce an ordinary job that alerts every night the disk is
# out.
#
# pair_label names the RELATIONSHIP (zfs-backup.sh client) a section belongs
# to (REV-20260804-045). It reaches the transfer command, the staleness
# monitor, AND the delsnaps line -- every job this package puts in a crontab
# for that relationship.
#
# THE PRUNE LINE USED TO BE UNGATED, AND THAT REASONING IS WORTH KEEPING,
# because it was right about the case it considered and wrong about the one
# it did not. It said: "retention of what already landed stays correct while
# a relationship is paused; only new transfers and the alarms about their
# absence stop." True for an ordinary pause. False for the reason a pause is
# most needed.
#
# Measured on the lab, 2026-08-27: during a restore campaign the source-side
# prune fired at :21, applied its GFS ladder to a source the restore had just
# rolled back, and destroyed the recovery point itself. The relationship was
# left with no common snapshot at all. "Retention stays correct" assumed the
# data underneath it was not moving; a restore is exactly when it is.
#
# Owner direction, 2026-08-27: "pausa ma wstrzymac wszelkie operacje cronowe
# naszego pakietu z prunem wlacznie." delsnaps.sh gained -L for it and the
# freeze was lifted for that change.
#
# NOT by disabling cron: the host's crontab carries jobs that are not ours,
# and stopping the daemon to pause one relationship stops those too. The
# switch stays per relationship, inside our own jobs.
#
# Deliberately NOT in POLICY_FIELDS: no template/defaults inheritance -- a
# label that silently spread to unrelated sections would make one pause skip
# a stranger's backup.
# A [dataset:] reads all of POLICY_FIELDS off itself except the two wording
# fields build_dataset deliberately takes from the TEMPLATE only: notify_word
# (the noun in the synthesized text, a property of the tier) and
# notify_raw_prune (the prune line's literal text, likewise).
DATASET_POLICY_FIELDS="send_schedule prune_schedule prefix pattern keep retain
                       tier_label notify notify_raw
                       monitor_warn monitor_crit monitor_schedule monitor_exclude monitor_since
                       dst src autotune quiesce flags gfs"
# A [prune:] section does not send. send_schedule, prefix, dst, src, autotune,
# quiesce and flags are transfer-side fields build_prune_section never looks at,
# so accepting them here only ever meant a line that does nothing. notify_raw is
# the SEND line's literal text; the prune line's is notify_raw_prune, which is
# read. notify_word is template-only here as well.
PRUNE_POLICY_FIELDS="prune_schedule pattern keep retain
                     tier_label notify notify_raw_prune
                     monitor_warn monitor_crit monitor_schedule monitor_exclude monitor_since"
# bandwidth/compression/cipher are the LINK fields (see link_flag_letter_present):
# [dataset:] only, never POLICY_FIELDS -- a policy carrier is shared by datasets
# that do not share a destination, so there is no layer above the section where
# a link value would be true for everything that inherited it.
# passive/exclude_family/exclude_child_<n> are the SCOPE fields (see
# add_scope_flags): [dataset:] only for the same reason, and out of POLICY_FIELDS
# for a different one -- they say what this relationship takes from its source,
# which no layer above the section knows. exclude_child_<n> is numbered and therefore
# not listable here; validate_field_names carries its pattern.
# shellcheck disable=SC2086
_allow_fields dataset   use_template relation side pair_label recursive media pve_guest_guard pve_node \
                        bandwidth compression cipher history raw \
                        passive exclude_family prune_foreign quiesce_skip $DATASET_POLICY_FIELDS
# shellcheck disable=SC2086
_allow_fields prune     use_template relation side recursive clear_cut prune ssh_flags \
                        gfs gfs_pattern pair_label prune_foreign $PRUNE_POLICY_FIELDS
_allow_fields prune-bookmarks schedule age pattern recursive notify pair_label
# [relation:<name>] (X27): its own fields; the <tier>.<field> keys are checked by
# expand_relations against the [template:] list (they become template fields). The
# ENGINE settings live in the block too (owner 2026-10-14: a template is only tiers;
# how the copies travel belongs to the relationship) -- every [dataset:] section of
# the relationship reads them from here.
RELATION_ENGINE_FIELDS="history compression cipher autotune raw"
_allow_fields relation  tiers gfs $RELATION_ENGINE_FIELDS

# [replica:<name>] -- ANOTHER COPY OF WHAT THIS HOST ALREADY HOLDS.
#
# Owner's shape, 2026-08-28/29, modelled on FerroBackup: a source may have
# SEVERAL replica targets -- three in the case that prompted this, two of them
# weekly rotating disks and one a quarterly disk in a safe.
#
# WHY A SECTION TYPE AND NOT ANOTHER dst ON [dataset:]. A [dataset:] section is
# keyed by its path and there can only be one per path, so three replicas of one
# source cannot be spelled there at all -- `duplicate section` (measured while
# building the pve9 lab, 2026-08-29). Loosening that key was the alternative and
# it is the worse one: managed-by ownership, the staleness monitor, prune
# co-location, reconcile and cron2conf all assume one section per dataset, and
# every one of them would have to learn a second answer.
#
# A replica is also a different KIND of job, which is what makes the separate
# type honest rather than a workaround:
#   * it has no staleness monitor -- freshness is a property of the primary
#     copy, and alerting twice on one late backup is how alerts get ignored;
#   * it does not prune its source; the source is our own copy, pruned by
#     whatever already owns it;
#   * it belongs to no client relationship, so it carries no pair_label and no
#     managed-by marker;
#   * and there are N of them, which is the whole point.
#
# The name in the header is just a label -- it names the medium, not a dataset.
_allow_fields replica  source dst schedule prefix passive notify media recursive flags history monitor_warn monitor_crit monitor media_guids on_insert keep raw vacuum first_copy rotate_every rotate_beep module
_allow_fields excluded  keep
# [snaponly:<[user@]host:dataset>] (REV-20261017-152 round 1): snapshots on a
# REMOTE source, taken from here by `snapget.sh -s`, with NO copy anywhere. The
# section NAME is the source -- there is no local path, so the mode is explicit
# in the section kind and never inferred from a missing dst/src. Its tiers come
# from use_template like a [dataset:]'s (send_schedule, prefix, quiesce,
# tier_label, notify_word, monitor_*). ssh_flags: the same five options as
# [prune:]. Retention of the source lives in its own [prune:<scope>]
# (side = source), as for any remote source; this section never prunes.
_allow_fields snaponly  use_template pair_label recursive notify notify_raw ssh_flags pve_guest_guard pve_node monitor_since quiesce_skip

# The single most useful thing to say about a rejected field is "you put it in
# the wrong kind of section", which is a different mistake from "you misspelled
# it" and needs a different fix.
field_valid_elsewhere() {
    local field="$1" k out=""
    for k in defaults template dataset prune prune-bookmarks replica excluded snaponly; do
        [ -n "${FIELD_OK[${k}${SEP}${field}]+x}" ] && out="$out [$k:]"
    done
    printf '%s' "$out"
}

# ---------------------------------------------------------------------------
# The five paths that end up INSIDE every generated cron line. They were
# settable only through the environment, which meant a config could not describe
# its own host: every line said /root/scripts/*, and a job running as a
# delegated account cannot read notify-fail.sh there nor write cron.log there.
# The failure is quiet in the worst way -- the backup itself works, and only the
# alerting silently goes nowhere.
#
# Precedence: environment > [defaults] > built-in. The environment stays on top
# because that is the ad-hoc, this-one-run override (and what the test harness
# uses); the config is the durable, per-host answer.
#
# Absolute paths only. A relative one would resolve against cron's working
# directory, not the admin's, which is a different directory on every run.
apply_path_settings() {
    _path_setting REPO_DIR      repo_dir       "$REPO_DIR_ENV"
    _path_setting NOTIFY_SCRIPT notify_script  "$NOTIFY_SCRIPT_ENV"
    _path_setting WARN_SCRIPT   warn_script    "$WARN_SCRIPT_ENV"
    _path_setting DIGEST_SCRIPT digest_script  "$DIGEST_SCRIPT_ENV"
    _path_setting CRON_LOG      cron_log       "$CRON_LOG_ENV"
}
_path_setting() {
    local var="$1" field="$2" envval="$3" val
    ini_has defaults "$field" || return 0
    val="$(trim "$(ini_get defaults "$field")")"
    # Blank is rejected rather than ignored, same as pattern=/retain=/prefix=:
    # a field someone bothered to write and left empty is a mistake, not a way
    # of asking for the default.
    [ -n "$val" ] || die "[defaults] has '$field' but it is blank -- give it an absolute path, or remove the line to keep the default"
    case "$val" in
        /*) ;;
        # 'none' is the one non-path value, and only for digest_script: it means
        # "emit no digest line at all". Accepted here so the config field and the
        # DIGEST_SCRIPT environment variable behave identically -- a setting that
        # works one way and is rejected the other is a trap for whoever meets the
        # rejecting half first.
        none) [ "$field" = digest_script ] || die "[defaults] $field='none' is only meaningful for digest_script" ;;
        *) die "[defaults] $field='$val' must be an absolute path -- a relative one resolves against cron's working directory, not yours" ;;
    esac
    # Checked even when the environment is about to out-rank it. Validating only
    # the value that wins would mean a broken config line errors exclusively on
    # the host that happens NOT to set the variable -- which is the worst place
    # to find out, and invisible to a test harness that exports all five.
    [ -n "$envval" ] || printf -v "$var" '%s' "$val"
}

validate_field_names() {
    local key hdr field kind elsewhere
    for key in "${!INI[@]}"; do
        hdr="${key%%${SEP}*}"
        field="${key#*${SEP}}"
        kind="${SECTION_KIND[$hdr]:-}"
        [ -n "$kind" ] || continue
        [ "$kind" = relation ] && continue     # checked by expand_relations
        [ -n "${FIELD_OK[${kind}${SEP}${field}]+x}" ] && continue
        # flags_<tier>, send_schedule_<tier>, prune_schedule_<tier>: per-tier
        # overrides whose tier part cannot be enumerated ahead of time. The two
        # schedules joined flags on 2026-08-26 so that a multi-cadence profile
        # can be spread across the clock without one section-level value
        # flattening every tier it names.
        #
        # exclude_child_<n> is the other suffix family, and a different one: the
        # suffix is an INDEX, not a tier, so only digits are accepted here.
        # `exclude_family` must not fall through this arm -- it is a field in
        # its own right, in the allow-list above, and reaching this case at all
        # would mean it had been misspelled.
        # prune_schedule_<tier> is read in a [prune:] section too (K3,
        # 2026-10-06): zfs-backup.sh spreads a multi-cadence SOURCE prune tier
        # by tier there, the way it spreads the dataset's own tiers.
        case "$field" in
            flags_*)
                [ "$kind" = "dataset" ] && continue ;;
            send_schedule_*)
                { [ "$kind" = "dataset" ] || [ "$kind" = "snaponly" ]; } && continue ;;
            prune_schedule_*)
                { [ "$kind" = "dataset" ] || [ "$kind" = "prune" ]; } && continue ;;
            exclude_child_*)
                if [ "$kind" = "dataset" ]; then
                    case "${field#exclude_child_}" in
                        ""|*[!0-9]*) ;;
                        *) continue ;;
                    esac
                fi ;;
        esac
        elsewhere="$(field_valid_elsewhere "$field")"
        if [ -n "$elsewhere" ]; then
            die "[$hdr] has '$field', which gen-cron.sh does not read in a [$kind:] section (it is valid in:$elsewhere). Move it, or remove it -- left here it does nothing at all."
        fi
        die "[$hdr] has '$field', which is not a field gen-cron.sh reads anywhere. Check the spelling against the field reference in this script's header. Until now an unknown field was stored and silently ignored, which is why a typo could look like a working config."
    done
}

# resolve_field_v VAR FIELD DS TMPL DEFAULTS -- resolve_field into VAR without a $(...)
# subshell (#97, lab 2026-12-09: ~700 such subshells per gen-cron run). Same contract as
# resolve_field: VAR is empty and the status is 1 when no layer has FIELD.
resolve_field_v() {
    local __rf_k
    for __rf_k in "$3" "$4" "$5"; do
        if [ -n "$__rf_k" ] && [ -n "${INI[$__rf_k${SEP}$2]+x}" ]; then
            printf -v "$1" '%s' "${INI[$__rf_k${SEP}$2]}"; return 0
        fi
    done
    printf -v "$1" '%s' ""
    return 1
}
# resolve_field FIELD DS TMPL DEFAULTS -- prints value, return 1 if unresolved.
# Any of DS/TMPL/DEFAULTS may be "" to skip that layer. Each is a section header.
resolve_field() {
    local field="$1" ds="$2" tmpl="$3" defaults="$4"
    if [ -n "$ds" ] && ini_has "$ds" "$field"; then ini_get "$ds" "$field"; return 0; fi
    if [ -n "$tmpl" ] && ini_has "$tmpl" "$field"; then ini_get "$tmpl" "$field"; return 0; fi
    if [ -n "$defaults" ] && ini_has "$defaults" "$field"; then ini_get "$defaults" "$field"; return 0; fi
    return 1
}

# notify_label <section> [template] -- the section's notify, made unique (A5).
#
# Found in the field, 2026-11-05: zfs-backup.sh writes `notify = <relation>-<basename>`,
# so hdd/data and rpool/data of one relation both became "pve0-data" -- every job,
# alert and F2 row of the two read the same. Where another section of the same kind
# carries the identical value for a DIFFERENT dataset, the basename is spelled out
# as the whole path (pve0-hdd-data, pve0-rpool-data). Only then: a label that was
# already unique stays byte-identical, and so does every line, history and test that
# keys on it. A hand-written label that does not end in the basename is left alone.
notify_label() {
    local sec="$1" tmpl="${2:-}" v path b o
    resolve_field_v v notify "$sec" "$tmpl" "" || return 1
    path="${sec##*:}"; b="${path##*/}"
    case "$v" in *"-$b") ;; *) printf '%s' "$v"; return 0 ;; esac
    for o in "${SECTION_ORDER[@]}"; do
        [ "$o" != "$sec" ] && [ "${o%%:*}" = "${sec%%:*}" ] && [ "${o##*:}" != "$path" ] || continue
        ini_has "$o" notify && [ "${INI[$o${SEP}notify]}" = "$v" ] || continue   # no $(...) per section (#97)
        printf '%s' "${v%-"$b"}-$(printf '%s' "$path" | tr / -)"
        return 0
    done
    printf '%s' "$v"
}

# Same as resolve_field(), but for fields where a BLANK value is exactly as
# broken as a missing one -- 'pattern' has no sensible empty meaning (unlike
# 'dst', where blank legitimately means "no target, snapshot only"). ini_has
# only tests whether the key exists, so "pattern = " with nothing after the
# '=' used to read as "resolved" with an empty string -- a config typo that
# silently produced a delsnaps.sh line with an empty pattern (matches every
# snapshot). Callers use this function, instead of resolve_field(), in any
# case where an empty resolved value would be just as wrong as no value at
# all. 'prefix' and 'gfs_pattern' used to be in this category too (c90f6d1);
# Phase 3.5 gave them a sensible empty/omitted meaning of their own -- see
# resolve_field_or_omit(), defined further down -- so they no longer call
# this function.
require_field() {
    local field="$1" ds="$2" tmpl="$3" defaults="$4" val
    resolve_field_v val "$field" "$ds" "$tmpl" "$defaults" || return 1
    [ -n "$val" ] || return 1
    printf '%s' "$val"
}

# Phase 3.5: distinguishes "unresolved anywhere in the inheritance chain"
# (deliberate, accepted absence -- prints "", returns 0, exactly the same
# empty output resolve_field() itself would give a caller that ignored its
# own failure) from "resolved but blank" (a config typo, refused exactly the
# way require_field() has always refused it -- c90f6d1 stays fixed). Only
# for fields that have both an accepted native "not set at all" meaning AND
# a c90f6d1-shaped blank-typo risk: 'prefix' (no-prefix create/existing) and
# 'gfs_pattern' (prefixless single-series GFS ladder). 'pattern' is NOT one
# of these -- it has no accepted omitted meaning and must keep calling
# require_field().
resolve_field_or_omit() {
    local field="$1" ds="$2" tmpl="$3" defaults="$4" val
    if resolve_field_v val "$field" "$ds" "$tmpl" "$defaults"; then
        [ -n "$val" ] || return 1
        printf '%s' "$val"
    fi
    return 0
}

# resolve_field_tiered FIELD TIER DS TMPL DEFAULTS -- checks a per-tier
# override on the dataset (field_<tier>) before falling back to resolve_field.
resolve_field_tiered() {
    local field="$1" tier="$2" ds="$3" tmpl="$4" defaults="$5"
    if [ -n "$ds" ] && ini_has "$ds" "${field}_${tier}"; then ini_get "$ds" "${field}_${tier}"; return 0; fi
    resolve_field "$field" "$ds" "$tmpl" "$defaults"
}

# resolve_keep_retain DS TMPL TIER -- sets $RESOLVED_RETAIN and returns 0 on
# success; on failure returns 1 and sets $KEEP_RETAIN_ERROR to the specific
# reason (ambiguous vs. neither set vs. unknown tier letter), or leaves it
# empty for the generic "neither resolved" case. Must be called WITHOUT
# $(...) command substitution -- it communicates via globals, and a subshell
# would silently discard both of them (subshells get copies, not references).
RESOLVED_RETAIN=""
KEEP_RETAIN_ERROR=""
resolve_keep_retain() {
    local ds="$1" tmpl="$2" tier="$3" keep="" retain="" have_keep=0 have_retain=0
    RESOLVED_RETAIN=""
    KEEP_RETAIN_ERROR=""
    if [ -n "$ds" ] && ini_has "$ds" "keep"; then keep="$(ini_get "$ds" keep)"; have_keep=1
    elif [ -n "$tmpl" ] && ini_has "$tmpl" "keep"; then keep="$(ini_get "$tmpl" keep)"; have_keep=1; fi
    if [ -n "$ds" ] && ini_has "$ds" "retain"; then retain="$(ini_get "$ds" retain)"; have_retain=1
    elif [ -n "$tmpl" ] && ini_has "$tmpl" "retain"; then retain="$(ini_get "$tmpl" retain)"; have_retain=1; fi
    if [ "$have_keep" -eq 1 ] && [ "$have_retain" -eq 1 ]; then
        KEEP_RETAIN_ERROR="both 'keep' and 'retain' resolved -- ambiguous, set only one"
        return 1
    fi
    if [ "$have_keep" -eq 0 ] && [ "$have_retain" -eq 0 ]; then
        return 1
    fi
    # A key present but BLANK ("retain = " with nothing after it) is not the
    # same as the key being absent, and ini_has only tests presence -- a config
    # typo like this used to sail through as "resolved" with an empty value,
    # producing "delsnaps.sh ... " with no threshold flag at all. Not a
    # cosmetic gap: no flags at all silently defaults to age-mode with
    # threshold=now, i.e. delete everything older than this exact instant --
    # confirmed live, it deletes virtually everything a dataset already has.
    # Treated the same as the key being missing.
    if [ "$have_keep" -eq 1 ] && [ -z "$keep" ]; then
        KEEP_RETAIN_ERROR="'keep' is set but blank"
        return 1
    fi
    if [ "$have_retain" -eq 1 ] && [ -z "$retain" ]; then
        KEEP_RETAIN_ERROR="'retain' is set but blank"
        return 1
    fi
    if [ "$have_keep" -eq 1 ]; then
        if [ -z "${TIER_LETTER[$tier]+x}" ]; then
            KEEP_RETAIN_ERROR="no retain-flag letter known for tier '$tier' -- use 'retain=' instead of 'keep=', or add it to TIER_LETTER"
            return 1
        fi
        # keep is a COUNT and nothing else. Unvalidated it rode straight into
        # the flag ("-M${keep}"), so keep=abc produced -Mabc and surfaced as a
        # delsnaps parse error at 3 a.m. instead of here. Same class as the
        # retain lint below: this field builds arguments for the one tool whose
        # empty default is destructive, so its inputs get checked at the desk.
        case "$keep" in
            *[!0-9]*) KEEP_RETAIN_ERROR="'keep = $keep' is not a number -- keep takes a plain count (how many of this tier to retain)"; return 1 ;;
            0) KEEP_RETAIN_ERROR="'keep = 0' would keep nothing of this tier -- if that is really meant, say it with an explicit retain= flag, not a count of zero"; return 1 ;;
        esac
        RESOLVED_RETAIN="-${TIER_LETTER[$tier]}${keep}"
        return 0
    fi
    # Basket A3. retain reaches delsnaps.sh VERBATIM after the positionals, and
    # this was the one raw-flag field with no lint at all: ssh_flags refuses
    # everything outside its whitelist (and refuses -F by name), the bookmark
    # age field refuses -n, retain refused NOTHING. delsnaps' option surface
    # includes -F (clear-cut: zfs destroy -R, takes linked clones with it) and
    # a bare default that deletes everything -- so a typo here is not a syntax
    # error, it is a different operation.
    #
    # The whitelist is the retention flags and only those: lowercase = AGE
    # (delete older than N units), uppercase = COUNT (keep newest N), number
    # attached. One shape, no exceptions -- gfs=yes narrows it further to a
    # single uppercase flag, and that stricter check stays where it is.
    # Both spellings delsnaps' own parser accepts are legal here: '-h12' and
    # '-h 12'. The second is not hypothetical -- jobs.11.11.v4.conf carries
    # 'retain = -h 12' live, and the first version of this lint refused it.
    # Caught by rendering every fleet config as the regression control BEFORE
    # the change shipped, which is the whole argument for that control.
    local _tok _pending=""
    for _tok in $retain; do
        if [ -n "$_pending" ]; then
            case "$_tok" in
                ''|*[!0-9]*)
                    KEEP_RETAIN_ERROR="'retain = $retain': '$_pending' needs a number and '$_tok' is not one"; return 1 ;;
            esac
            _pending=""
            continue
        fi
        case "$_tok" in
            -[yYmMwWdDhH])
                _pending="$_tok" ;;
            -[yYmMwWdDhH][0-9]*)
                case "${_tok:2}" in *[!0-9]*)
                    KEEP_RETAIN_ERROR="'retain = $retain': '$_tok' has a malformed count"; return 1 ;;
                esac ;;
            *)
                KEEP_RETAIN_ERROR="'retain = $retain': '$_tok' is not a retention flag. This field takes only -y/-m/-w/-d/-h (AGE: delete snapshots older than N) or -Y/-M/-W/-D/-H (COUNT: keep the newest N), e.g. -D7, '-h 12', or '-H24 -D7'. Anything else is an OPERATION flag to delsnaps.sh (-F there means zfs destroy -R) and does not belong in a retention field"
                return 1 ;;
        esac
    done
    if [ -n "$_pending" ]; then
        KEEP_RETAIN_ERROR="'retain = $retain': '$_pending' at the end has no number"; return 1
    fi
    # The unit trap next door (basket A7): monitor_warn=90m two lines above a
    # retain=-m3 -- the first m is MINUTES, the second MONTHS. And on the tier
    # whose own letter this is, the case of one character flips the meaning:
    # keep=3 / retain=-M3 keeps three, retain=-m3 deletes everything older
    # than three months. A warning rather than a refusal, because age mode on
    # a monthly tier is a legitimate thing to want -- what is not legitimate
    # is meaning one and silently getting the other.
    if [ -n "${TIER_LETTER[$tier]+x}" ]; then
        local _lo; _lo=$(printf '%s' "${TIER_LETTER[$tier]}" | tr '[:upper:]' '[:lower:]')
        case " $retain " in
            *" -${_lo}"[0-9]*)
                warn "tier=$tier: 'retain = $retain' uses lowercase -${_lo}, which is AGE mode -- delete snapshots OLDER than that many. Keeping that many is keep= or uppercase -${TIER_LETTER[$tier]}. Proceeding as written." ;;
        esac
    fi
    RESOLVED_RETAIN="$retain"
    return 0
}

notify_text() {
    local host="$1" tier="$2" kind="$3" label="$4"
    if [ -n "$label" ]; then
        printf '%s %s %s (%s)' "$host" "$tier" "$kind" "$label"
    else
        printf '%s %s %s' "$host" "$tier" "$kind"
    fi
}

# lint_cron_schedule SPEC CTX FIELD -- a crontab time specification, checked at
# generate time.
#
# Nothing checked these until 2026-08-20. send_schedule = "0 2 *" generated with
# rc=0 and emitted
#
#   0 2 * echo "$(date -Is) ZFS-JOB BEGIN ..." >>/root/scripts/cron.log; ...
#
# where cron reads the command's own first tokens as the month and day-of-week
# fields. SIX fields is worse than three: the command then starts with a bare
# '*', which the shell glob-expands against the job's working directory before
# running whatever comes back. The only gate was crontab(1) itself at --install
# time -- the latest possible moment, on the far side of the host boundary, and
# it rejects the WHOLE crontab rather than the line at fault.
#
# Exactly five fields. The @daily/@reboot shorthands are deliberately NOT
# accepted even though cron takes them: cron2conf.sh parses the generated line's
# shape back into config and job_identity keys off it, and both assume a
# five-field prefix. "0 0 * * *" costs nothing and keeps one grammar.
#
# The per-field check is permissive about STRUCTURE -- lists, ranges, steps and
# the three-letter month/day names all pass -- and strict only about the
# alphabet and the numeric ranges. A validator that invented a restriction cron
# does not have would reject a working config, which is a worse failure than the
# hole it closes.
_cron_num_ok() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}
# _cron_field_ok FIELD LO HI NAMES_ALTERNATION
_cron_field_ok() {
    local f="$1" lo="$2" hi="$3" names="$4" item base step a b x
    [ -n "$f" ] || return 1
    local -a items=()
    # read -ra rather than word-splitting an unquoted expansion: a bare '*' is a
    # legal cron field and would be pathname-expanded against the working
    # directory, which is how a validator ends up passing or failing on what
    # happens to be sitting next to the script.
    IFS=',' read -ra items <<< "$f"
    for item in ${items[@]+"${items[@]}"}; do
        [ -n "$item" ] || return 1
        base="${item%%/*}"
        if [ "$base" != "$item" ]; then
            step="${item#*/}"
            _cron_num_ok "$step" 1 "$hi" || return 1
        fi
        [ "$base" = '*' ] && continue
        if [ "${base#*-}" != "$base" ]; then
            a="${base%%-*}"; b="${base#*-}"
        else
            a="$base"; b="$base"
        fi
        for x in "$a" "$b"; do
            if [ -n "$names" ] && printf '%s' "$x" | grep -qiE "^($names)$"; then continue; fi
            _cron_num_ok "$x" "$lo" "$hi" || return 1
        done
    done
    return 0
}
lint_cron_schedule() {
    local spec="$1" ctx="$2" field="$3"
    local -a f=()
    read -ra f <<< "$spec"
    [ "${#f[@]}" -eq 5 ] || die "$ctx: $field = '$spec' -- a crontab time specification is exactly 5 fields (minute hour day-of-month month day-of-week), this has ${#f[@]}. Too few shifts the command into the time fields; too many leaves the command starting with a leftover field. cron would only reject it at install time, and then it rejects the whole crontab."
    _cron_field_ok "${f[0]}" 0 59 ""                                    || die "$ctx: $field = '$spec' -- minute field '${f[0]}' is not valid (0-59, with * , - and / )"
    _cron_field_ok "${f[1]}" 0 23 ""                                    || die "$ctx: $field = '$spec' -- hour field '${f[1]}' is not valid (0-23, with * , - and / )"
    _cron_field_ok "${f[2]}" 1 31 ""                                    || die "$ctx: $field = '$spec' -- day-of-month field '${f[2]}' is not valid (1-31, with * , - and / )"
    _cron_field_ok "${f[3]}" 1 12 "jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec" \
                                                                        || die "$ctx: $field = '$spec' -- month field '${f[3]}' is not valid (1-12 or jan..dec, with * , - and / )"
    _cron_field_ok "${f[4]}" 0 7  "sun|mon|tue|wed|thu|fri|sat" \
                                                                        || die "$ctx: $field = '$spec' -- day-of-week field '${f[4]}' is not valid (0-7 where both 0 and 7 are Sunday, or sun..sat, with * , - and / )"
}

# ---------------------------------------------------------------------------
# How long a schedule can legitimately stay silent.
#
# A staleness monitor measures the age of the newest matching snapshot. Right
# after a run that age is zero; just before the next run it equals the gap
# between two consecutive fires. So a monitor_warn no larger than the LONGEST
# such gap alarms on a perfectly healthy job, every cycle, forever. That is not
# hypothetical: a */15 monitor against thresholds sized for the wrong cadence
# produced 384 mails in one night on this estate, and the same shape has now
# been hit three separate times. Both numbers are in gen-cron's hand at
# generate time, so it is the right place to refuse.
#
# _cron_name2num NAME NAMES_ALTERNATION -- three-letter month/day names to their
# numbers, passthrough for anything already numeric.
_cron_name2num() {
    local v="$1" names="$2" i=1 n
    [ -n "$names" ] || { printf '%s' "$v"; return 0; }
    case "$v" in ''|*[!0-9]*) ;; *) printf '%s' "$v"; return 0 ;; esac
    local -a list=()
    IFS='|' read -ra list <<< "$names"
    # months are 1-based, weekdays 0-based; the alternation's own order decides,
    # which is why the caller passes the list in calendar order.
    [ "${list[0]}" = "sun" ] && i=0
    for n in ${list[@]+"${list[@]}"}; do
        [ "$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]')" = "$n" ] && { printf '%s' "$i"; return 0; }
        i=$((i + 1))
    done
    printf '%s' "$v"
}
# _cron_expand FIELD LO HI NAMES -- every value the field matches, one per line.
# Assumes lint_cron_schedule already accepted the field.
_cron_expand() {
    local f="$1" lo="$2" hi="$3" names="$4" item base step a b i
    local -a items=()
    IFS=',' read -ra items <<< "$f"
    for item in ${items[@]+"${items[@]}"}; do
        base="${item%%/*}"; step=1
        [ "$base" != "$item" ] && step="${item#*/}"
        if [ "$base" = '*' ]; then
            a="$lo"; b="$hi"
        elif [ "${base#*-}" != "$base" ]; then
            a="$(_cron_name2num "${base%%-*}" "$names")"
            b="$(_cron_name2num "${base#*-}" "$names")"
        else
            a="$(_cron_name2num "$base" "$names")"
            # vixie reads "N/step" as "N-max/step", not as the single value N.
            if [ "$step" -gt 1 ]; then b="$hi"; else b="$a"; fi
        fi
        [ "$a" -le "$b" ] || continue
        for ((i = a; i <= b; i += step)); do printf '%s\n' "$i"; done
    done
}
# cron_max_gap_minutes SPEC -- the longest gap between two consecutive fires,
# observed over a fixed two-year window (2028-2029, so both a leap February and
# an ordinary one are in it). Echoes nothing when the window holds fewer than
# two fires.
#
# An OBSERVED gap is a real gap, so this is a lower bound on the true worst
# case even where the window cannot see the whole cycle (a Feb-29-only schedule
# fires once here and is therefore skipped rather than guessed at). Refusing
# only on a lower bound is what keeps the check free of false rejections.
#
# The calendar is walked arithmetically rather than by calling date(1) 731
# times: on the hosts that would be 731 processes per monitored tier, and this
# runs inside a generator that is expected to be instant.
declare -A CRON_GAP_CACHE=()
cron_max_gap_minutes() {
    local spec="$1"
    if [ -n "${CRON_GAP_CACHE[$spec]+x}" ]; then printf '%s' "${CRON_GAP_CACHE[$spec]}"; return 0; fi
    local -a f=(); read -ra f <<< "$spec"

    # #97 (lab 2026-12-09): the walk below ran in bash -- ~30k loop steps per schedule, and the
    # cache above never kept anything because every caller is a $(...) subshell; one gen-cron
    # run on a 300-line config took 5 s, and one edit-relation plan called it six times.
    # The same walk, the same rules, in one awk.
    local max
    max=$(awk -v ml="$(_cron_expand "${f[0]}" 0 59 "" | tr '\n' ' ')" \
              -v hl="$(_cron_expand "${f[1]}" 0 23 "" | tr '\n' ' ')" \
              -v dl="$(_cron_expand "${f[2]}" 1 31 "" | tr '\n' ' ')" \
              -v nl="$(_cron_expand "${f[3]}" 1 12 "jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec" | tr '\n' ' ')" \
              -v wl="$(_cron_expand "${f[4]}" 0 7 "sun|mon|tue|wed|thu|fri|sat" | tr '\n' ' ')" \
              -v domr="$([ "${f[2]}" = '*' ] && echo 0 || echo 1)" \
              -v dowr="$([ "${f[4]}" = '*' ] && echo 0 || echo 1)" '
        function load(list, set,    n, a, k) { n = split(list, a, " "); for (k = 1; k <= n; k++) if (a[k] != "") set[a[k] + 0] = 1 }
        BEGIN {
            load(ml, M); load(hl, H); load(dl, D); load(nl, N)
            n = split(wl, a, " "); for (k = 1; k <= n; k++) if (a[k] != "") W[(a[k] + 0) % 7] = 1
            nf = 0
            for (h = 0; h < 24; h++) if (h in H) for (m = 0; m < 60; m++) if (m in M) F[++nf] = h * 60 + m
            if (nf == 0) exit
            split("31 29 31 30 31 30 31 31 30 31 30 31", L, " ")   # 2028 is a leap year
            dow = 6; dayidx = 0; prev = -1; total = 0; max = 0
            for (y = 2028; y <= 2029; y++) {
                if (y == 2029) L[2] = 28
                for (mo = 1; mo <= 12; mo++) for (d = 1; d <= L[mo]; d++) {
                    hit = 0
                    if (mo in N) {
                        if (domr && dowr) { if ((d in D) || (dow in W)) hit = 1 }
                        else if ((d in D) && (dow in W)) hit = 1
                    }
                    if (hit) {
                        if (prev >= 0) { gap = (dayidx - prev) * 1440 - F[nf] + F[1]; if (gap > max) max = gap }
                        prev = dayidx; total += nf
                    }
                    dow = (dow + 1) % 7; dayidx++
                }
            }
            if (total < 2) exit
            for (k = 2; k <= nf; k++) { gap = F[k] - F[k-1]; if (gap > max) max = gap }
            printf "%d", max
        }')
    CRON_GAP_CACHE[$spec]="$max"
    printf '%s' "$max"
}

# duration_seconds STR CTX -- converts "<N>m/h/d" (same shorthand check-snap-age.sh
# itself parses) to seconds, or dies with CTX prefixed. Validated here too so a
# malformed threshold fails at generate time, not silently at 3am in cron.log.
#
# The double VALIDATION is the point above; the duplicated 60/3600/86400 TABLE
# is the price. check-snap-age.sh holds two more copies of it (parse_duration
# and, inverted, fmt_duration) and cannot source anything -- it is the monitor,
# deployed and run standalone, and it is a frozen engine besides. So three
# copies stay, and the rule is that the GRAMMAR is one thing: if <N>m/h/d ever
# grows a unit, it grows in all three or a threshold this generator accepts
# becomes one the monitor rejects at 3am. Noted 2026-08-20, after a duplication
# sweep read the untold half as an oversight.
duration_seconds() {
    local s="$1" ctx="$2"
    [[ "$s" =~ ^([0-9]+)([mhd])$ ]] || die "$ctx: invalid duration '$s' (expected <N>m, <N>h, or <N>d)"
    local num="${BASH_REMATCH[1]}" unit="${BASH_REMATCH[2]}"
    case "$unit" in
        m) echo $((num * 60)) ;;
        h) echo $((num * 3600)) ;;
        d) echo $((num * 86400)) ;;
    esac
}

# resolve_monitor DS TMPL CTX -- sets MONITOR_WARN/MONITOR_CRIT/MONITOR_SCHEDULE
# globals and returns 0 if this tier is monitored (monitor_warn/monitor_crit
# resolved -- both, or neither: exactly one is an error). Returns 1 if neither
# resolved (tier not monitored, not an error). Must be called WITHOUT $(...)
# command substitution -- see resolve_keep_retain's comment for why.
# resolve_bool_field FIELD SECTION TEMPLATE CONTEXT DEFAULT(0|1)
# A yes/no field, read strictly, answered in $BOOL_FIELD.
#
# These were all `= "yes"` after a trim+lowercase, which means every OTHER
# spelling -- a typo included -- meant "no", silently, with rc=0. On these
# sections that is not a harmless default:
#
#   recursive = ture   on a [prune:] turns a declared subtree sweep into a
#                      single dataset. Every child stops being pruned, and the
#                      only visible difference is a delsnaps line without -R.
#   gfs       = ture   turns one cascading ladder into N flat per-tier lines,
#                      which is a different retention shape, not a smaller one.
#
# [dataset:]'s own 'recursive' has been fatal-on-unknown since REV-20260807-054
# -- "an unrecognised value is fatal rather than falsy... precisely the
# fail-open this whole review exists to remove" -- and these are the sections
# that reform did not reach.
#
# Communicates via a global and must be called WITHOUT $(...), for the reason
# spelled out at lint_autotune: die() inside a command substitution kills only
# the subshell, leaving the script running at rc=0 with the value quietly
# dropped. A validator that can be silently skipped is worse than none.
BOOL_FIELD=0
resolve_bool_field() {
    local field="$1" sec="$2" tmpl="$3" ctx="$4" raw
    BOOL_FIELD="$5"
    resolve_field_v raw "$field" "$sec" "$tmpl" "" || return 0
    case "$(trim "$raw" | tr '[:upper:]' '[:lower:]')" in
        yes) BOOL_FIELD=1 ;;
        no)  BOOL_FIELD=0 ;;
        '')  die "$ctx: '$field' is blank -- a blank field is not a default, it is a question nobody answered (say yes or no)" ;;
        flat|atomic)
             # Basket B3, and only for the recursion field -- this function is
             # generic and 'gfs = flat' deserves the generic refusal, not a
             # lecture about send modes. Recursion is no|flat|atomic on a
             # [dataset:] (the engines have two recursion modes) but yes|no on
             # a [prune:]/[prune-bookmarks:], because delsnaps has exactly one
             # recursion (-R, a subtree walk). The word arriving here is almost
             # always a [dataset:] habit; name the mapping, not just 'expected
             # yes'.
             if [ "$field" = recursive ]; then
                 die "$ctx: $field = '$raw' -- this section's recursion is yes|no, not no|flat|atomic. delsnaps.sh has exactly ONE recursion mode (a subtree walk, its -R); 'flat' and 'atomic' are SEND modes and only a [dataset:] section chooses between them. If you meant 'recurse over the subtree', say ${field} = yes."
             fi
             die "$ctx: $field = '$raw' -- expected 'yes' or 'no'." ;;
        *)   die "$ctx: $field = '$raw' -- expected 'yes' or 'no'. Until 2026-08-20 every other spelling silently meant 'no', which is how a one-letter typo turned a declared policy into its opposite while generation still reported success." ;;
    esac
}

MONITOR_WARN=""
MONITOR_CRIT=""
MONITOR_SCHEDULE=""
# [monitor] interval in the host settings file (F10 in the GUI); a tier's own
# monitor_schedule still wins over it.
MONITOR_SCHEDULE_DEFAULT="$(settings_interval_to_cron "$(settings_get monitor.interval 15m)" 2>/dev/null)"     || MONITOR_SCHEDULE_DEFAULT="*/15 * * * *"
[ -n "$MONITOR_SCHEDULE_DEFAULT" ] || MONITOR_SCHEDULE_DEFAULT="*/15 * * * *"
resolve_monitor() {
    local ds="$1" tmpl="$2" ctx="$3" have_warn=0 have_crit=0
    MONITOR_WARN=""; MONITOR_CRIT=""; MONITOR_SCHEDULE=""
    if resolve_field_v MONITOR_WARN monitor_warn "$ds" "$tmpl" ""; then have_warn=1; fi
    if resolve_field_v MONITOR_CRIT monitor_crit "$ds" "$tmpl" ""; then have_crit=1; fi
    if [ "$have_warn" -eq 0 ] && [ "$have_crit" -eq 0 ]; then
        return 1
    fi
    if [ "$have_warn" -eq 0 ] || [ "$have_crit" -eq 0 ]; then
        die "$ctx: monitor_warn and monitor_crit must both be set together (only one resolved)"
    fi
    local warn_sec crit_sec
    warn_sec="$(duration_seconds "$MONITOR_WARN" "$ctx: monitor_warn")"
    crit_sec="$(duration_seconds "$MONITOR_CRIT" "$ctx: monitor_crit")"
    [ "$crit_sec" -ge "$warn_sec" ] || die "$ctx: monitor_crit ($MONITOR_CRIT) must be >= monitor_warn ($MONITOR_WARN)"
    resolve_field_v MONITOR_SCHEDULE monitor_schedule "$ds" "$tmpl" defaults || MONITOR_SCHEDULE="$MONITOR_SCHEDULE_DEFAULT"
    lint_cron_schedule "$MONITOR_SCHEDULE" "$ctx" monitor_schedule
    return 0
}
###############################################################################
#END 3

###############################################################################
#BEGIN 3.5 [ENTITY BUILDING]
###############################################################################
# Walks dataset sections (create+send + inline self-prune, both scoped to the
# dataset's own path) and prune sections (standalone additive tasks). A tier
# contributes a send entity only if send_schedule resolves; an inline prune
# entity only if prune_schedule resolves (then pattern + keep/retain are
# required). A monitor entity rides along an inline/section prune entity
# whenever that tier's monitor_warn/monitor_crit also resolve (see
# resolve_monitor) -- there is no separate monitor section to walk.
build_entities() {
    ini_has defaults host_label || die "[defaults] must set host_label (used to build notify text)"
    local host_label
    resolve_field_v host_label host_label "" "" defaults

    declare -ga SEND_ENTITIES=()
    declare -ga INLINE_PRUNE_ENTITIES=()
    declare -ga PRUNE_SEC_ENTITIES=()
    declare -ga GFS_PRUNE_SEC_ENTITIES=()
    declare -ga BOOKMARK_PRUNE_ENTITIES=()
    declare -ga REPLICA_ENTITIES=()
    declare -gA REPLICA_NEW=()
    declare -ga MONITOR_ENTITIES=()
    declare -ga PASSIVE_MONITOR_ENTITIES=()   # #D10.5: a passive source's monitor, kept only without a monitored copy
    declare -gA MONITOR_COPY_KEYS=()   # #D10.5: pair_label<SEP>pattern monitored on a [prune:] copy
    declare -ga SNAPONLY_ENTITIES=()
    declare -gA FOREIGN_SCOPES=()   # scope -> 1 when its section says prune_foreign = yes
    declare -ga SCOPE_PATTERNS=()   # "scope<SEP>pattern" per resolved prune op, for overlap check

    local section kind name
    # [excluded:] first: it produces a global flag fragment that every emitted
    # delsnaps line carries, so it has to be resolved before any of them exist.
    PROTECT_FLAGS=""
    for section in "${SECTION_ORDER[@]}"; do
        [ "${SECTION_KIND[$section]}" = "excluded" ] || continue
        build_excluded_section "$section" "${SECTION_NAME[$section]}"
    done

    for section in "${SECTION_ORDER[@]}"; do
        kind="${SECTION_KIND[$section]}"
        name="${SECTION_NAME[$section]}"

        case "$kind" in
            defaults|template|excluded) continue ;;
            dataset)         build_dataset "$section" "$name" "$host_label" ;;
            prune)            build_prune_section "$section" "$name" "$host_label" ;;
            prune-bookmarks)  build_bookmark_prune_section "$section" "$name" "$host_label" ;;
            replica)          build_replica_section "$section" "$name" "$host_label" ;;
            snaponly)         build_snaponly_section "$section" "$name" "$host_label" ;;
        esac
    done
}

# build_excluded_section SECTION_HEADER PREFIX
# [excluded:<prefix>] with `keep = N` -- how many of the NEWEST snapshots
# carrying a Proxmox-reserved prefix delsnaps.sh must leave alone, per dataset.
# Appends to the global PROTECT_FLAGS fragment pasted onto every delsnaps line.
#
# Global rather than per-scope on purpose: protection is a property of the
# snapshot NAME, not of where it lives, and a per-scope version would let the
# same reserved prefix be protected on one dataset and prunable on another --
# which is exactly the kind of split that goes wrong quietly.
build_excluded_section() {
    local sec="$1" prefix="$2" keep
    ini_has "$sec" keep || die "[excluded:$prefix] has no 'keep' (how many NEWEST to protect: a number, or 'all')"
    keep="$(trim "$(ini_get "$sec" keep)")"
    # A-S5 (audit 2026-12-04): `[1-9][0-9]*` is a glob, not a number -- it let
    # `12abc` and `12$(...)` through into `-P "prefix:keep"` in the cron line.
    case "$keep" in
        "") die "[excluded:$prefix]: 'keep' is set but blank -- use a number, or 'all'" ;;
        all|0) ;;
        0*|*[!0-9]*) die "[excluded:$prefix]: keep='$keep' -- expected a non-negative integer or 'all'" ;;
    esac
    PROTECT_FLAGS="$PROTECT_FLAGS-P \"$prefix:$keep\" "
}

# build_dataset SECTION_HEADER DATASET_PATH HOST_LABEL
build_dataset() {
    local ds="$1" ds_path="$2" host_label="$3"

    local tier_list
    resolve_field_v tier_list use_template "$ds" "" "" || die "[dataset:$ds_path] has no use_template"

    # REV-20260804-045: the relationship (zfs-backup.sh client) this
    # dataset's jobs belong to. Dataset-scope only (no template/defaults
    # inheritance -- a label that silently spread to unrelated datasets
    # would make one pause skip a stranger's backup). Validated to the same
    # charset as the scripts' own -L, because it becomes an -L argument and
    # a state-directory name.
    local pair_label
    resolve_field_v pair_label pair_label "$ds" "" "" || pair_label=""
    if [ -n "$pair_label" ]; then
        case "$pair_label" in
            *[!A-Za-z0-9._-]*) die "[dataset:$ds_path]: pair_label='$pair_label' -- letters, digits, dot, dash, underscore only (it becomes snapget/snapsend/check-snap-age -L and a directory name under /var/lib/zfs-snapshot-all/relationships)" ;;
        esac
    fi

    # media = removable: this target is a disk that gets unplugged. Anything
    # else is refused rather than ignored -- a typo here would silently produce
    # an ordinary job that alerts every night the disk is out, which is the
    # exact noise this field exists to remove.
    local media
    resolve_field_v media media "$ds" "" "" || media=""
    case "$media" in
        ''|removable) ;;
        *) die "[dataset:$ds_path]: media='$media' -- the only value is 'removable' (the target is a disk that gets unplugged, so the run is bracketed by zpool import/export and an absent disk is a skip rather than a failure). Leave the field out for an ordinary target." ;;
    esac

    # REV-20260807-054: recursion, declared ONCE for the whole section. The
    # three lines a [dataset:] can generate -- transfer, inline prune, monitor
    # -- all read this, which is the entire point: the old shape let the
    # transfer be recursive (via 'flags = -R') while the prune and the monitor
    # could not be, so a newly created child was replicated forever and never
    # pruned or watched, and the run looked healthy the whole time.
    #
    # Section scope only, like pair_label and like [prune:]'s own 'recursive':
    # a template that silently made an unrelated dataset recursive would be
    # the same class of accident, in the direction that destroys snapshots.
    #
    # An unrecognised value is fatal rather than falsy. "recursive = ture"
    # meaning "no" is precisely the fail-open this whole review exists to
    # remove, and a blank value is a question nobody answered.
    local ds_recursive rec_raw
    if resolve_field_v rec_raw recursive "$ds" "" ""; then
        case "$(trim "$rec_raw" | tr '[:upper:]' '[:lower:]')" in
            no)     ds_recursive=no ;;
            flat)   ds_recursive=flat ;;
            atomic) ds_recursive=atomic ;;
            '')     die "[dataset:$ds_path]: 'recursive' is blank -- a blank field is not a default, it is a question nobody answered (say no, flat or atomic)" ;;
            *)      die "[dataset:$ds_path]: recursive = '$rec_raw' -- expected 'no' (this dataset only), 'flat' (each descendant as its own job, snapsend/snapget -R) or 'atomic' (the subtree in one stream, -r). See docs/design/recursion-model.md" ;;
        esac
    else
        ds_recursive=no
    fi
    # Baseline render for --migrate-recursion: the legacy spelling lives in the
    # section's 'flags', so it has to be read HERE, before the tier loop, for
    # the same reason 'recursive' is -- it decides the prune and monitor scope
    # for the whole section, not just for whichever tier happens to be first.
    if [ "$MIGRATE_LEGACY" -eq 1 ]; then
        local legacy_raw
        resolve_field_v legacy_raw flags "$ds" "" "" || legacy_raw=""
        if [ -n "$legacy_raw" ]; then
            split_recursion_flags "$legacy_raw" || die "[dataset:$ds_path]: $SR_ERR"
            if [ -n "$SR_REC" ]; then
                [ "$ds_recursive" = no ] || die "[dataset:$ds_path]: has BOTH 'recursive = $ds_recursive' and legacy recursion in flags -- ambiguous, refusing rather than picking one"
                ds_recursive="$SR_REC"
            fi
        fi
    fi

    local rec_send_flag=""
    case "$ds_recursive" in
        flat)   rec_send_flag="-R" ;;
        atomic) rec_send_flag="-r" ;;
    esac
    # delsnaps.sh and check-snap-age.sh have no atomic mode and need none:
    # retention and staleness are per-dataset questions even when the transfer
    # that fed them was one atomic stream. -R is correct for both under either
    # recursive value.
    local rec_scope=0
    [ "$ds_recursive" = no ] || rec_scope=1

    local -a tiers=()
    IFS=',' read -ra tiers <<< "$tier_list"
    local tier tmpl
    for tier in "${tiers[@]}"; do
        tier="$(trim "$tier")"
        tmpl="template:${tier}"
        [ "${SECTION_KIND[$tmpl]:-}" = "template" ] || die "[dataset:$ds_path] references unknown template '$tier' (expected a [template:$tier] section)"

        # Display name for notify text -- lets an internal tier id (e.g.
        # store_hourly) surface as a friendlier word (hourly) in alerts.
        # Never affects template lookup or the keep-retain tier letter.
        local ntier
        resolve_field_v ntier tier_label "$ds" "$tmpl" "" || ntier="$tier"

        # ---- send ----
        # Captured for the create/prune agreement check and the monitor-vs-
        # cadence check below. Reset PER TIER: 'prefix' and 'send_schedule' are
        # both declared inside the send branch, so a tier that does not send
        # would otherwise still see the previous tier's values and be checked
        # against a family it never creates, at a cadence it never runs.
        local tier_created_prefix="" tier_creates=0 tier_send_schedule="" tier_mirror=0
        local send_schedule
        # PER TIER, like flags. A [dataset:] carrying several tiers with several
        # cadences could not be staggered before: a single section-level
        # send_schedule overrides EVERY tier it references, so writing one minute
        # would have collapsed daily/weekly/monthly onto the hourly cadence. The
        # spreader therefore wrote nothing at all, and every `prod` relationship
        # on a collector fired in the same minute (measured on pve9: two
        # relationships, two seconds apart).
        #
        # The tiered resolver was generic from the day it was written, and had
        # exactly one caller until now. This is the second.
        #
        # Its NAME is deliberately not written next to a following word here.
        # The allow-list test scrapes "<helper> <word>" out of this file and
        # cannot tell a comment from code, so naming the helper in prose invents
        # a field -- which is what the paragraph a few hundred lines up warns
        # about, and what my first version of this comment did ("... has been
        # generic" produced a field called `has`).
        if send_schedule="$(resolve_field_tiered send_schedule "$tier" "$ds" "$tmpl" defaults)"; then
            lint_cron_schedule "$send_schedule" "[dataset:$ds_path] tier=$tier" send_schedule
            tier_send_schedule="$send_schedule"
            local dst src prefix flags label raw_notify word notify direction remote_spec
            resolve_field_v dst dst "$ds" "$tmpl" defaults || dst=""
            resolve_field_v src src "$ds" "$tmpl" defaults || src=""
            if [ -n "$dst" ] && [ -n "$src" ]; then
                die "[dataset:$ds_path] tier=$tier: both 'dst' and 'src' resolved -- a dataset section pushes (dst) or pulls (src), never both. If a [defaults] dst is meant for other datasets, override it here with a blank 'dst = '."
            fi
            if [ -n "$src" ]; then
                direction="pull"
                remote_spec="$src"
                # A colon is mandatory now (v4.24+): 'src' must be a LITERAL
                # [user@]host:path, never a bare host. Sync mode is expressed
                # structurally instead (the section's own path equalling
                # 'path' exactly), so there is no bare-host shorthand left to
                # accept here -- and a bare host passed straight through
                # would land in snapget.sh's REMOTE_DATASETS position and be
                # misread as a local dataset literally named after the host.
                case "$src" in
                    *:*) ;;
                    *) die "[dataset:$ds_path] tier=$tier: src='$src' has no ':' -- must be [user@]host:path with the LITERAL remote dataset name (e.g. 'pve2:rpool/data'). Sync mode is expressed by making the section's own path equal that name exactly, not by omitting the path here." ;;
                esac
            else
                direction="push"
                remote_spec="$dst"
            fi
            # Phase 3.5: 'prefix' omitted across the whole ds/tmpl/defaults
            # chain is now the deliberate no-prefix case (a bare-timestamp
            # create, or an -e passive pickup of an already-named existing
            # snapshot) -- resolves to "", which reaches snapsend.sh/
            # snapget.sh as an explicit -m "" (identical to -m never given).
            # A key that IS present but blank is still refused, unchanged.
            prefix="$(resolve_field_or_omit prefix "$ds" "$tmpl" defaults)" || die "[dataset:$ds_path] tier=$tier: 'prefix' resolved to a blank value -- omit the field entirely for no-prefix, do not set it to nothing"
            tier_created_prefix="$prefix"; tier_creates=1
            flags="$(resolve_field_tiered flags "$tier" "$ds" "$tmpl" "")" || flags=""
            # SCOPE FIELDS -- passive, exclude_family, exclude_child_<n>. Section
            # only, and rendered FIRST so that the flags string keeps the order
            # zfs-backup.sh's hand-packed one always had (identity, then -X, then
            # -e, then -E, then the link options, then -A). Order is nothing to
            # getopts and everything to a crontab diff.
            #
            # Every collision check reads the flags string as it was WRITTEN,
            # before this function has added anything to it -- otherwise the
            # second field would collide with the first field's own rendering.
            local scope_passive="" scope_exsnap="" scope_excl="" scope_raw="$flags"
            if resolve_field_v scope_passive passive "$ds" "$tmpl" ""; then
                lint_scope_passive "$scope_passive" "$scope_raw" "[dataset:$ds_path] tier=$tier"
            else scope_passive=""; fi
            if resolve_field_v scope_exsnap exclude_family "$ds" "$tmpl" ""; then
                lint_scope_exclude_family "$scope_exsnap" "$scope_raw" "[dataset:$ds_path] tier=$tier"
            else scope_exsnap=""; fi
            lint_scope_excludes "$ds" "$scope_raw" "[dataset:$ds_path] tier=$tier"
            scope_excl="$(scope_exclude_values "$ds")"
            flags="$(add_scope_flags "$flags" "$scope_passive" "$scope_exsnap" "$scope_excl")"
            # An -e pickup STAMPS nothing: it takes the newest existing snapshot,
            # named upstream; 'prefix' only narrows WHICH family it takes. The
            # create-vs-prune lint below must not read that prefix as a family this
            # tier creates. Measured on pve10 2026-10-22: a sync over a source that
            # already carried automated_* (passive, prefix = automated_ on the
            # dataset) with the two-tier d7h24 was refused at activate --
            # "creates 'automated_...' but prunes 'automated_hourly'" -- although
            # that tier creates nothing at all.
            case " $flags " in *" -e "*) tier_creates=0 ;; esac
            # LINK FIELDS -- resolved from the [dataset:] section only (see the
            # block above link_flag_letter_present for why no template/defaults
            # layer), and rendered BEFORE -A is considered on purpose: an
            # explicit compressor makes snapsend's autotune stand down, and
            # maybe_add_autotune already knows that. Rendering them afterwards
            # would emit a line carrying both -A and -Z -- a cron line that
            # announces a no-op on every run.
            #
            # The lookup below returns 1 for an ABSENT field and prints "" for a
            # present but blank one. Those are different mistakes and the lints
            # say so, hence reading the status instead of collapsing both into
            # `|| x=""`.
            #
            # (The helper is deliberately not named in this sentence: the
            # allow-list test in test/run.sh scrapes "<helper> <word>" out of
            # this file, so prose naming it turns the next word into a field
            # that does not exist. The file says so a few hundred lines up, and
            # CI caught me doing it anyway.)
            local link_bw="" link_comp="" link_ciph=""
            if resolve_field_v link_bw bandwidth "$ds" "" ""; then
                lint_link_bandwidth "$link_bw" "$flags" "[dataset:$ds_path] tier=$tier"
            else link_bw=""; fi
            if resolve_field_v link_comp compression "$ds" "" ""; then
                lint_link_compression "$link_comp" "$flags" "[dataset:$ds_path] tier=$tier"
            else link_comp=""; fi
            if resolve_field_v link_ciph cipher "$ds" "" ""; then
                lint_link_cipher "$link_ciph" "$flags" "[dataset:$ds_path] tier=$tier" "$remote_spec"
            else link_ciph=""; fi
            flags="$(add_link_flags "$flags" "$link_bw" "$link_comp" "$link_ciph")"
            # HOW MUCH OF THE GAP TRAVELS (W16, owner 2026-10-11), the replica's own
            # 'history' field on a relationship: all (-I, every snapshot in between,
            # the default), newest (-i, only the diff to the newest -- fewer bytes and
            # no intermediate history on the target), auto:N (-T N, the engine
            # switches when the target is N of this dataset's intervals behind).
            local link_hist=""
            if resolve_field_v link_hist history "$ds" "" ""; then
                case " $flags " in
                    *" -i "*|*" -T "*) die "[dataset:$ds_path] tier=$tier: history='$link_hist' and 'flags' both decide how much of the gap travels ('$flags'). Say it once -- keep 'history' and drop -i/-T from flags." ;;
                esac
                case "$link_hist" in
                    all) ;;
                    newest) flags="${flags:+$flags }-i" ;;
                    auto:[1-9]|auto:[1-9][0-9]|auto:[1-9][0-9][0-9]) flags="${flags:+$flags }-T ${link_hist#auto:}" ;;
                    *) die "[dataset:$ds_path] tier=$tier: history='$link_hist' -- expected all (every snapshot in between, the default), newest (only the diff to the newest) or auto:N" ;;
                esac
            fi
            # ENCRYPTED SOURCE, SENT ENCRYPTED (W17, owner 2026-10-11): raw = yes is the
            # engines' -w -- the copy lands still encrypted and the collector never
            # needs the key. Set at creation (the wizard sees an encrypted source);
            # switching it on an existing copy needs a new full copy (measured
            # 2026-07-22: a raw stream onto a plain copy, or the reverse, is refused).
            local link_raw=""
            if resolve_field_v link_raw raw "$ds" "" ""; then
                case "$link_raw" in
                    yes|1|true)
                        case " $flags " in *" -w "*) die "[dataset:$ds_path] tier=$tier: raw = yes and -w in 'flags' -- say it once, keep 'raw'." ;; esac
                        flags="${flags:+$flags }-w" ;;
                    no|0|false|"") ;;
                    *) die "[dataset:$ds_path] tier=$tier: raw='$link_raw' -- expected yes or no" ;;
                esac
            fi
            local autotune
            resolve_field_v autotune autotune "$ds" "$tmpl" defaults || autotune=""
            lint_autotune "$autotune" "[dataset:$ds_path] tier=$tier"
            flags="$(maybe_add_autotune "$flags" "$remote_spec" "$autotune")"
            local quiesce
            resolve_field_v quiesce quiesce "$ds" "$tmpl" defaults || quiesce=""
            # ONLY when the tier said nothing. Reviewer contract, 2026-08-26: the
            # host file is a fallback for silence, never a widening of something
            # explicit -- a tier that says `auto` keeps meaning fail-closed
            # `auto`, and no host default may quietly turn it into
            # `auto,degrade`. That is why this tests for empty rather than
            # merging, and why it runs BEFORE lint_quiesce: whatever the host
            # file supplies has to survive exactly the same grammar as a value
            # written in the config.
            [ -n "$quiesce" ] || quiesce="$(settings_get quiesce "")"
            # A passive scope (-e) creates no snapshot, so there is nothing for a freeze to
            # make consistent: a freezing profile or the host default must not add -q there
            # (2026-10-25: local-backup --passive with 'full' warned four times per render).
            [ "$scope_passive" = yes ] && quiesce=""
            lint_quiesce "$quiesce" "[dataset:$ds_path] tier=$tier" "$direction"
            local qskip
            resolve_field_v qskip quiesce_skip "$ds" || qskip=""
            qskip="$(quiesce_skip_norm "$qskip" "[dataset:$ds_path]")" || exit 1
            quiesce_skip_flags_conflict "$flags" "$qskip" "[dataset:$ds_path] tier=$tier"
            quiesce="$(quiesce_with_skip "$quiesce" "$qskip" "[dataset:$ds_path]")" || exit 1
            flags="$(maybe_add_quiesce "$flags" "$quiesce")"
            case " $flags " in *" -q "*) if [ "$direction" = push ]; then quiesce_agent_check "$ds_path" "[dataset:$ds_path] tier=$tier" "$qskip"; fi ;; esac
            # MIRROR (-M, owner 2026-10-06: "synchro jako lustro"). The pull
            # itself makes the target hold what the source holds, so this
            # tier's own prune of the target would be a SECOND retention
            # fighting the first -- it is not emitted (the monitor still is).
            # Pull only: snapsend.sh has no -M. Not with recursive=atomic:
            # the engine mirrors per dataset and refuses -r.
            case " $flags " in *" -M "*) tier_mirror=1 ;; esac
            if [ "$tier_mirror" -eq 1 ]; then
                [ "$direction" = pull ] || die "[dataset:$ds_path] tier=$tier: -M (mirror) is a PULL option -- a sync relationship is pulled by the collector; snapsend.sh has no -M"
                [ "$ds_recursive" = atomic ] && die "[dataset:$ds_path] tier=$tier: -M (mirror) cannot go with recursive = atomic -- the mirror works per dataset; use recursive = flat"
            fi
            # Baseline render for --migrate-recursion: the recursion VALUE was
            # already taken from these flags before the tier loop; here the
            # letters are only stripped out, so lint_flags sees what a migrated
            # config would give it.
            if [ "$MIGRATE_LEGACY" -eq 1 ]; then
                split_recursion_flags "$flags" || die "[dataset:$ds_path] tier=$tier: $SR_ERR"
                flags="$SR_REST"
            fi
            lint_flags "$flags" "[dataset:$ds_path] tier=$tier" "$remote_spec"
            # PREPENDED, where a hand-written flags string would have carried it
            # (the engines take options in any order, but an operator reading a
            # generated line should meet the scope decision before the details).
            # Added after lint_flags on purpose: the lint refuses -r/-R coming
            # from the CONFIG, and must not trip over the one this generator
            # puts there itself.
            [ -n "$rec_send_flag" ] && flags="$rec_send_flag${flags:+ $flags}"
            # Appended to 'flags' rather than carried as a tuple field of its
            # own: flags are part of the send group key, so two relationships
            # can never merge into one cron line that a single pause would
            # have to half-skip -- and emit_send needs no change at all.
            [ -n "$pair_label" ] && flags="${flags:+$flags }-L $pair_label"
            label="$(notify_label "$ds")" || label=""
            resolve_field_v raw_notify notify_raw "$ds" "$tmpl" "" || raw_notify=""
            resolve_field_v word notify_word "" "$tmpl" "" || word="backup"
            if [ -n "$raw_notify" ]; then
                notify="$raw_notify"
            else
                notify="$(notify_text "$host_label" "$ntier" "$word" "$label")"
            fi
            # The 4th field carries whichever remote spec resolved (dst for push,
            # src for pull) -- 'direction' (9th field, added below) disambiguates
            # which one it is for emit_send. Kept in the SAME slot rather than
            # adding a parallel field so group_send's existing key shape needs only
            # one addition (direction itself) instead of two.
            # PVE guest guard (see job_cron_line): push marks its own source, pull the remote one.
            if [ "$direction" = pull ]; then
                pve_guard_mark "${remote_spec%%:*}" "${remote_spec#*:}" "$flags" "$ds" "$tmpl"
            else
                pve_guard_mark "" "$ds_path" "$flags" "$ds" "$tmpl"
            fi
            SEND_ENTITIES+=("${ds_path}${SEP}${tier}${SEP}${send_schedule}${SEP}${remote_spec}${SEP}${prefix}${SEP}${flags}${SEP}${notify}${SEP}${label}${SEP}${direction}${SEP}${media}${SEP}${pair_label}")
        fi

        # ---- inline self-prune (own path, non-recursive) ----
        # prune_schedule is the deliberate "yes, prune this dataset" signal.
        local prune_schedule
        # Per tier for the same reason as send_schedule above -- a flat profile
        # prunes from its tiers, so its prune minutes need spreading too.
        if prune_schedule="$(resolve_field_tiered prune_schedule "$tier" "$ds" "$tmpl" defaults)"; then
            lint_cron_schedule "$prune_schedule" "[dataset:$ds_path] tier=$tier" prune_schedule
            local pattern retain_flag plabel praw pnotify
            pattern="$(require_field pattern "$ds" "$tmpl" defaults)" || die "[dataset:$ds_path] tier=$tier: prune_schedule is set but 'pattern' did not resolve (missing, or set but blank)"
            # A tier that creates AND prunes must be able to prune what it
            # creates. delsnaps.sh matches by prefix, so the created name has to
            # START WITH the pruned prefix; otherwise this tier's own snapshots
            # are unreachable by its own retention -- they accumulate without
            # bound while every send and every prune still reports success, and
            # the rule instead consumes whichever family DOES match. Same silent
            # shape as REV-20260807-054, caught at generate time.
            #
            # Only when this tier actually creates a NAMED family: prefixless
            # (Phase 3.5) resolves prefix to "" for a bare-timestamp create or an
            # -e passive pickup, where the names come from upstream and 'pattern'
            # is rightly unrelated to anything we stamp.
            #
            # Compared as a LITERAL substring, not with `case ... in "$pattern"*)`:
            # a case arm GLOBS the pattern, so a 'pattern' carrying * ? or [
            # would satisfy the check while delsnaps.sh -- which matches
            # literally -- still matches nothing. That would pass exactly the
            # configs this guard exists to catch.
            if [ "$tier_creates" -eq 1 ] && [ -n "$tier_created_prefix" ] \
               && [ "${tier_created_prefix:0:${#pattern}}" != "$pattern" ]; then
                die "[dataset:$ds_path] tier=$tier: this tier creates snapshots named '${tier_created_prefix}...' but prunes ones matching '${pattern}' -- delsnaps.sh matches by prefix, so nothing this tier creates is ever pruned by this tier, and the created family grows without bound. Make 'pattern' a prefix of 'prefix' (usually they are equal); if this tier is deliberately meant to prune ANOTHER family, give it its own [prune:] section instead."
            fi
            resolve_keep_retain "$ds" "$tmpl" "$tier" || die "[dataset:$ds_path] tier=$tier: ${KEEP_RETAIN_ERROR:-prune_schedule is set but neither 'keep' nor 'retain' resolved}"
            retain_flag="$RESOLVED_RETAIN"
            plabel="$(notify_label "$ds" "$tmpl")" || plabel=""
            resolve_field_v praw notify_raw_prune "" "$tmpl" "" || praw=""
            if [ -n "$praw" ]; then pnotify="$praw"; else pnotify="$(notify_text "$host_label" "$ntier" "prune" "$plabel")"; fi
            # PER-TIER LADDER. `gfs = yes` on a tier makes THIS tier's own
            # delsnaps line carry -G, so its family is pruned by time buckets
            # ("one per hour for 24 hours") instead of by a flat count ("the 24
            # newest"). One rung per tier, four tiers, four ladders -- which is
            # the shape a [prune:] section cannot express, because its gfs is
            # ONE combined -G line over ONE family and a [prune:<path>] header
            # can only exist once per dataset.
            #
            # The difference is not cosmetic, measured on pve9 2026-09-01 with
            # three snapshots taken inside one hour (what a catch-up burst
            # looks like): flat -H2 kept the two newest, i.e. two seconds of
            # history; -G -H2 kept one per hourly bucket. A flat count silently
            # collapses the retention window after a burst; the ladder does not.
            #
            # Read from the tier, so a profile can state it once per [template:].
            resolve_bool_field gfs "$ds" "$tmpl" "[dataset:$ds_path] tier=$tier" 0
            local tier_gfs="$BOOL_FIELD"
            # Same rule the [prune:] ladder enforces, and for the same reason:
            # -G builds a rung per count letter and rejects age flags outright,
            # so a malformed retain is caught here rather than as a cryptic
            # delsnaps error in a cron mail at 01:31.
            if [ "$tier_gfs" -eq 1 ] && ! [[ "$retain_flag" =~ ^-[HDWMY][0-9]+$ ]]; then
                die "[dataset:$ds_path] tier=$tier: gfs=yes needs a single count-based retain flag (-H/-D/-W/-M/-Y followed by a number), got '$retain_flag'"
            fi
            # A mirrored tier keeps its pattern for the monitor below and
            # drops only the target prune (see tier_mirror above).
            resolve_bool_field prune_foreign "$ds" "" "[dataset:$ds_path]" 0
            [ "$BOOL_FIELD" -eq 1 ] && [ "$tier_mirror" -eq 0 ] && FOREIGN_SCOPES["$ds_path"]=1
            # A PASSIVE section adopts snapshots somebody else makes (passive = yes,
            # -e), so they are not ours to prune either: no inline prune of the
            # source, only the monitor (2026-10-24, lab rehearsal of Site-A pve2 --
            # a local copy of a pvesr replica rendered a GFS delsnaps on the replica).
            [ "$tier_mirror" -eq 1 ] || [ "$scope_passive" = yes ] || INLINE_PRUNE_ENTITIES+=("${ds_path}${SEP}${tier}${SEP}${pattern}${SEP}${retain_flag}${SEP}${prune_schedule}${SEP}${pnotify}${SEP}${rec_scope}${SEP}${pair_label}${SEP}${tier_gfs}")
            SCOPE_PATTERNS+=("${ds_path}${SEP}${pattern}")

            # ---- monitor (rides this same pattern and the same scope) ----
            if resolve_monitor "$ds" "$tmpl" "[dataset:$ds_path] tier=$tier"; then
                # A threshold no larger than this tier's own longest silence
                # alarms on a healthy job, every cycle, forever. Only checkable
                # where the CADENCE is known, which is exactly here: this tier
                # both sends and monitors, so the schedule that refreshes the
                # snapshot and the threshold that judges its age are the same
                # config's business.
                #
                # Deliberately NOT extended to [prune:] sections or to a
                # dataset tier with no send_schedule. There the family arrives
                # from upstream -- another host's push, a pvesr chain -- and
                # its cadence is not in this file. Guessing it is how a monitor
                # that is correctly sized for a two-hop chain would get
                # refused.
                #
                # The comparison is against a LOWER bound on the true worst
                # gap (see cron_max_gap_minutes), and it is strict: equality
                # already means the alarm fires exactly as the next run is due.
                if [ -n "$tier_send_schedule" ]; then
                    local gap_min warn_sec
                    gap_min="$(cron_max_gap_minutes "$tier_send_schedule")"
                    if [ -n "$gap_min" ]; then
                        warn_sec="$(duration_seconds "$MONITOR_WARN" "[dataset:$ds_path] tier=$tier: monitor_warn")"
                        [ "$warn_sec" -gt "$((gap_min * 60))" ] || die "[dataset:$ds_path] tier=$tier: monitor_warn ($MONITOR_WARN) is not longer than this tier's own longest gap between runs (${gap_min}m, from send_schedule '$tier_send_schedule') -- a healthy job reaches exactly that age just before every run, so this monitor would alert on every cycle and never on a real fault. Raise monitor_warn above ${gap_min}m with room for the run itself, or take the schedule down to the cadence the threshold assumes."
                    fi
                fi
                local mnotify mbroken mwarntext
                mnotify="$(notify_text "$host_label" "$ntier" "stale" "$plabel")"
                mbroken="$(notify_text "$host_label" "$ntier" "monitor BROKEN" "$plabel")"
                mwarntext="$(notify_text "$host_label" "$ntier" "getting stale" "$plabel")"
                # monitor_exclude (declared-passive, 2026-08-23): comma-separated name
                # PREFIXES this monitor must not see -- neither satisfying
                # freshness nor raising it. Reaches check-snap-age.sh as -x
                # flags. Resolved like every other tier field (ds overrides
                # template); absent = empty = the monitor sees everything,
                # exactly as before.
                local mexcl; mexcl="$(resolve_field_or_omit monitor_exclude "$ds" "$tmpl" "")" || mexcl=""
                local msince; msince="$(resolve_monitor_since "$ds" "$tmpl" "[dataset:$ds_path] tier=$tier")" || exit 1
                # #D10.5 (a production host 2026-12-14): a passive source holds only what others
                # leave there (pvesr, a short source retention); when the relation's copy has its own
                # monitor for this tier, the age is measured there (group_monitor decides).
                local _mon_e="${ds_path}${SEP}${pattern}${SEP}${MONITOR_WARN}${SEP}${MONITOR_CRIT}${SEP}${MONITOR_SCHEDULE}${SEP}${rec_scope}${SEP}${mnotify}${SEP}${mbroken}${SEP}${mwarntext}${SEP}${pair_label}${SEP}${mexcl}${SEP}${SEP}${msince}"
                if [ "$scope_passive" = yes ]; then PASSIVE_MONITOR_ENTITIES+=("$_mon_e"); else MONITOR_ENTITIES+=("$_mon_e"); fi
            fi
        fi
    done
}

# build_prune_section SECTION_HEADER SCOPE HOST_LABEL
# build_snaponly_section SECTION SCOPE HOST_LABEL (REV-20261017-152 round 1, F2/F3)
# One `snapget.sh -s` line per tier that has a send_schedule, never grouped with
# anything (no destination exists to group by, and a pull must never coalesce
# with it); a monitor per tier that sets monitor_warn/crit, read over ssh.
#
# EVERYTHING THAT WOULD SHAPE A TRANSFER OR A TARGET IS REFUSED, not dropped
# (F2: "reject incompatible policy rather than silently discarding it"): a dst
# or src, engine flags, autotune, and a TARGET prune (prune_schedule/keep/
# retain/gfs) on a tier, because there is no target. The link fields
# (compression, cipher, history, raw, bandwidth), passive and media are not
# in this section's allow-list at all, so they are refused by name. The
# source's retention is a [prune:<scope>] section of its own (side = source),
# the path every remote source already uses.
build_snaponly_section() {
    local sec="$1" scope="$2" host_label="$3"
    local ctx="[snaponly:$scope]"
    # The NAME is the source: [user@]host:dataset, checked the way the engine
    # and check-snap-age.sh will read it -- no shell syntax, nothing that is not
    # a plain host, account and dataset name.
    local rhost_part="${scope%%:*}" rds="${scope#*:}" ruser rhost
    case "$scope" in *:*) ;; *) die "$ctx: the section name must be the REMOTE source, [user@]host:dataset -- a snaponly relationship snapshots a dataset on another host" ;; esac
    [[ "$rhost_part" != */* ]] || die "$ctx: '$rhost_part' is a path, not a host -- the name must be [user@]host:dataset"
    if [[ "$rhost_part" == *@* ]]; then ruser="${rhost_part%%@*}"; rhost="${rhost_part#*@}"; else ruser=root; rhost="$rhost_part"; fi
    [[ "$rhost" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && [[ "$ruser" =~ ^[a-z_][a-z0-9_-]*$ ]] \
        || die "$ctx: '$rhost_part' is not a plain account@host"
    [[ "$rds" =~ ^[A-Za-z0-9][A-Za-z0-9_.:/-]*$ ]] || die "$ctx: '$rds' is not a dataset name"

    local pair_label
    resolve_field_v pair_label pair_label "$sec" "" "" || pair_label=""
    [ -n "$pair_label" ] || die "$ctx: pair_label is required -- it is the relationship's pause (-L) and the label its pair gate knows"
    case "$pair_label" in
        *[!A-Za-z0-9._-]*) die "$ctx: pair_label='$pair_label' -- letters, digits, dot, dash, underscore only" ;;
    esac

    local tier_list
    resolve_field_v tier_list use_template "$sec" "" "" || die "$ctx has no use_template"

    local rec_raw rec_flag="" rec_scope=0
    if resolve_field_v rec_raw recursive "$sec" "" ""; then
        case "$(trim "$rec_raw" | tr '[:upper:]' '[:lower:]')" in
            no)     ;;
            flat)   rec_flag="-R"; rec_scope=1 ;;
            atomic) rec_flag="-r"; rec_scope=1 ;;
            '')     die "$ctx: 'recursive' is blank -- say no, flat or atomic" ;;
            *)      die "$ctx: recursive = '$rec_raw' -- expected no, flat or atomic" ;;
        esac
    fi

    local ssh_flags
    resolve_field_v ssh_flags ssh_flags "$sec" "" "" || ssh_flags=""
    lint_ssh_flags "$ssh_flags" "$ctx" "$scope"

    local -a tiers=()
    IFS=',' read -ra tiers <<< "$tier_list"
    local tier tmpl f v emitted=0
    for tier in "${tiers[@]}"; do
        tier="$(trim "$tier")"
        tmpl="template:${tier}"
        [ "${SECTION_KIND[$tmpl]:-}" = "template" ] || die "$ctx references unknown template '$tier'"
        local tctx="$ctx tier=$tier"
        for f in dst src flags autotune prune_schedule keep retain gfs; do
            if resolve_field_v v "$f" "$sec" "$tmpl" "" && [ -n "$v" ]; then
                die "$tctx: '$f = $v' -- a snaponly relationship transfers nothing and has no target; '$f' cannot apply, so it is refused rather than ignored. The source's retention is a [prune:$scope] section (side = source)."
            fi
        done
        if v="$(resolve_field_tiered flags "$tier" "$sec" "$tmpl" "")" && [ -n "$v" ]; then
            die "$tctx: flags '$v' -- snaponly takes no engine flags (recursion, quiesce and ssh have their own fields)"
        fi
        local ntier
        resolve_field_v ntier tier_label "$sec" "$tmpl" "" || ntier="$tier"

        local send_schedule="" prefix=""
        if send_schedule="$(resolve_field_tiered send_schedule "$tier" "$sec" "$tmpl" defaults)"; then
            lint_cron_schedule "$send_schedule" "$tctx" send_schedule
            # F3: the family is this relationship's own and never empty: an empty
            # prefix makes a bare-timestamp family no retention pattern can own,
            # and a Proxmox-reserved one would be pruned or monitored as someone
            # else's (pvesr's __replicate_*, vzdump's own).
            resolve_field_v prefix prefix "$sec" "$tmpl" defaults || prefix=""
            [ -n "$prefix" ] || die "$tctx: 'prefix' is required and must not be blank -- the snapshots are this relationship's own family"
            case "$prefix" in
                __*|vzdump*) die "$tctx: prefix='$prefix' starts like a Proxmox-reserved family (__replicate_*, vzdump) -- pick this relationship's own" ;;
                *[!A-Za-z0-9._-]*) die "$tctx: prefix='$prefix' -- letters, digits, dot, dash, underscore only" ;;
            esac
            local quiesce
            resolve_field_v quiesce quiesce "$sec" "$tmpl" defaults || quiesce=""
            [ -n "$quiesce" ] || quiesce="$(settings_get quiesce "")"
            lint_quiesce "$quiesce" "$tctx" pull
            local qskip
            resolve_field_v qskip quiesce_skip "$sec" || qskip=""
            qskip="$(quiesce_skip_norm "$qskip" "$tctx")" || exit 1
            quiesce="$(quiesce_with_skip "$quiesce" "$qskip" "$tctx")" || exit 1
            local flags=""
            [ -n "$rec_flag" ] && flags="$rec_flag"
            flags="$(maybe_add_quiesce "$flags" "$quiesce")"
            [ -n "$ssh_flags" ] && flags="${flags:+$flags }$ssh_flags"
            flags="${flags:+$flags }-L $pair_label"
            flags_words_ok "$flags" "$tctx"
            local label raw_notify word notify
            label="$(notify_label "$sec")" || label=""
            resolve_field_v raw_notify notify_raw "$sec" "$tmpl" "" || raw_notify=""
            resolve_field_v word notify_word "" "$tmpl" "" || word="snapshot"
            if [ -n "$raw_notify" ]; then notify="$raw_notify"; else notify="$(notify_text "$host_label" "$ntier" "$word" "$label")"; fi
            pve_guard_mark "$rhost" "$rds" "$flags" "$sec" "$tmpl"
            SNAPONLY_ENTITIES+=("${scope}${SEP}${tier}${SEP}${send_schedule}${SEP}${prefix}${SEP}${flags}${SEP}${notify}")
            emitted=1
        fi

        if resolve_monitor "$sec" "$tmpl" "$tctx"; then
            local pattern
            resolve_field_v pattern pattern "$sec" "$tmpl" defaults || pattern="$prefix"
            [ -n "$pattern" ] || die "$tctx: the monitor needs this relationship's family (pattern or prefix)"
            [ -z "$prefix" ] || [ "${prefix:0:${#pattern}}" = "$pattern" ] \
                || die "$tctx: the monitor watches '$pattern' but this tier creates '$prefix...' -- it would judge someone else's family"
            if [ -n "$send_schedule" ]; then
                local gap_min warn_sec
                gap_min="$(cron_max_gap_minutes "$send_schedule")"
                if [ -n "$gap_min" ]; then
                    warn_sec="$(duration_seconds "$MONITOR_WARN" "$tctx: monitor_warn")"
                    [ "$warn_sec" -gt "$((gap_min * 60))" ] || die "$tctx: monitor_warn ($MONITOR_WARN) is not longer than this tier's own longest gap between runs (${gap_min}m, from send_schedule '$send_schedule') -- it would alert on every healthy cycle"
                fi
            fi
            local mlabel mnotify mbroken mwarntext
            mlabel="$(notify_label "$sec")" || mlabel=""
            mnotify="$(notify_text "$host_label" "$ntier" "stale" "$mlabel")"
            mbroken="$(notify_text "$host_label" "$ntier" "monitor BROKEN" "$mlabel")"
            mwarntext="$(notify_text "$host_label" "$ntier" "getting stale" "$mlabel")"
            local msince; msince="$(resolve_monitor_since "$sec" "$tmpl" "$tctx")" || exit 1
            MONITOR_ENTITIES+=("${scope}${SEP}${pattern}${SEP}${MONITOR_WARN}${SEP}${MONITOR_CRIT}${SEP}${MONITOR_SCHEDULE}${SEP}${rec_scope}${SEP}${mnotify}${SEP}${mbroken}${SEP}${mwarntext}${SEP}${pair_label}${SEP}${SEP}${ssh_flags}${SEP}${msince}")
            emitted=1
        fi
    done
    [ "$emitted" -eq 1 ] || die "$ctx: no tier has a send_schedule or a monitor -- the section would emit nothing"
}

build_prune_section() {
    local sec="$1" scope="$2" host_label="$3"

    local tier_list
    resolve_field_v tier_list use_template "$sec" "" "" || die "[prune:$scope] has no use_template"

    local recursive clearcut
    resolve_bool_field recursive "$sec" "" "[prune:$scope]" 0; recursive="$BOOL_FIELD"
    resolve_bool_field clear_cut "$sec" "" "[prune:$scope]" 0; clearcut="$BOOL_FIELD"
    resolve_bool_field prune_foreign "$sec" "" "[prune:$scope]" 0
    if [ "$BOOL_FIELD" -eq 1 ]; then
        case "$scope" in
            *:*) die "[prune:$scope]: prune_foreign = yes on a REMOTE scope -- foreign snapshots on a source belong to whoever made them there; this host prunes foreign snapshots only on its own landing" ;;
        esac
        FOREIGN_SCOPES["$scope"]=1
    fi

    local ssh_flags
    resolve_field_v ssh_flags ssh_flags "$sec" "" "" || ssh_flags=""
    lint_ssh_flags "$ssh_flags" "[prune:$scope]" "$scope"

    # REV-20260804-045 said this reached ONLY the staleness monitor, because the
    # delsnaps line was never gated by the logical pause. That stopped being
    # true when delsnaps.sh gained -L: the label now reaches BOTH the monitor
    # and the prune, and the prune exits before any listing, SSH or destroy
    # while the pause stands. Corrected under REV-20260829-124 F2 -- a comment
    # describing the opposite of the code is how the next reader reintroduces
    # the gap.
    local pair_label
    resolve_field_v pair_label pair_label "$sec" "" "" || pair_label=""
    if [ -n "$pair_label" ]; then
        case "$pair_label" in
            *[!A-Za-z0-9._-]*) die "[prune:$scope]: pair_label='$pair_label' -- letters, digits, dot, dash, underscore only (it becomes check-snap-age -L and a directory name under /var/lib/zfs-snapshot-all/relationships)" ;;
        esac
    fi

    # gfs=yes: every tier in use_template contributes its retain COUNT LETTER
    # to ONE combined delsnaps.sh -G line (cascading ladder) instead of each
    # getting its own separate line summed flat. See delsnaps.sh's own header
    # ("GFS LADDER") for what -G actually does. gfs_pattern is a SEPARATE field
    # from the per-template 'pattern' on purpose: the per-template patterns
    # (automated_hourly, automated_daily, ...) stay exactly as they are and
    # keep driving each tier's own MONITOR (freshness is still checked per
    # tier, unaffected by how retention is grouped) -- gfs_pattern is the one
    # shared prefix the COMBINED ladder call matches against, which is a
    # different, wider net by design (it has to see snapshots from every
    # contributing tier to bucket them by elapsed time).
    local gfs gfs_pattern="" gfs_retain_parts="" gfs_schedule="" any_prune=0 mute_tiers=0
    local _mon_before=${#MONITOR_ENTITIES[@]}
    resolve_bool_field gfs "$sec" "" "[prune:$scope]" 0; gfs="$BOOL_FIELD"
    if [ "$gfs" -eq 1 ]; then
        # Phase 3.5: 'gfs_pattern' omitted across the section/defaults chain
        # is now the deliberate prefixless-ladder case -- resolves to "",
        # reaching delsnaps.sh as an explicit empty positional PATTERN
        # argument, matching every otherwise-eligible snapshot on the scope
        # (subject to the same protected-prefix/overlap guards as always). A
        # key that IS present but blank is still refused, unchanged.
        gfs_pattern="$(resolve_field_or_omit gfs_pattern "$sec" "" defaults)" \
            || die "[prune:$scope]: 'gfs_pattern' resolved to a blank value -- omit the field entirely for an intentional prefixless GFS ladder, do not set it to nothing"
    fi

    local -a tiers=()
    IFS=',' read -ra tiers <<< "$tier_list"
    local tier tmpl
    for tier in "${tiers[@]}"; do
        tier="$(trim "$tier")"
        tmpl="template:${tier}"
        [ "${SECTION_KIND[$tmpl]:-}" = "template" ] || die "[prune:$scope] references unknown template '$tier' (expected a [template:$tier] section)"

        local ntier
        resolve_field_v ntier tier_label "$sec" "$tmpl" "" || ntier="$tier"

        local prune_schedule pattern retain_flag plabel praw pnotify emit_prune
        # prune=no: this section is a MONITOR carrier only. The monitor derives
        # from a (scope,pattern) pair that a prune already needed, which is
        # normally exactly right -- but a leaf sitting under a recursive
        # [prune:<parent>] is already pruned by that parent, so repeating the
        # rule here emits a SECOND delsnaps line with the same schedule, the
        # same pattern and the same retention over the same snapshots.
        # That is not the harmless no-op it looks like: the two lines race, the
        # loser finds the snapshots already gone, reports "could not find any
        # snapshots to destroy", exits non-zero and raises an alert. Seen on
        # pve2, 63 times in one day, two alerts landing in the same second.
        # (delsnaps' own lock cannot prevent it -- it is keyed on the dataset
        # list, and these two lines legitimately have different lists.)
        resolve_bool_field prune "$sec" "$tmpl" "[prune:$scope] tier=$tier" 1; emit_prune="$BOOL_FIELD"
        [ "$emit_prune" -eq 1 ] && any_prune=1

        plabel="$(notify_label "$sec" "$tmpl")" || plabel=""
        pattern="$(require_field pattern "$sec" "$tmpl" defaults)" \
            || die "[prune:$scope] tier=$tier: 'pattern' did not resolve (missing, or set but blank)"

        # Basket A4, the [prune:] half. build_dataset already refuses a tier
        # that CREATES one family and prunes another; a [prune:] section does
        # not create, so that guard never sees it -- but when its tier's own
        # template carries a 'prefix', the template is declaring which family
        # it is about, and a pattern that cannot see that family is the same
        # silent divergence: the family the template creates elsewhere grows
        # without bound while this prune reports success against whatever DOES
        # match. Checked only from the section/template pair, never [defaults]
        # -- a defaults-level prefix is a send-side convenience, and judging a
        # section that legitimately prunes an upstream family against it would
        # refuse correct configs.
        local _tpl_prefix
        resolve_field_v _tpl_prefix prefix "$sec" "$tmpl" "" || _tpl_prefix=""
        if [ -n "$_tpl_prefix" ] && [ "${_tpl_prefix:0:${#pattern}}" != "$pattern" ]; then
            die "[prune:$scope] tier=$tier: this tier's template names the family 'prefix = $_tpl_prefix' but prunes 'pattern = $pattern' -- delsnaps.sh matches by literal prefix, so this prune can never touch that family. Make 'pattern' a prefix of 'prefix' (usually they are equal), or drop 'prefix' from a template that is only about pruning."
        fi

        if [ "$emit_prune" -eq 1 ] && [ "$gfs" -eq 1 ]; then
            # This tier is about to hand the ladder a bucket letter and a count.
            # For that to mean anything the ladder has to be able to SEE this
            # tier's snapshots -- delsnaps.sh matches by literal prefix, so the
            # tier's 'pattern' must start with 'gfs_pattern'. Otherwise the
            # count is applied to whichever family gfs_pattern DOES match, and
            # this tier's own family is pruned by nothing at all while its
            # monitor -- which keeps using its own 'pattern' -- stays green
            # because fresh snapshots do keep arriving. Same silent shape as the
            # create/prune disagreement guarded in build_dataset.
            #
            # An omitted gfs_pattern (Phase 3.5 prefixless ladder) is the empty
            # string, which is a prefix of everything, so it passes here without
            # a special case -- correctly: an empty pattern matches every
            # snapshot on the scope, which is exactly what prefixless means.
            #
            # Only CONTRIBUTING tiers are checked. A prune=no tier is a monitor
            # carrier that gives the ladder nothing, so its pattern is its own
            # business.
            if [ "${pattern:0:${#gfs_pattern}}" != "$gfs_pattern" ]; then
                die "[prune:$scope] tier=$tier: this tier feeds the gfs ladder but its 'pattern' ('$pattern') does not start with 'gfs_pattern' ('$gfs_pattern') -- delsnaps.sh matches by prefix, so the ladder never sees this tier's snapshots. Its retention count would be spent on whatever gfs_pattern does match, and '$pattern' snapshots would be pruned by nothing while their monitor stays green. Make 'gfs_pattern' a common prefix of every tier in use_template (e.g. 'automated_' for automated_hourly/automated_daily), or omit it entirely for a prefixless ladder."
            fi
            prune_schedule="$(resolve_field_tiered prune_schedule "$tier" "$sec" "$tmpl" defaults)" || die "[prune:$scope] tier=$tier: template has no prune_schedule"
            lint_cron_schedule "$prune_schedule" "[prune:$scope] tier=$tier" prune_schedule
            resolve_keep_retain "$sec" "$tmpl" "$tier" || die "[prune:$scope] tier=$tier: ${KEEP_RETAIN_ERROR:-prune_schedule is set but neither 'keep' nor 'retain' resolved}"
            retain_flag="$RESOLVED_RETAIN"
            # gfs mode only takes count-based single-letter flags -- -G itself
            # rejects age flags and needs exactly one letter per tier to build
            # the ladder from, so a malformed or multi-flag retain= is caught
            # here rather than surfacing as a cryptic delsnaps.sh error later.
            [[ "$retain_flag" =~ ^-[HDWMY][0-9]+$ ]] \
                || die "[prune:$scope] tier=$tier: gfs=yes needs a single count-based retain flag (-H/-D/-W/-M/-Y followed by a number), got '$retain_flag'"
            gfs_retain_parts="${gfs_retain_parts}${retain_flag} "
            # The combined line runs on the FIRST contributing tier's own
            # schedule (by convention use_template is listed finest-first,
            # e.g. store_hourly,store_daily,store_weekly) -- the finest tier
            # needs the most frequent re-evaluation, and re-running the coarser
            # buckets' arithmetic on that same tick is cheap and idempotent.
            [ -z "$gfs_schedule" ] && gfs_schedule="$prune_schedule"
        elif [ "$emit_prune" -eq 1 ]; then
            prune_schedule="$(resolve_field_tiered prune_schedule "$tier" "$sec" "$tmpl" defaults)" || die "[prune:$scope] tier=$tier: template has no prune_schedule"
            lint_cron_schedule "$prune_schedule" "[prune:$scope] tier=$tier" prune_schedule
            resolve_keep_retain "$sec" "$tmpl" "$tier" || die "[prune:$scope] tier=$tier: ${KEEP_RETAIN_ERROR:-prune_schedule is set but neither 'keep' nor 'retain' resolved}"
            retain_flag="$RESOLVED_RETAIN"
            # PER-TIER LADDER, as in [dataset:] (build_dataset): with no section-level
            # gfs, a SOURCE-side tier whose TEMPLATE says `gfs = yes` gets its own -G line. Read
            # with the section only before, so a profile's gfs never reached a
            # [prune:] -- a GFS relationship's source prune ran as flat counts
            # (measured pve11 -> pve10, 2026-10-17). The section still wins: an
            # explicit `gfs = no` in [prune:] keeps the tier flat.
            # ONLY ON THE SOURCE SIDE (`side = source`). A landing ([prune:<target>],
            # side = target or unmarked) stays a flat count: a per-tier ladder empties
            # a family whose newest snapshot left its range -- measured 2026-09-04,
            # -G -D7 after 8 days without a new copy keeps 0 -- and a landing is the
            # backup itself. The collectors' landings were flat all along; this does
            # not change them.
            local tier_gfs=0
            if ini_has "$sec" side && [ "$(trim "$(ini_get "$sec" side)")" = source ]; then
                resolve_bool_field gfs "$sec" "$tmpl" "[prune:$scope] tier=$tier" 0
                tier_gfs="$BOOL_FIELD"
            fi
            if [ "$tier_gfs" -eq 1 ] && ! [[ "$retain_flag" =~ ^-[HDWMY][0-9]+$ ]]; then
                die "[prune:$scope] tier=$tier: gfs=yes needs a single count-based retain flag (-H/-D/-W/-M/-Y followed by a number), got '$retain_flag'"
            fi
            resolve_field_v praw notify_raw_prune "$sec" "$tmpl" "" || praw=""
            if [ -n "$praw" ]; then pnotify="$praw"; else pnotify="$(notify_text "$host_label" "$ntier" "prune" "$plabel")"; fi
            PRUNE_SEC_ENTITIES+=("${scope}${SEP}${tier}${SEP}${pattern}${SEP}${retain_flag}${SEP}${prune_schedule}${SEP}${pnotify}${SEP}${recursive}${SEP}${clearcut}${SEP}${ssh_flags}${SEP}${pair_label}${SEP}${tier_gfs}")
            SCOPE_PATTERNS+=("${scope}${SEP}${pattern}")
        elif ! resolve_monitor "$sec" "$tmpl" "[prune:$scope] tier=$tier" 2>/dev/null; then
            # Per tier this is only "this tier emits nothing" -- normal on a
            # ladder whose section says prune = no (a mirrored sync landing:
            # some tiers carry the monitors, others only ever pruned). The
            # refusal that matters is a SECTION that emits nothing at all,
            # checked once after the loop.
            mute_tiers=$((mute_tiers + 1))
        fi

        # ---- monitor (rides this same pattern, same scope/recursive as the prune) ----
        if resolve_monitor "$sec" "$tmpl" "[prune:$scope] tier=$tier"; then
            # A REMOTE scope is read over ssh by check-snap-age.sh itself
            # (REV-20261017-152, round 2), with THIS section's ssh_flags -- the
            # pinned key and host alias its prune line already uses. It used to be
            # refused here: the monitor was local-only and ran `zfs list` against
            # the literal "user@host:tank/data", an UNKNOWN forever. A local
            # scope's ssh_flags only draw a warning (lint_ssh_flags) and are NOT
            # passed to its monitor, so a local line is byte-identical to before.
            local mssh=""
            case "$scope" in *:*) mssh="$ssh_flags" ;; esac
            local mnotify mbroken mwarntext
            mnotify="$(notify_text "$host_label" "$ntier" "stale" "$plabel")"
            mbroken="$(notify_text "$host_label" "$ntier" "monitor BROKEN" "$plabel")"
            mwarntext="$(notify_text "$host_label" "$ntier" "getting stale" "$plabel")"
            local mexcl; mexcl="$(resolve_field_or_omit monitor_exclude "$sec" "$tmpl" "")" || mexcl=""
            local msince; msince="$(resolve_monitor_since "$sec" "$tmpl" "[prune:$scope] tier=$tier")" || exit 1
            MONITOR_ENTITIES+=("${scope}${SEP}${pattern}${SEP}${MONITOR_WARN}${SEP}${MONITOR_CRIT}${SEP}${MONITOR_SCHEDULE}${SEP}${recursive}${SEP}${mnotify}${SEP}${mbroken}${SEP}${mwarntext}${SEP}${pair_label}${SEP}${mexcl}${SEP}${mssh}${SEP}${msince}")
            [ -z "$pair_label" ] || MONITOR_COPY_KEYS["${pair_label}${SEP}${pattern}"]=1
        fi
    done

    # One combined entity for the whole section, built from every tier's
    # contribution collected in the loop above -- not per-tier, because the
    # whole point of gfs=yes is ONE delsnaps.sh -G line covering every tier at
    # once instead of one line each.
    if [ "$any_prune" -eq 0 ] && [ "${#MONITOR_ENTITIES[@]}" -eq "$_mon_before" ]; then
        die "[prune:$scope]: prune=no and no monitor_warn/monitor_crit on any tier -- the section would emit nothing at all"
    fi
    # A ladder section whose every tier says prune = no is a MONITOR-only
    # section (a mirrored sync landing: the pull decides what stays). It used
    # to die here for having no retain to build a -G line from.
    if [ "$gfs" -eq 1 ] && [ "$any_prune" -eq 1 ]; then
        gfs_retain_parts="$(trim "$gfs_retain_parts")"
        [ -n "$gfs_retain_parts" ] || die "[prune:$scope]: gfs=yes but no tier in use_template actually contributed a retain value (all prune=no?) -- nothing for -G to build a ladder from"
        local gpraw gpnotify
        resolve_field_v gpraw notify_raw_prune "$sec" "" "" || gpraw=""
        if [ -n "$gpraw" ]; then
            gpnotify="$gpraw"
        else
            local gplabel
            gplabel="$(notify_label "$sec")" || gplabel=""
            gpnotify="$(notify_text "$host_label" "gfs" "prune" "$gplabel")"
        fi
        GFS_PRUNE_SEC_ENTITIES+=("${scope}${SEP}${gfs_pattern}${SEP}${gfs_retain_parts}${SEP}${gfs_schedule}${SEP}${gpnotify}${SEP}${recursive}${SEP}${clearcut}${SEP}${ssh_flags}${SEP}${pair_label}")
        SCOPE_PATTERNS+=("${scope}${SEP}${gfs_pattern}")
    fi
}

# build_bookmark_prune_section SECTION_HEADER SCOPE HOST_LABEL
# No templates/tiers: bookmark pruning is one age-threshold operation per
# scope, unrelated to any send/prune tier's own cadence. Reads fields
# directly off the section (ini_has/ini_get), not through resolve_field's
# dataset/template/defaults layering -- there is no layering to do here.
# build_replica_section SECTION_HEADER NAME HOST_LABEL
#
# [replica:<name>] -- one more copy of a dataset this host already holds, most
# often onto a disk that gets unplugged. See the field allow-list above for why
# this is a section type of its own rather than a second dst on [dataset:].
#
# Deliberately NOT inherited from [template:]. A template carries a backup
# policy -- retention tiers, prune schedules, a monitor -- and a replica has
# none of those; letting it use_template would mean silently ignoring most of
# what the template says, which is how a config comes to mean something other
# than it reads.
build_replica_section() {
    local sec="$1" name="$2" host_label="$3"

    case "$name" in
        ''|*[!A-Za-z0-9._-]*) die "[replica:$name]: the name is a label for the medium -- letters, digits, dot, dash, underscore only (it becomes the notify text and the media gate's state file name)" ;;
    esac

    # SOURCE IS A LIST. One medium often holds more than one thing worth
    # keeping, and the alternative -- a second [replica:] section onto the same
    # disk -- is refused on purpose by add-replica's one-medium-one-replica
    # check, because two jobs sharing a pool export it out from under each
    # other mid-write. So the list belongs on the job.
    #
    # Comma-separated, the same list separator the rest of this config uses
    # (monitor_exclude, the bookmark-prune scope list). Every entry is validated
    # on its own: a typo in the second dataset must fail here, not at 02:30.
    ini_has "$sec" source || die "[replica:$name] has no 'source' -- name the dataset on THIS host to copy (a replica copies what we already hold; it does not reach for a remote)"
    local source; source="$(ini_get "$sec" source)"
    local -a rsources=(); local _rs
    IFS=',' read -ra rsources <<< "$source"
    [ "${#rsources[@]}" -gt 0 ] || die "[replica:$name]: source is empty"
    for _rs in "${rsources[@]}"; do
        [ -n "$_rs" ] || die "[replica:$name]: source='$source' has an empty entry -- a stray comma"
        case "$_rs" in
            */*) ;;
            *) die "[replica:$name]: source='$_rs' is a pool name, not a dataset -- name the dataset to copy" ;;
        esac
        case "$_rs" in
            *[!A-Za-z0-9._:/-]*|-*) die "[replica:$name]: source='$_rs' is not a valid ZFS dataset name" ;;
        esac
    done
    # THE SAME DATASET TWICE would send it twice into the same target in one
    # run, the second send finding the first one's snapshot already there.
    local _i _j
    for ((_i=0; _i<${#rsources[@]}; _i++)); do
        for ((_j=_i+1; _j<${#rsources[@]}; _j++)); do
            [ "${rsources[_i]}" = "${rsources[_j]}" ] \
                && die "[replica:$name]: source lists '${rsources[_i]}' twice"
        done
    done

    ini_has "$sec" dst || die "[replica:$name] has no 'dst' -- the base dataset on the target medium, e.g. usbrep1/replica"
    local dst; dst="$(ini_get "$sec" dst)"
    # LOCAL ONLY, and refused rather than quietly accepted. A remote replica is
    # a backup relationship and belongs in [dataset:] with a pair_label, where
    # it gets the monitor and the pause a remote link needs. Accepting a
    # user@host here would produce a job with neither.
    case "$dst" in
        *:*) die "[replica:$name]: dst='$dst' names a remote target. A replica is a LOCAL copy of what this host already holds; a copy onto another machine is a backup relationship and belongs in a [dataset:] section with a pair_label, so that it gets the staleness monitor and the pause that a remote link needs." ;;
    esac
    case "$dst" in
        */*) ;;
        *) die "[replica:$name]: dst='$dst' is a pool name, not a dataset. Name the base dataset the administrator prepares on the medium (e.g. ${dst}/replica) -- that dataset existing is what tells the gate the RIGHT disk is in the slot, and a pool root cannot say that." ;;
    esac
    case "$dst" in
        *[!A-Za-z0-9._:/-]*|-*) die "[replica:$name]: dst='$dst' is not a valid ZFS dataset name" ;;
    esac
    # The source cannot be inside its own target, or every run would copy the
    # previous run's copy. Checked per source: with a list it is the SECOND
    # entry that a single check would wave through.
    for _rs in "${rsources[@]}"; do
        case "$dst" in
            "$_rs"|"$_rs"/*) die "[replica:$name]: dst='$dst' is inside source='$_rs' -- each run would copy the previous run's copy" ;;
        esac
        case "$_rs" in
            "$dst"/*) die "[replica:$name]: source='$_rs' is inside dst='$dst' -- the target holds the source" ;;
        esac
    done

    ini_has "$sec" schedule || die "[replica:$name] has no 'schedule'"
    local schedule; schedule="$(ini_get "$sec" schedule)"
    # ON-INSERT (owner 2026-10-07: "replika ma swoj harmonogram ... wersja after
    # connect"): no time at all, the job runs when its disk is plugged in. It is
    # rendered as a COMMENT in the managed block, so cron never fires it, and
    # run-replicas -- which the udev rule (install-media-trigger) calls on every
    # insertion -- runs it like any other replica line.
    if [ "$schedule" != on-insert ]; then
    lint_cron_schedule "$schedule" "[replica:$name]" schedule

    # A REPLICA THAT RUNS MORE THAN ONCE A DAY IS EXPOSING THE MEDIUM MORE THAN
    # ONCE A DAY, and that is the whole cost model here: the disk can only be
    # hurt while its pool is imported, so the number of runs IS the exposure.
    # Measured on the lab, 2026-08-29: a medium pulled while imported hung the
    # host until it was reset. The owner's model is once a night, after the daily
    # tier, or on insertion -- not an online mirror.
    #
    # Said, not refused. Someone may genuinely want a replica onto a fixed disk
    # every hour, and that is their call to make with the cost in front of them.
    case "$schedule" in
        *'*'*' '*' '*' '*' '*) ;;   # checked below by field, this is just a guard
    esac
    local _min _hr
    _min="${schedule%% *}"; _hr="$(printf '%s' "$schedule" | awk '{print $2}')"
    case "$_hr" in
        *'*'*|*,*|*-*)
            warn "[replica:$name]: schedule='$schedule' runs more than once a day. Every run imports '$name''s medium, and a medium can only be harmed while its pool is imported -- on the lab, pulling one mid-run hung the host until it was reset. A replica is meant to run once a night after the daily tier, or when the disk is plugged in. Keeping it is your call; the cost is the number of runs." ;;
    esac
    fi   # schedule != on-insert

    # A FAMILY OF ITS OWN, and this is the owner's point (2026-08-28): the
    # replica's snapshots must not be mistaken for the source's. They exist on
    # the copy and not on the machine the data came from, so sharing the
    # incoming family's prefix would make the collector's own retention and
    # staleness reasoning answer for snapshots it never took.
    local prefix; resolve_field_v prefix prefix "$sec" "" "" || prefix=""
    # PASSIVE (owner note 20, 2026-10-08): a replica of a RELATIONSHIP'S COPIES on
    # this collector must not take snapshots of its own there. Measured on pve9b:
    # replica_ snapshots on hdd/backups/192.168.28.96/... were discarded by the
    # next pull of that relationship (P-0, a backup copy follows its source) --
    # every hour, in the log and on the GUI. `passive = yes` takes no snapshot and
    # carries what is already there (snapget -e), every family.
    local passive; resolve_bool_field passive "$sec" "" "[replica:$name]" 0; passive="$BOOL_FIELD"
    if [ "$passive" = 1 ]; then
        [ -z "$prefix" ] || die "[replica:$name]: passive = yes together with prefix='$prefix' -- a passive replica takes no snapshots, so it has no family to name. Say one of them."
    fi
    [ -n "$prefix" ] || [ "$passive" = 1 ] || die "[replica:$name] has no 'prefix' -- a replica takes its own snapshot family, separate from the one it is copying, so that the copy's snapshots are never confused with the source's (or say passive = yes: no snapshots of its own, it carries the ones already there)"
    case "$prefix" in
        *[!A-Za-z0-9._-]*) die "[replica:$name]: prefix='$prefix' -- letters, digits, dot, dash, underscore only (it becomes part of a snapshot name)" ;;
    esac

    # Composed here, like every other section type, so the emitter has nothing
    # to assemble and $host_label does not have to be in scope at emit time.
    local label notify
    label="$(notify_label "$sec")" || label=""
    [ -n "$label" ] || label="$name"
    notify="$(notify_text "$host_label" "replica" "copy" "$label")"

    # STALENESS (2026-10-08, owner: "dwie repliki tygodniowe i jedna miesieczna --
    # na kazdy nosnik oddzielna ilosc dni?"). Not by hand for each medium: the
    # thresholds follow the replica's own rhythm -- daily 2d/4d, weekly 9d/14d,
    # monthly 35d/45d -- and monitor_warn/monitor_crit in the section override
    # them. An on-insert replica has no rhythm to derive from, so it is watched
    # only when the section says so.
    local mwarn mcrit mon
    resolve_field_v mwarn monitor_warn "$sec" "" "" || mwarn=""
    resolve_field_v mcrit monitor_crit "$sec" "" "" || mcrit=""
    # `monitor = no` switches it off -- what cron2conf writes for a replica
    # recovered from a crontab that had no monitor line for it.
    resolve_field_v mon monitor "$sec" "" "" || mon=""
    case "$mon" in
        ''|yes) ;;
        no) [ -z "$mwarn$mcrit" ] || die "[replica:$name]: monitor = no together with monitor_warn/monitor_crit -- say one of them" ;;
        *)  die "[replica:$name]: monitor = '$mon' -- yes or no" ;;
    esac
    if [ "$mon" = no ]; then
        :
    elif [ -n "$mwarn$mcrit" ]; then
        [ -n "$mwarn" ] && [ -n "$mcrit" ] \
            || die "[replica:$name]: monitor_warn and monitor_crit go together (got '$mwarn' / '$mcrit')"
        local _mv _ms _msecs=()
        for _mv in "$mwarn" "$mcrit"; do
            [[ "$_mv" =~ ^[0-9]+[mhdw]$ ]] \
                || die "[replica:$name]: monitor threshold '$_mv' -- a number and ONE unit: m, h, d or w (e.g. 9d)"
            case "$_mv" in
                *m) _ms=$(( ${_mv%m} * 60 )) ;;  *h) _ms=$(( ${_mv%h} * 3600 )) ;;
                *d) _ms=$(( ${_mv%d} * 86400 )) ;; *w) _ms=$(( ${_mv%w} * 604800 )) ;;
            esac
            _msecs+=("$_ms")
        done
        # The gate refuses the same thing at run time (rc 3, "monitor BROKEN");
        # said here, where it is written, instead of every fifteen minutes there.
        [ "${_msecs[0]}" -lt "${_msecs[1]}" ] \
            || die "[replica:$name]: monitor_warn ($mwarn) must be below monitor_crit ($mcrit)"
    elif [ "$schedule" != on-insert ]; then
        local _mi _ho _dom _mon _dow
        read -r _mi _ho _dom _mon _dow <<< "$schedule"
        if [ "$_dom" != "*" ] || [ "$_mon" != "*" ]; then mwarn=35d; mcrit=45d
        elif [ "$_dow" != "*" ]; then mwarn=9d; mcrit=14d
        else mwarn=2d; mcrit=4d
        fi
    fi
    local mnotify="" mwarntext="" mbroken=""
    if [ -n "$mwarn" ]; then
        mnotify="$(notify_text "$host_label" "replica" "stale" "$label")"
        mwarntext="$(notify_text "$host_label" "replica" "getting stale" "$label")"
        mbroken="$(notify_text "$host_label" "replica" "monitor BROKEN" "$label")"
    fi

    local media; resolve_field_v media media "$sec" "" "" || media=""
    case "$media" in
        ''|removable) ;;
        *) die "[replica:$name]: media='$media' -- the only value is 'removable' (the target is a disk that gets unplugged, so the run is bracketed by zpool import/export and an absent disk is a skip rather than a failure). Leave the field out for a target that is always there." ;;
    esac

    local recursive; resolve_bool_field recursive "$sec" "" "[replica:$name]" 0; recursive="$BOOL_FIELD"

    local flags; resolve_field_v flags flags "$sec" "" "" || flags=""
    lint_flags "$flags" "[replica:$name]"

    # history -- HOW MUCH OF THE GAP TRAVELS, when a common snapshot survived.
    #
    # Owner's question, 2026-08-29: for a disk that was in a safe for a quarter,
    # dragging every snapshot in between may be exactly wrong -- or exactly the
    # point. There is no default that is right for both of his own disks:
    #
    #   * the weekly rotating pair carries the current state, and the snapshots
    #     that happened while it was in the drawer are cheap but pointless;
    #   * the quarterly disk IS the archive, and the full history is arguably
    #     the whole reason for fetching it out.
    #
    # So it is stated, not guessed. `all` keeps zfs send -I, the default this
    # package has always had; `newest` is -i; `auto:N` is -T N, which measures
    # the gap in the DATASET'S OWN snapshot intervals rather than wall-clock.
    #
    # It only bites when a common snapshot still exists. Once retention has
    # eaten it the engine falls back to the bookmark anchor, and a bookmark
    # carries no data -- the send is one diff whatever this field says.
    #
    # THE COST, because a field that hides it would be worse than no field: with
    # `newest` or `auto`, the copy gets HOLES. Snapshots taken between two
    # visits of the medium never reach it. What is already on the disk stays.
    local history hist_flags=""
    resolve_field_v history history "$sec" "" "" || history=""
    case "$history" in
        ''|all)   hist_flags="" ;;
        newest)   hist_flags="-i" ;;
        auto:*)   local _n="${history#auto:}"
                  case "$_n" in
                      ''|*[!0-9]*) die "[replica:$name]: history='$history' -- auto: takes a count of the dataset's own snapshot intervals, e.g. auto:3" ;;
                  esac
                  [ "$_n" -gt 0 ] 2>/dev/null || die "[replica:$name]: history='$history' -- auto:0 would switch on the first run, which is what 'newest' says plainly"
                  hist_flags="-T $_n" ;;
        auto)     die "[replica:$name]: history='auto' needs the count it switches at, e.g. auto:3 -- how many of this dataset's own snapshot intervals may pass before the run stops carrying intermediates" ;;
        *)        die "[replica:$name]: history='$history' -- expected 'all' (every snapshot in between, zfs send -I, the default), 'newest' (only the diff to the newest, -i) or 'auto:N' (-T N: let the engine decide, measured in this dataset's own snapshot intervals)" ;;
    esac
    # TWO ANSWERS TO ONE QUESTION IS A REFUSAL, not a precedence rule. Somebody
    # who wrote both meant one of them, and picking for them is how a config
    # comes to mean something other than it reads.
    if [ -n "$hist_flags" ]; then
        case " $flags " in
            *" -i "*|*" -T "*) die "[replica:$name]: history='$history' and 'flags' both decide how much of the gap travels ('$flags'). Say it once -- keep 'history' and drop -i/-T from flags." ;;
        esac
    fi

    # THE DISKS OF THIS REPLICA BY GUID (owner 2026-10-09, P5: "po ID"). Handed to
    # the gate's attach, which refuses a disk whose pool merely has the right name.
    # Empty = the gate decides by name and base dataset, as before.
    local guids; resolve_field_v guids media_guids "$sec" "" "" || guids=""
    guids="${guids// /}"
    case "$guids" in
        '') ;;
        *[!0-9,]*|,*|*,|*,,*) die "[replica:$name]: media_guids='$guids' -- pool GUIDs (digits), comma-separated, e.g. 1234567890123456789,987654321" ;;
    esac
    [ -z "$guids" ] || [ "$media" = removable ] || die "[replica:$name]: media_guids only means something for a REMOVABLE medium (the gate that reads it brackets only those)"
    # ROTATE_EVERY (owner 2026-12-12): the disk must be swapped at least this often; past it
    # the monitor mails "disk not swapped" (zfs-media-gate.sh rotation). Only a removable
    # medium is swapped. Absent: no such check, as before.
    local rotate rnotify="" rbroken=""; resolve_field_v rotate rotate_every "$sec" "" "" || rotate=""
    if [ -n "$rotate" ]; then
        [ "$media" = removable ] || die "[replica:$name]: rotate_every only means something for a REMOVABLE medium -- a fixed one is never swapped"
        [[ "$rotate" =~ ^[1-9][0-9]*[hdw]$ ]] || die "[replica:$name]: rotate_every='$rotate' -- a number and ONE unit: h, d or w (e.g. 7d: swap the disk at least weekly)"
        rnotify="$(notify_text "$host_label" "replica" "disk not swapped" "$label")"
        rbroken="$(notify_text "$host_label" "replica" "monitor BROKEN" "$label")"
    fi
    # ROTATE_BEEP (REV-20261214-B16, owner 2026-12-14): the disk left in the server past
    # rotate_every also beeps (the PC speaker), Monday to Friday within these hours. yes = 08-16.
    # The mail stays the alarm; the beep is an addition, never instead of it.
    local beep; resolve_field_v beep rotate_beep "$sec" "" "" || beep=""
    case "$beep" in
        ''|no) beep="" ;;
        yes)   beep="08-16" ;;
    esac
    if [ -n "$beep" ]; then
        [ -n "$rotate" ] || die "[replica:$name]: rotate_beep needs rotate_every -- it beeps for a disk not swapped within it"
        [[ "$beep" =~ ^([01][0-9]|2[0-3])-([01][0-9]|2[0-4])$ ]] && [ "${beep%-*}" -lt "${beep#*-}" ] 2>/dev/null \
            || die "[replica:$name]: rotate_beep='$beep' -- yes, no, or hours HH-HH (e.g. 08-16: from 8:00 to 16:00, Monday to Friday)"
    fi
    # ON INSERT, PER REPLICA (owner 2026-10-09, note 6). The udev rule runs
    # `run-replicas --on-insert`, which runs the '#on-insert' lines only: a replica
    # that runs ONLY on insertion has one already; on_insert = yes gives a scheduled
    # replica a second, commented copy of its line as well. Default no -- a
    # scheduled replica no longer runs on every insertion of any disk.
    local on_insert; resolve_bool_field on_insert "$sec" "" "[replica:$name]" 0; on_insert="$BOOL_FIELD"
    # ITS OWN RETENTION ON THE MEDIUM (W18, owner 2026-10-11: a disk put in once a
    # month that keeps 12 states of its own, not a mirror of the collector). keep = N:
    # NO mirror (-M would drop what the collector pruned), and after each copy the
    # medium keeps the N newest snapshots of the replica's own family. Measured on
    # pve9b the same day: without -M every run adds one snapshot, sent as an
    # increment from the collector's bookmark. Own family only -- a passive replica
    # carries the relationship's snapshots, which are not this replica's to count.
    local keep; resolve_field_v keep keep "$sec" "" "" || keep=""
    case "$keep" in
        '') ;;
        *[!0-9]*|0*) die "[replica:$name]: keep='$keep' -- how many of the replica's own snapshots the medium keeps, a whole number above 0" ;;
    esac
    [ -z "$keep" ] || [ "$passive" != 1 ] || die "[replica:$name]: keep = $keep with passive = yes -- a passive replica takes no snapshots of its own, so there is nothing of its own to keep. Use prefix (its own family) or drop keep."
    # THE VACUUM (owner note #42, 2026-11-29: "potrzebny w trzech firmach z małym rpool").
    # vacuum = <family>:<N> ...: a passive replica WITHOUT the mirror (-M), so what the
    # source's own retention drops stays on the medium, and after each copy the medium
    # keeps the N newest of each named family (one delsnaps per family, as keep = N does
    # for its own). A family not named is never pruned. N >= 1 keeps the newest snapshot
    # of every family, so the next increment's base (the newest on the medium) is never
    # destroyed. Measured on pve10 the same day: the source's dropped hourlies stayed,
    # the grid pruned per family, the bookmark bridge carried a run whose base the source
    # had destroyed; passive without vacuum lost them (docs/project/DESIGN-VACUUM-REPLICA-2026-11-29.md).
    local vacuum; resolve_field_v vacuum vacuum "$sec" "" "" || vacuum=""
    if [ -n "$vacuum" ]; then
        [ "$passive" = 1 ] || die "[replica:$name]: vacuum = '$vacuum' needs passive = yes -- the vacuum carries the source's own snapshot families, it takes none of its own"
        case "$history" in ''|all) ;; *) die "[replica:$name]: vacuum with history='$history' -- the vacuum collects every snapshot in between (history = all), or it has nothing to collect" ;; esac
        # The flags themselves, through the option parser, so a compact form (-eM, -iT3)
        # is seen too (REV-20261129-B01 B2): -M mirrors the medium and destroys what the
        # source dropped before the vacuum keeps it; -i/-T skip the snapshots in between.
        local _vl
        for _vl in $(flags_opt_letters "$flags"); do
            case "$_vl" in
                M)   die "[replica:$name]: vacuum with -M in flags ('$flags') -- -M mirrors the medium and destroys there what the source dropped; the vacuum keeps it. Drop -M." ;;
                i|T) die "[replica:$name]: vacuum with -$_vl in flags ('$flags') -- the vacuum collects every snapshot in between; -$_vl skips them. Drop -$_vl." ;;
            esac
        done
        # #S1 (REV-20261208-B17): every vacuum replica also prunes prev_ -- the old copies snapget
        # renamed when the source reused a name -- by count (default 7, Owner 2026-12-08; prev_:N
        # sets it), and only those whose name ends in their own GUID (delsnaps -S). No other
        # family may overlap prev_, or it would count those copies without that proof.
        local _vt _vf _vn _vo _vseen="prev_"
        for _vt in $vacuum; do
            _vf="${_vt%:*}"; _vn="${_vt##*:}"
            case "$_vt" in *:*) ;; *) die "[replica:$name]: vacuum entry '$_vt' -- expected <family>:<count>, e.g. automated_hourly:48" ;; esac
            case "$_vf" in ''|*[!A-Za-z0-9._-]*) die "[replica:$name]: vacuum family '$_vf' -- letters, digits, dot, dash, underscore only (it is a snapshot name prefix in a cron line)" ;; esac
            # At most 6 digits (REV-20261129-B01 B1): a longer count overflowed delsnaps'
            # arithmetic into a negative keep, which destroyed the whole family.
            case "$_vn" in ''|*[!0-9]*|0*|???????*) die "[replica:$name]: vacuum $_vf:$_vn -- how many of that family the medium keeps, a whole number from 1 to 999999" ;; esac
            [ "$_vf" = prev_ ] && continue
            for _vo in $_vseen; do
                case "$_vf" in "$_vo"*) die "[replica:$name]: vacuum families '$_vo' and '$_vf' -- one is the start of the other, and delsnaps matches the start of a name, so '$_vo' would count both" ;; esac
                case "$_vo" in "$_vf"*) die "[replica:$name]: vacuum families '$_vf' and '$_vo' -- one is the start of the other, and delsnaps matches the start of a name, so '$_vf' would count both" ;; esac
            done
            _vseen="$_vseen $_vf"
        done
    fi
    # ...and only the replica's own snapshot travels (-i, "history = newest"): with -I
    # the snapshots the relationship stamped in between landed on the medium too and
    # nothing there ever pruned them (measured on pve9b, 2026-10-12: keep = 2 left
    # 2 replica_ plus every automated_hourly of the gap). An explicit history wins.
    [ -n "$keep" ] && [ -z "$history" ] && [ -z "$hist_flags" ] && hist_flags="-i"
    # B17 (#204, owner 2026-12-08): first_copy = second-oldest -- the replica "with full
    # history". Its first copy into an empty medium starts at the second-oldest snapshot
    # (weekly, monthly or yearly), not the newest; a second pass of the same run sends the
    # rest with -I (#D11). snapget.sh decides per dataset and says which (see --first-copy).
    # #D11 round 2: it carries the whole history, so it refuses -i (history = newest, or
    # keep without history, which implies it) -- the engine refuses the same pair.
    local first_copy; resolve_field_v first_copy first_copy "$sec" "" "" || first_copy=""
    case "$first_copy" in
        ''|newest) ;;
        second-oldest)
            [ "$passive" = 1 ] || die "[replica:$name]: first_copy = second-oldest needs passive = yes -- only a passive replica copies the snapshots that are already on the source"
            case " $hist_flags " in *" -i "*) die "[replica:$name]: first_copy = second-oldest carries the whole history to the medium, but this replica sends only its newest snapshot (history = newest, or keep without history) -- set history = all, or drop first_copy" ;; esac
            hist_flags="${hist_flags:+$hist_flags }--first-copy=second-oldest" ;;
        *)  die "[replica:$name]: first_copy='$first_copy' -- expected newest (the default: the first copy is the newest snapshot) or second-oldest (the first copy starts at the second-oldest, the history follows)" ;;
    esac
    # AN ENCRYPTED SOURCE SENT ENCRYPTED (owner 2026-10-12, asked "wszystko
    # zaszyfrowane" / "zrodlo zaszyfrowane, kolektor nie"): a relationship that
    # pulls raw (W17) leaves its copy on the collector WITHOUT its key, and a plain
    # send of that copy fails ("dataset key must be loaded") -- the replica has to
    # send it raw too. raw = yes is the engine's -w; the wizard sets it when the
    # source is encrypted. Raw onto an encrypted medium works (measured W19, D).
    local rraw; resolve_field_v rraw raw "$sec" "" "" || rraw=""
    case "$rraw" in
        yes|1|true)
            case " $flags " in *" -w "*) die "[replica:$name]: raw = yes and -w in 'flags' -- say it once, keep 'raw'." ;; esac
            flags="${flags:+$flags }-w" ;;
        ''|no|0|false) ;;
        *) die "[replica:$name]: raw='$rraw' -- expected yes or no" ;;
    esac


    # module = new (design A10): this replica is run by zfs-replica.sh. It takes only what the
    # new module knows; anything else is refused here, never run in some other way.
    local module; resolve_field_v module module "$sec" "" "" || module=""
    case "$module" in
        ''|old) ;;
        new)
            local _why=""
            [ "$passive" = 1 ] || _why="it makes its own snapshots (prefix); the new module copies the ones already there (passive = yes)"
            [ "$recursive" = 1 ] || _why="recursive is not 'yes'; for the same scope say recursive = yes and leave the children out: flags = -X ^<source>/"
            case " $hist_flags " in *" -T "*) _why="history = auto:N; say all or newest" ;; esac
            local _fl; for _fl in $(flags_opt_letters "$flags"); do
                case "$_fl" in X|E|w) ;; *) _why="flags carry -$_fl; it takes only -X and -E (and raw = yes)" ;; esac
            done
            case " $flags" in *" --"*) _why="flags carry a long option; it takes only -X and -E (and raw = yes)" ;; esac
            [ -z "$_why" ] || die "[replica:$name]: module = new, but $_why. Change it, or put the replica back on the old module: zfs-backup.sh replica-module $name old"
            REPLICA_NEW[$name]=1 ;;
        *) die "[replica:$name]: module='$module' -- expected new or old (the default)" ;;
    esac

    REPLICA_ENTITIES+=("${name}${SEP}${source}${SEP}${dst}${SEP}${schedule}${SEP}${prefix}${SEP}${notify}${SEP}${media}${SEP}${recursive}${SEP}${hist_flags}${SEP}${flags}${SEP}${mwarn}${SEP}${mcrit}${SEP}${mnotify}${SEP}${mwarntext}${SEP}${mbroken}${SEP}${passive}${SEP}${guids}${SEP}${on_insert}${SEP}${keep}${SEP}${vacuum}${SEP}${rotate}${SEP}${rnotify}${SEP}${rbroken}${SEP}${beep}")
}

build_bookmark_prune_section() {
    local sec="$1" scope="$2" host_label="$3"

    # The same rule as delsnaps.sh parse_remote: a host is a part before ':' without a '/'.
    case "$scope" in *:*) case "${scope%%:*}" in */*) ;; *)
        die "[prune-bookmarks:$scope] is on another host. Bookmarks are pruned on their own host only: put the section into that host's config" ;; esac ;; esac
    ini_has "$sec" schedule || die "[prune-bookmarks:$scope] has no 'schedule'"
    local schedule
    schedule="$(ini_get "$sec" schedule)"
    lint_cron_schedule "$schedule" "[prune-bookmarks:$scope]" schedule

    ini_has "$sec" age || die "[prune-bookmarks:$scope] has no 'age' (raw delsnaps.sh age flags, e.g. \"-d30\")"
    local age
    age="$(ini_get "$sec" age)"
    # Same whitelist as retain= (basket A3), for the same reason: this string
    # reaches delsnaps.sh verbatim, and "only -n is refused" left every
    # operation flag -- including -F, clear-cut -- valid in a field named
    # 'age'. The -n refusal keeps its own specific message because a dry-run
    # here has a specific consequence (a job that never prunes), not just a
    # wrong shape.
    local tok _age_pending=""
    for tok in $age; do
        [ "$tok" = "-n" ] && die "[prune-bookmarks:$scope]: 'age' contains -n (dry-run) -- never actually prunes anything as a recurring job"
        if [ -n "$_age_pending" ]; then
            case "$tok" in
                ''|*[!0-9]*) die "[prune-bookmarks:$scope]: 'age' -- '$_age_pending' needs a number and '$tok' is not one" ;;
            esac
            _age_pending=""
            continue
        fi
        case "$tok" in
            -[yYmMwWdDhH])
                _age_pending="$tok" ;;
            -[yYmMwWdDhH][0-9]*)
                case "${tok:2}" in *[!0-9]*)
                    die "[prune-bookmarks:$scope]: 'age' token '$tok' has a malformed count" ;;
                esac ;;
            *)
                die "[prune-bookmarks:$scope]: 'age' token '$tok' is not a retention flag (takes -y/-m/-w/-d/-h or -Y/-M/-W/-D/-H with a number, e.g. -d30 or '-d 30'). Operation flags do not belong here" ;;
        esac
    done
    [ -n "$_age_pending" ] && die "[prune-bookmarks:$scope]: 'age' -- '$_age_pending' at the end has no number"

    # Unlike the two snapshot-pattern sites above, a blank value here falls
    # back to the safe default rather than dying -- this field already HAS a
    # sensible empty-means-default behaviour by design, so "pattern = " with
    # nothing after it should behave exactly like the key being absent, not
    # like an error. Blank was previously read as "resolved" with an empty
    # string, which under the same glob match (`[[ "$markname" == "${pat}"*`)
    # matches every bookmark on the scope instead of just this tool's own.
    local pattern
    pattern="$(ini_get "$sec" pattern)"
    if ! ini_has "$sec" pattern || [ -z "$pattern" ]; then pattern="tgt-"; fi

    local recursive
    resolve_bool_field recursive "$sec" "" "[prune-bookmarks:$scope]" 0; recursive="$BOOL_FIELD"

    local label notify
    label="$(notify_label "$sec")" || label=""
    notify="$(notify_text "$host_label" "bookmarks" "prune" "$label")"


    # The same relationship gate as every other prune line. A bookmark is what
    # a restore falls back to when the snapshot itself is gone, so a bookmark
    # prune still running through a recovery can take the last thing standing.
    local pair_label
    resolve_field_v pair_label pair_label "$sec" "" "" || pair_label=""
    if [ -n "$pair_label" ]; then
        case "$pair_label" in
            *[!A-Za-z0-9._-]*) die "[prune-bookmarks:$scope]: pair_label='$pair_label' -- letters, digits, dot, dash, underscore only (it becomes delsnaps -L and a directory name under /var/lib/zfs-snapshot-all/relationships)" ;;
        esac
    fi
    BOOKMARK_PRUNE_ENTITIES+=("${scope}${SEP}${pattern}${SEP}${age}${SEP}${schedule}${SEP}${notify}${SEP}${recursive}${SEP}${pair_label}")
}
###############################################################################
#END 3.5

###############################################################################
#BEGIN 3.6 [GROUPING]
###############################################################################
# Send groups by (schedule, dst, prefix, flags): identical resolved cadence and
# target -> one snapsend line. Inline prune groups by (schedule, pattern,
# retain): identical retention -> one delsnaps line listing the datasets by
# full path. Prune sections are emitted one line per tier, not grouped.
group_send() {
    declare -gA SEND_GROUPS=()
    declare -ga SEND_GROUP_ORDER=()
    local e ds tier schedule dst prefix flags notify label direction key
    for e in "${SEND_ENTITIES[@]}"; do
        IFS="$SEP" read -r ds tier schedule dst prefix flags notify label direction media plabel <<< "$e"
        # direction is IN the key: a push and a pull could otherwise share an
        # identical (schedule,remote-spec,prefix,flags) tuple by coincidence and
        # merge into one line that calls the wrong script for half its members.
        # 'media' is IN the key. The import/export bracket wraps the whole cron
        # line, so a removable target merged with an ordinary one would either
        # export a pool the other job still needs, or skip that other job every
        # time the disk is out. They are different lines by construction.
        # The PVE guest guard skips a WHOLE line when a guest moved, so disks of two
        # different guests never share one: a migration of one would stop the other.
        key="${schedule}${SEP}${dst}${SEP}${prefix}${SEP}${flags}${SEP}${direction}${SEP}${media}${SEP}${plabel}${SEP}$(pve_guard_key "$ds")"
        [ -z "${SEND_GROUPS[$key]+x}" ] && SEND_GROUP_ORDER+=("$key")
        SEND_GROUPS["$key"]+="${e}${LSEP}"
    done
}

group_inline_prune() {
    declare -gA INLINE_PRUNE_GROUPS=()
    declare -ga INLINE_PRUNE_GROUP_ORDER=()
    local e ds tier pattern retain schedule notify recursive pairlbl gfs key
    for e in "${INLINE_PRUNE_ENTITIES[@]}"; do
        IFS="$SEP" read -r ds tier pattern retain schedule notify recursive pairlbl gfs fprot <<< "$e"
        # 'recursive' is IN the key. A delsnaps.sh line carries -R or it does
        # not, for every dataset it names -- so merging a recursive dataset
        # with a non-recursive one would silently give one of them the wrong
        # scope, either leaving descendants unpruned or pruning descendants
        # nobody asked about.
        #
        # 'notify' is in the key for exactly the same reason, one field later.
        # The render below takes its label from members[0] and drops the rest,
        # so a group spanning two relationships was swept correctly and
        # REPORTED under one name. Measured on pve9, 2026-08-25: two prod
        # relationships, four merged prune lines, every one of them announcing
        # itself as "(p1-at)" -- a failure pruning p2's dataset would have sent
        # an operator to look at p1. The estate has paid for misattributed
        # alerts before (never blame the data for a link failure), and a
        # retention job that names the wrong relationship is the same defect
        # wearing the retention hat.
        #
        # MERGE ONLY WHAT CAN BE REPORTED AS ONE THING. The cost is one prune
        # line per relationship per tier instead of one per tier -- which is
        # what the SEND side already emits, so the two sides now match rather
        # than one of them quietly folding relationships together.
        # pair_label joins the key for the same reason 'notify' did one field
        # earlier: the line carries ONE -L, so a group spanning two
        # relationships would gate both on one of them -- and a pause taken for
        # a restore would leave the other relationship's retention running
        # under a label that says it is stopped. In practice 'notify' already
        # separates them; this makes the property structural rather than
        # incidental to how the notify text happens to be built.
        #
        # 'gfs' is in the key for the same reason 'recursive' is, one field
        # later: the line carries -G or it does not, for every dataset it
        # names. Merging a ladder tier with a flat one would give one of them
        # the other's retention MEANING -- either a flat count where time
        # buckets were asked for, or the reverse -- while the config still read
        # correctly. That is the exact shape of the merge defects this key has
        # already been widened for twice.
        # 'pve_guard_key': one guest per line, as in group_send.
        key="${schedule}${SEP}${pattern}${SEP}${retain}${SEP}${recursive}${SEP}${notify}${SEP}${pairlbl}${SEP}${gfs}${SEP}${fprot}${SEP}$(pve_guard_key "$ds")"
        [ -z "${INLINE_PRUNE_GROUPS[$key]+x}" ] && INLINE_PRUNE_GROUP_ORDER+=("$key")
        INLINE_PRUNE_GROUPS["$key"]+="${e}${LSEP}"
    done
}

# Monitor groups by (schedule, pattern, warn, crit, recursive): identical check
# -> one check-snap-age.sh line listing the scopes by full path (comma list,
# same as check-snap-age.sh already accepts for delsnaps-style datasets lists).
group_monitor() {
    declare -gA MONITOR_GROUPS=()
    declare -ga MONITOR_GROUP_ORDER=()
    local e scope pattern warn crit schedule recursive notify broken warntext pairlbl key
    # #D10.5: a passive source's monitor joins only when no [prune:] copy of the same relation
    # (pair_label) watches this family; with one, the age is the copy's alone.
    local -a _mon_all=("${MONITOR_ENTITIES[@]}")
    for e in "${PASSIVE_MONITOR_ENTITIES[@]}"; do
        IFS="$SEP" read -r scope pattern warn crit schedule recursive notify broken warntext pairlbl mexcl mssh msince <<< "$e"
        [ -n "$pairlbl" ] && [ -n "${MONITOR_COPY_KEYS["${pairlbl}${SEP}${pattern}"]+x}" ] && continue
        _mon_all+=("$e")
    done
    for e in "${_mon_all[@]}"; do
        IFS="$SEP" read -r scope pattern warn crit schedule recursive notify broken warntext pairlbl mexcl mssh msince <<< "$e"
        # pair_label is IN the key (REV-045): two relationships sharing a
        # threshold shape must not merge into one check-snap-age line --
        # pausing one would silence the staleness alarm of the other.
        # mexcl is part of the key: two monitors that differ only in what they
        # must NOT see cannot share one line -- merging them would silently
        # apply one relation's blind spots to the other.
        # ssh identity and the remote endpoint are IN the key too (REV-20261017-152
        # F4): one check-snap-age line carries ONE set of ssh options, so two
        # remote scopes with a different key, port or host alias must not merge
        # -- the second would be read with the first one's identity. The host
        # (the scope's part before ':') is in the key for the same reason.
        local mhost=""; case "$scope" in *:*) mhost="${scope%%:*}" ;; esac
        # monitor_since is IN the key (U137 C2): one line carries ONE -S, and a tier
        # started later must not be measured from an earlier tier's start.
        key="${schedule}${SEP}${pattern}${SEP}${warn}${SEP}${crit}${SEP}${recursive}${SEP}${pairlbl}${SEP}${mexcl}${SEP}${mssh}${SEP}${mhost}${SEP}${msince}"
        [ -z "${MONITOR_GROUPS[$key]+x}" ] && MONITOR_GROUP_ORDER+=("$key")
        MONITOR_GROUPS["$key"]+="${e}${LSEP}"
    done
}

# Bookmark-prune groups by (schedule, pattern, age, recursive, ssh_flags):
# identical cleanup rule -> one delsnaps.sh -B line listing the scopes by full
# path. ssh_flags is IN the key, not just carried along -- two remote scopes
# that happen to share schedule/pattern/age/recursive but need different SSH
# options (different port, different host) would otherwise merge into one
# delsnaps.sh line built from only the FIRST member's ssh_flags, silently
# using the wrong port/cipher/key for the other host's entries.
group_bookmark_prune() {
    declare -gA BOOKMARK_PRUNE_GROUPS=()
    declare -ga BOOKMARK_PRUNE_GROUP_ORDER=()
    local e scope pattern age schedule notify recursive pairlbl key
    # EVERY field is named. `read` puts the unread remainder in the LAST
    # variable, so a reader one name short does not fail -- it silently glues
    # the extra field onto it. That is what happened here (ssh_flags, since removed) when
    # pair_label was appended to this tuple: the rendered line carried
    # `-p 2222<SEP>relacja1` as if it were a port. Third time in this file for
    # the same family; see the error log's R3 and E21.
    for e in "${BOOKMARK_PRUNE_ENTITIES[@]}"; do
        IFS="$SEP" read -r scope pattern age schedule notify recursive pairlbl <<< "$e"
        # pair_label is IN the key: -L becomes part of the emitted command, so
        # two scopes belonging to different relationships cannot share a line.
        key="${schedule}${SEP}${pattern}${SEP}${age}${SEP}${recursive}${SEP}${pairlbl}"
        [ -z "${BOOKMARK_PRUNE_GROUPS[$key]+x}" ] && BOOKMARK_PRUNE_GROUP_ORDER+=("$key")
        BOOKMARK_PRUNE_GROUPS["$key"]+="${e}${LSEP}"
    done
}
###############################################################################
#END 3.6

###############################################################################
#BEGIN 3.7 [SAME-SCOPE PATTERN OVERLAP CHECK]
###############################################################################
# delsnaps.sh matches snapshots by literal string prefix. If two resolved prune
# operations target the SAME literal scope and one pattern is a prefix of (or
# equal to) the other, a single snapshot could match both retention rules.
# Checked on the final resolved (scope, pattern) pairs collected in build.
# A [prune-bookmarks:] scope that covers the SOURCE of a removable replica.
#
# `record_send_bookmark` leaves one bookmark per target, named tgt-<8 hex>, on
# the SOURCE dataset. For an ordinary target that bookmark is a convenience. For
# a disk that gets unplugged it is the whole feature: when the medium comes back
# after the collector's retention has pruned the last common snapshot, that
# bookmark is the only thing left anchoring an incremental send. Without it the
# next run is a full re-seed, which on the ten-terabyte case this was built for
# is the difference between minutes and days.
#
# And -B is aimed squarely at it. Its whole premise is that a bookmark nobody
# refreshed within the threshold is orphaned -- true for a decommissioned VM,
# false for a disk in a safe, which is refreshed only when it is plugged in. A
# medium rotated quarterly against `-d30` is indistinguishable, to -B, from a
# job that no longer exists.
#
# WARN, DO NOT REFUSE, AND DO NOT QUIETLY EXCLUDE. Both tempting alternatives
# take the decision away from the administrator: a refusal blocks a config that
# may be exactly what was meant, and a silent exclusion leaves a prune rule that
# does not do what it says. Say what the collision is and let the person who
# owns the disks decide.
validate_media_anchor_prune() {
    local e ds media _f
    local b scope pattern age recursive _g hit
    local -a removable=()
    for e in "${SEND_ENTITIES[@]+"${SEND_ENTITIES[@]}"}"; do
        IFS="$SEP" read -r ds _f _f _f _f _f _f _f _f media _f <<< "$e"
        [ "$media" = removable ] && removable+=("$ds")
    done
    [ "${#removable[@]}" -gt 0 ] || return 0

    for b in "${BOOKMARK_PRUNE_ENTITIES[@]+"${BOOKMARK_PRUNE_ENTITIES[@]}"}"; do
        IFS="$SEP" read -r scope pattern age _g _g recursive _g _g <<< "$b"
        # Could this pattern match a name of the form tgt-<hash>? delsnaps
        # matches by literal string prefix, so either the pattern is a prefix of
        # "tgt-" (it matches every anchor) or "tgt-" is a prefix of the pattern
        # (it matches some of them). Anything else cannot touch an anchor and is
        # not worth a word.
        # #Z20261222-1: a medium's anchor is now med-<pool GUID>-<tag>, which the
        # default pattern "tgt-" does not match; a tgt- anchor left from before still is the
        # only base of a disk that has not been copied to since. Both are said.
        local pf
        for pf in med- tgt-; do
            case "$pf" in
                "$pattern"*) : ;;
                *) case "$pattern" in "$pf"*) : ;; *) continue ;; esac ;;
            esac
            for ds in "${removable[@]}"; do
                hit=0
                [ "$scope" = "$ds" ] && hit=1
                [ "$recursive" = "1" ] && case "$ds" in "$scope"/*) hit=1 ;; esac
                [ "$hit" -eq 1 ] || continue
                if [ "$pf" = med- ]; then
                    warn "[prune-bookmarks:$scope] covers '$ds', the source of a replica onto REMOVABLE media, and its pattern '$pattern' can match the med- anchor bookmark each disk of that replica depends on."
                else
                    warn "[prune-bookmarks:$scope] covers '$ds', the source of a replica onto REMOVABLE media, and its pattern '$pattern' can match a tgt- anchor made before anchors were per disk -- the only base of a disk not copied to since."
                fi
                warn "  That anchor is refreshed only when the disk is plugged in, so a medium rotated less often than '$age' looks orphaned to -B and is pruned. The next sync after the disk returns is then a FULL re-seed instead of an increment."
                warn "  Not refused, and nothing has been excluded for you: narrow the scope, lengthen the age past your longest rotation, or accept the re-seed. It is your disk rotation, not the generator's to guess."
            done
        done
    done
}

validate_retain_patterns() {
    local -a scopes=() patterns=()
    local pair scope pattern
    for pair in "${SCOPE_PATTERNS[@]}"; do
        IFS="$SEP" read -r scope pattern <<< "$pair"
        scopes+=("$scope")
        patterns+=("$pattern")
    done

    local n="${#scopes[@]}" i j pi pj
    for ((i = 0; i < n; i++)); do
        for ((j = i + 1; j < n; j++)); do
            [ "${scopes[$i]}" = "${scopes[$j]}" ] || continue
            pi="${patterns[$i]}"
            pj="${patterns[$j]}"
            [ "$pi" = "$pj" ] && continue   # same tier resolved twice is not a conflict
            if [[ "$pi" == "$pj"* ]] || [[ "$pj" == "$pi"* ]]; then
                die "pattern overlap for scope='${scopes[$i]}': pattern='$pi' and pattern='$pj' -- one is a prefix of (or equal to) the other, so a single snapshot could match both retention rules. Use mutually exclusive prefixes."
            fi
        done
    done
}
###############################################################################
#END 3.7

###############################################################################
# The pull transfer contract, in ONE place so every caller applies it.
#
# REV-20260808-072 F1: this rule used to live only inside emit_send, which
# --reconcile never reaches. So the audit could certify a config that normal
# generation refuses to execute -- a checker that is more permissive than the
# thing it checks, which is worse than no checker.
#
# Returns status and sets globals rather than echoing, deliberately. If it
# echoed, every caller would write `x="$(pull_check ...)"` and a `die` inside
# that command substitution would kill only the SUBSHELL -- the fail-OPEN
# already recorded in this project once.
PULL_LOCAL_BASE=""
PULL_ERR=""
pull_check() {   # <local dataset> <src value>  -> 0 valid, 1 invalid
    local ds="$1" src="$2" remote_name="${2#*:}"
    PULL_LOCAL_BASE=""; PULL_ERR=""
    if [ "$ds" = "$remote_name" ]; then
        return 0
    elif [[ "$ds" == */"$remote_name" ]]; then
        PULL_LOCAL_BASE="${ds%/$remote_name}"
        return 0
    fi
    PULL_ERR="[dataset:$ds] direction=pull: the local path must end with the remote dataset name ('$remote_name', from src='$src') -- e.g. local dataset:<base>/$remote_name. snapget.sh has no way to reconcile an unrelated local name with a fixed remote one."
    return 1
}

# Every semantic check a config must pass before ANY consumer trusts it.
# Called before the --reconcile branch as well as before emission, so the audit
# and the generator accept exactly the same inputs.
# lint_tier_minutes: two tiers of ONE dataset that start in the same minute.
# The engines take one lock per dataset, so the second waits for the first or
# gives up (snapget exit 75) -- on pve2 (2026-10-26 .. 11-05) the daily copy
# lost to the hourly one every night after a config edit put all tiers on :40.
# A warning, not a refusal: the data is safe, only that run is lost. Decided
# from the first two cron fields; a literal minute shared by two tiers whose
# hours can meet ('*' or the same literal) is the case found live. Day of week
# is compared too: weekly on Sunday and workday Mon-Fri at the same 3:00 never
# meet. A day field this cannot read (names, steps) counts as meeting.
_lint_dow_set() {   # <cron dow field> -> " 0 1 ... " or empty when unreadable
    local f="$1" part a b i out=" "
    [ "$f" = '*' ] && { echo " 0 1 2 3 4 5 6 "; return; }
    case "$f" in *[!0-9,-]*|'') return ;; esac
    local -a parts=()
    IFS=',' read -ra parts <<< "$f"
    for part in "${parts[@]}"; do
        case "$part" in
            *-*) a=${part%-*}; b=${part#*-} ;;
            *)   a=$part; b=$part ;;
        esac
        case "$a$b" in ''|*[!0-9]*) return ;; esac
        for ((i = a; i <= b; i++)); do out+="$((i % 7)) "; done
    done
    echo "$out"
}
_lint_dow_meet() {   # <dow a> <dow b> -> 0 when they share a day (or cannot be read)
    local sa sb d
    sa=$(_lint_dow_set "$1"); sb=$(_lint_dow_set "$2")
    [ -n "$sa" ] && [ -n "$sb" ] || return 0
    for d in $sa; do case "$sb" in *" $d "*) return 0 ;; esac; done
    return 1
}
lint_tier_minutes() {
    local e ds tier schedule rest key m h dw
    declare -A _tm=()
    for e in "${SEND_ENTITIES[@]+"${SEND_ENTITIES[@]}"}" "${SNAPONLY_ENTITIES[@]+"${SNAPONLY_ENTITIES[@]}"}"; do
        IFS="$SEP" read -r ds tier schedule rest <<< "$e"
        [ -n "$schedule" ] || continue
        read -r m h _ _ dw _ <<< "$schedule"
        case "$m" in ''|*[!0-9]*) continue ;; esac
        key="$ds${SEP}$m"
        _tm[$key]+="${tier}=${h}=${dw:-*}${LSEP}"
    done
    local k list a b ta tb ha hb da db
    for k in "${!_tm[@]}"; do
        list="${_tm[$k]}"
        local -a its=()
        IFS="$LSEP" read -ra its <<< "${list%${LSEP}}"
        [ "${#its[@]}" -gt 1 ] || continue
        for a in "${!its[@]}"; do
            for b in "${!its[@]}"; do
                [ "$a" -lt "$b" ] || continue
                IFS='=' read -r ta ha da <<< "${its[$a]}"
                IFS='=' read -r tb hb db <<< "${its[$b]}"
                [ "$ta" != "$tb" ] || continue
                _lint_dow_meet "$da" "$db" || continue
                if [ "$ha" = '*' ] || [ "$hb" = '*' ] || [ "$ha" = "$hb" ]; then
                    warn "[dataset:${k%%${SEP}*}]: tiers $ta and $tb both start at minute ${k##*${SEP}} (hours '$ha' and '$hb' meet) -- one lock per dataset, so the later run waits or gives up (exit 75). Give each tier its own minute."
                fi
            done
        done
    done
}

validate_transfer_semantics() {
    local key list ds tier schedule dst prefix flags notify label direction
    for key in "${SEND_GROUP_ORDER[@]+"${SEND_GROUP_ORDER[@]}"}"; do
        list="${SEND_GROUPS[$key]}"
        local -a members=()
        IFS="$LSEP" read -ra members <<< "${list%${LSEP}}"
        IFS="$SEP" read -r ds tier schedule dst prefix flags notify label direction media plabel <<< "${members[0]}"
        [ "$direction" = "pull" ] || continue
        if [ "${#members[@]}" -gt 1 ]; then
            die "[dataset:$ds] and other section(s) all resolved the identical src='$dst' -- pull datasets cannot be merged (snapget.sh needs one local destination per literal remote name). Give each a distinct remote path, or split them onto different schedules/prefixes/flags."
        fi
        pull_check "$ds" "$dst" || die "$PULL_ERR"
    done
}

#BEGIN 3.8 [EMISSION]
###############################################################################
# Appends into JOB_LINES/RETAIN_LINES (consumed unchanged by generate_block
# in BEGIN 4) rather than printing directly.
emit_send() {
    local key list ds tier schedule dst prefix flags notify label direction
    for key in "${SEND_GROUP_ORDER[@]}"; do
        list="${SEND_GROUPS[$key]}"
        local -a members=()
        IFS="$LSEP" read -ra members <<< "${list%${LSEP}}"
        IFS="$SEP" read -r ds tier schedule dst prefix flags notify label direction media plabel <<< "${members[0]}"

        # Pull never groups: 'dst' here holds 'src's raw value, a LITERAL
        # remote name, so two different local datasets could only land in the
        # same group by coincidentally pulling the identical remote source --
        # a config mistake, not something to silently merge (snapget.sh's
        # single LOCAL_BASE argument cannot place two different local
        # destinations in one call anyway).
        if [ "$direction" = "pull" ]; then
            if [ "${#members[@]}" -gt 1 ]; then
                die "[dataset:$ds] and other section(s) all resolved the identical src='$dst' -- pull datasets cannot be merged (snapget.sh needs one local destination per literal remote name). Give each a distinct remote path, or split them onto different schedules/prefixes/flags."
            fi
            local local_base
            pull_check "$ds" "$dst" || die "$PULL_ERR"
            local_base="$PULL_LOCAL_BASE"
            local cmd
            cmd="$REPO_DIR/snapget.sh -m \"$prefix\""
            [ -n "$flags" ] && cmd="$cmd $(flags_sh "$flags")"
            cmd="$cmd \"$dst\""
            [ -n "$local_base" ] && cmd="$cmd \"$local_base\""
            cmd="$(media_bracket "$media" "$local_base" "${plabel:-$label}" "$cmd")"
            JOB_LINES+=("$(job_cron_line "$schedule" "$cmd" "$notify" "$(pve_guard_spec "${dst%%:*}" "${dst#*:}")")")
            jl_flags get "$flags"
            case "$dst" in
                ?*:?*) jl_copy get "$notify" "$schedule" "${dst#*:}" "${dst%%:*}" "$local_base" 0 0 "$media" "" ;;
                *) jl unknown "reason=a pull source without host:path" ;;
            esac
            jl_end J 1
            continue
        fi

        local src notify_out
        if [ "${#members[@]}" -eq 1 ]; then
            src="$ds"
            notify_out="$notify"
        else
            local -a datasets=() notifies=()
            local m mds mtier msch mdst mpre mflg mnot mlab mdir
            for m in "${members[@]}"; do
                IFS="$SEP" read -r mds mtier msch mdst mpre mflg mnot mlab mdir mmed mplb <<< "$m"
                datasets+=("$mds")
                notifies+=("$mnot")
            done
            src="$(IFS=,; printf '%s' "${datasets[*]}")"

            local -a distinct=()
            local n found existing
            for n in "${notifies[@]}"; do
                found=0
                for existing in "${distinct[@]}"; do [ "$existing" = "$n" ] && found=1 && break; done
                [ "$found" -eq 0 ] && distinct+=("$n")
            done

            if [ "${#distinct[@]}" -eq 1 ]; then
                notify_out="${distinct[0]}"
            else
                local -a lseen=()
                local f2 e2
                for m in "${members[@]}"; do
                    IFS="$SEP" read -r mds mtier msch mdst mpre mflg mnot mlab mdir mmed mplb <<< "$m"
                    [ -z "$mlab" ] && continue
                    f2=0
                    for e2 in "${lseen[@]}"; do [ "$e2" = "$mlab" ] && f2=1 && break; done
                    [ "$f2" -eq 0 ] && lseen+=("$mlab")
                done
                local joined
                joined="$(IFS=+; printf '%s' "${lseen[*]}")"
                if [[ "$notify" == *"("* ]]; then
                    local host_tier="${notify%%(*}"
                    host_tier="$(trim "$host_tier")"
                    notify_out="${host_tier} (${joined})"
                else
                    notify_out="$notify"
                fi
            fi
        fi

        # Only push reaches here -- pull already emitted and 'continue'd above.
        # A LOCAL copy (dst with no ':') runs on snapget.sh's local form since
        # 2026-10-20 (owner: "Przenies kopie lokalna na snapget przed 1.0 (jak
        # replike)") -- the same switch replica_engine_cmd made on 2026-10-06:
        # one engine for every copy that lands on this host, and the pull's
        # divergence gate on the target. snapget creates the source snapshot
        # locally when the source has no host. A remote dst (push over ssh:
        # [user@]host:path, or a bare user@host -- push-sync, REV-20261020-154)
        # and no dst at all (snapshots only: snapget with one argument is a
        # SYNC, not a snapshot) stay on snapsend.sh. -q (freezing guests) works
        # on a local source in snapget.sh since the same day.
        local cmd engine=snapsend.sh
        [ -n "$dst" ] && [[ "$dst" != *:* ]] && [[ "$dst" != *@* ]] && engine=snapget.sh
        cmd="$REPO_DIR/$engine -m \"$prefix\""
        [ -n "$flags" ] && cmd="$cmd $(flags_sh "$flags")"
        cmd="$cmd \"$src\""
        [ -n "$dst" ] && cmd="$cmd \"$dst\""
        # The LANDING dataset, not just the pool: snapsend composes dst/src, and
        # WHAT IDENTIFIES THE MEDIUM IS THE BASE, NOT THE LANDING PATH.
        #
        # This used to hand the gate "$dst/$src" -- where the write actually
        # lands -- on the theory that checking the real destination is the
        # honest check. It is the opposite. That leaf is created BY the engine,
        # so on a freshly prepared disk it does not exist yet, and the gate
        # answered the very first sync with "pool is imported but DATASET is not
        # on it -- it is the wrong one". The right disk, refused as the wrong
        # one, and under the status rules above that refusal alerts. A new
        # removable disk could never be seeded. Proven live on pve0, 2026-08-29.
        #
        # The base is what the administrator creates once when preparing the
        # disk, so it exists before the first write and stays for the life of
        # the medium: exactly the property an identity check needs. A different
        # disk carrying a pool of the same name but not that dataset is still
        # caught, which is the case the check exists for. Where the base IS the
        # pool root the test degrades to presence, which is honest.
        _mb_target="$dst"
        cmd="$(media_bracket "$media" "$_mb_target" "${plabel:-$label}" "$cmd")"

        local -a _gds=()
        IFS=, read -ra _gds <<< "$src"
        JOB_LINES+=("$(job_cron_line "$schedule" "$cmd" "$notify_out" "$(pve_guard_spec "" "${_gds[@]}")")")
        local _je=send _js
        [ "$engine" = snapget.sh ] && _je=get
        jl_flags "$_je" "$flags"
        for _js in "${_gds[@]}"; do
            # snapget.sh takes what stands before the first ":" for a host, so such a name is
            # not the local dataset the config means.
            case "$_je:$_js" in
                get:*:*) jl unknown "reason=a local source with ':' in its name: $_js" ;;
                *) jl_copy "$_je" "$notify_out" "$schedule" "$_js" "" "$dst" 0 0 "$media" "" ;;
            esac
        done
        jl_end J "$src"
    done
}

# THE JOB LIST (--job-list=FILE, design A9): what each transfer and retention line does, as
# data, written where the line is written and from the same values. Read by lib-joblist.sh, which
# describes the format. Without the option none of this runs, and the block never depends on it.
JOB_LIST=""
declare -a JL_RECS=() JL_LINE=()
jl() {   # <kind> <key=value>... : one action of the line being emitted
    [ -n "$JOB_LIST" ] || return 0
    local f rec="$1"; shift
    for f in "$@"; do
        case "$f" in schedule=*|options=*) f="${f//$'\t'/ }" ;; esac   # a tab is white space there, and legal
        case "$f" in *[[:cntrl:]]*) die "job list: a control character in '$f'" ;; esac
        rec="$rec"$'\t'"$f"
    done
    JL_LINE+=("$rec")
}
# The line is in its array: number its actions. Fewer or more than the emitter says it has
# (its sources, its families) is an `unknown`, never a shorter list that looks whole.
# The second argument is that number, or the comma list as it stands in the line: one section can
# name several datasets, so the number of sections says nothing.
jl_end() {   # <J|R> <actions expected | comma list>
    [ -n "$JOB_LIST" ] || return 0
    local id n="${#JL_LINE[@]}" i=0 r want="$2"
    case "$want" in ''|*[!0-9]*) want="${want//[!,]/}"; want=$((${#want} + 1)) ;; esac
    if [ "$1" = J ]; then id="J${#JOB_LINES[@]}"; else id="R${#RETAIN_LINES[@]}"; fi
    if [ "$n" -ne "$want" ] || [ "$n" -eq 0 ]; then
        JL_RECS+=("unknown"$'\t'"line=$id"$'\t'"ord=1/1"$'\t'"reason=$n actions recorded, $want expected")
    else
        for r in "${JL_LINE[@]}"; do
            i=$((i + 1)); JL_RECS+=("${r%%$'\t'*}"$'\t'"line=$id"$'\t'"ord=$i/$n"$'\t'"${r#*$'\t'}")
        done
    fi
    JL_LINE=()
}
# The engine options of a job, walked once as getopts would. An option not known here makes the
# whole action unknown: half-read options are not facts.
# -> JF (key=value fields), JF_REC, JF_ATOMIC, JF_TAG, JF_PASSIVE, JF_SNAPONLY, JF_BAD
jl_flags() {   # <send|get|prune> <option words>
    local known args w c rest v i=0
    local -a t=()
    JF=(); JF_REC=0; JF_ATOMIC=0; JF_TAG=""; JF_PASSIVE=0; JF_SNAPONLY=0; JF_BAD=""
    JF_PORT=""; JF_KEY=""; JF_KH=""; JF_CIPHER=""
    JF_EXACT=0; JF_NOPARENT=0; JF_MIRROR=0; JF_SKEEP=""; JF_OPTS="$2"
    [ -n "$JOB_LIST" ] || return 0
    case "$1" in
        send) known=mezZgNlvrRtniHjuUfwVpkAqToxcbFXSKOLE;     args=mlvjpkqToxcbXKOLE ;;
        get)  known=mezZgNlvrRtniHjuUfwVpkATqQoxcbFMXSKOLEs;  args=mlvjpkTqQoxcbXKOLE ;;
        *)    known=pkcKO;                                    args=pkcKO ;;
    esac
    read -r -d '' -a t <<< "$2" || true
    while [ "$i" -lt "${#t[@]}" ]; do
        w="${t[$i]}"; i=$((i + 1))
        case "$1:$w" in
            prune:--*) JF_BAD="option $w"; return 0 ;;
            *:--recursive=atomic) JF_REC=1; JF_ATOMIC=1; continue ;;
            *:--recursive=flat) JF_REC=1; continue ;;
            *:--recursive=no|*:--first-copy=newest|*:--first-copy=second-oldest) continue ;;
            *:--source-keep=*[!0-9]*|*:--source-keep=) JF_BAD="option $w"; return 0 ;;
            *:--source-keep=*) JF_SKEEP="${w#*=}"; continue ;;
            *:--*|*:-) JF_BAD="option $w"; return 0 ;;
            *:-*) ;;
            *) JF_BAD="word '$w' among the options"; return 0 ;;
        esac
        rest="${w#-}"
        while [ -n "$rest" ]; do
            c="${rest:0:1}"; rest="${rest:1}"; v=""
            case "$known" in *"$c"*) ;; *) JF_BAD="option -$c"; return 0 ;; esac
            case "$args" in *"$c"*)
                if [ -n "$rest" ]; then v="$rest"; rest=""
                elif [ "$i" -lt "${#t[@]}" ]; then v="${t[$i]}"; i=$((i + 1))
                else JF_BAD="option -$c without its value"; return 0; fi ;;
            esac
            case "$c" in
                R) JF_REC=1 ;;
                r) JF_REC=1; JF_ATOMIC=1 ;;
                s) JF_SNAPONLY=1 ;;
                t) JF_EXACT=1 ;;
                S) JF_NOPARENT=1 ;;
                M) JF_MIRROR=1 ;;
                e) JF_PASSIVE=1 ;;
                j) JF_TAG="$v" ;;
                X) JF+=("exclude=$v") ;;
                E) JF+=("exclude_family=$v") ;;
                O) JF+=("sshopt=$v") ;;
                p) JF_PORT="$v" ;;
                k) JF_KH="$v" ;;
                K) JF_KEY="$v" ;;
                c) JF_CIPHER="$v" ;;
            esac
        done
    done
    JF+=("port=$JF_PORT" "key=$JF_KEY" "known_hosts=$JF_KH" "cipher=$JF_CIPHER")
}
# One source of a transfer. `local` is about the SOURCE: 1 = a dataset of this host.
jl_copy() {   # <engine> <label> <schedule> <source> <remote> <target> <recursive> <passive> <medium> <disks>
    [ -n "$JOB_LIST" ] || return 0
    if [ -n "$JF_BAD" ]; then jl unknown "reason=$JF_BAD"; return 0; fi
    case "$4" in *,*) jl unknown "reason=several sources where the line has one: $4"; return 0 ;; esac
    local loc=1 rec="$7" pas="$8"
    [ -n "$5" ] && loc=0
    [ "$JF_REC" -eq 1 ] && rec=1
    [ "$JF_PASSIVE" -eq 1 ] && pas=1
    if [ -z "$6" ] && [ "$1" = send ] || [ "$JF_SNAPONLY" -eq 1 ]; then
        jl snap "label=$2" "schedule=$3" "source=$4" "remote=$5" "recursive=$rec" "skip_parent=$JF_NOPARENT" "options=$JF_OPTS" "${JF[@]}"
        return 0
    fi
    jl copy "label=$2" "schedule=$3" "engine=$1" "source=$4" "local=$loc" "remote=$5" "target=$6" "recursive=$rec" \
        "atomic=$JF_ATOMIC" "tag=$JF_TAG" "passive=$pas" "medium=$9" "disks=${10}" "exact=$JF_EXACT" \
        "skip_parent=$JF_NOPARENT" "mirror=$JF_MIRROR" "source_keep=$JF_SKEEP" "options=$JF_OPTS" "${JF[@]}"
}
# The scope of one retention line, a comma list; host:path is remote as delsnaps.sh reads it
# (no "/" before the first ":").
jl_prune() {   # <snapshots|bookmarks|replica> <label> <schedule> <scope list> <recursive> <pattern> <ssh words> <pair label>
    [ -n "$JOB_LIST" ] || return 0
    local d host
    local -a ds=()
    jl_flags prune "$7"
    IFS=, read -ra ds <<< "$4"
    for d in "${ds[@]}"; do
        if [ -n "$JF_BAD" ]; then jl unknown "reason=$JF_BAD"; continue; fi
        host=""
        case "${d%%:*}" in "$d"|*/*) ;; *) host="${d%%:*}"; d="${d#*:}" ;; esac
        jl prune "label=$2" "schedule=$3" "scope=$1" "dataset=$d" "remote=$host" "recursive=$5" "pattern=$6" "pair=$8" "${JF[@]}"
    done
}
jl_prune_section() {   # a [prune:] line, plain or ladder: the emitter's own variables
    [ -n "$JOB_LIST" ] || return 0
    local rec=0
    [ "$recursive" = 1 ] && rec=1
    jl_prune snapshots "$notify" "$schedule" "$scope" "$rec" "$(delsnaps_pattern "$pattern")" "$sshflags" "$pairlbl"
    jl_end R "$scope"
}
jl_write() {   # the whole file or a refusal: a reader never sees half a list from a rc 0
    [ -n "$JOB_LIST" ] || return 0
    local r
    # Only a list is ever written over: not the config (by any name of it), nor another file.
    if [ "$JOB_LIST" -ef "$CONFIG" ]; then die "--job-list=$JOB_LIST is the config itself"; return 1; fi
    if [ -f "$JOB_LIST" ] && [ -s "$JOB_LIST" ]; then
        IFS= read -r r < "$JOB_LIST" || r=""
        case "$r" in '#joblist'$'\t'*) ;; *) die "--job-list=$JOB_LIST: the file exists and is not a job list"; return 1 ;; esac
    fi
    {
        printf '#joblist\t1\tconfig=%s\taccount=%s\n' "$CONFIG" "$(id -un)"
        for r in "${JL_RECS[@]+"${JL_RECS[@]}"}"; do printf '%s\n' "$r"; done
        printf '#end\tjobs=%s\tretain=%s\trecords=%s\n' "${#JOB_LINES[@]}" "${#RETAIN_LINES[@]}" "${#JL_RECS[@]}"
    } > "$JOB_LIST" || die "could not write the job list to $JOB_LIST"
}

# One job line: run the command, keep its stderr in the cron log exactly as
# before, and on failure hand the TAIL of that output to the notify script as a
# second argument, so the daily digest can report what actually went wrong
# instead of only the label from this config.
#
# The output goes to a temp file rather than straight into the log, because the
# tail has to be read back after the command exits. A side effect worth naming:
# a job's lines now land in cron.log as one contiguous block when it finishes,
# instead of streaming while it runs -- which also means two overlapping jobs no
# longer interleave their output there.
#
# BEGIN/END markers (added 2026-08-17 after a live finding). On 2026-08-09 the
# weekly job for pve2's CT 103 fired, exited in under a second and left NO trace
# in ANY of this project's three instruments at once: nothing in cron.log (the
# script never reached its first `log` call), no record in the stats log (it
# never reached `emit_stats`, which fires even for skipped_lock/skipped_paused),
# and no failure mail (rc was never non-zero). The dataset went 14 days without
# a weekly copy and the only reason anyone ever learned of it was check-snap-age
# escalating to CRITICAL five days later.
#
# The structural cause is that every instrument lives INSIDE the engine, so a
# run that dies before the engine really starts is invisible to all of them
# simultaneously. The only place that can witness such a death is the cron line
# itself, which is why the markers belong here and not in snapsend/delsnaps.
#
# BEGIN without a matching END is the signature of exactly that class, and it is
# greppable: `grep ZFS-JOB cron.log`. Two lines per run is a deliberate cost --
# one line carrying only the exit code would still have recorded nothing on
# 2026-08-09, because the failure happened before any exit code existed.
#
# `date -Is` rather than a `date +FORMAT`: cron treats an unescaped `%` in a
# command as end-of-command plus stdin, so a format string here would silently
# truncate every job line in the crontab.
#
# The mktemp fallback closes the one concrete silent-death mechanism identified
# while investigating: bare `e=$(mktemp)` leaves `$e` EMPTY when mktemp fails, an
# empty redirect target makes `2>"$e"` fail, and a failed redirection means the
# command never runs at all -- silently, with no output to carry the reason. The
# fallback lands beside the cron log instead, which is normally a different
# filesystem from TMPDIR, so a full /tmp can no longer swallow a backup whole.
# THE IMPORT/EXPORT BRACKET around one job whose target is a removable disk.
#
# Returns the command unchanged for an ordinary target, so every existing line
# is byte-identical and this can only affect a section that asked for it.
#
# The shape is `if attach; then ENGINE; fi; detach`, and each piece of that is
# deliberate:
#
#   * A SUBSHELL, and that is not cosmetic. job_cron_line puts this into a slot
#     built for ONE command: `CMD 2>"$e"; rc=$?`. This used to emit a bare
#     `if ...; fi; detach` sequence there, and both halves of the wrapper then
#     bound to the LAST command only -- so the engine's stderr never reached
#     "$e" (it went to cron's own stderr, i.e. the mail flood this package
#     exists to stop) and `rc=$?` was detach's status. Proven live on pve0,
#     2026-08-29: the engine exited 1 and the line reported 0.
#   * detach runs OUTSIDE the `if`, so a failed transfer still puts the pool
#     back. A disk left imported after a failure is a disk somebody unplugs.
#   * THE STATUS IS CHOSEN, NOT INHERITED. The whole point of this field is to
#     separate the one silence that is correct from every noise that is not:
#       attach 0 -> the engine ran, and the LINE reports what the ENGINE said;
#       attach 1 -> the disk is in a safe. Silence. This case, and only this;
#       attach 2 -> the WRONG disk is in the slot, or the import could not be
#                   recorded. Not an absent medium, and it alerts.
#     A bracket returning 0 for all three suppresses real backup failures,
#     which is worse than having no bracket at all.
#   * detach's failure raises too, when nothing worse already has: the pool is
#     still imported on a disk somebody is about to unplug, and its DO NOT
#     UNPLUG lands in the mail body. A confusing alert after a good transfer
#     beats silence about a replica about to be corrupted.
#
# The pool is the first component of the target path -- that is what gets
# imported, and the full path is passed as --dataset so the gate can tell an
# absent disk from the WRONG disk in the slot.
# A FIXED replica's subshell, handed to a shell the same way media_bracket hands the
# removable one. Found 2026-10-12 testing W18 on pve9b: the multi-source FIXED form
# put a bare "( m=0; for ... )" after zfs-job's "--", which execs "$@" -- a syntax
# error, so such a replica never ran from cron or run-replicas (the render passed).
sh_subshell() {   # <body without the parentheses> -> /bin/sh -c '( body )'
    case "$1" in
        *"'"*) die "sh_subshell: the command generated for a replica contains a single quote, which cannot be quoted for sh -c: $1" ;;
    esac
    printf "/bin/sh -c '( %s )'" "$1"
}

media_bracket() {   # <media field> <target path> <label> <command> [source[,source...]] [prefix] [cmd_captures_status] [guids] [recursive 1/0]
    local media="$1" target="$2" label="$3" cmd="$4" src="${5:-}" pref="${6:-}" caps="${7:-0}" guids="${8:-}" rec="${9:-0}"
    [ "$media" = removable ] || { printf '%s' "$cmd"; return 0; }
    [ -n "$target" ] || { printf '%s' "$cmd"; return 0; }
    local pool="${target%%/*}"
    [ -n "$pool" ] || { printf '%s' "$cmd"; return 0; }
    local gate="$REPO_DIR/zfs-media-gate.sh"
    # --source/--prefix let attach answer 'is there anything to copy' on the
    # SOURCE, before the medium is touched at all. The window in which pulling
    # this disk can hang the host is exactly the window in which its pool is
    # imported, so a run with nothing to send should not open one.
    #
    # One --source per dataset: the fast path is a conjunction over all of them
    # (a medium current for one source and behind on another must NOT skip), so
    # the gate has to be told each one.
    # ONE flag carrying the comma list, not one flag per dataset. The line is
    # measured against cron's limit (CRON_CMD_MAX) and appears twice
    # (attach and detach), so a repeated `--source ` costs 18 bytes per source
    # for nothing. The gate splits on commas; a ZFS name cannot contain one.
    local srcopt=""
    [ -n "$src" ] && [ -n "$pref" ] && srcopt=" --source $src --prefix $pref"
    # The replica's disks by GUID go to ATTACH only -- that is where a disk is let in;
    # detach acts on what attach imported. Not repeated on detach: the line is
    # measured against cron's limit.
    local attopt="$srcopt"
    [ -n "$guids" ] && attopt="$attopt --guids $guids"
    # U183: attach sizes a first copy by the whole source tree only for a recursive replica.
    [ "$rec" = 1 ] && [ -n "$srcopt" ] && attopt="$attopt --recursive"
    # The caller may already have captured the engine status into $m -- a
    # replica with several sources folds N statuses into one, and only it knows
    # how. Everything else hands over a plain command and this adds the capture.
    local capture="; m=\$?"
    [ "$caps" = "1" ] && capture=""
    # detach is told the ENGINE's status, and the source/prefix with it. That is
    # what lets it record -- while the pool is still imported, the only moment
    # its guid is readable -- which snapshot THIS medium now holds, and only
    # after a transfer that actually succeeded. REV-20260829-126 F1: without a
    # per-medium fact the no-work fast path skipped rotated media for ever.
    # SHELL SYNTAX, so it is handed to a shell EXPLICITLY.
    #
    # This is a subshell with control flow, not a command with arguments, and
    # since the envelope moved into zfs-job.sh (which execs "$@") a bare `(` in
    # the argument list is a syntax error rather than a bracket. It goes through
    # `sh -c` as ONE argument -- which is what cron did with the whole line
    # before, so the semantics are unchanged.
    #
    # Single-quoted, and REFUSED rather than mangled if it could not be: every
    # value reaching this text is validated to [A-Za-z0-9._:/-] elsewhere, so a
    # single quote cannot occur -- and "cannot occur because of a check
    # somewhere else" is exactly the reasoning that should fail loudly if it
    # ever stops being true.
    local _body
    # U182 (Site-A 2026-11-09): a run killed as a whole (TERM to its process group)
    # died in the middle and never reached detach -- the pool waited for a hand export,
    # the run's markers stayed. Two levels now: the INNER subshell (attach + engines)
    # leaves at once on a signal, with 143, so no further source is started; the
    # OUTER one only notes the signal and goes on to detach with that status.
    # Measured with dash on pve11, 2026-11-11: without the trap a group TERM never
    # reached detach; with it, detach ran with m=143.
    _body=$(printf '( trap : TERM INT HUP; ( trap "exit 143" TERM INT HUP; %s attach %s %s --dataset %s%s; a=$?; if [ $a -eq 0 ]; then %s%s; elif [ $a -eq 1 ]; then m=0; else m=$a; fi; exit $m ); m=$?; %s detach %s %s%s --engine-rc $m; d=$?; [ $m -ne 0 ] && exit $m; exit $d )' \
        "$gate" "$pool" "${label:-media}" "$target" "$attopt" "$cmd" "$capture" "$gate" "$pool" "${label:-media}" "$srcopt")
    case "$_body" in
        *"'"*) die "media_bracket: the bracket generated for this job contains a single quote, which cannot be quoted for sh -c. Something reached it that the name validation should have refused: $_body" ;;
    esac
    printf "/bin/sh -c '%s'" "$_body"
}

# THE ENVELOPE IS A SCRIPT, not 336 characters repeated in every line.
#
# cron refuses a command over 998 bytes and says only "command too long",
# which reaches the operator as an install that rolled back for no stated
# reason. Measured on pve9, 2026-08-30, on an ORDINARY two-relationship host:
# backups at 890 and 889, a source-side prune at 846, a one-source replica at
# 934. A second source on the replica reached 1160 and was refused outright.
#
# The first attempt shortened the PATHS instead, naming them once as crontab
# variables. It bought ~140 bytes and cost more than it bought: a line copied
# out of the crontab and run by hand -- what an admin does to diagnose a job --
# died with `$ZSA_LOG: ambiguous redirect`. Owner's call, and the measurement
# agrees: the envelope is a THIRD of every line and the paths never were the
# problem.
#
# So the envelope moved to zfs-job.sh and the ENGINE COMMAND stays in plain
# sight. The line is self-contained -- copy it, run it, it behaves as cron runs
# it -- nothing is hidden from `crontab -l`, and cron2conf.sh still reads the
# engine call back out of it.
#
# The command goes after `--` and is NOT quoted as a unit: zfs-job.sh execs
# "$@", so the words the generator emitted are the words that run, with no
# second round of shell parsing to get wrong.
# snaponly: one `snapget.sh -s` line per entity, never grouped (see
# build_snaponly_section). No destination argument and no transfer flag -- the
# engine refuses both, and the generator does not even emit them.
emit_snaponly() {
    local e scope tier schedule prefix flags notify cmd
    for e in "${SNAPONLY_ENTITIES[@]+"${SNAPONLY_ENTITIES[@]}"}"; do
        IFS="$SEP" read -r scope tier schedule prefix flags notify <<< "$e"
        cmd="$REPO_DIR/snapget.sh -s -m \"$prefix\""
        [ -n "$flags" ] && cmd="$cmd $(flags_sh "$flags")"
        cmd="$cmd \"$scope\""
        JOB_LINES+=("$(job_cron_line "$schedule" "$cmd" "$notify" "$(pve_guard_spec "${scope%%:*}" "${scope#*:}")")")
        jl_flags get "$flags"; JF_SNAPONLY=1
        case "$scope" in
            ?*:?*) jl_copy get "$notify" "$schedule" "${scope#*:}" "${scope%%:*}" "" 0 0 "" "" ;;
            *) jl_copy get "$notify" "$schedule" "$scope" "" "" 0 0 "" "" ;;
        esac
        jl_end J 1
    done
}

job_cron_line() {
    local schedule="$1" cmd="$2" notify="$3" guard="${4:-}"
    printf '%s %s/zfs-job.sh "%s" --log=%s --notify=%s --detail=%s%s -- %s'         "$schedule" "$REPO_DIR" "$notify" "$CRON_LOG" "$NOTIFY_SCRIPT"         "$DETAIL_LINES" "${guard:+ --pve-guests=$guard}" "$cmd"
}

# PVE GUEST GUARD (owner 2026-10-28, from another cluster's notes; 1.0.x). A guest's
# disk is snapshotted and pruned only where the guest RUNS. After a migration the
# old node holds a pvesr replica: our snapshots there are destroyed by pvesr's
# `recv -F` a second later while the job logs success (measured, CT 990,
# 2026-10-16), and a prune there fights pvesr. The generator cannot know where a
# guest is at run time; it marks WHICH datasets of a line are live guest disks
# and on WHICH host they must live, and zfs-job.sh checks /etc/pve/nodes before
# the engine runs (skip + alarm).
#
# Only datasets this config itself treats as a live SOURCE are marked: a push
# source (not passive -e), a pull source, a snaponly scope -- and a prune of
# exactly such a dataset. A backup target named vm-N-disk-M is never marked, and
# neither is a passive copy, which reads a replica on purpose. A recursive scope
# counts only when its own path is a guest disk (its descendants are that
# guest's). A parent like rpool/data names no guest: on a RECURSIVE line (-R or -r)
# it is marked as a TREE (`tree` in the mark), and zfs-job.sh works out at run time
# which guests of other nodes have a replica under it (owner 2026-10-29, variant A:
# the config keeps its one line; a -R snapshot leaves those disks out, anything
# else waits). `pve_guest_guard = no` ([defaults] or the section) turns it off.
declare -gA GUARD_SCOPES=()
pve_guest_id() {   # <dataset> -> the guest id of vm-N-disk-M / subvol-N-disk-M
    local b="${1##*/}" id
    case "$b" in
        vm-*-disk-*)     id="${b#vm-}" ;;
        subvol-*-disk-*) id="${b#subvol-}" ;;
        *) return 1 ;;
    esac
    id="${id%%-*}"
    case "$id" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$id"
}
# #R3 (a production host 2026-12-15): a freezing source over a VM whose qemu-guest-agent is not
# enabled in its config was found only by the first run (every run then degrades to a '_crash_'
# snapshot, rc 8; with ',strict' none). Read-only, at render: the VM disks under a LOCAL freezing source are listed
# and each VM whose config has no 'agent: 1' / 'enabled=1' is named once. Only the config is read:
# whether the agent answers inside the guest is still found by the run. A remote source (pull)
# is not reachable from here; a container has no agent and is not named.
declare -gA QUIESCE_AGENT_SEEN=()
quiesce_agent_check() {   # <local dataset> <context> [quiesce_skip]
    local ds="$1" d id conf a bad="" unread="" pdir="${QUIESCE_PVE_DIR:-/etc/pve}" skip=" ${3//,/ } "
    [ -d "$pdir/qemu-server" ] || return 0
    [ -z "${QUIESCE_AGENT_SEEN["$ds"]+x}" ] || return 0
    QUIESCE_AGENT_SEEN["$ds"]=1
    while IFS= read -r d; do
        id="$(pve_guest_id "$d")" || continue
        conf="$pdir/qemu-server/$id.conf"
        [ -f "$conf" ] || continue
        case " $bad $unread $skip " in *" $id "*) continue ;; esac
        # #P12 (2026-12-20): run as the delegated account, /etc/pve/qemu-server/*.conf is
        # 0640 root:www-data -- unreadable is NOT "no agent" (VM 100 had one and was named).
        if ! a="$(sed -n '/^\[/q; s/^agent:[[:space:]]*//p' "$conf" 2>/dev/null)"; then
            unread="${unread:+$unread }$id"; continue
        fi
        a="${a%%$'\n'*}"
        case ",$a," in ,1,*|*,enabled=1,*) ;; *) bad="${bad:+$bad }$id" ;; esac
    done < <(zfs list -H -o name -r "$ds" 2>/dev/null)
    [ -z "$bad" ] || warn "$2: quiesce is set, but VM $bad has no qemu-guest-agent enabled ('agent:' in $pdir/qemu-server/ID.conf) -- the run cannot freeze it: it takes a crash-consistent '_crash_' snapshot (rc 8), with ',strict' none. Fix: qm set ID --agent enabled=1, the agent installed in the guest, the VM restarted; or leave that VM unfrozen: zfs-backup.sh quiesce-skip RELATIONSHIP --vm=ID"
    [ -z "$unread" ] || echo "gen-cron.sh: note: $2: the agent setting of VM $unread was NOT checked -- $pdir/qemu-server/ID.conf is not readable by $(id -un 2>/dev/null || echo this account) (root reads it); the run itself asks the guest" >&2
    return 0
}
pve_guard_mark() {   # <host, "" = this one> <dataset> <engine flags> <section> <template>
    local host="${1#*@}" ds="$2" raw
    case " $3 " in *" -e "*) return 0 ;; esac
    if ! pve_guest_id "$ds" >/dev/null; then
        case " $3 " in *" -R "*|*" -r "*) ;; *) return 0 ;; esac     # a tree, see above
    fi
    if resolve_field_v raw pve_guest_guard "$4" "$5" defaults; then
        case "$(trim "$raw" | tr '[:upper:]' '[:lower:]')" in
            no)  return 0 ;;
            yes) ;;
            *)   die "[$4]: pve_guest_guard = '$raw' -- expected 'yes' or 'no'" ;;
        esac
    fi
    # pve_node: the PVE node name of a REMOTE host given by address. A delegated
    # account cannot map an address to a node (corosync.conf and .members are not
    # readable to it, measured on pve2 2026-10-28, and the DNS there answered
    # 'pve1' with a wildcard), so a collector that reaches pve1 by its address
    # names the node here; the line then carries the node instead of the address.
    local node=""
    if [ -n "$host" ] && resolve_field_v node pve_node "$4" "$5" ""; then
        node="$(trim "$node")"
        [[ "$node" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] || die "[$4]: pve_node = '$node' is not a node name"
    fi
    GUARD_SCOPES["$host|$ds"]="${node:-$host}"
}
pve_guard_spec() {   # <host, "" = this one> <dataset>... -> "node-or-host:id,id" for the marked ones, or nothing
    local host="${1#*@}" d id ids="" where=""
    shift
    for d in "$@"; do
        [ -n "${GUARD_SCOPES["$host|$d"]+x}" ] || continue
        where="${GUARD_SCOPES["$host|$d"]}"
        id="$(pve_guest_id "$d")" || id=tree
        case ",$ids," in *",$id,"*) ;; *) ids="${ids:+$ids,}$id" ;; esac
    done
    [ -n "$ids" ] && printf '%s:%s' "$where" "$ids"
    return 0
}
prune_guard_spec() {   # <prune scope [user@]host:path or path>
    case "$1" in
        *:*) pve_guard_spec "${1%%:*}" "${1#*:}" ;;
        *)   pve_guard_spec "" "$1" ;;
    esac
}
pve_guard_key() {   # <dataset> -> its guest id when marked as a local source (a grouping key part)
    [ -n "${GUARD_SCOPES["|$1"]+x}" ] && pve_guest_id "$1"
    return 0
}

# Inline prune: one delsnaps line per (schedule,pattern,retain,recursive) group,
# listing every member dataset BY FULL PATH.
#
# -R appears here only when the section said 'recursive =' (REV-20260807-054).
# It is never inferred: a group of separately named datasets that happen to
# share a parent is still a list, not a subtree, and collapsing it to a sweep
# would prune snapshots nobody named.
# CONFIG v4's '-' ("no pattern", every family) as delsnaps.sh spells it: an
# EMPTY prefix (R5-2, 2026-10-04). check-snap-age.sh understands '-' itself;
# delsnaps.sh does not -- it matches the argument as a literal prefix, so '-'
# selected only names starting with a dash, i.e. nothing, and the prune
# reported success while deleting nothing. Measured while making passive-flat
# prefixless: its inline prune rendered `"hdd/lab/ct-201" "-" -H168`. The GFS
# ladder never hit this because it prunes on gfs_pattern, which is omitted
# (empty) for a prefixless ladder rather than spelled '-'.
# FOREIGN SNAPSHOTS ARE PRUNED LIKE OUR OWN (U4, owner 2026-10-06: "obce
# migawki powinny byc ciete jak wlasne"). On a backup collector every pull
# carries -I, so whatever the source holds between two of our snapshots lands
# here too -- a manual snapshot, another tool's family -- and no prune line
# ever named it: it stayed for good (measured on the a<b<>c lab).
#
# A delsnaps.sh line with NO pattern takes every snapshot that is not
# protected by -P. So the FINEST tier's line on such a path loses its pattern
# and gains `-P "<family>:all"` for every OTHER family a prune line on the same
# path names: those keep their own rules untouched, and the finest tier now
# counts its own family AND everything foreign together -- a foreign snapshot
# lives exactly as long as an hourly would ("the 24 newest" of the two). The
# newest snapshot, which is the next pull's base, is always among those kept,
# own or foreign. A GFS ladder on the path is the carrier instead (it already
# buckets every family it matches). The replica families (any [replica:]
# prefix here, and add-replica's default replica_) keep their 2 newest -- the
# newest is a medium's next base -- and stop growing for ever.
#
# The finest tier is the one whose retention flag has the smallest unit
# (H < D < W < M < Y, case-insensitive); a tie goes to the first. Remote scopes
# never get here (refused where the field is read).
retain_rank() {   # <retain flags> -> 1 (hours) .. 5 (years), 9 unknown
    case "${1#-}" in
        [Hh]*) echo 1 ;; [Dd]*) echo 2 ;; [Ww]*) echo 3 ;; [Mm]*) echo 4 ;; [Yy]*) echo 5 ;; *) echo 9 ;;
    esac
}
apply_foreign_prune() {
    local scope i s t p r rank best bestrank kind carrier_pat fprot pair sp spat pfx e
    for scope in "${!FOREIGN_SCOPES[@]}"; do
        best=""; bestrank=99; kind=""; carrier_pat=""
        for i in "${!GFS_PRUNE_SEC_ENTITIES[@]}"; do
            IFS="$SEP" read -r s p _ <<< "${GFS_PRUNE_SEC_ENTITIES[$i]}"
            [ "$s" = "$scope" ] && { best=$i; kind=gfs; carrier_pat="$p"; break; }
        done
        if [ -z "$kind" ]; then
            for i in "${!INLINE_PRUNE_ENTITIES[@]}"; do
                IFS="$SEP" read -r s t p r _ <<< "${INLINE_PRUNE_ENTITIES[$i]}"
                [ "$s" = "$scope" ] || continue
                rank=$(retain_rank "$r")
                [ "$rank" -lt "$bestrank" ] && { bestrank=$rank; best=$i; kind=inline; carrier_pat="$p"; }
            done
            for i in "${!PRUNE_SEC_ENTITIES[@]}"; do
                IFS="$SEP" read -r s t p r _ <<< "${PRUNE_SEC_ENTITIES[$i]}"
                [ "$s" = "$scope" ] || continue
                rank=$(retain_rank "$r")
                [ "$rank" -lt "$bestrank" ] && { bestrank=$rank; best=$i; kind=sec; carrier_pat="$p"; }
            done
        fi
        if [ -z "$kind" ]; then
            warn "'$scope': prune_foreign = yes, but no prune line covers that path -- foreign snapshots there are NOT pruned"
            continue
        fi
        # Everything else a prune line names on this path keeps its own rule.
        declare -A _seen=(); fprot=""
        for pair in "${SCOPE_PATTERNS[@]}"; do
            IFS="$SEP" read -r sp spat <<< "$pair"
            [ "$sp" = "$scope" ] || continue
            case "$spat" in ''|-) continue ;; esac
            [ "$spat" = "$carrier_pat" ] && continue
            [ -n "${_seen[$spat]:-}" ] && continue
            _seen[$spat]=1
            fprot="${fprot}-P \"${spat}:all\" "
        done
        for e in "${REPLICA_ENTITIES[@]+"${REPLICA_ENTITIES[@]}"}" "x${SEP}x${SEP}x${SEP}x${SEP}replica_"; do
            IFS="$SEP" read -r _ _ _ _ pfx _ <<< "$e"
            [ -n "$pfx" ] && [ -z "${_seen[$pfx]:-}" ] || continue
            _seen[$pfx]=1
            fprot="${fprot}-P \"${pfx}:2\" "
        done
        unset _seen
        # REV-20261024-174: the EXACT set added here, for the installer's guard
        # (zfs-backup.sh foreign_protections_kept) -- shape alone is not provenance.
        [ -n "${GEN_CRON_FOREIGN_REPORT:-}" ] && printf '%s\t%s\n' "$scope" "$fprot" >> "$GEN_CRON_FOREIGN_REPORT"
        case "$kind" in
            gfs)    GFS_PRUNE_SEC_ENTITIES[$best]="$(foreign_rewrite "${GFS_PRUNE_SEC_ENTITIES[$best]}" 2)${SEP}${fprot}" ;;
            inline) INLINE_PRUNE_ENTITIES[$best]="$(foreign_rewrite "${INLINE_PRUNE_ENTITIES[$best]}" 3)${SEP}${fprot}" ;;
            sec)    PRUNE_SEC_ENTITIES[$best]="$(foreign_rewrite "${PRUNE_SEC_ENTITIES[$best]}" 3)${SEP}${fprot}" ;;
        esac
    done
}
# Replace field N (1-based) of a SEP-joined entity with "-" (no pattern).
# Split by hand: `read -a` drops TRAILING empty fields (an unset pair_label),
# and the protections appended after the entity would then land in its slot.
foreign_rewrite() {   # <entity> <field number>
    local rest="$1" n="$2" out="" f i=1
    while :; do
        if [[ "$rest" == *"$SEP"* ]]; then
            f="${rest%%"$SEP"*}"; rest="${rest#*"$SEP"}"
            [ "$i" -eq "$n" ] && f="-"
            out="${out}${f}${SEP}"; i=$((i + 1))
        else
            [ "$i" -eq "$n" ] && rest="-"
            out="${out}${rest}"; break
        fi
    done
    printf '%s' "$out"
}

delsnaps_pattern() {   # <config pattern> -> delsnaps.sh pattern argument
    if [ "$1" = "-" ]; then printf ''; else printf '%s' "$1"; fi
}

emit_inline_prune() {
    local key list ds tier pattern retain schedule notify recursive pairlbl gfs fprot
    for key in "${INLINE_PRUNE_GROUP_ORDER[@]}"; do
        list="${INLINE_PRUNE_GROUPS[$key]}"
        local -a members=()
        IFS="$LSEP" read -ra members <<< "${list%${LSEP}}"
        IFS="$SEP" read -r ds tier pattern retain schedule notify recursive pairlbl gfs fprot <<< "${members[0]}"

        local -a targets=()
        local m mds mtier mpat mret msch mnot mrec mlbl mgfs
        for m in "${members[@]}"; do
            IFS="$SEP" read -r mds mtier mpat mret msch mnot mrec mlbl mgfs <<< "$m"
            targets+=("$mds")
        done
        local joined
        joined="$(IFS=,; printf '%s' "${targets[*]}")"

        local rflag="" lflag="" gflag=""
        [ "$recursive" = "1" ] && rflag="-R "
        [ "$gfs" = "1" ] && gflag="-G "
        [ -n "$pairlbl" ] && lflag="-L $pairlbl "
        local cmd="$REPO_DIR/delsnaps.sh ${gflag}${rflag}${lflag}${fprot}${PROTECT_FLAGS}\"$joined\" \"$(delsnaps_pattern "$pattern")\" $retain"
        RETAIN_LINES+=("$(job_cron_line "$schedule" "$cmd" "$notify" "$(pve_guard_spec "" "${targets[@]}")")")
        jl_prune snapshots "$notify" "$schedule" "$joined" "$([ "$recursive" = 1 ] && echo 1 || echo 0)" "$(delsnaps_pattern "$pattern")" "" "$pairlbl"
        jl_end R "$joined"
    done
}

# Prune sections: one standalone delsnaps line per tier. recursive -> -R,
# clear_cut -> -F. Additive; no cross-check against inline prune (B semantics).
emit_prune_sections() {
    local e scope tier pattern retain schedule notify recursive clearcut sshflags pairlbl tgfs fprot
    for e in "${PRUNE_SEC_ENTITIES[@]}"; do
        IFS="$SEP" read -r scope tier pattern retain schedule notify recursive clearcut sshflags pairlbl tgfs fprot <<< "$e"
        local flag="" fflag="" sflag="" lflag=""
        [ "$tgfs" = "1" ] && flag="-G "
        [ "$recursive" = "1" ] && flag="${flag}-R "
        [ "$clearcut" = "1" ] && fflag="-F "
        [ -n "$sshflags" ] && sflag="$sshflags "
        [ -n "$pairlbl" ] && lflag="-L $pairlbl "
        local cmd="$REPO_DIR/delsnaps.sh ${flag}${fflag}${lflag}${sflag}${fprot}${PROTECT_FLAGS}\"$scope\" \"$(delsnaps_pattern "$pattern")\" $retain"
        RETAIN_LINES+=("$(job_cron_line "$schedule" "$cmd" "$notify" "$(prune_guard_spec "$scope")")")
        jl_prune_section
    done
}

# gfs=yes sections: one combined delsnaps.sh -G line per section, covering
# every contributing tier's retain count at once (see build_prune_section).
emit_gfs_prune_sections() {
    local e scope pattern retain schedule notify recursive clearcut sshflags pairlbl fprot
    for e in "${GFS_PRUNE_SEC_ENTITIES[@]}"; do
        IFS="$SEP" read -r scope pattern retain schedule notify recursive clearcut sshflags pairlbl fprot <<< "$e"
        local flag="" fflag="" sflag="" lflag=""
        [ "$recursive" = "1" ] && flag="-R "
        [ "$clearcut" = "1" ] && fflag="-F "
        [ -n "$sshflags" ] && sflag="$sshflags "
        [ -n "$pairlbl" ] && lflag="-L $pairlbl "
        local cmd="$REPO_DIR/delsnaps.sh -G ${flag}${fflag}${lflag}${sflag}${fprot}${PROTECT_FLAGS}\"$scope\" \"$(delsnaps_pattern "$pattern")\" $retain"
        RETAIN_LINES+=("$(job_cron_line "$schedule" "$cmd" "$notify" "$(prune_guard_spec "$scope")")")
        jl_prune_section
    done
}

# Monitor: one check-snap-age.sh line per (schedule,pattern,warn,crit,recursive)
# group, listing every member scope BY FULL PATH (comma list). recursive=1 ->
# -R, mirroring the [prune:] section it rode in on.
#
# Unlike send/prune lines (plain "cmd || notify", any failure alerts equally),
# a monitor line reads the exit code and alerts with DIFFERENT wording per
# outcome, following the Nagios convention check-snap-age.sh implements:
#
#   0 OK       -- silent.
#   1 WARNING  -- routed to $WARN_SCRIPT, which only queues it (no mail) for
#                 alert-digest.sh to summarize once a day. Not urgent enough
#                 to interrupt anyone, but worth a same-day record.
#   2 CRITICAL -- emails the "<tier> stale" text via $NOTIFY_SCRIPT: a
#                 snapshot really is too old. $NOTIFY_SCRIPT rate-limits
#                 repeats of the identical message, so a stuck CRITICAL pages
#                 once, not once per cron tick.
#   >=3        -- emails the "<tier> monitor BROKEN" text instead. This covers
#                 UNKNOWN (3) from the script itself (bad threshold, missing
#                 zfs, dataset gone) AND shell-level failures the script never
#                 got to report: 126 (not executable), 127 (not found).
#
# Splitting >=3 from 2 is the whole point: both page, but they say different
# things and need different fixes. Collapsing them (the old "exit >= 2" test)
# produced a mail claiming snapshots were stale when the truth was that the
# script had no execute bit and never ran -- and, worse, a typo'd threshold
# exits 1, which that same test swallowed silently while the check verified
# nothing at all, indefinitely.
#
# EVERY command in the line redirects stderr to $CRON_LOG, the notify calls
# included -- not just the check. cron mails whatever a job writes to stdout OR
# stderr, and the notify scripts are not silent: notify-fail.sh reports its own
# cooldown suppression ("suppressed repeat within cooldown") on stderr. With the
# redirect on the check alone, a monitor sitting at CRITICAL therefore sent a
# raw cron mail on EVERY tick -- 96 a day per monitor at */15 -- which is the
# exact flood the rate-limiting inside notify-fail.sh exists to prevent. The
# same applies to the "|| notify" job and prune lines above, for the same reason.
# Do not drop these redirects; a host with MAILTO="" set merely hides the
# symptom, and not every host has it.
# monitor_since (U137 C2, owner 2026-11-01, variant C): the epoch at which this tier of the
# relationship STARTED -- written once by zfs-backup.sh when the relationship or the tier is
# created and never moved. Relationships take no snapshot at creation any more, so until a
# tier's first cron run there is nothing to measure; with -S the monitor measures from
# whichever is later, the newest matching snapshot or this start. A family older than the
# relationship (leftovers, an old cron's weekly) then reads as WAITING, not stale, until the
# first own snapshot -- unless its age from the start passes warn/crit (a first run that never came). Absent = empty = no -S, the line exactly as before.
# #189 (2026-12): a dataset added later carries its own monitor_since in its section; the tier's
# start stays in the template. The LATER of the two counts -- a dataset added after the tier,
# or a tier added after the dataset, is measured from its own start (no section value = the
# template's, exactly as before).
resolve_monitor_since() {   # <section> <template> <context> -> epoch or ""
    local v w=""
    v=""; [ -n "$1" ] && ini_has "$1" monitor_since && v="$(ini_get "$1" monitor_since)"
    [ -n "$2" ] && ini_has "$2" monitor_since && w="$(ini_get "$2" monitor_since)"
    case "$v" in ''|*[!0-9]*) [ -z "$v" ] || die "$3: monitor_since = '$v' -- an epoch (seconds), written by zfs-backup.sh" ;; esac
    case "$w" in ''|*[!0-9]*) [ -z "$w" ] || die "$3: monitor_since = '$w' -- an epoch (seconds), written by zfs-backup.sh" ;; esac
    if [ -n "$w" ] && { [ -z "$v" ] || [ "$w" -gt "$v" ]; }; then v="$w"; fi
    printf '%s' "$v"
}

emit_monitor() {
    local key list scope pattern warn crit schedule recursive notify broken warntext pairlbl
    for key in "${MONITOR_GROUP_ORDER[@]}"; do
        list="${MONITOR_GROUPS[$key]}"
        local -a members=()
        IFS="$LSEP" read -ra members <<< "${list%${LSEP}}"
        IFS="$SEP" read -r scope pattern warn crit schedule recursive notify broken warntext pairlbl mexcl mssh msince <<< "${members[0]}"

        local -a targets=()
        local m mscope mpat mwarn mcrit msch mrec mnot mbrk mwtxt mplbl
        for m in "${members[@]}"; do
            IFS="$SEP" read -r mscope mpat mwarn mcrit msch mrec mnot mbrk mwtxt mplbl mexcl2 <<< "$m"
            targets+=("$mscope")
        done
        local joined
        joined="$(IFS=,; printf '%s' "${targets[*]}")"

        local flag="" lflag=""
        [ "$recursive" = "1" ] && flag="-R "
        # REV-045: while the relationship is paused, its staleness IS the
        # expected state -- check-snap-age -L reports OK-paused instead of
        # paging every monitor interval for a backup that was stopped on
        # purpose. Resume restores normal thresholds with no other change.
        [ -n "$pairlbl" ] && lflag="-L $pairlbl "
        # -x exclusions ride ahead of the positional args; comma list from the
        # config's monitor_exclude, one flag per prefix. Empty = no flags,
        # byte-identical line to before the field existed.
        local xflags="" _mx
        if [ -n "${mexcl:-}" ]; then
            for _mx in ${mexcl//,/ }; do xflags+="-x $_mx "; done
        fi
        # ssh options (a remote scope only, REV-20261017-152): the section's
        # ssh_flags, already linted to the five options check-snap-age.sh accepts.
        local sflags=""; [ -n "${mssh:-}" ] && sflags="$mssh "
        # -S <epoch> (U137 C2): measured from the later of the newest snapshot and the
        # tier's start. Absent = the line exactly as before.
        local sinceflag=""; [ -n "${msince:-}" ] && sinceflag="-S $msince "
        # One line per group, unless the dataset list makes it longer than cron
        # takes (998 bytes per command): then the list is split over as many lines
        # as it needs, each with the same flags, thresholds and alerts. A remote
        # group carries its ssh options on every line, so three datasets of a
        # snaponly relationship already reached 1001 bytes (Site-A pve2 ->
        # pve1, 2026-10-25: add-source refused, config and cron restored).
        local -a chunk=() lines_out=()
        local t try line=""
        monitor_line() {   # <comma list> -> the whole cron line in $REPLY
            local c="$REPO_DIR/check-snap-age.sh ${flag}${lflag}${xflags}${sinceflag}${sflags}\"$1\" \"$pattern\" $warn $crit"
            # #224 (Site-A pve2 -> pve1, 2026-12-09): 15 remote monitors of one relationship
            # started in the same second; the source's sshd (MaxStartups 10:30:100) throttled
            # and dropped some -- "could not reach ... (exit 255)", UNKNOWN, ~1000 times. A
            # remote line of a "*/N * * * *" schedule takes the next minute of the N-minute
            # window per peer: */N, 1-59/N, 2-59/N... Same cadence; the first line unchanged.
            # Only when a line is EMITTED (_mon_emit): the 990-byte split is measured on the
            # plain schedule, so the datasets fall into the same lines as before (+5 bytes at
            # most, under cron's 998).
            local schedule="$schedule" _sk _sn
            if [ "${_mon_emit:-0}" = 1 ] && [ -n "${mssh:-}" ] && [[ "$schedule" =~ ^\*/([0-9]+)\ \*\ \*\ \*\ \*$ ]]; then
                _sn="${BASH_REMATCH[1]}"; _sk="${pairlbl:-}|${mssh}"
                if [ "$_sn" -ge 2 ] && [ "$_sn" -le 59 ] && [ $(( ${MON_STAGGER[$_sk]:-0} % _sn )) -gt 0 ]; then
                    schedule="$(( ${MON_STAGGER[$_sk]:-0} % _sn ))-59/$_sn * * * *"
                fi
            fi
            # The verdict is CAPTURED and handed to the notify script, not just
            # appended to the log. check-snap-age.sh already prints the dataset, the
            # pattern, the newest snapshot, its real age and both thresholds -- all
            # of it was going to cron.log while the mail carried only the label from
            # this config, which tells the reader nothing they can act on. It still
            # reaches cron.log too; nothing is lost.
            REPLY="$schedule d=\$($c 2>&1); rc=\$?; [ -n \"\$d\" ] && echo \"\$d\" >>$CRON_LOG; [ \$rc -eq 1 ] && $WARN_SCRIPT \"$warntext\" \"\$d\" 2>>$CRON_LOG; [ \$rc -eq 2 ] && $NOTIFY_SCRIPT \"$notify\" \"\$d\" 2>>$CRON_LOG; [ \$rc -ge 3 ] && $NOTIFY_SCRIPT \"$broken\" \"\$d\" 2>>$CRON_LOG"
        }
        monitor_push() {   # <comma list> -> MONITOR_LINES; a remote line moves its peer's next minute (#224)
            _mon_emit=1 monitor_line "$1"
            MONITOR_LINES+=("$REPLY")
            [ -n "${mssh:-}" ] && MON_STAGGER["${pairlbl:-}|${mssh}"]=$(( ${MON_STAGGER["${pairlbl:-}|${mssh}"]:-0} + 1 ))
            return 0
        }
        monitor_line "$joined"
        if [ "$(cron_cmd_bytes "$REPLY")" -le 990 ] || [ "${#targets[@]}" -lt 2 ]; then
            monitor_push "$joined"
        else
            for t in "${targets[@]}"; do
                try="$(IFS=,; printf '%s' "${chunk[*]+${chunk[*]},}$t")"
                monitor_line "$try"
                if [ "$(cron_cmd_bytes "$REPLY")" -gt 990 ] && [ "${#chunk[@]}" -gt 0 ]; then
                    monitor_push "$(IFS=,; printf '%s' "${chunk[*]}")"
                    chunk=("$t")
                else
                    chunk+=("$t")
                fi
            done
            monitor_push "$(IFS=,; printf '%s' "${chunk[*]}")"
        fi
    done
}

# Bookmark prune: one delsnaps.sh -B line per (schedule,pattern,age,recursive)
# group, listing every member scope BY FULL PATH. Not monitored (check-snap-
# age.sh watches snapshot staleness, not bookmarks) and not part of the
# same-scope pattern-overlap check (different ZFS object type than snapshots).
# One cron line per [replica:] section. Never grouped: each replica names its
# own medium, and the import/export bracket wraps the whole line, so merging two
# would either export a pool the other still needs or skip the other every time
# one disk is out. That is the same reason 'media' sits in the send group key.
emit_replicas() {
    local e name source dst schedule prefix notify media recursive hist flags cmd
    local mwarn mcrit mnotify mwarntext mbroken mcmd mtargets passive fam rotate rnotify rbroken beep
    local -a srcs=(); local s one
    # With a replica on the new module every crontab line is checked by its label, so no two
    # replicas may have the same one (without notify the label is the name).
    local -A _labels=()
    for e in "${REPLICA_ENTITIES[@]+"${REPLICA_ENTITIES[@]}"}"; do
        IFS="$SEP" read -r name _ _ _ _ notify _ <<< "$e"
        case "${REPLICA_NEW[$name]:+x}$notify" in x*$'\t'*) die "[replica:$name] is on the new module and its notify holds a tab -- take it out" ;; esac
        s="${_labels[$notify]:-}"; _labels[$notify]="$name"
        [ -n "$s" ] && [ "${#REPLICA_NEW[@]}" -gt 0 ] || continue
        die "[replica:$name] and [replica:$s] have the same job label '$notify', and this host has a replica on the new module -- give each its own notify"
    done
    for e in "${REPLICA_ENTITIES[@]+"${REPLICA_ENTITIES[@]}"}"; do
        IFS="$SEP" read -r name source dst schedule prefix notify media recursive hist flags mwarn mcrit mnotify mwarntext mbroken passive guids on_insert keep vacuum rotate rnotify rbroken beep <<< "$e"
        # What the gate and the monitor look for: the replica's own family, or
        # with passive = yes any snapshot ("-", as check-snap-age and the gate read it).
        fam="$prefix"; [ "$passive" = 1 ] && fam="-"
        IFS=',' read -ra srcs <<< "$source"
        # REV-20261112-194 F1: A REPLICA SOURCE IS LOCAL, and ZFS allows ':' in a
        # dataset name (tank/data:part). snapget.sh reads everything before the
        # first ':' of a source as [user@]host, so such a name went to ssh while
        # the media gate checked it literally -- two programs, two datasets. An
        # empty host part (':tank/data:part') is the engine's own spelling of
        # "local, no ssh", so a list holding any ':' gets that prefix on every
        # engine argument. Lines without a ':' stay byte-identical.
        local lp=""
        for s in "${srcs[@]}"; do case "$s" in *:*) lp=":" ;; esac; done
        # ONE ENGINE CALL PER SOURCE, ALL INSIDE ONE BRACKET.
        #
        # The shape depends on the count, and deliberately:
        #
        #   one source  ->  CMD; m=$?
        #                   byte-identical to what every deployed host already
        #                   carries. A list is a new capability; it is not a
        #                   reason to rewrite every existing replica line.
        #
        #   several     ->  m=0; CMD; r=$?; [ $m -eq 0 ] && m=$r; CMD; r=$? ...
        #                   THE FIRST NON-ZERO WINS. A later success must not
        #                   mask an earlier failure: m is what detach is told
        #                   through --engine-rc, and a zero there advances the
        #                   record that says this medium is current. One
        #                   dataset that failed to copy is one dataset the
        #                   medium is NOT current for.
        #
        # Every source is still attempted even after one fails -- the same
        # reason a flat -R send does not abort its siblings.
        cmd=""
        # keep = N (W18): after a successful copy the medium keeps the N newest of the
        # replica's family under <dst>/<source>; its rc folds into the copy's.
        # vacuum (#42): one delsnaps per family, joined with && -- a failed prune stops
        # the rest of this run's pruning (pruning less is the safe side) and its rc folds
        # into the copy's; the next run prunes again.
        local _keepcmd="" _vt _vd
        # -A (#99): before the first copy of a source that has no snapshot yet, <dst>/<source>
        # does not exist -- nothing to prune, not a failed run.
        _vd="$REPO_DIR/delsnaps.sh -A$([ "$recursive" = 1 ] && printf ' -R')"
        if [ -n "$keep" ]; then
            _keepcmd="$_vd \"$dst/%s\" \"$prefix\" -M$keep"
        elif [ -n "$vacuum" ]; then
            local _vprev=7
            for _vt in $vacuum; do
                [ "${_vt%:*}" = prev_ ] && { _vprev=${_vt##*:}; continue; }
                _keepcmd="${_keepcmd:+$_keepcmd && }$_vd \"$dst/%s\" \"${_vt%:*}\" -M${_vt##*:}"
            done
            # #S1: the renamed old copies, proven by their own GUID (-S); see the vacuum check.
            _keepcmd="${_keepcmd:+$_keepcmd && }$_vd -S \"$dst/%s\" \"prev_\" -M$_vprev"
        fi
        if [ "${#srcs[@]}" -le 1 ]; then
            cmd="$(replica_engine_cmd "$prefix" "$recursive" "$hist" "$flags" "$lp$source" "$dst" "$passive" "$keep" "$vacuum")"
            if [ -n "$_keepcmd" ]; then
                cmd="$cmd; m=\$?; [ \$m -eq 0 ] && { $(medium_prune "$_keepcmd" "$source"); m=\$?; }"
                [ "$media" = removable ] || cmd="$(sh_subshell "$cmd; exit \$m")"
            elif [ "$media" = removable ]; then
                cmd="$cmd; m=\$?"
            fi
            cmd="$(media_bracket "$media" "$dst" "$name" "$cmd" "$source" "$fam" 1 "$guids" "$recursive")"
        else
            # A LOOP, not the engine call repeated. Same reason as the comma
            # list above: cron refuses a command over 998 bytes, and repeating
            # the whole invocation costs ~130 bytes per source against ~27 for
            # one more quoted dataset in the `for` list. Measured on pve9,
            # 2026-08-30: the ONE-source line is already 934 characters, so the
            # repeated form put two sources at 1160 and cron said
            # "command too long".
            local quoted=""
            for s in "${srcs[@]}"; do quoted="$quoted \"$s\""; done
            # replica_engine_cmd quotes its source argument, so passing the
            # literal $s yields "$s" in the emitted line -- expanded by the
            # shell cron runs it in, and quoted there, which is what we want.
            one="$(replica_engine_cmd "$prefix" "$recursive" "$hist" "$flags" "$lp"'$s' "$dst" "$passive" "$keep" "$vacuum")"
            if [ -n "$_keepcmd" ]; then
                one="$one; r=\$?; [ \$r -eq 0 ] && { $(medium_prune "$_keepcmd" '$s'); r=\$?; }"
                cmd="m=0; for s in${quoted}; do $one; [ \$m -eq 0 ] && m=\$r; done"
            else
                cmd="m=0; for s in${quoted}; do $one; r=\$?; [ \$m -eq 0 ] && m=\$r; done"
            fi
            if [ "$media" = removable ]; then
                cmd="$(media_bracket "$media" "$dst" "$name" "$cmd" "$source" "$fam" 1 "$guids" "$recursive")"
            else
                # NO BRACKET, so nothing else would carry the folded status out:
                # the line's rc would be that of the last `[ $m -eq 0 ]` test,
                # which is not the engines' verdict. A subshell that exits $m is
                # the whole of what the bracket contributes here.
                cmd="$(sh_subshell "$cmd; exit \$m")"
            fi
        fi
        if [ "$REPLICA_RECORD" = "$name" ]; then replica_record; return 0; fi
        if [ "$REPLICA_ANCHORS" -eq 1 ]; then
            [ -z "${REPLICA_NEW[$name]:-}" ] || for s in "${srcs[@]}"; do printf 'anchor\t%s\t%s\t%s\n' "$dst" "$s" "$guids"; done
            continue
        fi
        # OVER CRON'S LIMIT: THE LINE NAMES THE REPLICA, NOT ITS COMMAND (W11).
        # The source list rides in a replica's line three times (attach, the
        # loop, detach), so its length grows with the sources: ten of them on
        # pve9b, 2026-10-11, made 1029 bytes and the install rolled back. Such a
        # line calls `zfs-backup.sh run-replicas --name=NAME --inner`, which
        # renders this same config with --replica-full and runs the full command
        # -- one source of truth, no limit, the label (and so the log, F2, F6)
        # unchanged. A line that fits stays byte-identical to what hosts carry.
        if [ "$REPLICA_FULL" -eq 0 ]; then
            local _full; _full="$(job_cron_line "* * * * *" "$cmd" "$notify")"
            _full="${_full#"* * * * * "}"
            # The new module has only this form; --replica-full still gives the full line, which is
            # what the guards read and what it must do (zfs-backup.sh replica-module compares).
            if [ -n "${REPLICA_NEW[$name]:-}" ] || [ "$(cron_cmd_bytes "$_full")" -gt "$CRON_CMD_MAX" ]; then
                cmd="$REPO_DIR/zfs-backup.sh run-replicas --name=$name --inner"
            fi
        fi
        if [ "$schedule" = on-insert ]; then
            # A comment: cron skips it, run-replicas strips the marker and runs it.
            JOB_LINES+=("$(job_cron_line "#on-insert" "$cmd" "$notify")")
            jl_replica on-insert
        else
            JOB_LINES+=("$(job_cron_line "$schedule" "$cmd" "$notify")")
            jl_replica "$schedule"
            [ "$on_insert" = 1 ] && { JOB_LINES+=("$(job_cron_line "#on-insert" "$cmd" "$notify")"); jl_replica on-insert; }
        fi
        # THE STALENESS MONITOR, in the same shape as every other monitor line
        # (rc 1 warn, 2 crit, >=3 broken), so `monitor`, the queue and the daily
        # digest take it as they are. A REMOVABLE medium is usually not in the
        # machine, so its age is the gate's record of when it was last proved
        # current; a FIXED one always is, and every run stamps a new replica
        # snapshot on it, so the ordinary check-snap-age reads the copy itself.
        # A RECURSIVE replica is watched with -R, as a recursive relation is: a
        # source like hdd/backups is a container that never holds a snapshot
        # of its own, so checked as a leaf it was a CRITICAL on every run
        # however current the copy (pve10 lab, 2026-10-28); under -R the
        # roots get the empty-container leniency and the real leaves are read.
        replica_mon_line() {   # <comma list> -> the monitor line in $REPLY; a removable one uses $mcmd
            local c="${mcmd:-$REPO_DIR/check-snap-age.sh$([ "$recursive" = 1 ] && printf ' -R') -L $name \"$1\" \"$fam\" $mwarn $mcrit}"
            REPLY="$MONITOR_SCHEDULE_DEFAULT d=\$($c 2>&1); rc=\$?; [ -n \"\$d\" ] && echo \"\$d\" >>$CRON_LOG; [ \$rc -eq 1 ] && $WARN_SCRIPT \"$mwarntext\" \"\$d\" 2>>$CRON_LOG; [ \$rc -eq 2 ] && $NOTIFY_SCRIPT \"$mnotify\" \"\$d\" 2>>$CRON_LOG; [ \$rc -ge 3 ] && $NOTIFY_SCRIPT \"$mbroken\" \"\$d\" 2>>$CRON_LOG"
        }
        if [ -n "$mwarn" ]; then
            if [ "$media" = removable ]; then
                mcmd="$REPO_DIR/zfs-media-gate.sh age \"${dst%%/*}\" \"$name\" --warn $mwarn --crit $mcrit"
            else
                mcmd=""
                # Many sources: split over as many lines as cron needs, like every other
                # monitor (16 sources made one of 1057 bytes, #Z20261224-1).
                mtargets=""
                for s in "${srcs[@]}"; do
                    replica_mon_line "${mtargets:+$mtargets,}$dst/$s"
                    if [ -n "$mtargets" ] && [ "$(cron_cmd_bytes "$REPLY")" -gt 990 ]; then
                        replica_mon_line "$mtargets"; MONITOR_LINES+=("$REPLY")
                        mtargets="$dst/$s"
                    else
                        mtargets="${mtargets:+$mtargets,}$dst/$s"
                    fi
                done
            fi
            replica_mon_line "$mtargets"; MONITOR_LINES+=("$REPLY")
        fi
        # rotate_every (owner 2026-12-12): its own line, its own mail -- independent of the age
        # monitor above (monitor = no does not switch it off: it was asked for by name).
        if [ -n "$rotate" ]; then
            mcmd="$REPO_DIR/zfs-media-gate.sh rotation \"${dst%%/*}\" \"$name\" --every $rotate${guids:+ --guids $guids}${beep:+ --beep $beep}"
            MONITOR_LINES+=("$MONITOR_SCHEDULE_DEFAULT d=\$($mcmd 2>&1); rc=\$?; [ -n \"\$d\" ] && echo \"\$d\" >>$CRON_LOG; [ \$rc -eq 2 ] && $NOTIFY_SCRIPT \"$rnotify\" \"\$d\" 2>>$CRON_LOG; [ \$rc -ge 3 ] && $NOTIFY_SCRIPT \"$rbroken\" \"\$d\" 2>>$CRON_LOG")
        fi
    done
}

# One run of a replica on the new module, for zfs-replica.sh (which says what each fact is), from
# emit_replicas' own variables. Facts it only compares between two reads are here too: an edit of
# any of them between the two is a different replica.
replica_record() {
    local s t w _prev=7
    [ -n "${REPLICA_NEW[$name]:-}" ] || die "--replica-record: the replica '$name' is on the old module (no module = new in its section)"
    printf 'account\t%s\nbin\t%s\ndst\t%s\nmedia\t%s\nguids\t%s\nrecursive\t%s\n' "$(id -un)" "$REPO_DIR" "$dst" "${media:-fixed}" "$guids" "$recursive"
    printf 'schedule\t%s\non_insert\t%s\nnotify\t%s\nmonitor\t%s %s\nrotate\t%s %s\n' "$schedule" "$on_insert" "$notify" "$mwarn" "$mcrit" "$rotate" "$beep"
    for s in "${srcs[@]}"; do printf 'source\t%s\t%s\n' "$s" "$lp$s"; done
    printf 'option\t-e\n'
    [ -n "$vacuum" ] || printf 'option\t-M\n'
    [ "$recursive" = 1 ] && printf 'option\t-R\n'
    local -a words=(); read -r -d '' -a words <<< "$hist $flags" || true
    for w in "${words[@]+"${words[@]}"}"; do printf 'option\t%s\n' "$w"; done
    if [ -n "$vacuum" ]; then
        for t in $vacuum; do
            if [ "${t%:*}" = prev_ ]; then _prev="${t##*:}"; else printf 'prune\t%s\t%s\n' "${t%:*}" "${t##*:}"; fi
        done
        printf 'prune\tprev_\t%s\n' "$_prev"
    fi
    printf 'end\n'
}

# The job list of one replica line, from emit_replicas' own variables: per source the copy, then
# the prunes of its target (keep: one family, vacuum: one per family and prev_).
jl_replica() {   # <schedule or on-insert>
    [ -n "$JOB_LIST" ] || return 0
    local s t rec=0 commas="${source//[!,]/}" fams=0
    # What the engine call adds by itself (mirror, source keep) is asked of its one author.
    local own; own="$(replica_engine_cmd p 0 "$hist" "" s d "${passive:-0}" "$keep" "$vacuum")"
    [ "$recursive" = 1 ] && rec=1
    if [ -n "$keep" ]; then fams=1
    elif [ -n "$vacuum" ]; then
        fams=1; for t in $vacuum; do [ "${t%:*}" = prev_ ] || fams=$((fams + 1)); done
    fi
    for s in "${srcs[@]}"; do
        jl_flags get "$flags"
        [[ "$own" == *" -M"* ]] && JF_MIRROR=1
        [[ "$own" == *" --source-keep=1"* ]] && [ -z "$JF_SKEEP" ] && JF_SKEEP=1
        jl_copy get "$notify" "$1" "$s" "" "$dst" "$rec" "${passive:-0}" "${media:-fixed}" "$guids"
        if [ -n "$keep" ]; then jl_prune replica "$notify" "$1" "$dst/$s" "$rec" "$prefix" "" ""
        elif [ -n "$vacuum" ]; then
            for t in $vacuum; do
                [ "${t%:*}" = prev_ ] || jl_prune replica "$notify" "$1" "$dst/$s" "$rec" "${t%:*}" "" ""
            done
            jl_prune replica "$notify" "$1" "$dst/$s" "$rec" prev_ "" ""
        fi
    done
    jl_end J $(( (${#commas} + 1) * (1 + fams) ))
}

# One engine call for one source of a replica job.
#
# snapget.sh -M since 2026-10-06 (owner: replica onto the same engine as sync,
# "Tak, rob w tej kolejnosci"). A replica copies what THIS host already holds,
# so the source is local and the call is snapget's local form ("src" "dst",
# no host) -- the same code path snapsend took for it, measured in the merge
# study (docs/project). What the switch buys:
#   -M  the medium holds what the collector holds: after the copy it drops
#       every snapshot gone from the source and older than the common base,
#       so it stops growing for ever (it had no retention of its own);
#   the pull's divergence gate: a medium carrying a snapshot newer than the
#       base that the source does not have is refused, where the push
#       overwrote it.
# The #tgt- anchor bookmark is the same one: both engines tag it with
# md5(target, -j), and neither sets -j here.
# The medium's prune command(s) for one source: every %s in the template becomes the
# source (keep = N has one, a vacuum one per family). Not printf: the template is not a
# format, and a source repeated per %s would need as many arguments.
medium_prune() {   # <template> <source>
    local t="$1" out=""
    while [[ "$t" == *%s* ]]; do out="$out${t%%\%s*}$2"; t="${t#*%s}"; done
    printf '%s' "$out$t"
}
replica_engine_cmd() {   # <prefix> <recursive> <hist> <flags> <source> <dst> [passive] [keep] [vacuum]
    local prefix="$1" recursive="$2" hist="$3" flags="$4" src="$5" dst="$6" passive="${7:-0}" keep="${8:-}" vacuum="${9:-}" c
    # passive: -e, no -m -- the newest snapshot already there, whatever family.
    # keep (W18): no -M -- the medium keeps its own N, not the collector's set.
    # vacuum (#42): passive without -M -- what the source dropped stays on the medium.
    if [ "$passive" = 1 ] && [ -n "$vacuum" ]; then c="$REPO_DIR/snapget.sh -e"
    elif [ "$passive" = 1 ]; then c="$REPO_DIR/snapget.sh -e -M"
    # keep + --source-keep=1 (W5, owner 2026-11-12: the source keeps only the newest
    # replica snapshot; the #tgt- bookmark carries the next increment). Not for the -M
    # variant: there the medium mirrors the source, so pruning the source would prune it.
    # REV-20261112-197: --source-keep needs -i (one new snapshot per run on each medium;
    # the safety is the owner stamp in snapget.sh); an explicit history = all / auto:N
    # keeps the source untouched, as before W5.
    elif [ -n "$keep" ] && [ "$hist" = "-i" ]; then c="$REPO_DIR/snapget.sh -m \"$prefix\" --source-keep=1"
    elif [ -n "$keep" ]; then c="$REPO_DIR/snapget.sh -m \"$prefix\""
    else c="$REPO_DIR/snapget.sh -m \"$prefix\" -M"; fi
    [ "$recursive" = "1" ] && c="$c -R"
    [ -n "$hist" ] && c="$c $hist"
    [ -n "$flags" ] && c="$c $(flags_sh "$flags")"
    printf '%s "%s" "%s"' "$c" "$src" "$dst"
}

emit_bookmark_prune() {
    local key list scope pattern age schedule notify recursive pairlbl
    for key in "${BOOKMARK_PRUNE_GROUP_ORDER[@]}"; do
        list="${BOOKMARK_PRUNE_GROUPS[$key]}"
        local -a members=()
        IFS="$LSEP" read -ra members <<< "${list%${LSEP}}"
        IFS="$SEP" read -r scope pattern age schedule notify recursive pairlbl <<< "${members[0]}"

        local -a targets=()
        local m mscope _
        for m in "${members[@]}"; do
            IFS="$SEP" read -r mscope _ <<< "$m"
            targets+=("$mscope")
        done
        local joined
        joined="$(IFS=,; printf '%s' "${targets[*]}")"

        local flag="" lflag=""
        [ "$recursive" = "1" ] && flag="-R "
        # -L goes AFTER -R, matching the other three prune shapes. The order
        # is not cosmetic: cron2conf.sh parses these lines back into a config by
        # literal flag position, and its own comment pins "-L follows -R". Emit
        # them the other way round and the inverse tool silently misreads the
        # scope.
        #
        # -L at all, because this was the ONE prune shape missing it. The owner's
        # requirement was that a pause stops every cron operation of this
        # package, prune included; bookmark prune is the shape that destroys
        # the #tgt- anchors a removable replica needs to come back as an
        # increment, so it was the worst possible one to leave running.
        [ -n "$pairlbl" ] && lflag="-L $pairlbl "
        local cmd="$REPO_DIR/delsnaps.sh -B ${flag}${lflag}\"$joined\" \"$pattern\" $age"
        RETAIN_LINES+=("$(job_cron_line "$schedule" "$cmd" "$notify")")
        jl_prune bookmarks "$notify" "$schedule" "$joined" "$([ "$recursive" = 1 ] && echo 1 || echo 0)" "$pattern" "" "$pairlbl"
        jl_end R "$joined"
    done
}
###############################################################################
#END 3.8

###############################################################################
#BEGIN 4 [BLOCK GENERATION]
###############################################################################
# The block as it is PRINTED: markers included, because stdout is documented to
# be the crontab block itself (`gen-cron.sh > file` has to produce something
# installable).
generate_block() {
    echo "$MARKER_BEGIN"
    generate_block_body
    echo "$MARKER_END"
}

# The same content WITHOUT the markers -- what lib-cron.sh installs, since the
# markers are the library's business and it refuses a body carrying its own
# (a nested marker would make the next block's extent ambiguous).
generate_block_body() {
    echo "# Source: $CONFIG -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead"
    local line
    for line in "${JOB_LINES[@]}"; do echo "$line"; done
    if [ "${#JOB_LINES[@]}" -gt 0 ] && [ "${#RETAIN_LINES[@]}" -gt 0 ]; then
        echo ""
    fi
    for line in "${RETAIN_LINES[@]}"; do echo "$line"; done
    if { [ "${#JOB_LINES[@]}" -gt 0 ] || [ "${#RETAIN_LINES[@]}" -gt 0 ]; } && [ "${#MONITOR_LINES[@]}" -gt 0 ]; then
        echo ""
    fi
    for line in "${MONITOR_LINES[@]}"; do echo "$line"; done
    # NO DIGEST LINE HERE ANY MORE (2026-08-22). It used to be emitted at this
    # point, gated on `[ "${#MONITOR_LINES[@]}" -gt 0 ] && digest_script != none`,
    # and that gate is where pve9 went silent: 15 findings queued since the
    # previous day with `alert-digest` in ZERO crontabs.
    #
    # Every party was behaving correctly. There is ONE digest per host by
    # design, run by root, reading the queue BOTH accounts write; a delegated
    # account must opt out because deploy.sh deliberately never copies
    # alert-digest.sh to it. But a host whose only relationship lives in a
    # delegated account has no root block at all -- so the one party allowed to
    # schedule the digest was never asked, while the account that was asked was
    # right to decline. A boundary, not a bug in any line.
    #
    # The digest was never relationship-scoped in the first place: it summarises
    # the HOST's findings, on the HOST's schedule, into the HOST's one mail a
    # day. So it lives with the other host-level jobs -- the capacity check and
    # the auto-pull -- in deploy.sh's `zfs-backup-host` block, installed by
    # ADOPT so a hand-moved schedule survives. Emitting it from here as well
    # would give a host two digests, which is what pve1 had.
    #
    # digest_script is still parsed (an existing config naming it must not
    # break), and `none` still reads as "this account is not the sender" -- it
    # simply no longer has a line to suppress, because this function no longer
    # writes one.
    :
}
###############################################################################
#END 4

###############################################################################
#BEGIN 5 [IDEMPOTENT CRONTAB INSTALL]
###############################################################################
install_crontab() {
    command -v flock >/dev/null || die "flock command not found"
    command -v crontab >/dev/null || die "crontab command not found"

    # Same discipline as lib-cron.sh's cron_lock_acquire, and for the same
    # reasons -- this used to be a bare `exec 200>"$LOCKFILE"` whose failure
    # was then reported as "another --install is already running", which was
    # simply untrue: nothing was running, the file could not be opened. A lock
    # that misdiagnoses its own failure sends the operator looking for a
    # process that does not exist.
    local lockdir; lockdir="$(dirname "$LOCKFILE")"
    [ -d "$lockdir" ] && [ -w "$lockdir" ] \
        || die "the lock directory $lockdir is missing or not writable by $(id -un 2>/dev/null || echo '?') -- refusing to install rather than locking somewhere another writer would not look. Run deploy.sh to (re)create it (3775 root:zfsalert)."
    # A predictable path in a directory writable by more than one identity is
    # where a symlink can be pre-planted to redirect the open below.
    [ -L "$LOCKFILE" ] && die "$LOCKFILE is a symlink -- refusing to lock through it"
    # Probe with a scoped redirect first: a trailing 2>/dev/null on a bare
    # `exec` would apply to the whole shell permanently, not to the attempt.
    if ! : >"$LOCKFILE" 2>/dev/null; then
        die "could not open the lock file $LOCKFILE$([ -e "$LOCKFILE" ] && printf ' -- it exists but is not writable by %s. A lock file created by an earlier root-side run with a 0644 umask does this; fix once with: chmod 664 %s' "$(id -un 2>/dev/null || echo '?')" "$LOCKFILE")"
    fi
    # The truncate above used the CALLER's umask. Root usually gets here first
    # on a fresh host, and a 0644 root-owned file then locks the account out of
    # its own crontab for good. The setgid group directory scopes WHO shares
    # the lock; the file has to be group-writable for that to mean anything.
    chmod 664 "$LOCKFILE" 2>/dev/null || :
    exec 200>"$LOCKFILE"
    if ! flock -n 200; then
        die "another gen-cron.sh --install is already running (lock: $LOCKFILE) -- retry once it finishes"
    fi

    local me; me=$(id -un)

    # The one check that is gen-cron's own policy rather than the writer's: a
    # crontab with no managed block but with loose snapsend/delsnaps lines in it
    # is somebody's hand-built schedule. Installing next to it runs both, on
    # overlapping schedules -- which is what happened on 192.168.11.11 -- so it
    # refuses and names the lines.
    #
    # Deliberately BEFORE the install: lib-cron.sh preserves everything outside
    # its block, which is exactly why it would happily leave those lines running.
    local current
    current=$(mktemp) || die "mktemp failed"
    cron_read "$me" "$current" || { rm -f "$current"; die "$CRON_ERR"; }
    if ! grep -qE '^# BEGIN zfs-backup-managed' "$current" && [ -s "$current" ]; then
        local conflicts
        # Only lines that RUN: a commented-out line schedules nothing (A6, field
        # 2026-11-05: 25 '#...snapsend' lines of a retired schedule refused the install).
        conflicts="$(grep -vE '^[[:space:]]*#' "$current" | grep -E 'snapsend\.sh|snapget\.sh|delsnaps\.sh|check-snap-age\.sh' || true)"
        if [ -n "$conflicts" ]; then
            {
                echo "gen-cron.sh: error: crontab has no managed block yet, but already contains"
                echo "lines calling snapsend.sh/snapget.sh/delsnaps.sh/check-snap-age.sh (listed below)."
                echo "Appending blindly would run these jobs twice on overlapping schedules --"
                echo "this is exactly what happened on pve1.11 (192.168.11.11) previously."
                echo "Remove or migrate the old lines manually first, then re-run --install."
                echo "--- conflicting existing lines ---"
                printf '%s
' "$conflicts"
            } >&2
            rm -f "$current"
            exit 1
        fi
    fi
    # A host whose managed block still carries the pre-2026-08-22 digest line
    # LOSES it here: this install rewrites the block and generate_block_body no
    # longer writes one. That is the intended migration -- the digest is a HOST
    # job now, installed into deploy.sh's own block by adopt -- but the two are
    # not scheduled together. Deployment is an hourly `git pull`, not an hourly
    # deploy.sh, so between this install and whenever someone next runs deploy.sh
    # the host queues findings and mails nothing, saying nothing about it. That
    # is precisely how pve9 went silent for months.
    #
    # A warning, not a refusal: the line is legitimately leaving, and blocking
    # every host's first install after the change would be the worse failure.
    if awk '/^# BEGIN zfs-backup-managed/ { inblock = 1 }
            /^# END zfs-backup-managed/   { inblock = 0 }
            inblock && /alert-digest/     { found = 1 }
            END { exit !found }' "$current"; then
        {
            echo "gen-cron.sh: WARNING: this crontab's managed block still contains the daily"
            echo "alert digest, and this install REMOVES it. Since 2026-08-22 the digest is a"
            echo "host-level job that deploy.sh installs in its own block, not a relationship"
            echo "job -- a host that had both was sending two."
            echo "Until deploy.sh runs here, this host queues findings and mails NOTHING,"
            echo "silently. Run ./deploy.sh on this host right after this install."
        } >&2
    fi
    rm -f "$current"

    # Everything else -- locating the block, refusing a malformed one, keeping
    # every other line byte for byte, writing and reading back -- belongs to the
    # single writer. This function used to do all of it again, in its own way.
    local body
    body=$(mktemp) || die "mktemp failed"
    generate_block_body > "$body" || { rm -f "$body"; die "could not render the block"; }
    cron_inventory_lock || { rm -f "$body"; die "$CRON_ERR"; }
    cron_cross_account_duplicates "$me" "$body" || { rm -f "$body"; exit 1; }
    cron_prepublish_inventory "$me" "$body" \
        || { rm -f "$body"; die "could not publish this crontab's job names to $(cron_inventory_path "$me") before installing -- another account could not see them, so nothing was installed"; }
    local rc=0
    cron_block_install "$me" zfs-backup-managed "$body" "$MARKER_TAIL" || rc=$?
    rm -f "$body"
    if [ "$rc" -ne 0 ]; then
        cron_publish_inventory "$me" || :
        die "$CRON_ERR"
    fi
    cron_publish_inventory "$me" \
        || die "the crontab was installed, but its job names could not be published to $(cron_inventory_path "$me"); the list there still names every job installed (and the replaced ones), so other accounts refuse rather than duplicate. Run 'gen-cron.sh --publish-inventory' as $me once the directory is writable."
    if [ "${CRON_CHANGED:-1}" -eq 0 ]; then
        echo "gen-cron.sh: no changes -- crontab already up to date" >&2
        return 0
    fi
    echo "gen-cron.sh: crontab updated from $CONFIG" >&2
}
# The same job installed from two accounts (lab 2026-12-06, 1.0.44): root's --install of a copy
# of the delegated account's config, the hourly minute changed, went in next to that account's
# block -- one relation, one tier, one kind, run twice an hour by two identities, rc 0. A job's
# identity is the name zfs-job.sh is given ("<host> <tier> <kind> (<label>)", the tier as the config labels it): the
# minute is not part of it, which is the point. Every OTHER account's crontab that can be read
# is compared; a name in both refuses the install before anything is written. Unreadable is
# not a match: an account cannot read root's crontab, so this guard is root's, the identity
# that can see the others (owner's order: compare identity, not line text).
# Round 3 of B02 F2 (design 2d75c732): the names, the lock, the lists and the check live in
# lib-cron.sh, where cron_write enforces them for EVERY writer (resume, restore, install); what
# is left here is gen-cron's use of them, with its own messages.
cron_publish_inventory() {   # <me> -- root: every account's list and the index (the migration); an account: its own
    if cron_inv_acting_root; then cron_publish_all; else cron_publish_account "$1"; fi
}
# Before the write: my list becomes what I hold now PLUS what I am about to install, so a crash
# or a failed publication after the write leaves a list that names too much, never too little.
cron_prepublish_inventory() {   # <me> <rendered block> -> 1 when not written (then nothing is installed)
    local n rc=0
    n=$(mktemp) || return 1
    { cron_reserved_names "$2" > "$n" && cron_publish_account "$1" "$n"; } || rc=1
    rm -f "$n"
    return "$rc"
}
cron_cross_account_duplicates() {   # <me> <rendered block> -> 1 (and the reason on stderr) on a duplicate or no proof
    local n rc=0
    n=$(mktemp) || return 1
    cron_job_names "$2" > "$n" || { rm -f "$n"; return 1; }
    cron_inventory_conflicts "$1" "$n" || { echo "gen-cron.sh: error: $CONFIG: $CRON_ERR" >&2; rc=1; }
    rm -f "$n"
    return "$rc"
}
###############################################################################
#END 5

###############################################################################
#BEGIN 5b [RECURSION SCHEMA MIGRATION]  (REV-20260807-057)
#
# v4.27 hard-rejects `-r`/`-R` inside a [dataset:]'s 'flags'. That rejection is
# correct, but on its own it left a live config that the installed generator
# refuses -- the next administrator trying to REPAIR something would meet the
# refusal at the worst moment. This is the bounded path from the old accepted
# representation to the new one.
#
# It migrates the config and NOTHING else. It never touches the crontab: if the
# migrated config reproduces the installed block, there is nothing to install.
###############################################################################

# Rewrites the config text. Returns the new text on stdout, and sets
# MIG_REPORT (one "section<TAB>value" line per migrated section).
migrate_rewrite() {   # <config file>
    local file="$1" line key val sec="" indent
    local n=0
    MIG_REPORT=""
    MIG_COUNT=0
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n+1))
        case "$line" in
            '['*']')
                sec=""
                case "$line" in
                    '[dataset:'*) sec="${line#[dataset:}"; sec="${sec%]}" ;;
                esac
                printf '%s\n' "$line"
                continue ;;
        esac
        # Only a 'flags' assignment inside a [dataset:] section is a candidate.
        # Whitespace around the key and the '=' is free-form in live configs
        # (pve2 has "flags         = -e -v 3"), so it is matched, not assumed.
        if [ -n "$sec" ]; then
            key="${line%%=*}"
            if [ "$key" != "$line" ]; then
                local bare="$key"
                bare="${bare#"${bare%%[![:space:]]*}"}"
                bare="${bare%"${bare##*[![:space:]]}"}"
                if [ "$bare" = flags ]; then
                    val="${line#*=}"
                    val="${val#"${val%%[![:space:]]*}"}"
                    val="${val%"${val##*[![:space:]]}"}"
                    if ! split_recursion_flags "$val"; then
                        MIG_ERR="line $n, [dataset:$sec]: $SR_ERR"
                        return 1
                    fi
                    if [ -n "$SR_REC" ]; then
                        # Reuse the line's own indentation AND its '=' column,
                        # so the migrated file keeps the shape its author gave
                        # it. These configs align their values; leaving two
                        # lines out of column makes a hand-maintained file look
                        # machine-mangled, which is how people stop trusting
                        # the tool that touched it.
                        indent="${line%%[![:space:]]*}"
                        local eqcol pad
                        eqcol=$(( ${#key} - ${#indent} ))
                        pad=$(( eqcol - 9 )); [ "$pad" -lt 1 ] && pad=1     # 9 = len("recursive")
                        printf '%s%s%*s= %s\n' "$indent" "recursive" "$pad" "" "$SR_REC"
                        # A flags value that is now empty loses its line
                        # entirely -- "flags = " is not a tidier way to say
                        # nothing, it is a field someone will wonder about.
                        if [ -n "$SR_REST" ]; then
                            pad=$(( eqcol - ${#bare} )); [ "$pad" -lt 1 ] && pad=1
                            printf '%s%s%*s= %s\n' "$indent" "$bare" "$pad" "" "$SR_REST"
                        fi
                        MIG_REPORT="${MIG_REPORT}${sec}	${SR_REC}
"
                        MIG_COUNT=$((MIG_COUNT+1))
                        continue
                    fi
                fi
            fi
        fi
        printf '%s\n' "$line"
    done < "$file"
    return 0
}

# Renders a config to its managed block, NORMALISED for comparison. $1 =
# config, $2 = 1 for the legacy baseline. Runs this same script as a child so
# the two renders cannot share global state.
#
# Two lines are dropped, and neither is cosmetic:
#   - the BEGIN/END markers, because the lib's block readers return the block's
#     CONTENTS and comparing content against a marked-up render would differ
#     every time, for a reason that has nothing to do with the migration;
#   - "# Source: <path>", because the migrated config is rendered from a temp
#     file. Left in, every migration would look like a change to the one line
#     that only ever names where the config was read from.
migrate_normalise() { grep -vE '^# (BEGIN|END) zfs-backup-managed|^# Source: '; }

migrate_render() {   # <config> <legacy 0|1>  -> normalised block on stdout
    local self="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
    if [ "$2" -eq 1 ]; then
        "$self" --internal-legacy-render -c "$1" | migrate_normalise
    else
        "$self" -c "$1" | migrate_normalise
    fi
}

# Finds the ONE installed managed block that belongs to <config>, whoever owns
# the crontab it lives in (REV-20260807-058 F1).
#
# The problem this solves: on this fleet configs are root:root 0644 in /etc, so
# only root can commit a migration -- but the managed block belongs to the
# DELEGATED ACCOUNT. Reading only the current user's crontab meant the
# strongest control was unavailable in the only mode that can write the file,
# and the command degraded to a weaker two-way proof while still committing.
# A two-way proof preserves pre-existing drift, which is exactly what the
# three-way structure exists to catch.
#
# Binding key is the block's own "# Source:" line. Candidates: this user, plus
# every passwd user when running as root -- `getent passwd` rather than a cron
# spool path, because the spool location is distro-specific and a wrong guess
# would silently narrow the search.
#
# Sets MCB_BLOCK / MCB_USER. Returns 0 found, 1 none anywhere, 2 refuse (MCB_ERR).
migrate_find_control_block() {   # <config file>
    local file="$1" canon who cur src n=0
    MCB_BLOCK=""; MCB_USER=""; MCB_ERR=""; MCB_WHY=""
    canon="$(readlink -f "$file" 2>/dev/null || printf '%s' "$file")"

    # No cron at all is a DECIDED state, not an uncertain one: nothing can be
    # installed on a system with no crontab(1), so "not installed" is proved
    # rather than assumed. Kept distinct from "a crontab exists and could not
    # be read", which is uncertainty and must refuse (REV-058 §8).
    if ! command -v crontab >/dev/null 2>&1; then
        MCB_WHY="this system has no crontab(1), so no config can be installed anywhere"
        return 1
    fi

    local -a users=()
    users+=("$(id -un)")
    if [ "$(id -u)" = 0 ]; then
        local list
        if ! list="$(getent passwd 2>/dev/null | cut -d: -f1)" || [ -z "$list" ]; then
            # Refusing rather than falling back to "just me": a narrowed search
            # that finds nothing is indistinguishable from a config that is
            # genuinely not installed, and one of those may be committed safely
            # while the other may not.
            MCB_ERR="running as root but the user list could not be read (getent passwd) -- cannot prove which crontab holds this config's installed block"
            return 2
        fi
        while IFS= read -r who; do
            [ -n "$who" ] && [ "$who" != "$(id -un)" ] && users+=("$who")
        done <<< "$list"
    fi

    MCB_WHY="searched every user's crontab"
    cur="$(mktemp)" || { MCB_ERR="mktemp failed"; return 2; }
    for who in "${users[@]}"; do
        if ! cron_read "$who" "$cur"; then
            # An unreadable crontab is not an empty one. Treating it as empty
            # here is precisely how the proof would go missing again.
            rm -f "$cur"
            MCB_ERR="could not read ${who}'s crontab, so the installed state cannot be proved: ${CRON_ERR:-unknown error}"
            return 2
        fi
        cron_block_locate "$cur" zfs-backup-managed || continue
        [ "$CRON_B" -gt 0 ] && [ "$CRON_E" -gt $((CRON_B+1)) ] || continue
        local body
        body="$(sed -n "$((CRON_B+1)),$((CRON_E-1))p" "$cur")"
        src="$(printf '%s\n' "$body" | sed -n 's/^# Source: \(.*\) -- DO NOT EDIT.*$/\1/p' | head -1)"
        [ -n "$src" ] || continue
        [ "$(readlink -f "$src" 2>/dev/null || printf '%s' "$src")" = "$canon" ] || continue
        n=$((n+1))
        if [ "$n" -gt 1 ]; then
            rm -f "$cur"
            MCB_ERR="two crontabs (${MCB_USER} and ${who}) both hold a managed block naming $file -- which one is authoritative is a guess, so nothing is migrated"
            return 2
        fi
        MCB_BLOCK="$body"; MCB_USER="$who"
    done
    rm -f "$cur"
    [ "$n" -eq 1 ] && return 0
    return 1
}

migrate_recursion() {   # <config file>
    local file="$1"
    [ -w "$file" ] || die "cannot write $file -- migration would not be able to commit"

    local work
    work="$(mktemp)" || die "could not create a work file"
    # shellcheck disable=SC2064
    trap "rm -f '$work' '$work.base' '$work.mig'" EXIT

    # NOT in a command substitution: that runs the rewriter in a subshell, and
    # MIG_COUNT/MIG_REPORT would be set in a shell that then exits.
    if ! migrate_rewrite "$file" > "$work"; then
        die "refusing to migrate: ${MIG_ERR:-unrepresentable input}"
    fi

    if [ "$MIG_COUNT" -eq 0 ]; then
        echo "$file: no legacy recursion in any [dataset:] 'flags' -- nothing to migrate."
        return 0
    fi

    # ---- the three-way comparison, control FIRST ---------------------------
    # A comparison whose baseline is not itself verified proves nothing. That
    # mistake was made by hand during REV-055 and caught only because the
    # control differed; it is mechanised here so it cannot be skipped.
    echo "checking that the migration changes nothing that runs..."
    migrate_render "$file" 1 > "$work.base" 2>/dev/null \
        || die "could not render the CURRENT config even in legacy mode -- aborting before touching anything"
    migrate_render "$work" 0 > "$work.mig" 2>/dev/null \
        || die "the migrated config does not generate -- aborting, $file is untouched"

    if ! diff -q "$work.base" "$work.mig" >/dev/null; then
        echo "REFUSED: the migrated config would generate a DIFFERENT crontab block." >&2
        diff "$work.base" "$work.mig" >&2
        die "$file is untouched"
    fi
    echo "  before/after render: identical"

    # Control: does the CURRENT config still describe what is installed? If it
    # does not, that mismatch predates this migration and is the operator's to
    # resolve -- migrating on top of it would silently adopt the drift.
    #
    # Only when the installed block actually CAME FROM this config. The block
    # records that in its own "# Source:" line, which is exactly what it is
    # for. Comparing against whatever this user happens to have installed would
    # abort every migration of a second config, a staging copy or a test
    # fixture with a "pre-existing drift" message that is simply untrue --
    # found by running this suite as the delegated account on a host whose
    # crontab holds a different config's block.
    local installed rc_find=0
    migrate_find_control_block "$file" || rc_find=$?
    case "$rc_find" in
        2) echo "REFUSED: $MCB_ERR" >&2; die "$file is untouched" ;;
        1) echo "  installed crontab block: none -- ${MCB_WHY}; there is no installed state to prove, proceeding" ;;
        0) installed="$(printf '%s\n' "$MCB_BLOCK" | migrate_normalise)"
           echo "  installed crontab block: found in ${MCB_USER}'s crontab" ;;
    esac
    if [ -n "$installed" ]; then
        if diff -q <(printf '%s\n' "$installed") "$work.base" >/dev/null 2>&1; then
            echo "  installed crontab block: matches (control passed)"
        else
            echo "NOTE: the installed managed block does not match what this config renders," >&2
            echo "      and that is true BEFORE the migration as well -- so it is pre-existing" >&2
            echo "      drift, not something this migration would cause. Resolve it first:" >&2
            echo "      the usual cause is a render environment (REPO_DIR/CRON_LOG/NOTIFY_SCRIPT/" >&2
            echo "      WARN_SCRIPT/DIGEST_SCRIPT) different from the one the block was made with." >&2
            die "$file is untouched"
        fi
    fi

    # ---- transactional commit ----------------------------------------------
    local backup stage
    backup="${file}.pre-recursion.$(date +%Y%m%d-%H%M%S)"
    cp -p "$file" "$backup" || die "could not write the rollback copy $backup"
    stage="${file}.migrating.$$"
    # cp -p first so the staged file inherits owner and mode from the original;
    # the content is then overwritten in place, and the rename carries both.
    cp -p "$file" "$stage" || die "could not stage the new config"
    cat "$work" > "$stage" || { rm -f "$stage"; die "could not write the staged config"; }
    # Read back before the rename: a short write here becomes a live config.
    if ! diff -q "$stage" "$work" >/dev/null; then
        rm -f "$stage"
        die "the staged config does not match what was validated -- $file is untouched"
    fi
    mv -f "$stage" "$file" || die "could not commit the migrated config (rollback copy: $backup)"

    echo
    echo "$file: MIGRATED"
    printf '%s' "$MIG_REPORT" | while IFS="	" read -r s v; do
        [ -n "$s" ] && echo "  [dataset:$s] -> recursive = $v"
    done
    echo "  rollback copy: $backup"
    echo "  crontab: NOT touched -- the generated block is unchanged, so there is nothing to install."
    return 0
}

###############################################################################
#BEGIN 6 [MAIN]
###############################################################################
CONFIG=""
INSTALL=0
UNINSTALL=0
MIGRATE=0
REPLICA_FULL=0
REPLICA_RECORD=""
REPLICA_ANCHORS=0
REPLICAS_LOCKED=0

while [ $# -gt 0 ]; do
    case "$1" in
        # A-G1 (audit 2026-12-04): `-c` with no value: `shift 2` fails with one argument left and
        # the loop spun forever on the same "-c".
        -c) [ $# -ge 2 ] || { echo "Error: -c needs a config file" >&2; exit 1; }
            CONFIG="$2"; shift 2 ;;
        --install) INSTALL=1; shift ;;
        --uninstall) UNINSTALL=1; shift ;;
        # The job names of this account's crontab, into the shared lock directory, and exit:
        # what a delegated account's install compares against (cron_cross_account_duplicates).
        --publish-inventory)
            cron_inventory_lock || { echo "gen-cron.sh: error: $CRON_ERR" >&2; exit 1; }
            cron_publish_inventory "$(id -un)" \
                || { echo "gen-cron.sh: error: could not publish to $(cron_inventory_path "$(id -un)")" >&2; exit 1; }
            exit 0 ;;
        --migrate-recursion) MIGRATE=1; shift ;;
        --reconcile) RECONCILE=1; shift ;;
        # The full replica commands even when a line is over cron's limit --
        # what `zfs-backup.sh run-replicas` renders to find the command it runs
        # (W11, see emit_replicas). Never with --install: refused below.
        --replica-full) REPLICA_FULL=1; shift ;;
        # What one run of a replica on the new module does, as data, and nothing else on stdout:
        # read by zfs-replica.sh (design A10). See replica_record.
        --replica-record=?*) REPLICA_RECORD="${1#*=}"; shift ;;
        # What the bookmarks of the replicas on the new module are named after: target, source,
        # disks. Read by delsnaps.sh -B and zfs-backup.sh; nothing else on stdout, last line "end".
        --replica-anchors) REPLICA_ANCHORS=1; shift ;;
        # With --install: the caller (zfs-backup.sh) holds the locks of the replicas it changes.
        --replicas-locked) REPLICAS_LOCKED=1; shift ;;
        # The same render as data, into FILE (A9, see jl); the block still goes to stdout.
        --job-list=?*) JOB_LIST="${1#*=}"; shift ;;
        # Undocumented, and deliberately so: it renders a PRE-v4.27 config as
        # the baseline --migrate-recursion compares against. Refused together
        # with --install below, so it can only ever reach stdout.
        --internal-legacy-render) MIGRATE_LEGACY=1; shift ;;
        -V|--version) echo "$VERSION"; exit 0 ;;
        # Prints "<kind> <field>" for every accepted field and exits. Exists so
        # the suite can check the allow-list against the lookups in the code
        # WITHOUT re-parsing this file's source text -- a check that scrapes the
        # declaration would break on a line continuation rather than on a real
        # drift, and a test that fails for formatting reasons gets muted.
        --dump-fields)
            for _k in "${!FIELD_OK[@]}"; do printf '%s %s\n' "${_k%%${SEP}*}" "${_k#*${SEP}}"; done | sort
            exit 0 ;;
        # Same reason as --dump-fields, for the other table a profile has to
        # agree with. A profile may write the ergonomic `keep = 24`, but its
        # tier names are NAMESPACED before they reach this file, so the letter
        # can no longer be derived here -- the profile renderer derives it and
        # emits `retain`. Asking for the table instead of copying it keeps one
        # authority: a letter added here is available there the same day, and a
        # second copy cannot quietly disagree about what -W means.
        --dump-tier-letters)
            for _k in "${!TIER_LETTER[@]}"; do printf '%s %s\n' "$_k" "${TIER_LETTER[$_k]}"; done | sort
            exit 0 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument: $1 (see -h)" ;;
    esac
done

[ "$MIGRATE_LEGACY" -eq 1 ] && [ "$INSTALL" -eq 1 ] \
    && die "--internal-legacy-render cannot be combined with --install: it renders a config shape this version refuses, and must never reach a crontab"
[ "$REPLICA_FULL" -eq 1 ] && [ "$INSTALL" -eq 1 ] \
    && die "--replica-full cannot be combined with --install: its replica lines may be over cron's 998-byte limit -- it is what run-replicas reads, never a crontab"
[ "$REPLICA_ANCHORS" -eq 1 ] && [ "$((INSTALL + UNINSTALL + MIGRATE + RECONCILE))" -gt 0 ] \
    && die "--replica-anchors only prints -- it cannot be combined with --install, --uninstall, --migrate-recursion or --reconcile"
[ -n "$REPLICA_RECORD" ] && [ "$((INSTALL + UNINSTALL + MIGRATE + RECONCILE))" -gt 0 ] \
    && die "--replica-record describes one replica -- it cannot be combined with --install, --uninstall, --migrate-recursion or --reconcile"
[ -n "$JOB_LIST" ] && [ "$((INSTALL + UNINSTALL + MIGRATE + RECONCILE))" -gt 0 ] \
    && die "--job-list describes a rendered block -- it cannot be combined with --install, --uninstall, --migrate-recursion or --reconcile"
[ "$MIGRATE" -eq 1 ] && [ "$INSTALL" -eq 1 ] \
    && die "--migrate-recursion migrates the CONFIG only and never installs -- run --install separately if you actually want to reinstall"

###############################################################################
# --reconcile: what the config backs up, against what actually exists
###############################################################################
#
# The failure this answers, from this fleet and not from imagination: VM 104 on
# pve0 ran with ZERO automated snapshots because it was created after the config
# was written, and nothing ever compared those two facts. A config enumerates;
# reality grows.
#
# READ-ONLY. It never edits a config, never writes a crontab, never touches a
# snapshot. It reports and sets an exit code.
#
# "Covered" means A SEND JOB EXISTS -- not "some rule mentions it". A dataset
# with only a prune rule is being trimmed, not backed up, and calling that
# covered would reproduce the exact silence being hunted.
#
# System datasets are LISTED AND MARKED, never silently dropped. deploy.sh's
# --draft-scope excludes them because it decides what to ACTIVATE by default,
# where a narrow default is the safe direction. Here the dangerous direction is
# the opposite: an omission is invisible, and invisibility is the whole bug. So
# the audit shows them and says why it is not counting them.

RECONCILE_SYSTEM_NAMES="ROOT swap"

# A system ANCHOR is a depth-1 dataset whose LAST component is exactly one of
# the names above -- never a substring, so a workload called "swap-backups" or
# "rootfs" is never mistaken for Proxmox's own.
reconcile_is_system_anchor() {   # <dataset>
    local ds="$1" n
    case "$ds" in */*/*) return 1 ;; */*) ;; *) return 1 ;; esac
    for n in $RECONCILE_SYSTEM_NAMES; do
        [ "${ds##*/}" = "$n" ] && return 0
    done
    return 1
}

# The anchor AND everything beneath it. REV-20260808-071 F2: `rpool/ROOT/pve-1`
# is the ordinary Proxmox boot dataset and was being reported as an uncovered
# workload, because the old rule matched the anchor only.
#
# The boundary that must survive: depth alone does not make something system.
# `rpool/data/swap` is deeper than an anchor but is not BENEATH one, so it stays
# an ordinary finding -- which is the whole reason the check is anchored rather
# than matching the last component anywhere in the path.
reconcile_is_system() {   # <dataset>
    local ds="$1" anchor="${1%%/*}/${1#*/}" head
    reconcile_is_system_anchor "$ds" && return 0
    case "$ds" in */*/*) ;; *) return 1 ;; esac
    head="${ds%%/*}/$(printf '%s' "${ds#*/}" | cut -d/ -f1)"
    reconcile_is_system_anchor "$head" && return 0
    return 1
}

# Guest attribution, for a report a human can act on. ATTRIBUTION ONLY -- it
# labels a finding, it never decides one, which is why matching on names is
# acceptable here and was not when I once read disk names to decide what was an
# orphan and nearly proposed destroying VM 107's EFI and TPM state.
#
# The volume names come from `qm config` / `pct config`, which is authoritative
# for every disk a guest has, including efidisk0 and tpmstate0.
declare -A RECONCILE_GUEST_OF=()

reconcile_guest_map() {
    command -v qm >/dev/null 2>&1 || command -v pct >/dev/null 2>&1 || return 0
    local tool listcmd id vol base
    for tool in qm pct; do
        command -v "$tool" >/dev/null 2>&1 || continue
        while read -r id _; do
            case "$id" in ''|*[!0-9]*) continue ;; esac
            while IFS= read -r vol; do
                base="${vol##*/}"; base="${base##*:}"
                [ -n "$base" ] && RECONCILE_GUEST_OF["$base"]="$tool/$id"
            done < <("$tool" config "$id" 2>/dev/null \
                     | sed -n 's/^[a-z]*[0-9]*:[[:space:]]*\([^,]*\).*/\1/p')
        done < <("$tool" list 2>/dev/null | tail -n +2)
    done
}

reconcile_label() {   # <dataset> -> " (qm/104)" or ""
    local g="${RECONCILE_GUEST_OF[${1##*/}]:-}"
    [ -n "$g" ] && printf ' (%s)' "$g"
}

# Received trees: what THIS host's jobs WRITE, as opposed to what they read.
#
# REV-20260808-071 F1. The first version compared against send jobs only and
# never asked what any job writes, so a collector's received tree came back as
# "exists, and no send job backs it up" -- demanding that a backup be backed up.
# On pve2 that was most of the output, and the guest label made it read as
# "guest 103 is unprotected" when that dataset IS guest 103's copy.
#
# Derived from the CONFIG topology, never from names. A path is not classified
# as received because it contains "backup"; it is classified because a job in
# this file writes there.
#
#   push, LOCAL dst   ->  <dst>/<source path>          derivable here
#   push, REMOTE dst  ->  the target is on the PEER     NOT derivable here
#   pull, src=h:R     ->  <section path>/<R>            derivable here
#
# The middle row is a real limit and is reported rather than guessed: an inbound
# push is declared in the SENDING host's config, which this host does not have.
# Inventing a rule for it would be exactly the quiet-classification the review
# forbids.
reconcile_receive_roots() {   # -> one root per line
    local e ds tier sched remote rest
    for e in "${SEND_ENTITIES[@]+"${SEND_ENTITIES[@]}"}"; do
        # NAMED, not "whatever is left ends in pull". This matched the TAIL of
        # the tuple, so appending a field to it -- media, 2026-08-29 -- made
        # every pull section stop being recognised, silently, in a coverage
        # report whose whole job is to say what is not covered. The suite caught
        # it; the shape did not have to be catchable.
        IFS="$SEP" read -r ds tier sched remote _prefix _flags _notify _label _dir _rest <<< "$e"
        [ -n "$ds" ] || continue
        case "${SEP}${_dir}" in
            "${SEP}pull") 
                # A VALID pull section's own path ALREADY ends with the literal
                # remote dataset name -- emit_send enforces that contract -- so
                # the local receive root is the section dataset itself.
                #
                # REV-20260808-071 interim direction 3: my first version wrote
                # <section>/<remote name>, and the test that "proved" it used a
                # config normal generation REJECTS. It passed only because
                # --reconcile returns before emit_send validates the suffix. A
                # test that cannot exist as a real config proves nothing.
                printf '%s
' "$ds" ;;
            *)
                # push: only a LOCAL destination lands on this host. A remote
                # one writes on the peer and is not derivable here -- reported
                # as a limit rather than guessed.
                [ -n "$remote" ] || continue
                case "$remote" in *:*|*@*) continue ;; esac
                printf '%s/%s
' "$remote" "$ds" ;;
        esac
    done
}

# The container levels a receive creates on its way to the root: `tank/store`
# and `tank/store/tank` on the way to `tank/store/tank/vm-1`. They exist only
# because the job writes through them, so calling them unprotected workloads is
# the same false finding one level up.
#
# Matched EXACTLY by the caller, never as a subtree. Declaring `tank/store` a
# receive root outright would be simpler and would quietly absolve anything an
# operator later put beneath it, including a real workload. `tank/store-other`
# and `tank/store/something-else` must still be found.
reconcile_receive_structure() {   # <root>... -> ancestor paths, one per line
    local r p rest
    for r in "$@"; do
        [ -n "$r" ] || continue
        p="${r%%/*}"
        rest="${r#*/}"
        while :; do
            case "$rest" in
                */*) p="$p/${rest%%/*}"; rest="${rest#*/}"; printf '%s
' "$p" ;;
                *)   break ;;
            esac
        done
    done
}

# A structural container: every child is covered, and it holds no data of its
# own. `rpool/data` and `hdd/vm-disks` are the fleet's examples -- they exist
# only to group vm-*-disk-* beneath them.
#
# Owner decision 2026-08-08: suppress these. The reasoning is the project's own:
# snapsend's -S flag is documented as exactly this case, "the container case:
# rpool/data holds no data of its own and exists only to group vm-*-disk-*
# beneath it". Alerting that a container has no snapshot, when backing up its
# children individually is the deliberate design, is noise.
#
# TWO guards, because "suppress the parent" done carelessly hides real data:
#
#   * EVERY child must be covered. One uncovered child and the parent stays a
#     finding, because then it is not a solved container.
#   * It must hold no data OF ITS OWN -- usedbydataset above a small floor means
#     somebody put files directly in it, and that data has no backup.
#
# Suppressed means "not counted and not alerted", NOT invisible: they are
# printed under their own heading, like the system datasets.
RECONCILE_CONTAINER_MAX_OWN=1048576   # 1 MiB: an empty ZFS filesystem is ~100 KiB

reconcile_is_container() {   # <dataset> ; needs COVERED_LIST in the caller
    local ds="$1" child own kids=0
    own="$(zfs get -Hp -o value usedbydataset -- "$ds" 2>/dev/null)"
    case "$own" in ''|*[!0-9]*) return 1 ;; esac
    [ "$own" -gt "$RECONCILE_CONTAINER_MAX_OWN" ] && return 1
    while IFS= read -r child; do
        [ -n "$child" ] || continue
        [ "$child" = "$ds" ] && continue
        kids=$((kids+1))
        [ -n "${covered[$child]:-}" ] || return 1
    done < <(zfs list -H -o name -r -- "$ds" 2>/dev/null)
    [ "$kids" -gt 0 ]
}

do_reconcile() {
    command -v zfs >/dev/null 2>&1 || die "--reconcile needs zfs on this host"

    local -A covered=()
    local section ds mode line
    local -a missing=()

    # Coverage is derived from the send entities the generator ACTUALLY built,
    # and only from PUSH ones.
    #
    # REV-20260808-071 interim direction 4: the first version walked every
    # [dataset:] section and called it covered before asking whether any tier
    # resolves a send schedule -- so a prune-only or monitor-only section looked
    # backed up. It also counted a PULL section's local destination as
    # source-side coverage, which is backwards: that path is where a copy
    # LANDS.
    local e etier esched eremote eprefix eflags enotify elabel edir
    for e in "${SEND_ENTITIES[@]+"${SEND_ENTITIES[@]}"}"; do
        # Same reason as above: edir was the LAST variable, so read gave it the
        # whole remainder once the tuple grew.
        IFS="$SEP" read -r ds etier esched eremote eprefix eflags enotify elabel edir _erest <<< "$e"
        [ -n "$ds" ] || continue
        [ "$edir" = "pull" ] && continue
        if ! zfs list -H -o name -- "$ds" >/dev/null 2>&1; then
            case " ${missing[*]-} " in *" $ds "*) ;; *) missing+=("$ds") ;; esac
            continue
        fi
        resolve_field_v mode recursive "dataset:$ds" "" "" || true
        case "$mode" in
            flat|atomic)
                # -S and -X change WHICH datasets the run actually touches, so
                # coverage has to honour them. Expanding with a plain
                # `zfs list -r` claims coverage for a parent the engine skips
                # (-S) or for a child it filters out (-X) -- a FALSE NEGATIVE,
                # the direction that hides an unprotected dataset. Latent
                # rather than live today: no config in this fleet uses either.
                local skip_parent=0 oletter oarg
                local -a excl=()
                while IFS="$(printf '	')" read -r oletter oarg; do
                    case "$oletter" in
                        S) skip_parent=1 ;;
                        X) [ -n "$oarg" ] && excl+=("$oarg") ;;
                    esac
                done < <(flags_opt_pairs "$eflags")
                while IFS= read -r line; do
                    [ -n "$line" ] || continue
                    [ "$skip_parent" -eq 1 ] && [ "$line" = "$ds" ] && continue
                    local rx dropped=0
                    for rx in "${excl[@]+"${excl[@]}"}"; do
                        printf '%s' "$line" | grep -Eq -- "$rx" && { dropped=1; break; }
                    done
                    [ "$dropped" -eq 1 ] && continue
                    covered["$line"]=1
                done < <(zfs list -H -o name -r -- "$ds" 2>/dev/null) ;;
            *)  covered["$ds"]=1 ;;
        esac
    done

    reconcile_guest_map

    local -a recv_roots=() recv_struct=()
    mapfile -t recv_roots < <(reconcile_receive_roots | sort -u)
    mapfile -t recv_struct < <(reconcile_receive_structure "${recv_roots[@]+"${recv_roots[@]}"}" | sort -u)

    local -a uncovered=() systems=() received=() containers=()
    while IFS= read -r ds; do
        [ -n "$ds" ] || continue
        case "$ds" in */*) ;; *) continue ;; esac      # a pool root is not a workload
        [ -n "${covered[$ds]:-}" ] && continue
        local r hit=0
        for r in "${recv_roots[@]+"${recv_roots[@]}"}"; do
            [ -z "$r" ] && continue
            if [ "$ds" = "$r" ] || case "$ds" in "$r"/*) true ;; *) false ;; esac; then hit=1; break; fi
        done
        if [ "$hit" -eq 0 ]; then
            for r in "${recv_struct[@]+"${recv_struct[@]}"}"; do
                [ "$ds" = "$r" ] && { hit=1; break; }
            done
        fi
        if [ "$hit" -eq 1 ];        then received+=("$ds")
        elif reconcile_is_system "$ds";    then systems+=("$ds")
        elif reconcile_is_container "$ds"; then containers+=("$ds")
        else                                    uncovered+=("$ds"); fi
    done < <(zfs list -H -o name -t filesystem,volume 2>/dev/null | sort)

    echo "=== scope reconciliation: $CONFIG on $(hostname -s 2>/dev/null || hostname)"
    echo
    echo "covered by a send job: ${#covered[@]} dataset(s)"
    echo

    if [ "${#uncovered[@]}" -gt 0 ]; then
        echo "UNCOVERED -- exists, and no send job backs it up:"
        for ds in "${uncovered[@]}"; do printf '  %s%s\n' "$ds" "$(reconcile_label "$ds")"; done
        echo
    fi
    if [ "${#received[@]}" -gt 0 ]; then
        echo "received backups -- a job in this config WRITES here, so these are copies,"
        echo "not unprotected workloads:"
        for ds in "${received[@]}"; do printf '  %s
' "$ds"; done
        echo
    fi
    if [ "${#missing[@]}" -gt 0 ]; then
        echo "DECLARED BUT ABSENT -- the config names it, ZFS does not have it:"
        for ds in "${missing[@]}"; do printf '  %s\n' "$ds"; done
        echo "  (a job pointing at nothing fails nightly, or worse, quietly does nothing)"
        echo
    fi
    if [ "${#containers[@]}" -gt 0 ]; then
        echo "not counted -- structural containers: every child is covered and they hold no"
        echo "data of their own (snapsend's -S case). Listed so the omission is visible:"
        for ds in "${containers[@]}"; do printf '  %s
' "$ds"; done
        echo
    fi
    if [ "${#systems[@]}" -gt 0 ]; then
        echo "not counted -- Proxmox system datasets ($RECONCILE_SYSTEM_NAMES), listed so the"
        echo "omission is visible rather than assumed:"
        for ds in "${systems[@]}"; do printf '  %s\n' "$ds"; done
        echo
    fi

    if [ "${#uncovered[@]}" -eq 0 ] && [ "${#missing[@]}" -eq 0 ]; then
        echo "OK -- every dataset on this host is either covered or a named system dataset."
        return 0
    fi
    echo "NOT OK -- ${#uncovered[@]} uncovered, ${#missing[@]} declared but absent."
    # 3, not 1 (basket B10). 1 is what die() exits with, so a script driving
    # --reconcile could not tell "there are uncovered datasets" from "gen-cron
    # crashed before it looked" -- and the two demand opposite reactions: a
    # report to act on, versus a report that never happened. clean-relationships
    # already draws this exact line (3 = orphans found); adopted here as the
    # package convention: 0 clean, 1 broken, 2 usage, 3 findings.
    return 3
}

# --uninstall runs BEFORE the config is required, and that is the point of it.
#
# gen-cron.sh WRITES the managed block, and until now nothing could take it
# back. A relationship could be torn down (`remove-client` calls
# cron_block_remove when the last one goes), but a LOCAL backup -- one host,
# --source/--target, no peer -- installed a block that no verb could remove:
# remove-client needs a relationship, clean-relationships.sh correctly reports
# it is not one, and an emptied config is refused ("no send/prune/monitor rules
# resolved"). Measured on pve9 2026-08-20 while working through a deployment
# matrix. The writer of a thing should be able to unwrite it.
#
# No config needed, deliberately: the common reason to want this is that the
# config is already gone, or wrong, or the one thing you are trying to get rid
# of. Requiring it would refuse exactly when it is most needed.
#
# Scope is the block and nothing else. The config file and the datasets are
# NAMED and left, the same stance the package takes everywhere -- remove-client
# with known_hosts, clean-relationships.sh with data.
if [ "$UNINSTALL" -eq 1 ]; then
    [ "$INSTALL" -eq 1 ] && die "--install and --uninstall are opposites -- pick one"
    command -v crontab >/dev/null || die "crontab command not found"
    # Same guard install_crontab already has, and for a reason worth repeating:
    # without it, a missing flock surfaces from the lock helper as "could not
    # acquire the crontab lock within 10s -- another writer is holding it",
    # which sends the operator hunting for a process that does not exist. A
    # missing tool and a contended lock are different problems.
    command -v flock >/dev/null || die "flock command not found"
    _me=$(id -un)
    cron_inventory_lock || die "$CRON_ERR"
    if ! cron_block_remove "$_me" zfs-backup-managed; then
        die "$CRON_ERR"
    fi
    cron_publish_inventory "$_me" \
        || die "the managed block was removed, but $(cron_inventory_path "$_me") could not be rewritten -- it still names the removed jobs (other accounts refuse them). Run 'gen-cron.sh --publish-inventory' as $_me once the directory is writable."
    if [ "${CRON_CHANGED:-1}" -eq 0 ]; then
        echo "gen-cron.sh: no managed block in ${_me}'s crontab -- nothing to remove" >&2
        exit 0
    fi
    echo "gen-cron.sh: managed block removed from ${_me}'s crontab" >&2
    echo "gen-cron.sh: the config and the datasets are untouched. This removed the SCHEDULE, not the backups." >&2
    [ -n "$CONFIG" ] && [ -f "$CONFIG" ] && \
        echo "gen-cron.sh:   config still at $CONFIG -- delete it manually if this deployment is really finished" >&2
    exit 0
fi

if [ -z "$CONFIG" ]; then
    CONFIG="$SCRIPT_DIR/jobs.$(hostname -s 2>/dev/null || hostname).conf"
fi
[ -f "$CONFIG" ] || die "config file not found: $CONFIG (pass -c to specify one)"

if [ "$MIGRATE" -eq 1 ]; then
    migrate_recursion "$CONFIG"
    exit 0
fi

parse_ini "$CONFIG"
[ "${#SECTION_ORDER[@]}" -gt 0 ] || die "no sections found in $CONFIG"
expand_relations
validate_field_names
apply_path_settings

build_entities
apply_foreign_prune
group_send
group_inline_prune
group_bookmark_prune
group_monitor
validate_retain_patterns
validate_media_anchor_prune
validate_transfer_semantics
lint_tier_minutes

if [ "${RECONCILE:-0}" -eq 1 ]; then
    do_reconcile
    exit $?
fi

emit_send
emit_snaponly
emit_inline_prune
emit_prune_sections
emit_gfs_prune_sections
emit_bookmark_prune
# A replica on the new module (A10) shares its disks and bookmarks with whatever ran before, so its
# schedule is installed only by the commands that hold its locks, from a config where delsnaps.sh
# -B and zfs-job.sh look for it.
if [ "$INSTALL" -eq 1 ] && [ "${#REPLICA_NEW[@]}" -gt 0 ]; then
    [ "$REPLICAS_LOCKED" -eq 1 ] \
        || die "this config has a replica on the new module (module = new), so it is installed by zfs-backup.sh only: make the change with zfs-backup.sh edit-config, add-replica, replica-module or remove-replica"
    # In the list delsnaps.sh -B and zfs-job.sh read, as they read it: the pattern is expanded, since
    # in a `case` its `*` would match a '/' too.
    _in=0; for _f in ${SCHEDULE_CONF_GLOB:-/etc/zfs-snapshot-all/jobs.*.conf}; do [ ! -r "$_f" ] || [ ! "$_f" -ef "$CONFIG" ] || _in=1; done
    [ "$_in" -eq 1 ] || die "a replica on the new module needs its config among ${SCHEDULE_CONF_GLOB:-/etc/zfs-snapshot-all/jobs.*.conf} -- $CONFIG is not"
fi
if [ "$REPLICA_ANCHORS" -eq 1 ]; then
    _rr=$(emit_replicas) || exit 1
    [ -z "$_rr" ] || printf '%s\n' "$_rr" | cut -f2-
    echo end; exit 0
fi
if [ -n "$REPLICA_RECORD" ]; then
    _rr=$(emit_replicas) || exit 1
    case "$_rr" in *$'\nend') printf '%s\n' "$_rr"; exit 0 ;; esac
    die "--replica-record: no replica '$REPLICA_RECORD' in $CONFIG"
fi
emit_replicas
emit_monitor

# MONITOR_LINES counts too. A config made only of monitor carriers
# ([prune:<scope>] with prune = no) resolves zero send and zero prune rules by
# design, yet produces a perfectly valid crontab of staleness checks -- the
# obvious case being a host that WATCHES datasets whose retention is run
# somewhere else. Counting only send/prune rejected that config as "empty"
# while sitting on a block it had already generated. Found by a scenario test
# whose whole point was a monitor-only config.
[ "${#JOB_LINES[@]}" -gt 0 ] || [ "${#RETAIN_LINES[@]}" -gt 0 ] || [ "${#MONITOR_LINES[@]}" -gt 0 ] \
    || { jl_write; die "no send/prune/monitor rules resolved from $CONFIG"; }   # an empty list, whole

# A-S6 (audit 2026-12-04): in a crontab an unescaped `%` ends the command and
# feeds the rest to its stdin -- a value carrying one would silently cut a job
# line. Nothing this generator writes uses `%` itself, so any `%` came from the
# config: refuse it here, whatever field it rode in on.
for _pl in "${JOB_LINES[@]}" "${RETAIN_LINES[@]}" "${MONITOR_LINES[@]}"; do
    case "$_pl" in
        *%*) die "a value from $CONFIG puts '%' into a cron line (cron cuts the command there): $_pl" ;;
    esac
done

if [ "$INSTALL" -eq 1 ]; then
    install_crontab
else
    jl_write
    generate_block
fi
###############################################################################
#END 6
