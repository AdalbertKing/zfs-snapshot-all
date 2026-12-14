#!/bin/bash
# update-control.sh -- self-update/rollback/resume control plane, deployed
# OUTSIDE the git checkout it manages.
#
# REV-20260730-001 F1: the hold/rollback logic used to live entirely inside
# $REPO_DIR/deploy.sh -- the exact tree `--rollback` runs `git reset --hard`
# on. Rolling back from a post-fix revision to a pre-fix one checked out the
# OLD deploy.sh, which knew nothing about the (new, or any) hold, so the very
# next hourly cron tick undid the rollback within the hour. Reproduced live on
# all 4 hosts (pve0/pve1 11.x + site-a pve1/pve2).
#
# Fix: this file is deployed by deploy.sh's Phase 7 into $UPDATE_STATE_DIR,
# which is root-private (0700) and lives OUTSIDE $REPO_DIR -- `git reset
# --hard $REPO_DIR` cannot touch it no matter what revision is being rolled
# back to or from. Once deployed, BOTH the hourly cron line and deploy.sh's
# own --self-update/--rollback/--resume-updates dispatch exec THIS file
# instead of running the logic built into whatever $REPO_DIR happens to be.
# A rollback can put arbitrarily old (or no) update-control awareness into
# $REPO_DIR/deploy.sh; it cannot touch this copy, so the hold is enforced by
# the same reviewed code regardless of what is checked out.
#
# deploy.sh substitutes the two placeholders below for the host's real paths
# every time it deploys a fresh copy of this file. Manual/test invocation
# overrides them with REPO_DIR/UPDATE_STATE_DIR environment variables,
# exactly like deploy.sh's own self-update test harness does -- see
# test/selfupdate/run.sh.
# cron starts jobs with PATH=/usr/bin:/bin; ZFS before 2.1 has zfs/zpool only in /sbin and /usr/sbin (U18).
for _u18 in /usr/local/sbin /usr/sbin /sbin; do case ":${PATH:-}:" in *":$_u18:"*) ;; *) PATH="${PATH:-/usr/bin:/bin}:$_u18" ;; esac; done; unset _u18; export PATH
set -uo pipefail

# Not "$0": when test/selfupdate/run.sh `source`s this file from a differently
# named test-harness script (to reach emergency_disable directly without
# triggering the dispatch at the bottom), "$0" is the SOURCING script's own
# name, not this file's path -- but BASH_SOURCE[0] is always bash's own
# resolved path to whatever file is currently being read, sourced or executed
# alike. Using "$0" here caused a live miss on pve0 (2026-07-30): a test
# invocation shaped `bash -c 'source "$f"; ...'` left $0 as the literal string
# "bash", so emergency_disable's crontab-fallback ran `grep -vF "bash"` for
# real and silently dropped the unrelated `SHELL=/bin/bash` header line from
# the live crontab (restored by hand immediately after).
SELF="${BASH_SOURCE[0]}"

REPO_DIR="${REPO_DIR:-__REPO_DIR__}"
UPDATE_STATE_DIR="${UPDATE_STATE_DIR:-__UPDATE_STATE_DIR__}"
PREV_REV_FILE="$UPDATE_STATE_DIR/previous-revision"
UPDATE_HOLD_FILE="$UPDATE_STATE_DIR/update-hold"
GRANT_DATASETS_FILE="$UPDATE_STATE_DIR/grant-datasets"
APPLIED_REV_FILE="$UPDATE_STATE_DIR/applied-revision"

log()  { echo ">>> $*"; }
warn() { echo "!!! $*" >&2; }
die()  { echo "FATAL: $*" >&2; exit 1; }

# Identical semantics to deploy.sh's own copies (kept in sync deliberately --
# see the comment at deploy.sh's UPDATE_STATE_DIR block). Fails closed: a
# symlinked or group/world-writable state directory is treated as
# untrustworthy and stops the caller rather than being used anyway.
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
    if [ $(( 0${_mode} & 0022 )) -ne 0 ]; then
        warn "$UPDATE_STATE_DIR is group- or world-writable (mode $_mode) -- refusing to trust it as update-control state. Fix: chmod 0700 $UPDATE_STATE_DIR"
        return 1
    fi
    return 0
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

read_state_file() {
    local src="$1"
    if [ -L "$src" ]; then
        warn "$src is a symlink -- refusing to read through it. Remove it manually: ls -la $src"
        return 1
    fi
    [ -f "$src" ] || return 1
    cat "$src" 2>/dev/null
}

remove_state_file() {
    local dst="$1"
    if [ -L "$dst" ]; then
        warn "$dst is a symlink, not the state file this script wrote -- refusing to remove it automatically. Inspect and remove manually: ls -la $dst"
        return 1
    fi
    [ -e "$dst" ] || return 0
    rm -f "$dst" 2>/dev/null
}

# REV-20260730-001 F2: several branches used to just `warn` when the hold
# write itself failed, leaving the hourly cron entry free to keep retrying --
# the opposite of the required fail-closed default. This is the last-resort
# escalation for exactly that situation: try the normal hold file first, and
# if that cannot be written, try progressively more drastic ways to make sure
# the next scheduled invocation cannot advance the checkout anyway.
emergency_disable() {
    local reason="$1"
    if write_state_file "$UPDATE_HOLD_FILE" "$reason"; then
        sync_hold_marker
        return 0
    fi
    warn "could not write the update hold at $UPDATE_HOLD_FILE -- attempting an emergency circuit breaker instead"
    if chmod 000 "$SELF" 2>/dev/null; then
        warn "removed exec permission on $SELF -- the hourly cron line will now fail closed instead of retrying. Fix $UPDATE_STATE_DIR manually, then: chmod 0700 $SELF"
        return 0
    fi
    if crontab -l 2>/dev/null | grep -vF "$SELF" | crontab - 2>/dev/null; then
        warn "removed the hourly cron line invoking $SELF as a last-resort circuit breaker -- re-add it manually once $UPDATE_STATE_DIR is fixed"
        return 0
    fi
    warn "CRITICAL: could not write a hold, could not disable $SELF, could not remove its cron line -- $UPDATE_STATE_DIR needs immediate manual attention or this host will keep retrying hourly"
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
    log "release with: $SELF --resume-updates"
    return 0
}

# PULLING THE CODE IS NOT DEPLOYING IT.
#
# Measured on pve0 and pve1, 2026-09-02: both checkouts sat on the current main
# and both hosts were still mailing alert-digest.sh v9 -- thirteen versions
# behind. The hourly job fast-forwards $REPO_DIR and stops there, but four of
# the scripts the host actually RUNS (alert-digest.sh, notify-fail.sh,
# notify-warn.sh, check-pool-capacity.sh) are not files in the repo at all:
# they are generated from heredocs by deploy.sh and installed into
# /root/scripts. Nothing re-ran deploy.sh, so every change to them since v9 was
# merged, reviewed, green in CI -- and running nowhere. deploy.sh --check-only
# had been saying so on each host for weeks, to nobody.
#
# So a successful change of revision now applies itself. deploy.sh is
# idempotent on an already-deployed host by design (its own audit mode tells
# you to "re-run without --check-only to upgrade"), and measured at 4.7 s
# there, which is affordable hourly.
#
# THIS RUNS ON ROLLBACK TOO, and that is not symmetry for its own sake: a
# rollback that reset the checkout while leaving the NEWER generated scripts
# installed is the same defect mirrored, and worse, because the operator
# believes the host is back on the old code.
#
# EVIDENCE, because this is deploy.sh running unattended as root and this tool
# has wiped a crontab before. The root crontab is captured either side of the
# run; if it changed, the PRE-IMAGE is written to $UPDATE_STATE_DIR before the
# warning is printed, so the recovery material exists before anyone reads the
# log. The full output goes to $UPDATE_STATE_DIR/last-apply.log rather than
# into the hourly log, which would otherwise grow by 133 lines an hour.
#
# OPT-OUT: create $UPDATE_STATE_DIR/no-auto-apply. The host then tracks the
# repository without applying it -- which is exactly the state this function
# exists to end, so the file's own content says so.
# CRONTABS FOLLOW THE RELEASE (owner 2026-12-10, scope 1.1 point 3; REV-20261212-B13). deploy.sh
# writes no managed cron block, so a release that renders a config differently (#225, a quoted
# -X) left every installed block in the old form until somebody edited a relation. After every
# successful apply: `zfs-backup.sh cron-refresh --yes` -- the same jobs in a new form are
# rewritten, a change in WHICH jobs run is an alarm and waits for the admin. An account whose
# own checkout has not pulled this release yet (its pull runs at the same minute) is pending:
# the marker below makes the next hourly run, which has nothing to update, compare again.
# Never fatal to the update: the release is applied either way, the log and the alarm say what.
CRON_REFRESH_PENDING="$UPDATE_STATE_DIR/cron-refresh-pending"
# REV-20261213-B14: the revision the crontabs were last compared at. The first release with this
# code is applied by the previous updater, which has no refresh_crons and leaves no marker (lab,
# 1.0.59 -> 1.0.60): with no record of this revision, the next hourly run compares. Written before
# the comparison, so one that is stopped is not retried every hour (the marker above still is).
CRON_REFRESH_REV="$UPDATE_STATE_DIR/cron-refresh-rev"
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
        log "updates are HELD ($(read_state_file "$UPDATE_HOLD_FILE")) -- not updating. Resume with: $SELF --resume-updates"
        return 0
    fi
    if [ -L "$PREV_REV_FILE" ]; then
        warn "$PREV_REV_FILE is a symlink -- treating update-control state as tampered with, refusing to update. Resolve manually: ls -la $PREV_REV_FILE"
        return 1
    fi

    git -C "$REPO_DIR" fetch --quiet origin main 2>/dev/null \
        || { warn "fetch failed -- leaving $REPO_DIR on its current revision"; return 1; }

    local current target
    current=$(git -C "$REPO_DIR" rev-parse HEAD) || return 1
    target=$(git -C "$REPO_DIR" rev-parse FETCH_HEAD) || return 1

    local dirty
    dirty=$(git -C "$REPO_DIR" status --porcelain 2>&1)

    if [ "$current" = "$target" ]; then
        [ -n "$dirty" ] && warn "$REPO_DIR has uncommitted changes -- nothing to update, but this is worth a look: git -C $REPO_DIR status"
        # #228 (lab .96, 1.0.54, 2026-12-10): the checkout moved, deploy.sh then failed (the
        # delegated account's pull hit a full disk), and every later hourly run stopped here
        # with "nothing to update" -- the account stayed on the old release with no retry.
        # A revision the host was not applied at is applied again, each hour, until deploy.sh
        # succeeds. No record yet (a host updated before this file existed) counts as not
        # applied: one extra deploy.sh, which is idempotent. The no-auto-apply opt-out keeps
        # its meaning: the host tracks without applying.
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
    write_state_file "$PREV_REV_FILE" "$current" \
        || { warn "could not durably record $current at $PREV_REV_FILE -- refusing to activate $(printf '%.8s' "$target") without a working rollback point"; return 1; }

    local _move_ok=1
    if [ "$adopt" -eq 1 ]; then
        git -C "$REPO_DIR" reset -q --hard "$target" >/dev/null 2>&1 || _move_ok=0
    else
        git -C "$REPO_DIR" merge --ff-only "$target" >/dev/null 2>&1 || _move_ok=0
    fi
    if [ "$_move_ok" -eq 0 ]; then
        # F2: pointer-restoration failure after a bad fast-forward used to
        # only `warn`, leaving the hourly cron entry able to retry with an
        # uncertain rollback pointer. Escalate through emergency_disable.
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
    # The revision moved; whether the HOST moved is a separate fact, and the
    # return code now reports the second one. A checkout that advanced while
    # the installed scripts did not is not an updated host, and reporting 0
    # for it is the fail-open shape this project keeps finding.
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
    git -C "$REPO_DIR" cat-file -e "${target}^{commit}" 2>/dev/null \
        || die "recorded revision $target is not in $REPO_DIR -- resolve manually"

    write_state_file "$UPDATE_HOLD_FILE" \
        "rollback $(printf '%.8s' "$from") -> $(printf '%.8s' "$target") started $(date '+%Y-%m-%d %H:%M:%S')" \
        || die "could not record an update hold at $UPDATE_HOLD_FILE -- refusing to roll back without one. Fix $UPDATE_STATE_DIR and retry."
    sync_hold_marker

    if ! git -C "$REPO_DIR" reset --hard "$target" >/dev/null 2>&1; then
        # F2: this used to discard the re-write's own failure (2>/dev/null,
        # no check). If the reset itself failed AND the hold message can't
        # even be refreshed, escalate instead of silently trusting the
        # original (now possibly stale) hold to still be doing its job.
        emergency_disable "rollback to $(printf '%.8s' "$target") FAILED at $(date '+%Y-%m-%d %H:%M:%S') -- checkout may be inconsistent, held for manual investigation" \
            || warn "emergency circuit breaker also failed after a failed reset -- $UPDATE_STATE_DIR needs manual attention immediately"
        die "git reset --hard $target failed -- automatic updates remain HELD, investigate $REPO_DIR manually"
    fi

    write_state_file "$UPDATE_HOLD_FILE" \
        "rolled back from $(printf '%.8s' "$from") to $(printf '%.8s' "$target") on $(date '+%Y-%m-%d %H:%M:%S')" \
        || warn "rollback succeeded but could not refresh the hold message at $UPDATE_HOLD_FILE (the hold from before the reset is still in place)"

    # Re-generate at the OLD revision. Skipping this leaves the newer
    # alert-digest.sh (and friends) installed under a rolled-back checkout --
    # the same defect as an un-applied update, but more dangerous, because the
    # operator has just been told the host is back on the old code.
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
    log "When the fix is on main:  $SELF --resume-updates"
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
    # (or escalate) rather than defaulting open.
    if [ "$rc" -ne 0 ] && [ "$had_hold" -eq 1 ]; then
        warn "the explicit update after --resume-updates failed -- restoring the hold rather than leaving automatic updates enabled"
        emergency_disable "restored after a failed --resume-updates on $(date '+%Y-%m-%d %H:%M:%S') -- previous hold was: $hold_content" \
            || warn "emergency circuit breaker also failed after a failed resume -- automatic updates may retry hourly. Investigate $UPDATE_STATE_DIR manually."
    fi
    return "$rc"
}

# Guarded so test/selfupdate/run.sh can `source` this file to reach the
# functions above (e.g. emergency_disable) without also running the dispatch
# below -- a real invocation (`bash update-control.sh --self-update`, or cron
# exec'ing it directly) always has BASH_SOURCE[0] == $0 and is unaffected.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    case "${1:-}" in
        --self-update)    do_self_update;    exit $? ;;
        --rollback)       do_rollback;       exit $? ;;
        --resume-updates) do_resume_updates; exit $? ;;
        --hold-updates)   do_hold_updates;   exit $? ;;
        *) die "usage: $0 --self-update|--rollback|--resume-updates|--hold-updates" ;;
    esac
fi
