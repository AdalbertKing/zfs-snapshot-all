#!/bin/bash
# zfs-replica.sh -- one run of one replica on the new module (design A10).
#
#   zfs-replica.sh run NAME --config=FILE
#   zfs-replica.sh note NAME --config=FILE    only the state file below (zfs-backup.sh, on an edit)
#
# Called by `zfs-backup.sh run-replicas --name=NAME --inner`, the line a replica with
# `module = new` has in the crontab. It decides nothing: gen-cron.sh, the one parser, says
# what the run is (--replica-record=NAME) and this file does it, in this order:
#   1. lock the replica     (one run at a time; an edit of the replica takes the same lock)
#   2. read the record, and write from it NAME.module, the state file: this replica is on the new
#      module, under this label, and these are its target, sources and disks. zfs-job.sh refuses
#      an old line by it; delsnaps.sh -B keeps the bookmarks the disks come back by
#   3. attach the disk      (removable: zfs-media-gate.sh, as the old line does)
#   4. read the record again: anything different = nothing is copied
#   5. per source: copy, then the prunes of that source's copy, only if it succeeded.
#      Every source is tried; the first error is the result.
#   6. detach with that result, whatever happened
#
# rc: 0 done, or the disk is not here (the gate's quiet skip); 75 skipped (another run, an
# edit, or the record changed); 2 the record cannot be read; otherwise the first failed
# step's own rc.

set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
say() { echo "$(date '+%F %T') - replica '${NAME:-?}': $1" >&2; }   # stderr: what zfs-job puts in the log and the alert

NAME=""; CONFIG=""; VERB="${1:-}"
case "$VERB" in run|note) shift ;; *) echo "usage: zfs-replica.sh run|note NAME --config=FILE" >&2; exit 2 ;; esac
for a in "$@"; do
    case "$a" in
        --config=?*) CONFIG="${a#*=}" ;;
        -*) echo "zfs-replica.sh: unknown option '$a'" >&2; exit 2 ;;
        *)  [ -z "$NAME" ] || { echo "zfs-replica.sh: one NAME" >&2; exit 2; }; NAME="$a" ;;
    esac
done
case "$NAME" in ''|*[!A-Za-z0-9._-]*) echo "zfs-replica.sh: '$NAME' is not a replica name" >&2; exit 2 ;; esac
[ -r "$CONFIG" ] || { say "cannot read the config '$CONFIG' -- nothing was copied"; exit 2; }

# This checkout's programs, whatever repo_dir the config carries: an account runs its own copy
# and cannot read root's (gencron_as_target does the same).
REPO_DIR="${REPO_DIR:-$SCRIPT_DIR}"
STATE_DIR="${MEDIA_STATE_DIR:-/var/lib/zfs-snapshot-all/media}"
LOCK="$STATE_DIR/$NAME.module.lock"
mkdir -p "$STATE_DIR" 2>/dev/null || :
if [ "$VERB" = run ]; then      # note: the edit that asks holds the lock
# Opened for reading: a lock file made by root serves a delegated account too.
{ [ -e "$LOCK" ] || ( umask 022; : >> "$LOCK" ); } 2>/dev/null
{ exec {LOCKFD}<"$LOCK"; } 2>/dev/null || { say "cannot open $LOCK -- nothing was copied"; exit 2; }
flock -n "$LOCKFD" || { say "another run or an edit of this replica is in progress -- this run is skipped"; exit 75; }
fi

# The record, one fact per line, fields split by TAB. A record without its last line is a
# cut one, and an unknown fact means this file is older than the parser: both refuse.
record_read() {   # -> stdout
    local r
    r=$(REPO_DIR="$REPO_DIR" bash "$SCRIPT_DIR/gen-cron.sh" -c "$CONFIG" --replica-record="$NAME" 2>/dev/null) || return 1
    [ "${r##*$'\n'}" = "end" ] || return 1
    printf '%s' "$r"
}
RECORD=$(record_read) || { REPO_DIR="$REPO_DIR" bash "$SCRIPT_DIR/gen-cron.sh" -c "$CONFIG" --replica-record="$NAME" >/dev/null; say "the config '$CONFIG' gives no record of this replica on the new module (see above) -- nothing was copied"; exit 2; }

DST=""; MEDIA=""; BIN=""; GUIDS=""; LABEL=""; RECURSIVE=0; SRCS=(); ARGS=(); OPTS=(); PRUNES=()
while IFS=$'\t' read -r k v w; do
    case "$k" in
        dst)     DST="$v" ;;
        media)   MEDIA="$v" ;;
        bin)     BIN="$v" ;;
        guids)   GUIDS="$v" ;;
        recursive) RECURSIVE="$v" ;;
        source)  SRCS+=("$v"); ARGS+=("$w") ;;    # the dataset, and how the engine is given it
        option)  OPTS+=("$v") ;;                  # one word of the engine's options
        prune)   PRUNES+=("$v $w") ;;             # family, how many stay
        notify)  LABEL="$v" ;;
        schedule|on_insert|monitor|rotate|account|end) ;;   # compared, not used
        *) say "the record holds '$k', which this version does not know -- nothing was copied"; exit 2 ;;
    esac
done <<< "$RECORD"
[ -n "$DST" ] && [ -n "$BIN" ] && [ "${#SRCS[@]}" -gt 0 ] && case "$MEDIA" in removable|fixed) true ;; *) false ;; esac \
    || { say "the record is incomplete -- nothing was copied"; exit 2; }
STATE=$(printf 'label\t%s\ndst\t%s\nguids\t%s\n' "$LABEL" "$DST" "$GUIDS"; printf 'source\t%s\n' "${SRCS[@]}"; echo end)
if [ "$(cat "$STATE_DIR/$NAME.module" 2>/dev/null)" != "$STATE" ]; then
    tmp=$(mktemp "$STATE_DIR/.$NAME.module.XXXXXX") && printf '%s\n' "$STATE" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$STATE_DIR/$NAME.module" \
        || { rm -f "${tmp:-}"; say "cannot write $STATE_DIR/$NAME.module -- nothing was copied"; exit 2; }
fi
[ "$VERB" = run ] || exit 0

POOL="${DST%%/*}"; GATE="$BIN/zfs-media-gate.sh"
WHAT=(--source "$(IFS=,; printf '%s' "${SRCS[*]}")" --prefix -)

prune_copy() {   # <dataset on the disk>: stops at the first failed prune (less is the safe side)
    local p fam
    local -a rec=()
    [ "$RECURSIVE" = 1 ] && rec=(-R)
    for p in "${PRUNES[@]+"${PRUNES[@]}"}"; do
        fam="${p% *}"
        # prev_: copies the engine renamed because the source reused their name; -S proves
        # each by its own GUID.
        if [ "$fam" = prev_ ]; then "$BIN/delsnaps.sh" -A "${rec[@]+"${rec[@]}"}" -S "$1" "$fam" "-M${p##* }" || return
        else "$BIN/delsnaps.sh" -A "${rec[@]+"${rec[@]}"}" "$1" "$fam" "-M${p##* }" || return; fi
    done
}

# A subshell: the gate records its caller (this process) as the run that holds the disk, and
# a signal ends it between two sources while the detach below still happens.
copy_all() (
    trap 'exit 143' TERM INT HUP
    m=0
    if [ "$MEDIA" = removable ]; then
        at=("${WHAT[@]}")
        [ -z "$GUIDS" ] || at+=(--guids "$GUIDS")
        [ "$RECURSIVE" = 1 ] && at+=(--recursive)
        "$GATE" attach "$POOL" "$NAME" --dataset "$DST" "${at[@]}"; a=$?
        [ "$a" -ne 1 ] || exit 0        # the disk is not here
        [ "$a" -eq 0 ] || exit "$a"
    fi
    now=$(record_read) || { say "the config can no longer be read -- nothing was copied"; exit 2; }
    [ "$now" = "$RECORD" ] || { say "its config changed while this run was starting -- nothing was copied, the next run uses the new one"; exit 75; }
    for i in "${!SRCS[@]}"; do
        "$BIN/snapget.sh" "${OPTS[@]}" "${ARGS[$i]}" "$DST"; r=$?
        [ "$r" -ne 0 ] || { prune_copy "$DST/${SRCS[$i]}"; r=$?; }
        [ "$m" -ne 0 ] || m=$r
    done
    exit "$m"
)

trap : TERM INT HUP     # a signal must not skip the detach
copy_all; m=$?
[ "$MEDIA" = removable ] || exit "$m"
"$GATE" detach "$POOL" "$NAME" "${WHAT[@]}" --engine-rc "$m"; d=$?
[ "$m" -eq 0 ] || exit "$m"
exit "$d"
