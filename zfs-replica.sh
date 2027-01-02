#!/bin/bash
# zfs-replica.sh -- one run of one replica on the new module (design A10).
#
#   zfs-replica.sh run NAME --config=FILE
#
# Called by `zfs-backup.sh run-replicas --name=NAME --inner`, the line a replica with
# `module = new` has in the crontab. It decides nothing: gen-cron.sh, the one parser, says
# what the run is (--replica-record=NAME) and this file does it, in this order:
#   1. lock the replica     (one run at a time; an edit of the replica takes the same lock)
#   2. read the record
#   3. attach the disk      (removable: zfs-media-gate.sh, as the old line does)
#   4. read the record again: anything different = nothing is copied
#   5. what is over the retention already goes first, for room (prune_first); then per
#      source: copy, then the prunes of that source's copy, only if it succeeded.
#      Every source is tried; the first error is the result.
#   6. detach with that result, whatever happened
#
# rc: 0 done, or the disk is not here (the gate's quiet skip); 75 skipped (another run, an
# edit, or the record changed); 2 the record cannot be read; otherwise the first failed
# step's own rc.

set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
say() { echo "$(date '+%F %T') - replica '${NAME:-?}': $1" >&2; }   # stderr: what zfs-job puts in the log and the alert

NAME=""; CONFIG=""
case "${1:-}" in run) shift ;; *) echo "usage: zfs-replica.sh run NAME --config=FILE" >&2; exit 2 ;; esac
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
# Opened for reading: a lock file made by root serves a delegated account too.
{ [ -e "$LOCK" ] || ( umask 022; : >> "$LOCK" ); } 2>/dev/null
{ exec {LOCKFD}<"$LOCK"; } 2>/dev/null || { say "cannot open $LOCK -- nothing was copied"; exit 2; }
flock -n "$LOCKFD" || { say "another run or an edit of this replica is in progress -- this run is skipped"; exit 75; }

# The record, one fact per line, fields split by TAB. A record without its last line is a
# cut one, and an unknown fact means this file is older than the parser: both refuse.
record_read() {   # -> stdout
    local r
    r=$(REPO_DIR="$REPO_DIR" bash "$SCRIPT_DIR/gen-cron.sh" -c "$CONFIG" --replica-record="$NAME" 2>/dev/null) || return 1
    [ "${r##*$'\n'}" = "end" ] || return 1
    printf '%s' "$r"
}
RECORD=$(record_read) || { REPO_DIR="$REPO_DIR" bash "$SCRIPT_DIR/gen-cron.sh" -c "$CONFIG" --replica-record="$NAME" >/dev/null; say "the config '$CONFIG' gives no record of this replica on the new module (see above) -- nothing was copied"; exit 2; }

DST=""; MEDIA=""; BIN=""; GUIDS=""; RECURSIVE=0; SRCS=(); ARGS=(); OPTS=(); PRUNES=()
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
        schedule|on_insert|notify|monitor|rotate|account|end) ;;   # compared, not used
        *) say "the record holds '$k', which this version does not know -- nothing was copied"; exit 2 ;;
    esac
done <<< "$RECORD"
[ -n "$DST" ] && [ -n "$BIN" ] && [ "${#SRCS[@]}" -gt 0 ] && case "$MEDIA" in removable|fixed) true ;; *) false ;; esac \
    || { say "the record is incomplete -- nothing was copied"; exit 2; }

POOL="${DST%%/*}"; GATE="$BIN/zfs-media-gate.sh"
WHAT=(--source "$(IFS=,; printf '%s' "${SRCS[*]}")" --prefix -)

# Per dataset of the source that has a copy on the disk: its name, TAB, the newest snapshot of
# that copy the source still has (as a snapshot or a bookmark, by GUID) -- what the next
# increment starts from; "-" = none.
bases() {   # <source>; rc != 0: could not be read, or there is no copy yet
    local a b
    local -a deep=(-d 1)
    [ "$RECURSIVE" = 1 ] && deep=(-r)
    a=$(zfs list -H -o name,guid -s createtxg -t filesystem,volume,snapshot,bookmark "${deep[@]}" "$1" 2>/dev/null) || return 1
    b=$(zfs list -H -o name,guid -s createtxg -t snapshot "${deep[@]}" "$DST/$1" 2>/dev/null) || return 1
    [ -n "$a" ] && [ -n "$b" ] || return 1
    awk -F'\t' -v cut="$((${#DST} + 2))" '
        NR == FNR { n = $1; if (sub(/[@#].*/, "", n)) has[n, $2] = 1; else live[n] = 1; next }
        { n = substr($1, cut); sub(/@.*/, "", n); if (!(n in live)) next
          if ((n, $2) in has) base[n] = $1; else if (!(n in base)) base[n] = "-" }
        END { for (n in base) print n "\t" base[n] }' <(printf '%s\n' "$a") <(printf '%s\n' "$b")
}

# #S6: the prunes come after a successful copy, so a disk too full for the increment stayed
# full for ever. What they would remove anyway goes before the copy too. Normally that is
# nothing: the last run did it. A base is never given up for room, and what cannot be read
# leaves everything as it is. No result of its own: the same prunes run again after the copy.
prune_first() {   # <source>
    local b plan gone safe
    [ "${#PRUNES[@]}" -gt 0 ] && b=$(bases "$1") && [ -n "$b" ] || return 0
    plan=$(prune_copy "$DST/$1" -n 2>&1) || return 0
    # A family whose prune is running elsewhere is not in the plan, so the plan is not whole.
    case "$plan" in *" - skipping this run"*) return 0 ;; esac
    # One held now ("Would skip") may be free when the real prune comes: it counts as going.
    gone=$(sed -nE 's/^\[DRY-RUN\] Would (delete snapshot|skip snapshot \(.*\)): //p' <<< "$plan")
    [ -n "$gone" ] || return 0
    # Only a comparison that was made, and found no base, lets anything be removed.
    safe=$(awk -F'\t' 'NR == FNR { gone[$0] = 1; g++; next } { n++; if ($2 == "-" || $2 in gone) hit = 1 }
        END { if (g && n && !hit) print "safe" }' <(printf '%s\n' "$gone") <(printf '%s\n' "$b"))
    if [ "$safe" != safe ]; then
        say "'$DST/$1' is not pruned before the copy: a dataset there would be left with nothing in common with its source"
        return 0
    fi
    say "'$DST/$1' holds snapshots over its retention: removed before the copy"
    prune_copy "$DST/$1" || :
    timeout --foreground 600 zpool wait -t free "$POOL" 2>/dev/null || :     # the room comes back in the background
}

# After a failed copy: says so if the increment is bigger than the room. Silent when unsure.
short_of_room() {   # <source>
    local b n base top x need=0 free part=0
    local -a raw=()
    # With an exclusion, or the newest snapshot only, the estimate below would be too high.
    case " ${OPTS[*]} " in *" -X "*|*" -E "*|*" -i "*) return 0 ;; *" -w "*) raw=(-w) ;; esac
    b=$(bases "$1") && [ -n "$b" ] || return 0
    while IFS=$'\t' read -r n base; do
        top=$(zfs list -H -o name -s createtxg -t snapshot -d 1 "$n" 2>/dev/null) || return 0
        top="${top##*$'\n'}"; [ "${top#*@}" != "${base#*@}" ] || continue
        x=$(zfs send -nPc "${raw[@]+"${raw[@]}"}" -I "@${base#*@}" "$top" 2>/dev/null < /dev/null) || return 0
        x=$(awk '$1 == "size" { print $2 }' <<< "$x")
        case "$x" in ''|*[!0-9]*) return 0 ;; esac
        need=$((need + x))
        # What the failed receive left, to be resumed, is room this increment already has.
        x=$(zfs get -H -p -o value used "$DST/$n/%recv" 2>/dev/null)
        case "$x" in ''|*[!0-9]*) ;; *) part=$((part + x)) ;; esac
    done <<< "$b"
    free=$(zfs get -H -p -o value available "$DST/$1" 2>/dev/null)
    case "$free" in ''|*[!0-9]*) return 0 ;; esac
    free=$((free + part))
    [ "$need" -le "$free" ] || say "NO ROOM: the increment of '$1' needs about $(numfmt --to=iec "$need"), '$DST/$1' has $(numfmt --to=iec "$free") free, short by $(numfmt --to=iec "$((need - free))"). Lower the retention of this replica, or use a bigger disk."
}

prune_copy() {   # <dataset on the disk> [-n]: stops at the first failed prune (less is the safe side)
    local p fam
    local -a rec=(${2:+"$2"})
    [ "$RECURSIVE" = 1 ] && rec+=(-R)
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
    for i in "${!SRCS[@]}"; do prune_first "${SRCS[$i]}"; done     # all of them: they share the disk
    for i in "${!SRCS[@]}"; do
        "$BIN/snapget.sh" "${OPTS[@]}" "${ARGS[$i]}" "$DST"; r=$?
        if [ "$r" -eq 0 ]; then prune_copy "$DST/${SRCS[$i]}"; r=$?; else short_of_room "${SRCS[$i]}"; fi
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
