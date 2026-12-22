#!/bin/bash
# ------------------------------------------------------------------------------
# zfs-media-gate.sh -- the import/export bracket around a replica onto removable
# media.
#
# THE SHAPE, from the owner (2026-08-28), modelled on FerroBackup's replica: a
# source may have several replica targets -- three in the case that prompted
# this -- and two of them are pools on disks that get unplugged and carried
# away. So a write to one of those is bracketed:
#
#     zpool import  ->  sync  ->  zpool export
#
# and the disk can be pulled the moment the run ends. Triggered from cron, or by
# something firing when the medium is inserted; this file does not care which.
#
# THE TRANSFER ITSELF IS NOT NEW. A replica onto a local pool is what
# `zfs-backup.sh local-backup` already installs -- snapsend to a local target.
# What was missing is everything around it, and one thing in particular:
#
#     THE ABSENCE OF ONE MEDIUM IS NOT AN ERROR.
#
# It is a disk in a safe. Every other relationship in this package treats an
# unreachable target as a fault because for them it is one; here it is the
# normal state most of the time, and one replica being away must not fail the
# run, alarm anyone, or affect the other two.
#
#   zfs-media-gate.sh attach <pool> <label>   import if needed; 0 = go, 1 = away
#   zfs-media-gate.sh detach <pool> <label>   export, but ONLY if we imported it
#   zfs-media-gate.sh status <pool> <label>   look, change nothing
#   zfs-media-gate.sh hold|release <pool> <label>
#                                            the operator holds the medium (browsing,
#                                            a restore): scheduled copies skip it
#   zfs-media-gate.sh age <pool> <label> --warn D --crit D
#                                            how long since this medium was last
#                                            PROVED current; 0/1/2 like
#                                            check-snap-age, 3 = cannot tell
#
# ONLY WHAT WE TOOK. If the pool was already imported when `attach` ran, it was
# somebody else's decision -- a person looking at it, another job, an operator
# mid-task -- and `detach` leaves it alone. Exporting a pool this run did not
# import would yank the floor out from under whoever did. Same discipline as the
# restore's pause, and for the same reason.
# ------------------------------------------------------------------------------
# cron starts jobs with PATH=/usr/bin:/bin; ZFS before 2.1 has zfs/zpool only in /sbin and /usr/sbin (U18).
for _u18 in /usr/local/sbin /usr/sbin /sbin; do case ":${PATH:-}:" in *":$_u18:"*) ;; *) PATH="${PATH:-/usr/bin:/bin}:$_u18" ;; esac; done; unset _u18; export PATH
set -uo pipefail

VERSION='v1.1'

# Shared helpers (usb_queue_raise). The WHOLE library is sourced, from this file's own
# real directory -- the way zfs-backup.sh finds its LIBCOMMON -- so a gate invoked as
# $SCRIPT_DIR/zfs-media-gate.sh from cron or udev finds it next to itself. It defines
# nothing the gate also defines (checked 2026-11-09: warn/die/json_escape/read_server_conf/
# SERVER_CONF/CLIENTS_DIR/PEER_*/record_get/record_load..., against the gate's say/emit/
# record_snap_for/record_write); the gate's own definitions below come later and would win
# anyway. Missing is fatal with rc 2, the gate's "a human is needed", not a silent skip.
_GATE_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
[ -r "$_GATE_DIR/lib-backup-common.sh" ] || { echo "zfs-media-gate: cannot read $_GATE_DIR/lib-backup-common.sh -- the checkout is incomplete" >&2; exit 2; }
# shellcheck disable=SC1090
source "$_GATE_DIR/lib-backup-common.sh"

usage() {
    cat >&2 <<'EOF'
Usage: zfs-media-gate.sh <attach|detach|status|age|rotation|forget|running|scrubwait|scrub|stop|hold|release> <pool> <label> [--dataset D] [--dir DIR]...
                         [--source DS]... [--prefix P|-] [--stats FILE] [--quiet]

  --prefix - means ANY snapshot: a passive replica takes none of its own.

  --source is repeatable: one job may copy several datasets onto the same
  medium, inside ONE import/export window. The no-work fast path then needs
  every one of them quiet AND proved current on this medium.

  attach   import the pool if it is not already imported.
             0  the medium is here -- run the job
             1  it is not here -- skip the job, quietly, WITHOUT alerting
             2  something is wrong and a human is needed
  detach   export the pool, but only if this tool imported it.
  status   report presence; change nothing.
  age      --warn D --crit D (e.g. 9d, 36h): time since the medium was last
           proved current. 0 ok, 1 warning, 2 critical, 3 cannot tell --
           the exit codes of check-snap-age, so a monitor line reads it the
           same way.
  rotation --every D (e.g. 7d): has the disk been swapped within D? A monitor
           verb, run every quarter of an hour like `age`. It looks for this
           replica's disk WITHOUT importing it (imported, or in the slot), and
           records which disk is in use since when. Swapped = a different disk
           (several in --guids), or for a single disk: taken out (not seen by two
           looks in a row) and put back. A disk kept outside the server is fine.
           0 ok, 2 not swapped within D, 3 cannot tell (bad --every, the record
           cannot be written, zpool did not answer in MEDIA_ROT_TIMEOUT s).
           --beep HH-HH: a disk not swapped also beeps (the PC speaker),
           Monday to Friday from HH to HH; the line says whether it could.
  running  is a copy of this replica running now? 0 yes (says since when),
           1 no. Changes nothing.
  forget   remove this replica's state files (remove-replica). 0 done; 75 a
           copy is running -- its own run records stay for its detach.
  scrub    scrub the imported pool now, whatever the date, within
           MEDIA_SCRUB_WAIT (0 = no limit), and record it for `age`. Imports and
           exports nothing (scrub-media brackets it with attach/detach).
           0 done or paused; 1 not imported; 2 the scrub could not run.
  stop     stop the copy holding this medium (a hung disk): its engine fails the
           transfer and the job detaches; the resume point stays. --expect
           PID:START stops only that run. 0 stopped; 1 none running; 3 not
           copying now; 4 the engine outlived the stop; 5 not the expected run.
  hold     the operator holds this medium (zfs-backup.sh media-attach): until
           `release`, a scheduled attach skips the run (rc 1: nothing copied,
           nothing written) and a detach leaves the pool imported. Imports
           nothing itself. 0 held; 75 a copy is running now. --idle: 75 also
           while a run's medium is still imported (being put away, or the run
           was cut short); 2 if that cannot be told.
  release  end the operator's hold (zfs-backup.sh media-detach). 0 always.
EOF
    exit 2
}

# WHERE TO LOOK FOR THE DISK. `zpool import` scans /dev by default, which is
# right for a disk in a slot and wrong for anything else -- and when it is
# wrong the pool is simply not found, so a medium that IS present reads as
# away and the job skips for ever without saying anything is amiss.
#
# Found on the lab, 2026-08-29: a file-backed pool used to stand in for a
# removable disk was reported "not here" while sitting in /root. Repeatable,
# passed straight through to `zpool import -d`.
VERB=""; POOL=""; LABEL=""; DATASET=""; STATS=""; QUIET=0; _own=0; _erc=0; _fm=""
_skip=no; _rec_guid=""; _rec_snap=""; _now_guid=""; _new_snap=""; _src=""
RECURSIVE=0; _need=0; _new=""; _ok=""; _b=""; _free=""
SOURCE=""; PREFIX=""; ENGINE_RC=""; AGE_WARN=""; AGE_CRIT=""; ROT_EVERY=""; ROT_BEEP=""; STOP_PIN=""
# --prefix - : ANY snapshot (a passive replica, which takes none of its own and
# carries every family already there -- owner note 20, 2026-10-08). PREFIX is
# then empty, so "@${PREFIX}" matches every snapshot name; has_family says the
# family is known even though it has no name.
PREFIX_ANY=0
has_family() { [ -n "$PREFIX" ] || [ "$PREFIX_ANY" = 1 ]; }
# --guids G1,G2: THE DISKS OF THIS REPLICA, by pool GUID (owner 2026-10-09: "replika
# powinna jednoznacznie rozpoznawac dyski po ID, a nie po samej nazwie puli. Co sie
# stanie, gdy pomyle dysk z innej firmy i tez bedzie mial repl?"). A pool name is a
# convention, and another site using this package names its media the same way. With
# the list given, a disk whose pool merely has the right NAME is refused before it is
# imported -- read from the import scan, which needs no import. Without it the gate
# behaves as before (name + base dataset), so replicas configured earlier keep working.
ALLOWED_GUIDS=""
guid_ok() { [ -z "$ALLOWED_GUIDS" ] && return 0; case ",$ALLOWED_GUIDS," in *",$1,"*) return 0 ;; esac; return 1; }
# REV-20261214-B17: the beep for a sound card -- 48 kHz mono S16_LE, three 0.3 s tones of 1 kHz
# with 0.2 s of silence after each (Owner, a production host 2026-12-14: 1 kHz the loudest). Twin in deploy.sh.
beep_pcm() {
    perl -e '$r = 48000; for (1 .. 3) { print pack("s<*", map { int(32000 * sin(6.2831853 * 1000 * $_ / $r)) } 0 .. 14399), pack("s<*", (0) x 9600) }'
}
# --source is REPEATABLE. One replica job may copy several datasets onto the
# same medium, and it must do so inside ONE import/export window: the window is
# the exposure, so a job with three sources that bracketed each one separately
# would open three windows to save nothing.
#
# SOURCE stays as the FIRST source purely so the existing messages keep naming
# something concrete; every decision below reads SOURCES.
SOURCES=()
# A ZFS dataset name cannot contain a comma (measured: `zfs create hdd/x,y` is
# refused, "invalid character ','"), so a comma here is always a separator and
# never part of a name.
_msrc_add() {
    local _a _v="$1"
    while [ -n "$_v" ]; do
        _a="${_v%%,*}"
        [ -n "$_a" ] && SOURCES+=("$_a")
        case "$_v" in *,*) _v="${_v#*,}" ;; *) _v="" ;; esac
    done
}
IMPORT_DIRS=(); HOLD_IDLE=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        -V|--version) echo "$VERSION"; exit 0 ;;
        -h|--help)    usage ;;
        --quiet)      QUIET=1; shift ;;
        --stats)      STATS="${2:-}"; shift 2 ;;
        --stats=*)    STATS="${1#--stats=}"; shift ;;
        --dataset)    DATASET="${2:-}"; shift 2 ;;
        --dataset=*)  DATASET="${1#--dataset=}"; shift ;;
        --dir)        IMPORT_DIRS+=(-d "${2:-}"); shift 2 ;;
        --dir=*)      IMPORT_DIRS+=(-d "${1#--dir=}"); shift ;;
        # Repeatable AND comma-separated, because the generated cron line is
        # measured in characters against a hard limit: cron refuses a command
        # over 1000 bytes, and `--source ` in front of every dataset, twice per
        # line (attach and detach), is 18 bytes per source spent on nothing.
        # Measured on pve9 2026-08-30 -- the one-source replica line was
        # already 934 characters.
        --recursive)  RECURSIVE=1; shift ;;
        --idle)       HOLD_IDLE=1; shift ;;   # hold: only with no run's medium still imported
        --source)     _msrc_add "${2:-}"; shift 2 ;;
        --source=*)   _msrc_add "${1#--source=}"; shift ;;
        --expect)     STOP_PIN="${2:-}"; STOP_PIN="${STOP_PIN/:/ }"; STOP_PIN_SET=1; shift 2 ;;
        --engine-rc)   ENGINE_RC="${2:-}"; shift 2 ;;
        --engine-rc=*) ENGINE_RC="${1#--engine-rc=}"; shift ;;
        --guids)      ALLOWED_GUIDS="${2:-}"; shift 2 ;;
        --guids=*)    ALLOWED_GUIDS="${1#--guids=}"; shift ;;
        --prefix)     PREFIX="${2:-}"; shift 2 ;;
        --prefix=*)   PREFIX="${1#--prefix=}"; shift ;;
        --warn)       AGE_WARN="${2:-}"; shift 2 ;;
        --warn=*)     AGE_WARN="${1#--warn=}"; shift ;;
        --crit)       AGE_CRIT="${2:-}"; shift 2 ;;
        --crit=*)     AGE_CRIT="${1#--crit=}"; shift ;;
        --every)      ROT_EVERY="${2:-}"; shift 2 ;;
        --every=*)    ROT_EVERY="${1#--every=}"; shift ;;
        --beep)       ROT_BEEP="${2:-}"; shift 2 ;;
        --beep=*)     ROT_BEEP="${1#--beep=}"; shift ;;
        -*)           echo "unknown option: $1" >&2; usage ;;
        *)            if   [ -z "$VERB" ];  then VERB="$1"
                      elif [ -z "$POOL" ];  then POOL="$1"
                      elif [ -z "$LABEL" ]; then LABEL="$1"
                      else echo "too many arguments: $1" >&2; usage
                      fi; shift ;;
    esac
done
[ "$PREFIX" = "-" ] && { PREFIX=""; PREFIX_ANY=1; }
[ -n "$VERB" ] && [ -n "$POOL" ] && [ -n "$LABEL" ] || usage
case "$VERB" in attach|detach|status|age|rotation|forget|running|scrubwait|scrub|stop|hold|release) ;; *) echo "unknown verb: $VERB" >&2; usage ;; esac

# SOURCE is the first one, for the messages that name a dataset.
[ "${#SOURCES[@]}" -gt 0 ] && SOURCE="${SOURCES[0]}"

# A pool name and a label both reach a shell command and a file path. Checked
# here rather than assumed: this runs from cron with whatever the generator
# wrote, and from udev with whatever the rule passed.
case "$LABEL" in *[!A-Za-z0-9._-]*) echo "zfs-media-gate: '$LABEL' is not a valid label" >&2; exit 2 ;; esac
case "$POOL"  in *[!A-Za-z0-9._:-]*|''|-*) echo "zfs-media-gate: '$POOL' is not a valid pool name" >&2; exit 2 ;; esac
case "$ALLOWED_GUIDS" in *[!0-9,]*) echo "zfs-media-gate: --guids '$ALLOWED_GUIDS' -- pool GUIDs (digits), comma-separated" >&2; exit 2 ;; esac

command -v zfs   >/dev/null || { echo "zfs-media-gate: 'zfs' not found in PATH" >&2; exit 2; }
command -v zpool >/dev/null || { echo "zfs-media-gate: 'zpool' not found in PATH" >&2; exit 2; }

STATE_DIR="${MEDIA_STATE_DIR:-/var/lib/zfs-snapshot-all/media}"
SEEN="$STATE_DIR/$LABEL.last-seen"
WATCHED="$STATE_DIR/$LABEL.watched-since"   # first age check without any copy (#104)
TREE="$STATE_DIR/$LABEL.tree"                # what the medium holds, read at the last export (#D8)
OURS="$STATE_DIR/$LABEL.imported-by-us"
# #D5 (owner 2026-12-09: attach the disk from the menu, to browse its snapshots or restore
# from it). <epoch> <who>. While it exists the medium is the operator's: a scheduled run's
# attach skips (nothing copied, nothing marked current) and its detach does not export it
# from under a restore. Only zfs-backup.sh media-attach/media-detach set MEDIA_OPERATOR=1
# and pass. A hold left behind is seen: F6 shows it, and the age monitor alerts as for any
# medium that stops being copied.
HELD="$STATE_DIR/$LABEL.held-by-operator"
held_by_operator() { [ -f "$HELD" ] && [ "${MEDIA_OPERATOR:-0}" != 1 ]; }
held_since() { local e; e="$(awk 'NR==1{print $1}' "$HELD" 2>/dev/null)"; date -d "@$e" '+%Y-%m-%d %H:%M' 2>/dev/null || echo unknown; }
SCRUBREC="$STATE_DIR/$LABEL.scrub"     # <epoch> <done|paused|failed> <errors> <health> (owner note #29)
SCRUBWAIT="$STATE_DIR/$LABEL.scrubwait" # <epoch> <guid> <copy|scrub> <pid> <start>: a wait for the scrub (#A3, B20 r2)
# <epoch> <failed|refused>: the last export of this medium by a detach did not happen. Removed
# by the next export that succeeds. `age` turns it into a WARNING while the pool is still
# imported (REV-20261129-B02 B3): "DO NOT UNPLUG" must outlive the job's log.
EXPORTREC="$STATE_DIR/$LABEL.export"

say() { [ "$QUIET" -eq 1 ] || printf '%s - %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
emit() {
    # The per-run outcome (REV-20261129-B02 round 3): scrub-media hands detach a file of its
    # own run and calls the disk safe to unplug only on the word `exported` found there.
    if [ -n "${MEDIA_OUTCOME:-}" ]; then
        { printf '%s\n' "$1" > "$MEDIA_OUTCOME.tmp.$$" && mv -f "$MEDIA_OUTCOME.tmp.$$" "$MEDIA_OUTCOME"; } 2>/dev/null \
            || rm -f "$MEDIA_OUTCOME.tmp.$$" 2>/dev/null
    fi
    [ -n "$STATS" ] || return 0
    printf '{"time":"%s","script":"%s","pool":"%s","label":"%s","verb":"%s","status":"%s"}\n' \
        "$(date -u +%FT%TZ)" "$(basename "$0")" "$POOL" "$LABEL" "$VERB" "$1" \
        >> "$STATS" 2>/dev/null || true
}
imported() { zpool list -H -o name "$POOL" >/dev/null 2>&1; }

# HOW LONG AN EXPORT MAY TAKE BEFORE IT IS CALLED STUCK.
#
# Measured on the lab, 2026-08-29: with the ZFS default failmode=wait, pulling a
# medium mid-run left `zpool export` in uninterruptible sleep for ELEVEN MINUTES
# and still going -- unkillable, and re-inserting the disk did not free it,
# because the kernel gave the returning disk a NEW device node while ZFS was
# still waiting on the old one.
#
# That matters far beyond one command. `detach` runs OUTSIDE the generated
# bracket's `if`, so a cron job that meets this hangs FOREVER: it holds its
# flock, every later run of the same job is refused as contended, and nothing
# alerts, because a job that never exits never reports a status. Silent,
# permanent death of a backup job -- the exact shape this package keeps hunting.
#
# So the export is bounded. A timeout is not a fix for the underlying I/O -- it
# cannot be -- but it converts an unkillable silence into a loud, non-zero
# answer that names the disk and tells the operator not to unplug it.
MEDIA_EXPORT_TIMEOUT="${MEDIA_EXPORT_TIMEOUT:-90}"
bounded_export() {
    if command -v timeout >/dev/null 2>&1; then
        timeout "$MEDIA_EXPORT_TIMEOUT" zpool export "$POOL" 2>/dev/null
        return $?
    fi
    zpool export "$POOL" 2>/dev/null
}
pool_guid() { zpool get -H -o value guid "$POOL" 2>/dev/null; }

# #R1 (2026-12-10): with two disks in rotation the run log must say WHICH disk took the copy.
# One line, as much as the system can tell: the pool GUID (the identity the gate already
# checks), and for its first device the model and serial from lsblk and the device path.
# A file or loop device has no model or serial; then only the GUID and the path. Read-only,
# and never a reason to fail.
#
# REV-20261210-B06 round 2 (Reviewer F1): a disk that stops answering must not hold the run
# here -- in front of the bounded export, or of the attach's result. Every call is bounded
# by MEDIA_DESC_TIMEOUT seconds; without `timeout` nothing is asked at all and the line
# carries only the GUID it was given. A call that runs out leaves its part out.
MEDIA_DESC_TIMEOUT="${MEDIA_DESC_TIMEOUT:-10}"
medium_desc() {   # [guid] -> stdout: "guid G, disk MODEL SERIAL (/dev/...)"; no guid: read, bounded
    local _mg="$1" _mdev="" _mpk="" _mms=""
    if [ "${MD_READ:-0}" = 1 ]; then
        # #S3: disk_ident already read this disk in this run -- one reading, not two.
        [ -n "$_mg" ] || _mg="$MD_GUID"
        _mdev="$MD_DEV"; _mms="$(printf '%s %s' "$MD_MODEL" "$MD_SERIAL" | sed 's/^ //; s/ $//')"
    elif command -v timeout >/dev/null 2>&1; then
        [ -n "$_mg" ] || _mg="$(timeout "$MEDIA_DESC_TIMEOUT" zpool get -H -o value guid "$POOL" 2>/dev/null)"
        _mdev="$(timeout "$MEDIA_DESC_TIMEOUT" zpool list -v -H -P "$POOL" 2>/dev/null | awk '$1 ~ /^\/dev\// { print $1; exit }')"
        if [ -n "$_mdev" ] && command -v lsblk >/dev/null 2>&1; then
            _mpk="$(timeout "$MEDIA_DESC_TIMEOUT" lsblk -ndo PKNAME "$_mdev" 2>/dev/null | head -1)"
            [ -z "$_mpk" ] || _mpk="/dev/$_mpk"
            _mms="$(timeout "$MEDIA_DESC_TIMEOUT" lsblk -ndo MODEL,SERIAL "${_mpk:-$_mdev}" 2>/dev/null | head -1 \
                | tr -s ' \t' ' ' | sed 's/^ //; s/ $//')"
        fi
    fi
    printf 'guid %s' "${_mg:-unreadable}"
    [ -z "$_mms" ] || printf ', disk %s' "$_mms"
    [ -z "$_mdev" ] || printf ' (%s)' "$_mdev"
}

# #S3 (owner 2026-12-16, design docs/internal/designs/S3-per-disk-records.md): a replica with
# several disks keeps ONE RECORD PER DISK, <label>.disk.<guid>, key=value lines read as data.
# Written only for a GUID the existing checks accepted; a write that fails is a note and never
# changes the gate's result; a key whose reading is empty keeps its old value.
disk_ident() {   # <guid>: MD_GUID MD_DEV MD_MODEL MD_SERIAL, read once, bounded (imported pool)
    MD_GUID="$1"; MD_DEV=""; MD_MODEL=""; MD_SERIAL=""; MD_READ=1
    command -v timeout >/dev/null 2>&1 || return 0
    local _pk
    MD_DEV="$(timeout "$MEDIA_DESC_TIMEOUT" zpool list -v -H -P "$POOL" 2>/dev/null | awk '$1 ~ /^\/dev\// { print $1; exit }')"
    [ -n "$MD_DEV" ] && command -v lsblk >/dev/null 2>&1 || return 0
    _pk="$(timeout "$MEDIA_DESC_TIMEOUT" lsblk -ndo PKNAME "$MD_DEV" 2>/dev/null | head -1)"
    [ -z "$_pk" ] || _pk="/dev/$_pk"
    MD_MODEL="$(timeout "$MEDIA_DESC_TIMEOUT" lsblk -ndo MODEL "${_pk:-$MD_DEV}" 2>/dev/null | head -1 | tr -s ' \t' ' ' | sed 's/^ //; s/ $//')"
    MD_SERIAL="$(timeout "$MEDIA_DESC_TIMEOUT" lsblk -ndo SERIAL "${_pk:-$MD_DEV}" 2>/dev/null | head -1 | tr -s ' \t' ' ' | sed 's/^ //; s/ $//')"
}
disk_record() {   # <guid> key=value... -> rc 0 written (or nothing to write), 1 not written
    local _g="$1" _f _t _kv _k _keys
    shift
    case "$_g" in ''|*[!0-9]*) return 1 ;; esac
    _f="$STATE_DIR/$LABEL.disk.$_g"; _t="$_f.new.$$"
    mkdir -p "$STATE_DIR" 2>/dev/null || return 1
    [ ! -d "$_f" ] || return 1   # mv -f would put the record INSIDE it and say 0
    {
        # the old record minus the keys given with a value; a value is one line, no control bytes
        _keys=""
        for _kv in "$@"; do _k="${_kv%%=*}"; [ -n "${_kv#*=}" ] && _keys="$_keys|$_k|"; done
        [ -f "$_f" ] && awk -F= -v drop="$_keys" 'index(drop, "|" $1 "|") == 0' "$_f"
        for _kv in "$@"; do
            [ -n "${_kv#*=}" ] || continue
            printf '%s\n' "$_kv" | tr -d '\000-\011\013-\037' | head -1
        done
    } > "$_t" 2>/dev/null && mv -f "$_t" "$_f" 2>/dev/null || { rm -f "$_t" 2>/dev/null; return 1; }
    # #Z20261222-2: a disk withdrawn from this replica gets no record back, also from the detach
    # of a run that began before. Looked at AFTER the write: add-replica marks first and removes
    # the record second, so one of the two always removes it.
    [ ! -e "$STATE_DIR/$LABEL.withdrawn.$_g" ] || rm -f "$_f" 2>/dev/null
}
disk_seen() {   # <guid>: attach accepted this disk -- when, and what it is
    # #S3 decision 2 (owner 2026-12-16): the run's disk, in a line job-stats --runs reads by
    # replica name (as the SKIPPED line). Its wording is a contract with that reader.
    case "$1" in ''|*[!0-9]*) ;; *) say "medium '$POOL' for '$LABEL': disk ID $1 accepted" ;; esac
    disk_ident "$1"
    disk_record "$1" "seen=$(date +%s)" "model=$MD_MODEL" "serial=$MD_SERIAL" \
        || say "note: could not record disk $1 of '$LABEL' ($STATE_DIR/$LABEL.disk.$1) -- the replica window will not show this disk's details."
}
disk_space() {   # <guid> [yes = .tree was just read]: while imported -- space, newest snapshot
    local _sa _nw=""
    command -v timeout >/dev/null 2>&1 || return 0
    _sa="$(timeout "$MEDIA_DESC_TIMEOUT" zpool list -Hp -o size,alloc "$POOL" 2>/dev/null | head -1)"
    [ "${2:-}" != yes ] || _nw="$(awk -F'\t' 'NR > 1 && $3 + 0 > m { m = $3 + 0 } END { if (m) print m }' "$TREE" 2>/dev/null)"
    case "$_sa" in *[!0-9$'\t']*) _sa="" ;; esac
    disk_record "$1" "size=${_sa%%$'\t'*}" "alloc=${_sa#*$'\t'}" "newest=$_nw" \
        || say "note: could not record the space of disk $1 of '$LABEL' ($STATE_DIR/$LABEL.disk.$1)."
}

# #D8 (2026-12-10): a replica's source list changed (rpool/data -> hdd/backups) and the old
# copy stayed on the medium, 565G, refreshed by nothing and named by nothing. What is on the
# medium can be read only while it is imported, so the export path records it here: every
# filesystem and volume of the pool, its space used, and the creation time of its newest
# snapshot. zfs-backup.sh compares that with the replica's sources (list-replicas, GUI,
# report, replica-orphans) -- the gate does not know them on a passive replica's detach.
# Bounded like medium_desc, by MEDIA_TREE_TIMEOUT (a snapshot listing of a big pool takes
# longer than one property). A read that fails or runs out leaves the last record as it was.
MEDIA_TREE_TIMEOUT="${MEDIA_TREE_TIMEOUT:-30}"
record_tree() {
    command -v timeout >/dev/null 2>&1 || return 0
    local _tt="$TREE.new" _td _ts
    mkdir -p "$STATE_DIR" 2>/dev/null || return 1
    _td="$(timeout "$MEDIA_TREE_TIMEOUT" zfs list -H -p -o name,used -t filesystem,volume -r "$POOL" 2>/dev/null)" || return 1
    _ts="$(timeout "$MEDIA_TREE_TIMEOUT" zfs list -H -p -o name,creation -t snapshot -r "$POOL" 2>/dev/null)" || return 1
    [ -n "$_td" ] || return 1
    {
        printf '# scanned %s pool %s\n' "$(date +%s)" "$POOL"
        { printf '%s\n' "$_td" | sed 's/^/D\t/'; [ -z "$_ts" ] || printf '%s\n' "$_ts" | sed 's/^/S\t/'; } \
            | awk -F'\t' '$1 == "D" { n++; o[n] = $2; u[$2] = $3; next }
                          $1 == "S" { i = index($2, "@"); d = substr($2, 1, i - 1); if ($3 + 0 > s[d] + 0) s[d] = $3 }
                          END { for (i = 1; i <= n; i++) printf "%s\t%s\t%s\n", o[i], u[o[i]], s[o[i]] + 0 }'
    } > "$_tt" 2>/dev/null && mv -f "$_tt" "$TREE" 2>/dev/null || { rm -f "$_tt"; return 1; }
}

# THE SCRUB OF THE MEDIUM (owner note #29, 2026-11-29: every 30 days by itself, after a good
# copy; since #191 the export waits for the scrub to end -- the 60-minute limit with a pause
# lost the progress of a long scrub every night). docs/project/DESIGN-MEDIA-SCRUB-2026-11-29.md. Lab the same day (ZFS 2.1.11 and
# 2.2.10): a paused scrub survives export and import and resumes where it stopped; on 2.2 an
# export during a running scrub is refused "pool is busy" -- so it is ALWAYS paused first.
# The due date comes from the pool's own scan line: the disk carries its last scrub, so two
# rotating disks under one label never share an answer.
MEDIA_SCRUB_DAYS="${MEDIA_SCRUB_DAYS:-30}"
# #191 (field, a rotating medium 2026-12-07; owner: "scrub bez limitu raz na jakis czas"): the
# window was 3600 s, and the scrub of a 1.27T disk never finished. A sequential scrub keeps its
# progress only at checkpoints, every zfs_scan_checkpoint_intval = 7200 s (zfs(4) on that host,
# zfs-2.1.9: "To preserve progress across reboots..."); a pause before the first one went back to
# the start each night (0.36% -> 6.03% in ten minutes of the 8th night). The scrub is due once in
# MEDIA_SCRUB_DAYS and now runs to its end: the export waits for it. A limit set here still
# pauses it.
MEDIA_SCRUB_WAIT="${MEDIA_SCRUB_WAIT:-0}"   # 0 = no limit (GNU timeout: a duration of 0 disables it)
scan_line() { LC_ALL=C zpool status "$POOL" 2>/dev/null | sed -n 's/^[[:space:]]*scan: //p' | head -n 1; }
# #D6b (field, a rotating medium, 2026-12-09): a scrub paused in one run and resumed after an
# export/import finished with "scrub repaired 0B in 213503982313813 days 09:16:11 with 0 errors
# on Thu Jan  1 01:00:00 1970" -- the pool keeps no valid start or end time for it. Read as a
# date, that end is 56 years old, so every later run found the scrub due and scrubbed the disk
# again (4 h that night). This package writes its own end per medium GUID and uses it when the
# pool's end is before 2000; the printed line drops the false duration and date.
SCRUB_EPOCH_FLOOR=946684800   # 2000-01-01: no real scrub ended before it
scrubbed_file() { printf '%s/%s.scrubbed.%s' "$STATE_DIR" "$LABEL" "$1"; }
# A scan line with an end before 2000 loses its false duration and date, for every message.
scan_said() {   # <scan line>
    local t; t="$(date -d "${1##* on }" +%s 2>/dev/null)" || t=""
    case "$1" in
        "scrub repaired"*" on "*)
            if [ -n "$t" ] && [ "$t" -lt "$SCRUB_EPOCH_FLOOR" ]; then
                printf '%s (no valid duration or end time in zpool status: a resumed scrub)' \
                    "$(printf '%s' "$1" | sed 's/ in [0-9][0-9]* days [0-9:][0-9:]* / /; s/ on .*$//')"
                return 0
            fi ;;
    esac
    printf '%s' "$1"
}
# #A3 (a production host, 2026-12-14): the export waits for the scrub (#191), and nothing said so
# while it waited -- the copy had ended at 16:19, the job had no END line, and the disk had to stay.
# The wait is recorded (SCRUBWAIT) and said where people look: the job's log at once, `status`,
# the age monitor, F6 (the scrubwait verb). #191 itself is unchanged: the scrub runs to its end.
scrub_pct() { LC_ALL=C zpool status "$POOL" 2>/dev/null | sed -n 's/.* \([0-9][0-9.]*%\) done.*/\1/p' | head -n 1; }
# The record (B20 round 2): <epoch> <guid> <copy|scrub> <pid> <start>. The kind keeps a scrub-media
# scrub from reading as a finished copy; pid + start time (proc_start, field 22) prove the
# waiter is still there -- a killed detach leaves a record that is not read. Anything malformed,
# an empty or other GUID, an older two-field record: no wait (fail closed; the disk's own scan
# line is still shown by the caller).
scrub_waiting() {   # -> "<epoch> <pct> <copy|scrub>" while a live waiter waits for this disk's scrub
    local a g k p s
    [ -r "$SCRUBWAIT" ] || return 1
    read -r a g k p s < "$SCRUBWAIT" 2>/dev/null || return 1
    case "$a" in ''|*[!0-9]*) return 1 ;; esac
    case "$g" in ''|*[!0-9]*) return 1 ;; esac
    [ "$g" = "$(pool_guid)" ] || return 1
    case "$k" in copy|scrub) ;; *) return 1 ;; esac
    case "$p$s" in ''|*[!0-9]*) return 1 ;; esac
    [ -n "$p" ] && [ -n "$s" ] && [ "$(proc_start "$p")" = "$s" ] || return 1
    case "$(scan_line)" in "scrub in progress"*) ;; *) return 1 ;; esac
    local pc; pc="$(scrub_pct)"
    printf '%s %s %s\n' "$a" "${pc:--}" "$k"   # pct "-" = unknown (keeps the fields in place)
}
scrub_wait_words() {   # <epoch> [pct] [copy|scrub]
    local t; t="$(date -d "@$1" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$1")"
    if [ "${3:-copy}" = scrub ]; then
        printf 'a scrub of this disk without a copy (started %s) is running%s -- DO NOT UNPLUG while it runs' "$t" "${2:+ ($2 done)}"
    else
        printf 'the copy ended %s; the disk is being scrubbed%s -- DO NOT UNPLUG: the export follows the scrub' "$t" "${2:+ ($2 done)}"
    fi
}
scrub_due() {   # rc 0 = start or resume one now
    local s t
    s="$(scan_line)"
    # Only a resilver that is RUNNING is left alone (REV-20261129-B02 B2). A finished one
    # stays in the scan line ("resilvered ... on <date>") until the next scan, and it is
    # no proof of a recent scrub: it falls through to "due" below.
    case "$s" in
        "resilver in progress"*) return 1 ;;
    esac
    # `zfs-backup.sh scrub-media` (the GUI button): now, whatever the date -- and also when
    # the automatic scrub is off (MEDIA_SCRUB_DAYS=0), which is about the automatic one only.
    [ "${MEDIA_SCRUB_FORCE:-0}" = 1 ] && return 0
    case "$MEDIA_SCRUB_DAYS" in ''|*[!0-9]*|0) return 1 ;; esac
    case "$s" in
        "scrub paused"*|"scrub in progress"*) return 0 ;;
        "scrub repaired"*" on "*)
            # A date that does not parse is a doubt, and a scrub only reads: due.
            t="$(date -d "${s##* on }" +%s 2>/dev/null)" || return 0
            if [ "$t" -lt "$SCRUB_EPOCH_FLOOR" ]; then
                local g; g="$(pool_guid)"
                [ -n "$g" ] || return 0
                t="$(head -n 1 "$(scrubbed_file "$g")" 2>/dev/null)"
                case "$t" in ''|*[!0-9]*) return 0 ;; esac
            fi
            [ $(( $(date +%s) - t )) -ge $(( MEDIA_SCRUB_DAYS * 86400 )) ] ;;
        *) return 0 ;;   # none requested, canceled, unreadable
    esac
}
export_record() {   # <failed|refused>
    local tmp="$EXPORTREC.tmp.$$"
    { mkdir -p "$STATE_DIR" && printf '%s %s\n' "$(date +%s)" "$1" > "$tmp" && mv -f "$tmp" "$EXPORTREC"; } 2>/dev/null \
        || rm -f "$tmp" 2>/dev/null || :
}
scrub_record() {   # <state> [errors] [health]
    local tmp="$SCRUBREC.tmp.$$"
    { mkdir -p "$STATE_DIR" && printf '%s %s %s %s\n' "$(date +%s)" "$1" "${2:--}" "${3:--}" > "$tmp" && mv -f "$tmp" "$SCRUBREC"; } 2>/dev/null \
        || rm -f "$tmp" 2>/dev/null || :
}
# THE SAME MEDIUM AFTER THE WAIT (REV-20261129-B02 B1). The wait can last an hour, and a
# rotated disk can be imported under the same pool NAME meanwhile. SCRUB_GUID is the GUID
# the caller proved before the wait; every later act by name (pause, result, export) first
# checks that the pool under that name is still it. Empty or unreadable = not the same.
SCRUB_GUID=""
same_medium() { local g; g="$(pool_guid)"; [ -n "$SCRUB_GUID" ] && [ -n "$g" ] && [ "$g" = "$SCRUB_GUID" ]; }
# A pin passed by scrub-media (REV-20261129-B02 round 3): SET means required. Set but empty or
# not a number is a failed pin and is refused; unset is a direct call that pins what is there.
scrub_pin() {   # -> SCRUB_GUID; rc 1 = the required pin is missing or malformed
    if [ "${MEDIA_SCRUB_GUID+set}" = set ]; then
        case "$MEDIA_SCRUB_GUID" in
            ''|*[!0-9]*) say "REFUSING: the medium identity scrub-media verified at its attach is missing or malformed ('$MEDIA_SCRUB_GUID') -- '$POOL' is neither scrubbed nor exported by this run."
                         return 1 ;;
        esac
        SCRUB_GUID="$MEDIA_SCRUB_GUID"
    else
        SCRUB_GUID="$(pool_guid)"
    fi
}
# The GUID attach accepted, for scrub-media (round 3): the pin is what attach verified, never a
# medium adopted after attach returned. Not written = the caller fails closed.
publish_guid() {   # <guid>
    [ -n "${MEDIA_ATTACH_GUID_FILE:-}" ] || return 0
    case "$1" in ''|*[!0-9]*) return 0 ;; esac
    { printf '%s\n' "$1" > "$MEDIA_ATTACH_GUID_FILE.tmp.$$" && mv -f "$MEDIA_ATTACH_GUID_FILE.tmp.$$" "$MEDIA_ATTACH_GUID_FILE"; } 2>/dev/null \
        || rm -f "$MEDIA_ATTACH_GUID_FILE.tmp.$$" 2>/dev/null
    return 0
}
# scrub_window: rc 0 = done, paused, not due or not started (the export may follow);
# rc 3 = the pool under this name is no longer the medium of SCRUB_GUID -- nothing more is
# done to it by name, and the caller must not export it.
scrub_window() {
    scrub_due || return 0
    same_medium || { say "WARNING: the identity of '$POOL' cannot be proved before the scrub (guid ${SCRUB_GUID:-unknown}, now $(pool_guid | sed 's/^$/unreadable/')) -- no scrub, and no export by this run."; scrub_record failed; emit scrub_identity; return 3; }
    command -v timeout >/dev/null 2>&1 || { say "note: no 'timeout' here -- the scrub of '$POOL' is not started, it could hold the export without a limit."; return 0; }
    local s wrc e h lim="at most ${MEDIA_SCRUB_WAIT}s"
    [ "$MEDIA_SCRUB_WAIT" = 0 ] && lim="with no time limit"
    s="$(scan_line)"
    case "$s" in
        "scrub in progress"*) say "a scrub of '$POOL' is already running; waiting $lim." ;;
        *)  if ! zpool scrub "$POOL" 2>/dev/null; then
                say "WARNING: could not start a scrub of '$POOL' (${s:-no scan line}) -- exporting without it."
                scrub_record failed; emit scrub_failed; return 0
            fi
            say "scrub of '$POOL' started (last: $(scan_said "${s:-unknown}")); waiting $lim." ;;
    esac
    # #A3: the wait is recorded and, under zfs-job.sh, written to the job's log now (its own
    # lines reach the log only when the gate exits).
    local _we _wk=copy; _we="$(date +%s)"
    [ "$VERB" = scrub ] && _wk=scrub
    { mkdir -p "$STATE_DIR" && printf '%s %s %s %s %s\n' "$_we" "${SCRUB_GUID:--}" "$_wk" "$$" "$(proc_start $$)" > "$SCRUBWAIT"; } 2>/dev/null || :
    [ -z "${ZFS_JOB_LOG:-}" ] || printf '%s %s: %s\n' "$(date -Is)" "${ZFS_JOB_LABEL:-$LABEL}" \
        "$(scrub_wait_words "$_we" "$(scrub_pct)" "$_wk")" >> "$ZFS_JOB_LOG" 2>/dev/null || :
    timeout "$MEDIA_SCRUB_WAIT" zpool wait -t scrub "$POOL" 2>/dev/null; wrc=$?
    rm -f "$SCRUBWAIT" 2>/dev/null
    if ! same_medium; then
        say "WARNING: '$POOL' is no longer the medium this run scrubbed (guid $SCRUB_GUID, now $(pool_guid | sed 's/^$/unreadable/')). Nothing more is done to it: no pause, no export."
        scrub_record failed; emit scrub_identity; return 3
    fi
    if [ "$wrc" -eq 0 ]; then
        s="$(scan_line)"
        e="$(printf '%s' "$s" | sed -n 's/.* with \([0-9][0-9]*\) errors.*/\1/p')"
        h="$(zpool list -H -o health "$POOL" 2>/dev/null)"
        # An incomplete result (no error count or no health) is a failed scrub, never a
        # clean one (REV-20261129-B02 note).
        case "$s" in
            "scrub repaired"*) [ -n "$e" ] && [ -n "$h" ] ;;
            *) false ;;
        esac || {
            say "WARNING: the scrub of '$POOL' ended without a complete result (scan: ${s:-none}; health: ${h:-unreadable})."
            scrub_record failed "${e:--}" "${h:--}"; emit scrub_failed; return 0; }
        scrub_record done "$e" "$h"
        { mkdir -p "$STATE_DIR" && date +%s > "$(scrubbed_file "$SCRUB_GUID")"; } 2>/dev/null || :
        local _ss; _ss="$(scan_said "$s")"
        [ "$_ss" = "$s" ] || s="$_ss -- finished $(date '+%F %T')"
        if [ "$e" != 0 ] || [ "$h" != ONLINE ]; then
            say "WARNING: the scrub of '$POOL' found $e error(s), pool $h. Run 'zpool status -v $POOL' with the disk attached before trusting the copy on it."
            emit scrub_errors
        else
            say "scrub of '$POOL' finished: $s"
            emit scrub_done
        fi
        return 0
    fi
    # Not finished in time (or the wait failed): pause, so the export is not refused busy.
    if zpool scrub -p "$POOL" 2>/dev/null; then
        scrub_record paused
        say "scrub of '$POOL' paused after ${MEDIA_SCRUB_WAIT}s (wait rc $wrc); the next good copy of this medium resumes it."
        emit scrub_paused
    else
        scrub_record failed
        say "WARNING: could not pause the scrub of '$POOL' (wait rc $wrc) -- the export may be refused as busy."
        emit scrub_failed
    fi
}

# The GUID of the medium in the slot, WITHOUT importing it. `zpool import`'s scan
# prints `id: <guid>` for every importable pool, which is what makes a per-medium
# decision possible before the import window is opened at all.
scan_guid() {
    zpool import ${IMPORT_DIRS[@]+"${IMPORT_DIRS[@]}"} 2>/dev/null | awk -v p="$POOL" '
        $1=="pool:" { inpool = ($2==p) }
        inpool && $1=="id:" { print $2; exit }'
}

# The newest snapshot of the replica family on the source root, read after a successful
# run, and what a later run compares against to decide whether that medium is still
# current. It is a point on the SOURCE, not a list of what was sent (#R2, 2026-12-10): the
# engine's -E/-X filters are not applied here, so with an empty prefix (a passive replica)
# it can name a snapshot the engine excluded. Only the skip check reads it, and a passive
# replica never skips (skip_record_kept).
newest_source_snap() {   # [dataset] -- defaults to the first source
    local _nds="${1:-$SOURCE}"
    [ -n "$_nds" ] && has_family || return 1
    zfs list -H -t snapshot -o name -d 1 "$_nds" 2>/dev/null \
        | grep "@${PREFIX}" | tail -1 | sed 's/.*@//'
}

# What this medium last received, one line per source:
#
#     guid=<pool guid>
#     snap:<dataset>=<snapshot name>
#
# One line per source and not one line for the job, because the sources advance
# independently: a medium can be current for one dataset and a week behind on
# another, and a single `snap=` could only ever describe one of them. Skipping
# needs EVERY source proved, so the file has to be able to fail per source.
#
# A record written before this format (`snap=<name>`, no dataset) carries no
# per-source fact, so it matches nothing and the medium is imported. That is
# the same direction every other unreadable record takes -- one extra import
# per medium, once.
record_snap_for() {   # <dataset> -> the snapshot this medium was recorded holding
    local _rds="$1"
    [ -r "$SYNCED" ] || return 1
    awk -v ds="snap:$_rds=" 'index($0, ds)==1 { print substr($0, length(ds)+1); found=1; exit } END{ exit !found }' "$SYNCED"
}

# U187 (Site-C 2026-11-11): the skip record exists only to let a later run SKIP,
# and a passive replica (--prefix -) never skips (see "NOT FOR A PASSIVE REPLICA"
# at the skip check). Its sources are often containers with no snapshot of their
# own, so the all-or-nothing record often cannot be written, and every good run
# said "could not record" -- a failure that was not one. The record is still
# written when it can be (L8p); its absence is reported only where a skip needs it.
skip_record_kept() { [ -n "$PREFIX" ]; }

record_write() {   # <guid> -- every source, or nothing at all
    local _wg="$1" _wds _ws _wtmp
    [ -n "$_wg" ] || return 1
    [ "${#SOURCES[@]}" -gt 0 ] || return 1
    _wtmp="$SYNCED.new"
    mkdir -p "$STATE_DIR" 2>/dev/null || return 1
    : > "$_wtmp" 2>/dev/null || return 1
    printf 'guid=%s\n' "$_wg" >> "$_wtmp" 2>/dev/null || { rm -f "$_wtmp"; return 1; }
    for _wds in "${SOURCES[@]}"; do
        _ws="$(newest_source_snap "$_wds")"
        # A source with no snapshot of this family cannot be recorded as
        # delivered. Write nothing rather than a partial record -- a partial
        # one would let a later run skip on the sources it does name.
        [ -n "$_ws" ] || { rm -f "$_wtmp"; return 1; }
        printf 'snap:%s=%s\n' "$_wds" "$_ws" >> "$_wtmp" 2>/dev/null || { rm -f "$_wtmp"; return 1; }
    done
    mv -f "$_wtmp" "$SYNCED" 2>/dev/null || { rm -f "$_wtmp"; return 1; }
}

SYNCED="$STATE_DIR/$LABEL.synced"
# WHEN THIS MEDIUM WAS LAST PROVED CURRENT (2026-10-08, owner: a warning when a
# replica has gone too long without a copy). Two moments prove it: a run that
# copied and recorded what the medium now holds, and a run that SKIPPED because
# the medium already held everything. The second matters: a quiet source makes
# no new copy, and a medium that is up to date must not read as stale.
CURRENT="$STATE_DIR/$LABEL.current"

# ONE REPLICA, ONE RUN AT A TIME (A11/A13, owner 2026-11-06).
#
# Found in the field, 2026-11-06: the first copy onto a 2 TB USB disk runs for two
# days, and the next scheduled or on-insert run of the SAME replica started under
# it. The engines lock per source+target, so the second run went straight to the
# next source and wrote to the same disk in parallel -- and worse, its detach found
# the imported-by-us marker of the FIRST run, matched the GUID, called the pool its
# own and would have exported it in the middle of that copy.
#
# So attach records which run holds the medium: the pid of the bracket's subshell
# (attach's parent, $PPID; detach runs in the outer one, see clear_running) and that
# process's start time, so a reused pid is not mistaken for it. Another run of the
# same label meets a live holder and stops: attach exits 75 before it touches the
# disk (zfs-job reports 75 as a skipped run, a WARN, not a failure), its detach
# leaves the medium alone, and `age` reports the copy as running instead of
# warning that none was ever made. No queue, nothing killed. A holder that is no
# longer alive is a run that died; its record is ignored.
RUNNING="$STATE_DIR/$LABEL.running"
proc_start() { awk '{print $22}' "/proc/$1/stat" 2>/dev/null; }
running_claim() {   # -> "pid start since" of a LIVE run holding this medium, or nothing
    local pid st since
    [ -r "$RUNNING" ] || return 0
    read -r pid st since < "$RUNNING" 2>/dev/null || return 0
    case "$pid$st$since" in ''|*[!0-9]*) return 0 ;; esac
    [ "$(proc_start "$pid")" = "$st" ] && printf '%s %s %s\n' "$pid" "$st" "$since"
    return 0
}
running_holder() {   # -> "pid since" of a LIVE run holding this medium, or nothing
    local c; c=$(running_claim)
    [ -n "$c" ] && printf '%s %s\n' "${c%% *}" "${c##* }"
    return 0
}
running_since() { date -d "@${1#* }" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "${1#* }"; }
# #107 (a firm's replica, 2026-12-04; every replica on the lab too): the cron bracket runs
# attach in an INNER subshell (the one that turns TERM into rc 143) and detach in the OUTER
# one, so detach's $PPID is never the holder attach recorded -- by detach time that holder
# has ended -- and the record stayed after every run. Harmless to the guard (a dead holder is
# ignored), but it named a pid that is long gone. So detach removes the record when it is
# this run's OR when its run is no longer alive, under attach's lock: a live holder's record
# (another run that claimed the medium meanwhile) is never touched.
clear_running() {   # this run's record, or one whose run has ended
    [ -e "$RUNNING" ] || return 0
    { exec 9>>"$RUNNING.lock" && flock -w 30 9; } 2>/dev/null || return 0
    local h; h=$(running_holder)
    { [ -z "$h" ] || [ "${h%% *}" = "$PPID" ]; } && rm -f "$RUNNING" "$RUNNING.kind" 2>/dev/null
    exec 9>&-
    return 0
}
# STOPPING A HUNG COPY (#46b, owner 2026-11-29: a GUI button, and the monitor by itself at
# CRITICAL). Measured on pve10 the same day with the replica's own cron line:
#   - The holder in .running is the job's inner `sh`; its child snapget.sh/snapsend.sh is the
#     engine. TERM to the job's wrappers made zfs-job log END rc=143 while the engine, now
#     PPID 1, copied on for minutes: so only the ENGINE's descendants are signalled.
#   - TERM to them ends `zfs send`; a `zfs recv` that hangs (D, or stopped) ignores it, and
#     KILL after MEDIA_STOP_WAIT seconds ends it unless it is in D. The engine then ends
#     (progress record `interrupted`, rc 143), and the job goes on to its detach.
#   - The in-flight hold and the receive token on the medium STAY. That is the engine's own
#     policy for a failed transfer: the next run resumes from them. The hold is named here,
#     with how to release it by hand; this verb does not trade the resume away.
# rc 0 stopped; 1 nothing running; 3 not copying now (attach/detach/scrub); 4 the engine
# outlived the stop (a process in D: the medium hangs in the kernel), or the run neither ended
# nor reached its detach in MEDIA_STOP_IDLE seconds after it; 5 the run is not the
# one that was assessed (pinned stop only).
# Identity, not numbers (REV FYI on #1405): every pid is carried with its start time from
# /proc and re-read just before a signal; a pid that now belongs to another process is not
# signalled. The automatic stop in `age` passes the holder it measured as stalled ("pid
# start"); a different holder -- the stalled run ended and a new one took the medium in
# between -- is refused (rc 5), never stopped. The manual `stop` verb passes no pin: it
# stops whatever copy holds the medium when it is called, and says which.
# The tree is walked only under a root proved to be the original one (REV-20261130-B01 B1). A
# child's parent and start time come from ONE read of its stat, and the root's identity is
# checked after it: a root that still has its start time then had it at that read too.
proc_pst() { awk '{print $4, $22}' "/proc/$1/stat" 2>/dev/null; }   # "ppid start", one read
stop_desc() {   # <pid> <start> -> "pid:start" of every descendant of exactly that process
    local p pp ps
    same_proc "$1" "$2" || return 0
    for p in $(pgrep -P "$1" 2>/dev/null); do
        pp=""; ps=""
        read -r pp ps <<< "$(proc_pst "$p")"
        [ "$pp" = "$1" ] && [ -n "$ps" ] && same_proc "$1" "$2" || continue
        echo "$p:$ps"
        stop_desc "$p" "$ps"
    done
}
same_proc() { [ -n "$2" ] && [ "$(proc_start "$1")" = "$2" ]; }   # pid start
# THE RUN, not one transfer (counterexamples on the package, 2026-11-30). A replica of several
# sources is one `for s in ...` line that starts the next engine after a failed one, and one
# `-R` engine goes on to its next dataset. So the engine itself is TERMed FIRST -- its trap runs
# when the transfer under it ends, marks the progress `interrupted` and exits 143 -- then its
# descendants, and every further engine the same holder starts, until the holder is gone or at
# its detach.
argv_c() { local a b; { IFS= read -r -d '' a; IFS= read -r -d '' b; } 2>/dev/null < "/proc/$1/cmdline"; [ "${b:-}" = -c ]; }
stop_child() {   # <holder pid> <start> <engine|detach> -> "pid start" of the holder's own child
    local c t id
    for c in $(pgrep -P "$1" 2>/dev/null); do
        id=$(proc_pst "$c")
        [ "${id%% *}" = "$1" ] || continue
        argv_c "$c" && continue   # `sh -c <cron text>`: forked by the holder, not exec'ed yet
        t=" $(tr '\0' ' ' < "/proc/$c/cmdline" 2>/dev/null)"
        case "$3:$t" in
            engine:*"/snapget.sh "*|engine:*" snapget.sh "*|engine:*"/snapsend.sh "*|engine:*" snapsend.sh "*) ;;
            detach:*"/zfs-media-gate.sh detach "*|detach:*" zfs-media-gate.sh detach "*) ;;
            *) continue ;;
        esac
        # The same process before and after its command line was read, and the holder still the
        # claimed one (its children are its own).
        t=${id#* }
        same_proc "$c" "$t" && same_proc "$1" "$2" || continue
        printf '%s %s\n' "$c" "$t"
        return 0
    done
}
# kids: every descendant ever proved to be this engine's, kept after it is reparented. A process
# is added only under a proved root (the engine, or a kept one), never under a reused pid.
stop_scan() {   # uses the caller's eng, es, kids; -> kids, alive
    local c
    for c in $(stop_desc "$eng" "$es"; for c in $kids; do stop_desc "${c%%:*}" "${c#*:}"; done); do
        case " $kids " in *" $c "*) ;; *) kids="$kids $c" ;; esac
    done
    alive=""
    for c in $kids; do same_proc "${c%%:*}" "${c#*:}" && alive="$alive $c"; done
    same_proc "$eng" "$es" && alive="$alive $eng:$es"
    return 0
}
stop_engine() {   # <engine pid> <start>; rc 0 gone, 1 still there (STOP_LEFT = its processes in D)
    local eng="$1" es="$2" c p i kids="" alive="" w="${MEDIA_STOP_WAIT:-10}" ew="${MEDIA_STOP_ENGINE_WAIT:-30}"
    STOP_LEFT=""
    stop_scan
    same_proc "$eng" "$es" && kill -TERM "$eng" 2>/dev/null
    stop_scan   # what it started between the first scan and its TERM
    for c in $kids; do same_proc "${c%%:*}" "${c#*:}" && kill -TERM "${c%%:*}" 2>/dev/null; done
    for ((i = 0; i < w; i++)); do stop_scan; [ -n "$alive" ] || return 0; sleep 1; done
    stop_scan
    for c in $alive; do
        p=${c%%:*}; [ "$c" != "$eng:$es" ] || continue
        if [ "$(awk '{print $3}' "/proc/$p/stat" 2>/dev/null)" = D ]; then STOP_LEFT="$STOP_LEFT $p"
        else same_proc "$p" "${c#*:}" && kill -KILL "$p" 2>/dev/null; fi
    done
    for ((i = 0; i < ew; i++)); do stop_scan; [ -n "$alive" ] || return 0; sleep 1; done
    return 1
}
stop_run() {
    local pin="${1:-}" h hp hs e n=0 idle=0 iw="${MEDIA_STOP_IDLE:-30}"
    case "$iw" in *[!0-9]*) iw=30 ;; esac   # not a number: the wait must stay bounded
    h=$(running_claim)
    if [ -z "$h" ]; then
        say "no copy of '$LABEL' is running -- nothing to stop."; emit stop_none; return 1
    fi
    hp=${h%% *}; hs=${h#* }; hs=${hs%% *}
    if [ -n "$pin" ] && [ "$pin" != "$hp $hs" ]; then
        say "the run of '$LABEL' is not the one assessed (pid ${pin%% *} then, pid $hp now) -- nothing stopped."
        emit stop_changed; return 5
    fi
    h="$hp ${h##* }"
    e=$(stop_child "$hp" "$hs" engine)
    if [ -z "$e" ]; then
        say "the run of '$LABEL' (pid $hp, since $(running_since "$h")) is not copying now (attach, detach or scrub) -- nothing stopped; try again in a minute."
        emit stop_not_copying; return 3
    fi
    say "stopping the copy of '$LABEL': engine pid ${e%% *} (run since $(running_since "$h"))."
    while [ -n "$e" ] || same_proc "$hp" "$hs"; do
        if [ -n "$e" ]; then
            idle=0; n=$((n + 1))
            if [ "$n" -gt 200 ]; then
                say "the run of '$LABEL' (pid $hp) keeps starting new copies ($n stopped) -- it is NOT stopped; look at it."
                emit stop_stuck; return 4
            fi
            if ! stop_engine ${e%% *} ${e##* }; then
                say "the engine of '$LABEL' (pid ${e%% *}) is still there after the stop${STOP_LEFT:+; in the kernel (D), cannot be killed:$STOP_LEFT} -- the medium hangs: check the disk and its cable, then try again."
                emit stop_stuck; return 4
            fi
        else
            [ -z "$(stop_child "$hp" "$hs" detach)" ] || break   # verified at its detach
            # No engine, no detach, the holder lives: the next source may still start. That is
            # no proof of an end (REV-20261130-B01 B2), so a wait that runs out is not rc 0.
            idle=$((idle + 1))
            if [ "$idle" -gt "$iw" ]; then
                same_proc "$hp" "$hs" || break
                say "the copy that was running is ended ($n), but the run of '$LABEL' (pid $hp) lives on with no copy and no detach after $iw s -- NOT proved stopped: it may start the next copy; look at it, then try again."
                emit stop_stuck; return 4
            fi
            sleep 1
        fi
        e=$(stop_child "$hp" "$hs" engine)
    done
    say "the copy of '$LABEL' is stopped; its job now detaches the medium. The source snapshot keeps its hold 'zfssnapall_inflight' and the medium its resume point, so the next run continues where this one stopped. To free the snapshot instead (the next run then sends it again): zfs holds -r <source> | grep zfssnapall_inflight, then zfs release zfssnapall_inflight <snapshot>."
    emit stopped; return 0
}
mark_current() {   # [guid]: the replica is current; with a GUID, so is that disk (#S3)
    mkdir -p "$STATE_DIR" 2>/dev/null && date '+%s' > "$CURRENT" 2>/dev/null || :
    [ -z "${1:-}" ] || disk_record "$1" "current=$(date +%s)" \
        || say "note: could not record the copy on disk $1 of '$LABEL' ($STATE_DIR/$LABEL.disk.$1)."
}
# #153 (lab 2026-12-06): THE ENGINE'S SUCCESS IS NOT A COPY. A source with no snapshot yet
# makes the engine say "nothing to copy ... not a failure" with rc 0, and has_family only
# says a family is configured -- so an empty medium was marked current and the age
# monitor stayed green on a disk that held nothing. Current needs the medium to hold a
# snapshot of the family under .../<source> for AT LEAST ONE source (#205; until 1.0.50:
# every source). A child counts: a whole-pool replica's source is a container with no
# snapshot of its own. Matched on the name, not on <dataset>/<source>: the cron bracket's
# detach is not given --dataset (gen-cron.sh media_bracket), and the engine writes <dataset>/<source> on this pool either way.
medium_holds_copy() {
    local _hs _hl _n=0
    COPY_MISSING=()
    [ "${#SOURCES[@]}" -gt 0 ] || return 1
    _hl=$(zfs list -H -t snapshot -o name -r "${DATASET:-$POOL}" 2>/dev/null) || return 1
    for _hs in "${SOURCES[@]}"; do
        # awk reads to the end (no early exit): under pipefail an early exit can kill
        # printf with SIGPIPE on a long list, and that rc would read as "no copy".
        if printf '%s\n' "$_hl" | awk -v s="/$_hs/" -v p="@$PREFIX" '
            { i = index($0, "@") }
            i && index(substr($0, 1, i - 1) "/", s) && index(substr($0, i), p) == 1 { f = 1 }
            END { exit !f }'; then _n=$((_n + 1)); else COPY_MISSING+=("$_hs"); fi
    done
    [ "$_n" -gt 0 ]
}
# rc 0 = the medium holds a copy; otherwise says why it is not marked current.
# #205 (Site-X 2026-12-08, owner: "Tak, B18 z tą regułą"): ONE source copied is enough.
# The engine ended rc 0, so a source with nothing on the medium had nothing to send (no
# snapshot of its own, e.g. an empty rpool/data); requiring every source left such a
# relationship never current and its age monitor counting from the last day before it.
# The sources without a copy are named on every run, so the gap is not silent; a medium
# with no copy of any source is still not current (#153).
empty_copy_said() {
    if medium_holds_copy; then
        [ "${#COPY_MISSING[@]}" -eq 0 ] \
            || say "marking '$POOL' current, but the medium holds no snapshot$([ -n "$PREFIX" ] && echo " '@${PREFIX}*'") of ${COPY_MISSING[*]} -- the engine succeeded, so that source had nothing to copy (no snapshot of its own); remove it from the job if it is never to have one."
        return 0
    fi
    say "not marking '$POOL' current: the engine succeeded, but the medium holds no snapshot$([ -n "$PREFIX" ] && echo " '@${PREFIX}*'") of any source of this job (${SOURCES[*]}) -- nothing was copied yet (a source with no snapshot)."
    return 1
}

# scrub (owner note #29, the GUI button through `zfs-backup.sh scrub-media`): on the
# imported pool, whoever imported it -- a medium left attached is scrubbed too, which the
# detach path (ours only) would never reach.
if [ "$VERB" = scrub ]; then
    imported || { say "'$POOL' is not imported -- nothing to scrub."; exit 1; }
    MEDIA_SCRUB_FORCE=1
    # The identity is pinned (REV-20261129-B02 B1, round 3): `scrub-media` passes the GUID its
    # attach verified (MEDIA_SCRUB_GUID, required once set); a direct call pins what is there.
    scrub_pin || { emit scrub_pin_missing; exit 2; }
    rm -f "$SCRUBREC.tmp."* 2>/dev/null || :
    _sb=$(date +%s)
    scrub_window || exit 2
    _sa=""; _ss=""; read -r _sa _ss _ 2>/dev/null < "$SCRUBREC" || :
    if [ "${_sa:-0}" -ge "$_sb" ] 2>/dev/null && [ "$_ss" != failed ]; then exit 0; fi
    exit 2
fi

# ROTATION (owner 2026-12-12: "definicja czasu w replice, po którym dysk nie zmieniany staje
# się nieświeży"). The age check above the copy says nothing about a disk that is copied every
# night and never leaves the server: fresh copy, one disk, one fire. `rotate_every = D` on the
# replica asks the other question -- has the disk been swapped within D?
#
# <label>.rotation, one line: <guid> <since epoch> <here|away>. The disk is looked for without
# importing it: imported (its guid), or in the slot (`zpool import` scan, as attach does).
# Away = kept outside the server, which is what rotation wants: nothing to say. In the slot:
# - another disk than the recorded one (rotation over several disks)   -> in use since now;
# - the same one back after it was away, and the replica has ONE disk   -> since now (that is
#   its swap: out and in again);
# - otherwise the recorded "since" stands, and D past it is CRITICAL (rc 2, the "stale" mail).
# A disk that is not one of --guids is not this replica's and counts as away. A disk is away
# only when two looks in a row (the monitor runs every quarter of an hour) did not see it, so a
# single disk out for less than about half an hour is not a swap: the alarm says since when,
# and a real out-and-in clears it. Record states: here, gone (one empty look), away.
if [ "$VERB" = rotation ]; then
    case "${ROT_EVERY:-}" in
        [1-9]*h|[1-9]*d|[1-9]*w) ;;
        *) echo "UNKNOWN replica=$LABEL -- --every needs a duration like 7d, 36h or 2w (got '${ROT_EVERY:-}')"; exit 3 ;;
    esac
    case "${ROT_EVERY%?}" in *[!0-9]*) echo "UNKNOWN replica=$LABEL -- --every needs a duration like 7d, 36h or 2w (got '$ROT_EVERY')"; exit 3 ;; esac
    case "$ROT_EVERY" in
        *h) _rev=$(( ${ROT_EVERY%h} * 3600 )) ;; *d) _rev=$(( ${ROT_EVERY%d} * 86400 )) ;; *w) _rev=$(( ${ROT_EVERY%w} * 604800 )) ;;
    esac
    # --beep HH-HH (REV-20261214-B16): checked before anything is looked at, like --every.
    if [ -n "$ROT_BEEP" ]; then
        [[ "$ROT_BEEP" =~ ^([01][0-9]|2[0-3])-([01][0-9]|2[0-4])$ ]] && [ $((10#${ROT_BEEP%-*})) -lt $((10#${ROT_BEEP#*-})) ] \
            || { echo "UNKNOWN replica=$LABEL -- --beep needs hours HH-HH like 08-16 (got '$ROT_BEEP')"; exit 3; }
    fi
    ROTREC="$STATE_DIR/$LABEL.rotation"
    _now=$(date +%s)
    # Fresh-context check (2026-12-12): every zpool call is bounded -- a hung disk must give
    # "cannot tell" (rc 3, the BROKEN mail), not a monitor that never returns.
    ROT_TMO="${MEDIA_ROT_TIMEOUT:-60}"
    # LC_ALL=C: the messages below are matched as ZFS prints them untranslated.
    rz() { if command -v timeout >/dev/null 2>&1; then LC_ALL=C timeout "$ROT_TMO" "$@"; else LC_ALL=C "$@"; fi; }
    rot_unknown() { echo "UNKNOWN replica=$LABEL pool=$POOL -- $1 (rotate_every=$ROT_EVERY)"; exit 3; }
    # REV-20261214-B15: only a look that worked may say "no disk" -- two such looks count a
    # single disk as taken out. Measured, ZFS 2.4.4 (lab .95, 2026-12-14): a pool that is not
    # there is `zpool list` rc 1 "no such pool"; a scan with nothing importable is rc 0 with
    # "no pools available to import", and so is a scan of a --dir that does not exist.
    _rd=""
    for _rd in ${IMPORT_DIRS[@]+"${IMPORT_DIRS[@]}"}; do
        [ "$_rd" = -d ] || [ -e "$_rd" ] || rot_unknown "--dir $_rd does not exist (the scan would say no pools)"
    done
    _rg=""
    _le=$(rz zpool list -H -o name "$POOL" 2>&1 >/dev/null); _rl=$?
    [ "$_rl" -eq 124 ] && rot_unknown "zpool list did not answer in ${ROT_TMO}s"
    if [ "$_rl" -ne 0 ]; then
        case "$_le" in *"no such pool"*) ;; *) rot_unknown "zpool list $POOL failed (rc $_rl): $(printf '%s' "$_le" | head -1)" ;; esac
    fi
    if [ "$_rl" -eq 0 ]; then
        _rg=$(rz zpool get -H -o value guid "$POOL" 2>/dev/null); _gr=$?
        [ "$_gr" -eq 124 ] && rot_unknown "zpool get did not answer in ${ROT_TMO}s"
        # B15 round 2 (Reviewer F1): membership is decided only on a guid that was read.
        [ "$_gr" -eq 0 ] || rot_unknown "zpool get guid $POOL failed (rc $_gr)"
        case "$_rg" in ''|*[!0-9]*) rot_unknown "zpool get guid $POOL gave no guid ('$_rg')" ;; esac
        [ -z "$ALLOWED_GUIDS" ] || guid_ok "$_rg" || _rg=""
    else
        # Every importable pool of this name, not only the first: with a foreign disk of the
        # same pool name in the slot, the listing order must not decide (fresh-context 1a).
        _sc=$(rz zpool import ${IMPORT_DIRS[@]+"${IMPORT_DIRS[@]}"} 2>&1); _sr=$?
        [ "$_sr" -eq 124 ] && rot_unknown "the zpool import scan did not answer in ${ROT_TMO}s"
        [ "$_sr" -eq 0 ] || rot_unknown "the zpool import scan failed (rc $_sr): $(printf '%s' "$_sc" | head -1)"
        # A scan that worked lists pools or says there are none; anything else cannot tell.
        case "$_sc" in *"no pools available to import"*) ;; *)
            printf '%s\n' "$_sc" | awk '$1=="pool:" { f=1 } END { exit !f }' \
                || rot_unknown "the zpool import scan said neither pools nor 'no pools available': $(printf '%s' "$_sc" | head -1)" ;;
        esac
        for _cg in $(printf '%s\n' "$_sc" | awk -v p="$POOL" '$1=="pool:" { inp = ($2==p) } inp && $1=="id:" { print $2 }'); do
            if [ -z "$ALLOWED_GUIDS" ] || guid_ok "$_cg"; then _rg="$_cg"; break; fi
        done
    fi
    _og=""; _os=""; _ow=""
    [ -r "$ROTREC" ] && read -r _og _os _ow < "$ROTREC" 2>/dev/null
    case "$_og" in ''|*[!0-9]*) _og=""; _os="" ;; esac
    case "$_os" in ''|*[!0-9]*) _og=""; _os="" ;; esac
    case "$_ow" in here|gone|away) ;; *) _ow=here ;; esac
    rot_write() {   # guid since here|gone|away
        { mkdir -p "$STATE_DIR" && printf '%s %s %s\n' "$1" "$2" "$3" > "$ROTREC.tmp.$$" && mv -f "$ROTREC.tmp.$$" "$ROTREC"; } 2>/dev/null \
            || { rm -f "$ROTREC.tmp.$$" 2>/dev/null; rot_unknown "cannot write $ROTREC: which disk is in use since when is not recorded"; }
    }
    # A clock that went back must not hold the alarm off until it catches up.
    [ -z "$_os" ] || [ "$_os" -le "$_now" ] || { _os=$_now; rot_write "$_og" "$_os" "$_ow"; }
    if [ -z "$_rg" ]; then
        # Away only on the SECOND empty look in a row (fresh-context 1b): one empty look can be
        # a copy importing or exporting the medium between our two zpool calls; taken as
        # "away" it would count the next look as a swap of a single disk that never left.
        if [ -n "$_og" ] && [ "$_ow" = here ]; then
            rot_write "$_og" "$_os" gone
        elif [ -n "$_og" ] && [ "$_ow" = gone ]; then
            rot_write "$_og" "$_os" away
        fi
        echo "OK replica=$LABEL pool=$POOL -- no disk of this replica in the server (rotate_every=$ROT_EVERY)"
        exit 0
    fi
    _single=1; case "$ALLOWED_GUIDS" in *,*) _single=0 ;; esac
    if [ -z "$_og" ] || [ "$_og" != "$_rg" ]; then
        _os=$_now
    elif [ "$_ow" = away ] && [ "$_single" -eq 1 ]; then
        _os=$_now
    fi
    [ "$_og $_os $_ow" = "$_rg $_os here" ] || rot_write "$_rg" "$_os" here
    _ra=$(( _now - _os )); [ "$_ra" -ge 0 ] || _ra=0
    _rsince=$(date -d "@$_os" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$_os")
    _rtxt="$(( _ra / 86400 ))d$(( _ra % 86400 / 3600 ))h"
    if [ "$_ra" -ge "$_rev" ]; then
        # REV-20261214-B16: the beep. The PC speaker is the kernel's input device "PC Speaker"
        # (pcspkr; Proxmox blacklists it -- deploy.sh --enable-beep loads it); a BEL written to
        # the console makes it sound. Monday to Friday within the hours only; never instead of
        # the mail. MEDIA_BEEP_AT="<weekday 1-7> <hour>", MEDIA_BEEP_SYS, MEDIA_BEEP_TTY: tests.
        # REV-20261214-B17: also the sound card. On a board whose internal speaker hangs on the
        # audio codec (HP EliteDesk, a production host 2026-12-14: the BEL was silent, a tone through the
        # codec was loud) the codec plays three 0.3 s tones of 1 kHz through aplay; both ways
        # when both are there (Owner). MEDIA_BEEP_ASOUND, MEDIA_BEEP_APLAY: tests.
        _rb=""
        if [ -n "$ROT_BEEP" ]; then
            read -r _bd _bh <<< "${MEDIA_BEEP_AT:-$(date '+%u %H')}"
            if [ "${_bd:-9}" -le 5 ] 2>/dev/null && [ $((10#${_bh:-99})) -ge $((10#${ROT_BEEP%-*})) ] \
               && [ $((10#${_bh:-99})) -lt $((10#${ROT_BEEP#*-})) ]; then
                _bsent=""; _bfail=""; _bcard=""
                for _bc in "${MEDIA_BEEP_ASOUND:-/proc/asound}"/card[0-9]*; do
                    grep -qsF '[Fixed] Speaker at Int' "$_bc"/codec#* && { _bcard="${_bc##*/card}"; break; }
                done
                if [ -n "$_bcard" ]; then
                    _bap="${MEDIA_BEEP_APLAY:-aplay}"
                    if ! command -v "$_bap" >/dev/null 2>&1 || ! command -v perl >/dev/null 2>&1; then
                        _bfail="sound card: no aplay or perl -- deploy.sh --enable-beep"
                    else
                        beep_pcm | timeout 10 "$_bap" -q -D "plughw:$_bcard,0" -f S16_LE -r 48000 -c 1 >/dev/null 2>&1
                        _bpr=$?
                        if [ "$_bpr" -eq 0 ]; then _bsent="sound card"; else _bfail="sound card: aplay rc $_bpr"; fi
                    fi
                fi
                if grep -qsx 'PC Speaker' "${MEDIA_BEEP_SYS:-/sys/class/input}"/*/name; then
                    if printf '\a' > "${MEDIA_BEEP_TTY:-/dev/tty0}" 2>/dev/null; then
                        _bsent="${_bsent:+$_bsent, }PC speaker"
                    else
                        _bfail="${_bfail:+$_bfail; }cannot write ${MEDIA_BEEP_TTY:-/dev/tty0}"
                    fi
                fi
                [ -n "$_bsent" ] && _rb="; beep sent ($_bsent)"
                [ -n "$_bfail" ] && _rb="$_rb; beep FAILED ($_bfail)"
                [ -n "$_rb" ] || _rb="; no beep: no speaker on this host (deploy.sh --enable-beep)"
            fi
        fi
        echo "CRITICAL replica=$LABEL pool=$POOL -- the disk (guid $_rg) has been in use since $_rsince ($_rtxt) without a swap; swap it at least every $ROT_EVERY (rotate_every)$_rb"
        exit 2
    fi
    echo "OK replica=$LABEL pool=$POOL -- disk guid $_rg in use since $_rsince ($_rtxt; swap every $ROT_EVERY)"
    exit 0
fi

if [ "$VERB" = age ]; then
    to_sec() {   # 90m / 36h / 9d / 2w -> seconds; empty on anything else
        case "$1" in
            *[!0-9mhdw]*|'') return 1 ;;
            *m) echo $(( ${1%m} * 60 )) ;;
            *h) echo $(( ${1%h} * 3600 )) ;;
            *d) echo $(( ${1%d} * 86400 )) ;;
            *w) echo $(( ${1%w} * 604800 )) ;;
            *)  return 1 ;;
        esac
    }
    _w=$(to_sec "$AGE_WARN") && _c=$(to_sec "$AGE_CRIT") && [ "$_w" -lt "$_c" ] \
        || { echo "UNKNOWN replica=$LABEL -- --warn and --crit need durations like 9d/36h, warn below crit (got '$AGE_WARN' / '$AGE_CRIT')"; exit 3; }
    _at=""
    if [ -r "$CURRENT" ]; then
        _at=$(head -1 "$CURRENT" 2>/dev/null); case "$_at" in ''|*[!0-9]*) _at="" ;; esac
    fi
    # A medium recorded before this file existed still has its .synced record:
    # its mtime is the last copy that advanced it.
    [ -n "$_at" ] || { [ -r "$SYNCED" ] && _at=$(stat -c %Y "$SYNCED" 2>/dev/null); }
    # A COPY RUNNING NOW (owner rule 2026-11-25, #26 and point 4). Two questions, and a
    # live process answers neither:
    #   does it MOVE? The engines' progress records for targets on this pool are read
    #     every run; their (target, done_bytes) set unchanged for 1 h is WARNING, for
    #     6 h CRITICAL -- "kopia stoi". A hung pipeline keeps its process and its lock,
    #     and every later run is skipped (rc 75) behind it, so nothing else says so.
    #   how old is the protection? Counted from the last COMPLETED copy, as when
    #     nothing runs: a copy in progress does not make the medium current. The FIRST
    #     copy has nothing to age from -- it says so, with its progress, not "overdue".
    # One read of the claim: the stall below is measured on this holder, and the automatic
    # stop is pinned to it ("pid start"), not to whatever holds the medium a moment later.
    _claim=$(running_claim); _run=""; _pin=""
    if [ -n "$_claim" ]; then _run="${_claim%% *} ${_claim##* }"; _pin="${_claim% *}"; fi
    if [ -n "$_run" ]; then
        _now=$(date +%s); _rs=${_run#* }; _ra=$(( _now - _rs ))
        _rtxt="a copy is running since $(running_since "$_run") ($(( _ra / 86400 ))d$(( (_ra % 86400) / 3600 ))h, pid ${_run%% *})"
        _rk=""; _rkp=""; _rks=""; read -r _rk _rkp _rks 2>/dev/null < "$RUNNING.kind" || :
        [ "$_rk $_rkp $_rks" = "scrub $_pin" ] && \
            _rtxt="a scrub of this disk without a copy (scrub-media) is running since $(running_since "$_run") ($(( _ra / 86400 ))d$(( (_ra % 86400) / 3600 ))h, pid ${_run%% *})"
        _pd="${ZFS_PROGRESS_DIR:-/var/lib/zfs-snapshot-all/progress}"
        _recs=$(cat "$_pd"/*.json 2>/dev/null | grep '"state":"running"' | grep -F -e "\"target\":\"$POOL/" -e "\"target\":\"$POOL\"")
        # wire_bytes counts too (#49, pve0 2026-11-27): `zfs send -v -P` stops printing its
        # count for good once the snapshot it sends is renamed under it (pvesr recv -F made
        # it @recv-<pid>-N at 06:01:46), so done_bytes froze at 12.7G for hours while
        # mbuffer's own count (wire_bytes) went on to 70G -- "STALLED" on a moving copy.
        # Either counter moving is movement; -1 (unmeasurable) is constant and adds nothing.
        _sig=$(printf '%s\n' "$_recs" | sed -n 's/.*"target":"\([^"]*\)".*"wire_bytes":\([0-9-]*\).*"done_bytes":\([0-9]*\).*/\1 \2 \3/p' | sort | cksum | tr ' ' '-')
        _prog=$(printf '%s\n' "$_recs" | sed -n 's/.*"target":"\([^"]*\)".*"total_bytes":\([0-9-]*\),"done_bytes":\([0-9]*\),"rate_bps":\([0-9-]*\),"eta_seconds":\([0-9-]*\).*/\1 \2 \3 \4 \5/p' | tail -1)
        _ptxt=""
        if [ -n "$_prog" ]; then
            set -- $_prog
            # Lab pve10 2026-11-25: whole GiB said "0G of 0G" for an 80 MB dataset -- one
            # decimal from 1 GiB up, MiB below it.
            _hb() { if [ "$1" -ge 1073741824 ] 2>/dev/null; then _t=$(( $1 * 10 / 1073741824 )); echo "$(( _t / 10 )).$(( _t % 10 ))G"; else echo "$(( ${1:-0} / 1048576 ))M"; fi; }
            _ptxt=", now $1: $(_hb "$3")"
            [ "$2" -gt 0 ] 2>/dev/null && _ptxt="$_ptxt of $(_hb "$2")"
            # #63 (lab pve9b 2026-11-27): the movement check counts wire_bytes too (#49), so
            # the text names it when it is ahead of done_bytes -- "364M" alone hid 549M sent.
            # And a rate under 1 MiB/s is KiB, not "0M/s" (integer division).
            _wb=$(printf '%s\n' "$_recs" | grep -F "\"target\":\"$1\"" | tail -1 | sed -n 's/.*"wire_bytes":\([0-9]*\).*/\1/p')
            [ "${_wb:-0}" -gt "$3" ] 2>/dev/null && _ptxt="$_ptxt ($(_hb "$_wb") on the wire)"
            if [ "$4" -ge 1048576 ] 2>/dev/null; then _ptxt="$_ptxt at $(( $4 / 1048576 ))M/s"
            elif [ "$4" -gt 0 ] 2>/dev/null; then _ptxt="$_ptxt at $(( $4 / 1024 ))K/s"; fi
            [ "$5" -gt 0 ] 2>/dev/null && _ptxt="$_ptxt, dataset ends ~$(date -d "@$(( _now + $5 ))" '+%Y-%m-%d %H:%M' 2>/dev/null)"
        fi
        _ff="$STATE_DIR/$LABEL.flow"; _fp=""; _ft=""; _fs=""
        # 2>/dev/null BEFORE the input redirection: redirections apply left to right, so the
        # other order printed "weekly-rotate.flow: No such file or directory" into cron.log on
        # the first run after an update (a third firm's pve1, 2026-11-25).
        # The record is keyed by the holder's full identity, "pid:start" (Reviewer on #1408): a
        # new run that reuses a PID and shows the same progress signature must not inherit the
        # old run's stall clock -- and its automatic stop. An old-format record (pid alone) never
        # matches, so it restarts the clock once.
        _fid="${_pin/ /:}"
        read -r _fp _ft _fs 2>/dev/null < "$_ff" || :
        if [ "$_fp" != "$_fid" ] || [ "$_fs" != "$_sig" ] || ! [ "${_ft:-x}" -gt 0 ] 2>/dev/null; then
            _ft=$_now
            { mkdir -p "$STATE_DIR" && printf '%s %s %s\n' "$_fid" "$_now" "$_sig" > "$_ff"; } 2>/dev/null || :
        fi
        _st=$(( _now - _ft ))
        # No record visible (another account's progress dir, a run still listing its
        # sources) is NOT measured as "no bytes": unmeasured never alarms as stalled.
        if [ -z "$_recs" ]; then _st=0; _ptxt=", progress not visible here"; fi
        if [ "$_st" -ge "${ZFS_STALL_CRIT:-21600}" ] || [ "$_st" -ge "${ZFS_STALL_WARN:-3600}" ]; then
            if [ "$_st" -ge "${ZFS_STALL_CRIT:-21600}" ]; then _v=CRITICAL; _rc=2; else _v=WARNING; _rc=1; fi
            # #46b (owner 2026-11-29): at CRITICAL the monitor stops the copy by itself and
            # says so in the same line, so the [ALERT] tells what was done. ZFS_STALL_STOP=0
            # leaves it running, as before.
            _stxt="later runs are skipped behind it"
            if [ "$_v" = CRITICAL ] && [ "${ZFS_STALL_STOP:-1}" != 0 ]; then
                _so=$(QUIET=0 stop_run "$_pin" 2>&1); _sr=$?
                case "$_sr" in
                    0) _stxt="STOPPED automatically (ZFS_STALL_STOP=0 turns this off); the next run resumes it" ;;
                    *) _stxt="the automatic stop failed (rc $_sr): $(printf '%s\n' "$_so" | tail -n 1 | sed 's/^[0-9: -]* - //')" ;;
                esac
            fi
            echo "$_v replica=$LABEL pool=$POOL -- STALLED: $_rtxt, but no bytes written for $(( _st / 3600 ))h$(( (_st % 3600) / 60 ))m$_ptxt; $_stxt (warn=$AGE_WARN crit=$AGE_CRIT)"
            exit "$_rc"
        fi
        if [ -z "$_at" ]; then
            echo "OK replica=$LABEL pool=$POOL -- first copy: $_rtxt$_ptxt (warn=$AGE_WARN crit=$AGE_CRIT)"
            exit 0
        fi
        _age=$(( _now - _at )); _when=$(date -d "@$_at" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$_at")
        if [ "$_age" -ge "$_c" ]; then _v=CRITICAL; _rc=2
        elif [ "$_age" -ge "$_w" ]; then _v=WARNING; _rc=1
        else _v=OK; _rc=0; fi
        echo "$_v replica=$LABEL pool=$POOL last_current=$_when age=$(( _age / 86400 ))d$(( (_age % 86400) / 3600 ))h -- the last completed copy; $_rtxt$_ptxt (warn=$AGE_WARN crit=$AGE_CRIT)"
        exit "$_rc"
    fi
    if [ -z "$_at" ]; then
        # NO COPY YET (owner #104, 2026-12-04): a new replica was WARNING from its first
        # minute, before it could have run once (Site-X: 68 rows of it in one report).
        # Its age is counted from the first time this monitor watched it, kept in
        # <label>.watched-since; the same warn/crit then apply. An unwritable state
        # directory keeps the old answer: WARNING at once.
        _ws=""
        [ -r "$WATCHED" ] && { _ws=$(head -1 "$WATCHED" 2>/dev/null); case "$_ws" in ''|*[!0-9]*) _ws="" ;; esac; }
        if [ -z "$_ws" ]; then
            _ws=$(date +%s)
            { mkdir -p "$STATE_DIR" && echo "$_ws" > "$WATCHED"; } 2>/dev/null || _ws=""
        fi
        if [ -z "$_ws" ]; then
            echo "WARNING replica=$LABEL pool=$POOL -- no copy has ever been recorded for this medium (warn=$AGE_WARN crit=$AGE_CRIT)"
            exit 1
        fi
        _age=$(( $(date +%s) - _ws ))
        _when=$(date -d "@$_ws" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$_ws")
        _d=$(( _age / 86400 )); _h=$(( (_age % 86400) / 3600 ))
        if [ "$_age" -ge "$_c" ]; then _v=CRITICAL; _rc=2
        elif [ "$_age" -ge "$_w" ]; then _v=WARNING; _rc=1
        else _v=OK; _rc=0; fi
        if [ "$_rc" -eq 0 ]; then
            echo "OK replica=$LABEL pool=$POOL -- no copy yet; watched since $_when age=${_d}d${_h}h (warn=$AGE_WARN crit=$AGE_CRIT)"
        else
            echo "$_v replica=$LABEL pool=$POOL -- no copy has ever been recorded for this medium; watched since $_when age=${_d}d${_h}h (warn=$AGE_WARN crit=$AGE_CRIT)"
        fi
        exit "$_rc"
    fi
    _age=$(( $(date +%s) - _at ))
    _when=$(date -d "@$_at" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$_at")
    _d=$(( _age / 86400 )); _h=$(( (_age % 86400) / 3600 ))
    if [ "$_age" -ge "$_c" ]; then _v=CRITICAL; _rc=2
    elif [ "$_age" -ge "$_w" ]; then _v=WARNING; _rc=1
    else _v=OK; _rc=0; fi
    # THE LAST SCRUB (owner note #29): what the detach wrote. Errors found, or a pool not
    # ONLINE after its scrub, are a WARNING -- the existing [WARNING] path of this monitor.
    _stxt=""
    # #A3: with the disk imported its own scan line comes first -- the record is per replica, and
    # the disk in the slot may be another one, with a scrub left unfinished on it.
    _sl=""; imported && _sl="$(scan_line)"
    # B20 round 2 F1: the live scan is TEXT only. The severity of the last scrub's record below is
    # read in every case -- a scan running or paused now does not prove the failure or the errors
    # of the last one gone (no supersession rule; owner note #29: an error is a WARNING).
    if [ -n "$_sl" ] && _sw="$(scrub_waiting)"; then
        read -r _swe _swp _swk <<<"$_sw"; [ "$_swp" != - ] || _swp=""
        _stxt=" scrub=running:${_swp:-?} -- $(scrub_wait_words "$_swe" "${_swp:-}" "${_swk:-}")"
    elif [ "${_sl#scrub in progress}" != "$_sl" ]; then
        _sp="$(scrub_pct)"; _stxt=" scrub=running:${_sp:-?} (this disk)"
    elif [ "${_sl#scrub paused}" != "$_sl" ]; then
        _stxt=" scrub=paused (this disk)"
    fi
    if [ -f "$SCRUBREC" ]; then
        _sa=""; _ss=""; _se=""; _sh=""
        read -r _sa _ss _se _sh 2>/dev/null < "$SCRUBREC" || :
        _swhen=$(date -d "@${_sa:-0}" '+%Y-%m-%d' 2>/dev/null || echo "?")
        _srec=" scrub=$_swhen:${_ss:-?}"; _sbad=""
        [ "$_ss" = done ] && _srec="$_srec errors=${_se:-?} health=${_sh:-?}"
        if [ "$_ss" = done ] && { [ "${_se:-0}" != 0 ] || [ "${_sh:-ONLINE}" != ONLINE ]; }; then
            _sbad=" -- THE LAST SCRUB FOUND A PROBLEM: run 'zpool status -v $POOL' with the disk attached"
        elif [ "$_ss" = failed ]; then
            # A scrub that could not start, be paused or report is a failure too (owner:
            # "błąd = [WARNING]"); the detach said why in the job's log.
            _sbad=" -- THE LAST SCRUB COULD NOT RUN OR REPORT: see the replica job's log"
        fi
        if [ -n "$_sbad" ]; then
            _stxt="$_stxt${_stxt:+ -- last:}$_srec$_sbad"
            [ "$_rc" -eq 0 ] && { _v=WARNING; _rc=1; }
        elif [ -z "$_stxt" ]; then
            _stxt="$_srec"
        fi
    fi
    # THE LAST EXPORT (REV-20261129-B02 B3): a detach that could not, or would not, export
    # leaves this record; while the pool is still imported the disk must not be unplugged.
    if [ -f "$EXPORTREC" ] && imported; then
        _ea=""; _es=""; read -r _ea _es 2>/dev/null < "$EXPORTREC" || :
        _stxt="$_stxt -- THE LAST EXPORT ${_es:-failed} ($(date -d "@${_ea:-0}" '+%Y-%m-%d %H:%M' 2>/dev/null || echo '?')): DO NOT UNPLUG THE DISK; export it by hand (zpool export $POOL)"
        [ "$_rc" -eq 0 ] && { _v=WARNING; _rc=1; }
    fi
    echo "$_v replica=$LABEL pool=$POOL last_current=$_when age=${_d}d${_h}h$_stxt (warn=$AGE_WARN crit=$AGE_CRIT)"
    exit "$_rc"
fi

# Is the marker OURS, and about the pool that is in the slot right now?
#
# REV-20260829-124 F1. The already-imported branch of `attach` used to begin
# with `rm -f "$OURS"`, on the reasoning that a pool already imported was
# somebody else's decision. That is true exactly once: when we never imported
# it. It is false after our OWN run was interrupted between attach and detach --
# a kill, a reboot, an overlapping retry -- and there the marker is the only
# fact that says the pool is ours to put away. Deleting it turned a
# package-owned import into an apparently foreign one, so the following detach
# reported success without exporting, and every retry after that did the same.
# The disk stayed live indefinitely while the job said it was safe to unplug.
#
# The marker therefore records the pool's GUID. A marker whose GUID matches the
# pool in the slot is our interrupted run resuming. A marker whose GUID does NOT
# match means a different pool of the same name is in the slot while we still
# hold ownership of another one -- rotated media share a name, so this is
# reachable -- and there the answer is to stop, not to guess: exporting would
# hit the wrong disk and deleting the marker would discard the evidence that we
# still owe an export somewhere.
#
# The one case this cannot see: our run died, an operator exported the pool and
# imported it again themselves, and the GUID is naturally identical. We will
# treat that as ours and export it. Nothing observable distinguishes the two,
# the reviewer's criterion 1 asks for exactly this, and the window is only ever
# open between an interrupted attach and the next run.
# 0 = ours, and it is this pool.  1 = no marker, so foreign.
# 2 = a marker exists that this run cannot confirm against the pool in the slot.
#     NOT the same as 1, and the distinction is the whole point: 1 means we owe
#     nothing, 2 means we owe an export on SOME medium and must not guess which.
marker_is_ours() {
    [ -f "$OURS" ] || return 1
    local want cur
    want="$(sed -n 's/^guid=//p' "$OURS" 2>/dev/null | head -1)"
    cur="$(pool_guid)"
    [ -n "$want" ] && [ -n "$cur" ] || return 2
    [ "$want" = "$cur" ] || return 2
    return 0
}

# The dataset check, run after the pool is in. "The disk is not plugged in" and
# "a disk IS in the slot but not the one I was told to write to" are different
# events and only the first is normal -- the second is the wrong medium, or a
# rename, or a destroy. An operator handed one message for both learns to treat
# the dangerous one as routine.
# AN ENCRYPTED MEDIUM (W19b, owner 2026-10-11/13). prepare-media --encrypt gives the
# marker dataset a key FILE on this host (keylocation=file://...), never a passphrase,
# so a nightly or an on-insert run can open it alone. Import does not load keys: on
# attach the key is loaded here, from the encryption root's own keylocation. A key
# that cannot be loaded is refused in words -- the engine would otherwise fail later
# with "dataset key must be loaded". Export unloads it again.
media_key_ready() {
    local ks root
    ks=$(zfs get -H -o value keystatus "$DATASET" 2>/dev/null)
    [ "$ks" = unavailable ] || return 0
    root=$(zfs get -H -o value encryptionroot "$DATASET" 2>/dev/null)
    [ -n "$root" ] && [ "$root" != - ] || root="$DATASET"
    zfs load-key "$root" >/dev/null 2>&1 || :
    ks=$(zfs get -H -o value keystatus "$DATASET" 2>/dev/null)
    [ "$ks" = available ] && { say "medium '$POOL': key of $root loaded."; return 0; }
    say "REFUSING: '$DATASET' is encrypted and its key could not be loaded ($(zfs get -H -o value keylocation "$root" 2>/dev/null)). The key file belongs on this host, written by prepare-media --encrypt; without it nothing on this disk can be read or written."
    emit key_unavailable
    return 2
}

check_dataset() {
    [ -n "$DATASET" ] || return 0
    if zfs list -H -o name "$DATASET" >/dev/null 2>&1; then
        [ "$VERB" = attach ] || return 0
        media_key_ready
        return $?
    fi
    say "REFUSING: pool '$POOL' is imported but '$DATASET' is not on it. That is not an absent medium -- it is the wrong one, or the dataset was renamed or destroyed. A human is needed."
    emit wrong_medium
    return 2
}

case "$VERB" in

scrubwait)
    # #A3: for F6 (list-replicas): "<epoch the copy ended> <pct>" on stdout, rc 0, while a detach
    # waits for the scrub of this disk; rc 1 otherwise. Reads only. B20 round 2: only a COPY's
    # wait -- a scrub-media scrub is not "kopia gotowa" (pct empty when unknown).
    imported || exit 1
    _sw="$(scrub_waiting)" || exit 1
    read -r _swe _swp _swk <<<"$_sw"
    [ "$_swk" = copy ] || exit 1
    [ "$_swp" != - ] || _swp=""
    printf '%s %s\n' "$_swe" "$_swp"
    exit 0
    ;;

running)
    # U178 (owner 2026-11-09): Del on F6 says so when a copy of this replica is running.
    h=$(running_holder)
    [ -n "$h" ] || exit 1
    say "a copy of '$LABEL' is running since $(running_since "$h") (pid ${h%% *})."
    exit 0
    ;;

stop)
    # --expect PID:START stops only that run (what the automatic stop does); without it, the
    # manual stop takes whatever copy holds the medium now. A pin that is given but is not two
    # numbers (an empty variable in a script) is refused, never an unpinned stop.
    if [ -n "${STOP_PIN_SET:-}" ]; then
        case "${STOP_PIN%% *}|${STOP_PIN#* }" in
            *[!0-9\|]*|\|*|*\||"${STOP_PIN}|${STOP_PIN}") say "REFUSING: --expect needs PID:START (two numbers) -- nothing stopped."; emit stop_bad_pin; exit 2 ;;
        esac
    fi
    stop_run "${STOP_PIN:-}"; exit $?
    ;;

forget)
    # U169 (owner 2026-11-09): remove-replica left <label>.current/.synced/.last-seen/
    # .running(.lock)/.imported-by-us behind, and a new replica of the same name would
    # read the old .current and .synced as its own. The copy on the medium and the
    # medium key are not touched. A RUNNING copy keeps the records its detach reads
    # (.running, .imported-by-us, the lock); an imported pool keeps the marker that
    # lets a later export call it ours.
    h=$(running_holder)
    rm -f "$SEEN" "$SYNCED" "$CURRENT" "$WATCHED" "$TREE" "$STATE_DIR/$LABEL.rotation" 2>/dev/null
    rm -f "$STATE_DIR/$LABEL".disk.[0-9]* 2>/dev/null   # #S3: the per-disk records go with the replica
    rm -f "$STATE_DIR/$LABEL".withdrawn.[0-9]* "$STATE_DIR/$LABEL.withdrawn-new" 2>/dev/null  # #Z20261222-2: and its withdrawn-disk marks
    if [ -n "$h" ]; then
        say "a copy of '$LABEL' is running since $(running_since "$h") (pid ${h%% *}); its run records in $STATE_DIR stay until it ends."
        emit forget_running; exit 75
    fi
    rm -f "$RUNNING" "$RUNNING.kind" "$RUNNING.lock" "$HELD" 2>/dev/null
    imported || rm -f "$OURS" 2>/dev/null
    say "state files of '$LABEL' in $STATE_DIR removed; the copy on the medium is not touched."
    emit forgotten; exit 0
    ;;

hold)
    # Under the run lock: a copy that is running keeps the medium; the operator waits or
    # stops it (F6). After this, no scheduled run starts on it.
    mkdir -p "$STATE_DIR" 2>/dev/null || :
    ( : >> "$RUNNING.lock" ) 2>/dev/null || { say "cannot create $RUNNING.lock -- '$LABEL' is not held"; emit failed; exit 2; }
    exec 8>>"$RUNNING.lock" || { say "cannot open $RUNNING.lock -- '$LABEL' is not held"; emit failed; exit 2; }
    flock -w 30 8 || { say "could not take $RUNNING.lock in 30 s -- '$LABEL' is not held"; emit busy; exit 75; }
    _run=$(running_holder)
    if [ -n "$_run" ]; then
        say "a copy onto '$LABEL' is running since $(running_since "$_run") (pid ${_run%% *}) -- the medium is not held; wait for it to end or stop it"
        emit busy; exit 75
    fi
    # REV-20261209-B02 F1: a hold that is there stays as it is -- a second media-attach must
    # not take it over (and then end it on its own failure). already_held tells the caller
    # this call did not create it.
    if [ -e "$HELD" ]; then
        say "the operator already holds '$LABEL' since $(held_since) -- the hold stays as it is"
        emit already_held; exit 0
    fi
    # #Z20261222-2 (REV-20261222-B42 F1): --idle also refuses while the medium is still in from a
    # run. The run's holder ends BEFORE its detach (see clear_running), and a detach that meets a
    # hold leaves the pool imported with nobody told. Asked here, under the lock a run claims the
    # medium with: no run can import and end between this answer and the hold. Our marker is
    # removed only after the export. Only "no such pool" says the pool is out.
    if [ "$HOLD_IDLE" = 1 ] && { [ -e "$OURS" ] || [ -L "$OURS" ]; }; then
        _zl="$(LC_ALL=C zpool list -H -o name "$POOL" 2>&1)"; _zr=$?
        if [ "$_zr" -eq 0 ]; then
            say "'$POOL' is still imported by a copy onto '$LABEL' (being put away, or the run was cut short) -- '$LABEL' is not held"
            emit still_imported; exit 75
        elif ! grep -q 'no such pool' <<< "$_zl"; then
            say "cannot tell whether '$POOL' is still imported (zpool list rc $_zr: ${_zl:-no message}) -- '$LABEL' is not held"
            emit failed; exit 2
        fi
    fi
    { printf '%s %s\n' "$(date +%s)" "${SUDO_USER:-${USER:-unknown}}" > "$HELD.tmp.$$" && mv -f "$HELD.tmp.$$" "$HELD"; } 2>/dev/null \
        || { rm -f "$HELD.tmp.$$" 2>/dev/null; say "cannot write $HELD -- '$LABEL' is not held"; emit failed; exit 2; }
    say "the operator now holds '$LABEL': scheduled copies skip it until it is released"
    emit held; exit 0
    ;;

release)
    # REV-20261209-B02 F1: under the same run lock as hold, and proved: a hold file that is
    # still there after rm is a hold, and saying "released" over it would be false.
    mkdir -p "$STATE_DIR" 2>/dev/null || :
    ( : >> "$RUNNING.lock" ) 2>/dev/null || { say "cannot create $RUNNING.lock -- '$LABEL' stays held"; emit failed; exit 2; }
    exec 8>>"$RUNNING.lock" || { say "cannot open $RUNNING.lock -- '$LABEL' stays held"; emit failed; exit 2; }
    flock -w 30 8 || { say "could not take $RUNNING.lock in 30 s -- '$LABEL' stays held"; emit busy; exit 75; }
    if ! [ -e "$HELD" ]; then
        say "'$LABEL' is not held by the operator -- nothing to release"
        emit not_held; exit 0
    fi
    rm -f "$HELD" 2>/dev/null
    if [ -e "$HELD" ]; then
        say "cannot remove $HELD -- '$LABEL' is STILL held: scheduled copies keep skipping it"
        emit failed; exit 2
    fi
    say "the operator's hold on '$LABEL' is released: the next scheduled copy runs as usual"
    emit released; exit 0
    ;;

status)
    [ -f "$HELD" ] && say "the operator holds '$LABEL' since $(held_since): scheduled copies skip it until zfs-backup.sh media-detach $LABEL"
    # THE ONE SENTENCE AN OPERATOR STANDING AT THE MACHINE NEEDS.
    #
    # Measured on the lab, 2026-08-29: pulling this disk while the pool is
    # imported is not a recoverable inconvenience. It hung `zpool export` in
    # unkillable sleep, and pulling during a write took the whole host down --
    # and so did the documented recovery (rescan the bus), twice. Upstream
    # OpenZFS has open issues for exactly this; the standing advice everywhere
    # is the same one: export before you unplug.
    #
    # Since no software here can make a surprise removal safe, the useful thing
    # is to make the WINDOW visible. The bracket already keeps it to the length
    # of one run; this says, in words, which side of it you are on.
    if imported && [ -n "$ALLOWED_GUIDS" ] && ! guid_ok "$(pool_guid)"; then
        say "medium '$POOL' is imported, but it is not a disk of '$LABEL' (guid $(pool_guid); this replica's: $ALLOWED_GUIDS)."
        emit foreign_medium; exit 2
    fi
    if imported; then
        check_dataset || exit $?
        # #A3: a copy that ended and waits for the scrub says so, with how far the scrub is.
        if _sw="$(scrub_waiting)"; then
            read -r _swe _swp _swk <<<"$_sw"; [ "$_swp" != - ] || _swp=""
            say "medium '$POOL' for '$LABEL' is present -- $(scrub_wait_words "$_swe" "$_swp" "$_swk")."
            emit present; exit 0
        fi
        say "medium '$POOL' for '$LABEL' is present -- DO NOT UNPLUG: the pool is imported and pulling it now can hang this host until it is reset."
        emit present; exit 0
    fi
    last="never"; [ -r "$SEEN" ] && last="$(cat "$SEEN" 2>/dev/null)"
    # 1.1 lab (2026-12-12): a disk left in the slot after its run is not "away".
    if [ -n "$(scan_guid)" ]; then
        say "medium '$POOL' for '$LABEL' is in the slot but not imported (last copy window: $last) -- SAFE TO UNPLUG."
    else
        say "medium '$POOL' for '$LABEL' is away (last seen: $last) -- SAFE TO UNPLUG: the pool is not imported."
    fi
    emit absent; exit 1
    ;;

attach)
    # ONE RUN AT A TIME (see RUNNING above). Checked and claimed under a short
    # flock, so two runs starting in the same second cannot both see "free".
    # FAIL CLOSED (REV-20261106-189): a lock that cannot be taken, or a claim
    # that cannot be written and read back as this run's, stops here -- before
    # any import, the medium untouched. A run that could not record itself is
    # invisible to the next one, and two runs on one medium is the harm this
    # guard exists for. The claim is written to a temp file and renamed over
    # the record, so a reader sees the old record or the new one, never half.
    claim_refuse() {
        say "cannot record this run as the holder of '$LABEL' ($1) -- will not proceed; the medium is not touched. Fix $STATE_DIR and run again."
        emit failed; exit 2
    }
    mkdir -p "$STATE_DIR" 2>/dev/null || :
    ( : >> "$RUNNING.lock" ) 2>/dev/null || claim_refuse "cannot create $RUNNING.lock"
    exec 8>>"$RUNNING.lock" || claim_refuse "cannot open $RUNNING.lock"
    flock -w 30 8 || { say "could not take $RUNNING.lock in 30 s -- skipping rather than risk two runs on one medium"; emit busy; exit 75; }
    _run=$(running_holder)
    if [ -n "$_run" ] && [ "${_run%% *}" != "$PPID" ]; then
        say "a copy onto '$LABEL' is already running since $(running_since "$_run") (pid ${_run%% *}) -- this run is skipped, the medium is not touched"
        emit busy; exit 75
    fi
    if held_by_operator; then
        say "the operator holds '$LABEL' since $(held_since) (browsing or a restore from this medium) -- this run is skipped: nothing is copied, nothing exported. Release it: zfs-backup.sh media-detach $LABEL"
        emit held; exit 1
    fi
    _st=$(proc_start "$PPID")
    [ -n "$_st" ] || claim_refuse "cannot read the start time of pid $PPID from /proc"
    _me="$PPID $_st"
    { printf '%s %s\n' "$_me" "$(date +%s)" > "$RUNNING.tmp.$$" && mv -fT "$RUNNING.tmp.$$" "$RUNNING"; } 2>/dev/null \
        || { rm -f "$RUNNING.tmp.$$" 2>/dev/null; claim_refuse "cannot write $RUNNING"; }
    _back=""; read -r _p _s _ < "$RUNNING" 2>/dev/null && _back="$_p $_s"
    [ "$_back" = "$_me" ] || claim_refuse "$RUNNING does not read back as this run"
    # B20 round 2 (lab, 15.12): scrub-media holds the medium through this claim too, and `age`
    # called it a copy. Its kind goes beside the claim (the claim keeps its three fields),
    # pinned to the same holder: a stale kind of another run never matches.
    if [ "${MEDIA_RUN_KIND:-}" = scrub ]; then
        printf 'scrub %s\n' "$_me" > "$RUNNING.kind" 2>/dev/null || :
    else
        rm -f "$RUNNING.kind" 2>/dev/null || :
    fi
    exec 8>&-

    # #Z20261222-2: A RUN STARTED FROM AN OLDER LINE. run-replicas renders every replica's
    # line first and runs them one after another, so a line can still carry --guids from
    # before add-replica withdrew a disk. Letting that disk in would write its record and its
    # anchor again, for good. add-replica marks the disk (<label>.withdrawn.<guid>, removed
    # when the disk is added back); a marked GUID is not on this run's list, whatever the line
    # says. "0" is no pool's GUID: an emptied list must not turn into "any disk".
    if [ -n "$ALLOWED_GUIDS" ]; then
        _wl=""
        for _g in ${ALLOWED_GUIDS//,/ }; do
            if [ -e "$STATE_DIR/$LABEL.withdrawn.$_g" ]; then
                say "disk $_g was withdrawn from '$LABEL' (zfs-backup.sh add-replica), but this run still lists it -- it is not used. If it was put back into media_guids by hand, remove $STATE_DIR/$LABEL.withdrawn.$_g"
                continue
            fi
            _wl="${_wl:+$_wl,}$_g"
        done
        ALLOWED_GUIDS="${_wl:-0}"
    fi

    # NOTHING TO SEND MEANS NOTHING TO RISK.
    #
    # The window in which pulling this disk can hang the host is exactly the
    # window in which its pool is imported. The bracket already keeps that to the
    # length of one run -- but it opened it on EVERY run, including the ones with
    # nothing to copy. On a source that is quiet most of the day that is the disk
    # exposed once an hour for no reason at all.
    #
    # So the question "is there anything to do" is answered on the SOURCE, before
    # the medium is touched. `written@<snap>` is the predicate: bytes written to
    # a dataset since that snapshot. Zero across the whole subtree means the last
    # replica snapshot still describes the source exactly, and the run would copy
    # nothing.
    #
    # `written@` LAGS BY A TRANSACTION GROUP, and that is accepted rather than
    # worked around. Data written seconds ago may still read as zero until the
    # txg commits (zfs_txg_timeout, 5s by default) -- measured again here while
    # proving this check, and already on record for this project. The worst it
    # can cost is ONE skipped run on an hourly schedule; the data is not lost and
    # the next run carries it. Forcing a sync to get a fresher number would mean
    # this check writing to the pool it exists to leave alone.
    #
    # Fail OPEN, deliberately. Anything unexpected -- no prior snapshot of this
    # family (a first seed), an unreadable property, a source that is not there --
    # imports and lets the engine decide. A check that skips a real backup
    # because it could not read a number would be far worse than one that
    # occasionally imports for nothing.
    #
    # REV-20260829-126 F1. The first cut of this asked only whether the SOURCE
    # was quiet, and skipped on that alone. That is not a fact about the disk in
    # the slot, and rotation is exactly where the difference bites:
    #
    #   medium A is synced through replica_s1 and carried off;
    #   medium B is inserted and takes the source to replica_s2;
    #   the source then goes quiet, so written@replica_s2 is zero;
    #   medium A comes back -- and was skipped, for ever, while still at s1.
    #
    # The log said there was nothing to copy, and the off-site copy silently
    # stopped advancing. On an archival dataset that is permanent.
    #
    # So the fast path now needs a fact about the MEDIUM, and it must be one that
    # can be had without importing it -- or the optimisation would cost the very
    # window it exists to avoid. Two things make that possible:
    #
    #   * `zpool import`'s scan prints each importable pool's GUID without
    #     importing anything, so the disk in the slot can be identified;
    #   * this run records, after a VERIFIED transfer, which source snapshot the
    #     medium of that GUID then held.
    #
    # Skipping therefore requires all three: the recorded GUID is the disk in the
    # slot, the snapshot it recorded is still the newest of the family, and
    # nothing has been written since. Anything else -- no record, unreadable,
    # a different disk, an older snapshot -- imports and lets the engine decide.
    # COUNTED BEFORE ANY GUID IS CONSULTED, and that ordering is the whole
    # point. REV-20260829-126 round 2: this block used to sit AFTER the
    # no-work fast path below, so with a current per-medium record the gate
    # read scan_guid() -- which prints the FIRST candidate and exits -- matched
    # it, and returned SKIPPED without ever reaching the refusal. Two disks in
    # at once then produced a silent skip attributed to whichever one ZFS
    # happened to list first.
    #
    # My own live check missed it because I ran it with NO record: the fast
    # path never fired, control reached the refusal, and the refusal worked.
    # The preconditions are what make the ordering visible.
    # AMBIGUITY IS A REFUSAL, NOT A CHOICE. Rotated media are usually identical
    # disks holding a pool of the same name, and if two are plugged in at once
    # `zpool import` sees two candidates. Picking one would mean writing this
    # replica onto whichever disk ZFS happened to list first -- and the operator
    # would have no way to know which.
    # BY ID WHEN THE REPLICA KNOWS ITS DISKS (W11b, pve9b 2026-10-11: a newly
    # formatted disk and the old one, both pool 'repl', in at once). With --guids
    # the candidates are narrowed to this replica's disks: exactly one of them is
    # imported BY ITS ID whatever else shares the name; none is a foreign disk
    # (refused, never imported); two of its own disks at once is still ambiguous.
    # Without --guids a shared name stays a refusal, as before.
    IMPORT_ID=""
    _cands="$(zpool import ${IMPORT_DIRS[@]+"${IMPORT_DIRS[@]}"} 2>/dev/null | awk -v p="$POOL" '
        $1=="pool:" { inpool = ($2==p) }
        inpool && $1=="id:" { print $2; inpool = 0 }')"
    cand=$(printf '%s\n' "$_cands" | grep -c '[0-9]')
    if [ -n "$ALLOWED_GUIDS" ] && [ "$cand" -ge 1 ] && ! imported; then
        _ours=""; _n_ours=0
        for _g in $_cands; do guid_ok "$_g" && { _ours="$_g"; _n_ours=$((_n_ours + 1)); }; done
        if [ "$_n_ours" -eq 0 ]; then
            say "REFUSING: the disk in the slot carries a pool named '$POOL' (guid $(printf '%s' "$_cands" | tr '\n' ' ')), but it is not one of the disks of '$LABEL' (guids $ALLOWED_GUIDS). Not importing it -- a disk from elsewhere with the same pool name must never receive this copy. Add it to the replica in the GUI (F6, 'e') if it IS yours."
            emit foreign_medium; exit 2
        fi
        if [ "$_n_ours" -gt 1 ]; then
            say "REFUSING: $_n_ours disks of '$LABEL' are in at once (pool '$POOL'). Unplug one and re-run -- this will not choose for you."
            emit ambiguous; exit 2
        fi
        IMPORT_ID="$_ours"
    elif [ "$cand" -gt 1 ]; then
        say "REFUSING: $cand pools named '$POOL' are available to import. Rotated media often share a name, so this is two disks in at once. Unplug one, or import the one you mean by its id and re-run -- this will not choose for you."
        emit ambiguous; exit 2
    fi

    # WITH SEVERAL SOURCES EVERY ONE OF THEM HAS TO BE QUIET AND PROVED.
    # The job copies all of them in one window, so one source with work to do
    # is reason enough to open it -- and one source this medium is behind on is
    # reason enough not to skip, however current the others are.
    # NOT FOR A PASSIVE REPLICA (--prefix -). "Quiet" below means: nothing written
    # since the newest snapshot of the replica's OWN family -- which every run of
    # an own-family replica stamps on every dataset of the tree. A passive replica
    # stamps nothing; the newest snapshot on a child is the one its relationship
    # just RECEIVED, so written@ is 0 there by construction and the tree always
    # looks quiet, while the record proves only the root's newest snapshot.
    # Measured on pve9b, 2026-10-08 23:03 UTC: usb1 (hdd/backups, passive) was
    # skipped as "already current" and copied nothing new. A passive replica
    # therefore always runs; the engine itself sends only what is missing.
    if [ "${#SOURCES[@]}" -gt 0 ] && [ -n "$PREFIX" ]; then
        _work=no
        for _src in "${SOURCES[@]}"; do
            if ! zfs list -H -o name "$_src" >/dev/null 2>&1; then _work=unknown; break; fi
            # REV-20261112-194 F4: a tree listing that failed, or came back without
            # the source itself, proves nothing -- it is unknown, never "quiet".
            # Before this an empty or failed listing ran the loop zero times and
            # left _work=no, so a missing listing could skip a copy with real work.
            _tree="$(zfs list -H -o name -r "$_src" 2>/dev/null)" || { _work=unknown; break; }
            printf '%s\n' "$_tree" | grep -cxF -- "$_src" >/dev/null || { _work=unknown; break; }
            while IFS= read -r _ds; do
                [ -n "$_ds" ] || continue
                _snap="$(zfs list -H -t snapshot -o name -d 1 "$_ds" 2>/dev/null | grep "@${PREFIX}" | tail -1)"
                if [ -z "$_snap" ]; then _work=unknown; break; fi
                _w="$(zfs get -H -p -o value "written@${_snap##*@}" "$_ds" 2>/dev/null)"
                case "$_w" in
                    ''|*[!0-9]*) _work=unknown; break ;;
                    0) : ;;
                    *) _work=yes; break ;;
                esac
            done <<EOF
$_tree
EOF
            [ "$_work" = no ] || break
        done
        # A quiet source is necessary and NOT sufficient. Everything below is
        # about the medium, and every branch of it fails OPEN.
        if [ "$_work" = no ]; then
            _skip=no
            if [ ! -r "$SYNCED" ]; then
                say "'$SOURCE' is quiet, but there is no record of what '$POOL' last received, so this run cannot tell a current medium from a rotated stale one. Importing to let the engine decide."
            else
                _rec_guid="$(sed -n 's/^guid=//p' "$SYNCED" 2>/dev/null | head -1)"
                _now_guid="${IMPORT_ID:-$(scan_guid)}"
                if [ -z "$_rec_guid" ]; then
                    say "the record of what '$POOL' last received is unreadable, so it proves nothing. Importing to let the engine decide."
                elif [ -z "$_now_guid" ]; then
                    say "'$SOURCE' is quiet, but the medium for '$POOL' could not be identified without importing it. Importing rather than assuming it is the same disk."
                elif [ "$_rec_guid" != "$_now_guid" ]; then
                    say "'$SOURCE' is quiet, but the disk in the slot (guid $_now_guid) is NOT the one this record describes (guid $_rec_guid) -- a rotated medium that may be behind. Importing to let the engine decide."
                else
                    # Per source, and the first one that fails ends it. A record
                    # written in the pre-multi-source format names no dataset,
                    # so record_snap_for finds nothing and this imports.
                    _skip=yes
                    for _src in "${SOURCES[@]}"; do
                        _rec_snap="$(record_snap_for "$_src")" || _rec_snap=""
                        _new_snap="$(newest_source_snap "$_src")"
                        if [ -z "$_rec_snap" ]; then
                            say "'$_src' is quiet, but this medium's record does not say what it holds for that dataset, so it proves nothing about it. Importing to let the engine decide."
                            _skip=no; break
                        elif [ -z "$_new_snap" ] || [ "$_rec_snap" != "$_new_snap" ]; then
                            say "'$_src' is quiet, but this medium last received '${_rec_snap}' and the family is now at '${_new_snap:-unknown}' -- it is behind. Importing to bring it up."
                            _skip=no; break
                        fi
                    done
                fi
            fi
            if [ "$_skip" = yes ]; then
                say "SKIPPED: this medium (guid $_now_guid) is already current for every source of this job (${SOURCES[*]}), and nothing has been written to any of them since. Nothing to copy, so the disk is left alone -- every minute this pool is NOT imported is a minute it can be pulled safely."
                mark_current "$_now_guid"
                emit skipped_nothing_to_do; exit 1
            fi
        fi
    fi

    # REV-20261129-B02 round 3 B1: the GUID checked here is the one carried to the pin. It is
    # read ONCE; check_dataset and media_preflight run in between, and attach_pin_ok below
    # refuses if the pool under the name is not that disk any more.
    _ag0=""
    if imported; then
        _ag0="$(pool_guid)"
        if [ -n "$ALLOWED_GUIDS" ] && { [ -z "$_ag0" ] || ! guid_ok "$_ag0"; }; then
            say "REFUSING: '$POOL' is imported, but its guid (${_ag0:-unreadable}) is not one of the disks of '$LABEL' (guids $ALLOWED_GUIDS). Not using it and not exporting it -- it is not this replica's disk."
            emit foreign_medium; exit 2
        fi
    fi
    # attach_pin_ok <guid accepted earlier>: the pool under the name is still that disk (a
    # number, the same, allowed). rc 1 = it changed or cannot be read: the caller refuses.
    attach_pin_ok() {
        local _now; _now="$(pool_guid)"
        case "$1" in ''|*[!0-9]*) return 1 ;; esac
        [ "$_now" = "$1" ] && guid_ok "$1"
    }
    attach_pin_refuse() {   # <accepted guid> <ours|theirs|new>
        say "REFUSING: '$POOL' is not the disk this attach accepted any more (accepted guid ${1:-none}, now $(pool_guid | sed 's/^$/unreadable/')). Nothing is copied or scrubbed, nothing is exported; $( [ "$2" = theirs ] && echo "it is left as it is" || echo "the ownership marker is kept" ). DO NOT UNPLUG until a human has looked at it."
        emit attach_identity_changed; exit 2
    }
    # attach_put_back <guid this run imported>: the ONLY export attach makes (round 5 B1). The
    # pool under the name must be that disk, read and compared just before the export; another
    # or an unreadable one is never exported -- it may be somebody else's. rc 0 exported, 1 the
    # export failed, 2 the identity is not proved. Both failures leave the export record, so the
    # age monitor keeps saying DO NOT UNPLUG while the pool is imported.
    attach_put_back() {
        if ! attach_pin_ok "$1"; then
            say "NOT exporting '$POOL': the disk under that name (guid $(pool_guid | sed 's/^$/unreadable/')) is not the one this run imported (${1:-unknown}). DO NOT UNPLUG until a human has looked at it."
            export_record refused; return 2
        fi
        bounded_export >/dev/null 2>&1 && return 0
        export_record failed; return 1
    }
    # REV-20261112-194 F3: THE SAME PREFLIGHT IN EVERY STATE. A pool imported before
    # this run -- our own interrupted run, or an operator's import -- used to return
    # 0 before the lineage and capacity checks below, so a first copy too big for the
    # disk, or onto a foreign lineage, started just because the pool was already
    # imported. The checks now run in all three states; only the way out differs:
    #   new    -- this run imported it: export, and clear the marker once exported;
    #   ours   -- our own earlier import (marker present): the same;
    #   theirs -- somebody else's import: NEVER exported; left as it was found.
    preflight_put_away() {   # <new|ours|theirs>
        if [ "$1" = theirs ]; then
            say "'$POOL' was imported before this run by somebody else, so it is left imported, as it was found."
            return 0
        fi
        # The disk is the marker's: 'new' wrote it from the GUID read after the import, 'ours'
        # was matched to it by marker_is_ours.
        attach_put_back "$(sed -n 's/^guid=//p' "$OURS" 2>/dev/null | head -n 1)"; local _pb=$?
        if [ "$_pb" -eq 0 ]; then
            rm -f "$OURS" 2>/dev/null || :
        elif [ "$_pb" -eq 1 ]; then
            say "DO NOT UNPLUG '$POOL': the refusal above stands, but exporting the pool afterwards did not succeed, so it is STILL IMPORTED. The ownership marker is kept so this run's detach can export it; pulling the disk now can hang this host."
        fi
    }
    media_preflight() {   # <new|ours|theirs> -- returns only when the medium may be used
        local _pf_own="$1" _src _tgt _tall _tsnaps _sall _ssnaps _common _one _bl _bg _need _new _ok _b _free
        # A MEDIUM THAT HOLDS SOMEBODY ELSE'S LINEAGE CANNOT BE WRITTEN, and the
        # error ZFS gives for it names the wrong layer.
        #
        # Measured on pve9, 2026-08-30, on a clean teardown-and-rebuild: the disk
        # still carried the replica of the relationship that had just been removed,
        # the rebuilt collector datasets carry a brand new snapshot family, and the
        # two share nothing. The engine can neither send an increment (no common
        # snapshot) nor seed afresh (the target has snapshots), so every night the
        # operator gets
        #
        #     cannot receive new filesystem stream: destination has snapshots
        #     (eg. ...@replica_2026-08-30_11-18-29) must destroy them to overwrite it
        #
        # which is true, is about ZFS, and says nothing about the decision in front
        # of them. Refusing HERE means the engine never runs and the log carries one
        # cause instead of a stream of receive errors -- and rc 2 is already this
        # verb's "something is wrong, alert", so the cron line's behaviour is
        # unchanged.
        #
        # ONLY when there is no common snapshot AT ALL. A target sharing any
        # snapshot of the family is an ordinary incremental and must not be touched
        # by this.
        if [ "${#SOURCES[@]}" -gt 0 ] && has_family && [ -n "$DATASET" ]; then
            for _src in "${SOURCES[@]}"; do
                _tgt="$DATASET/$_src"
                zfs list -H -o name "$_tgt" >/dev/null 2>&1 || continue
                # REV-20261112-194 F2: THE LINEAGE IS DECIDED BY GUID, the way the engine
                # decides it (find_common_snapshot): a snapshot of the same name counts only
                # with the same GUID, and a snapshot renamed on either side is found by its
                # GUID alone. The gate used to accept any name match and, failing that,
                # compared target GUIDs to source BOOKMARKS only -- so a renamed snapshot
                # was refused as "a DIFFERENT lineage" with destroy advice.
                # Evidence that cannot be read, or a snapshot listed without a GUID, is
                # UNKNOWN: no refusal and no destroy advice on a guess. The engine runs and
                # reports what it finds.
                _tall="$(zfs list -H -t snapshot -o name,guid -d 1 "$_tgt" 2>/dev/null)" || continue
                _tsnaps="$(printf '%s\n' "$_tall" | cut -f1 | grep "@${PREFIX}" | sed 's/.*@//')"
                [ -n "$_tsnaps" ] || continue
                _sall="$(zfs list -H -t snapshot -o name,guid -d 1 "$_src" 2>/dev/null)" || continue
                _bl="$(zfs list -H -t bookmark -o guid -d 1 "$_src" 2>/dev/null)" || continue
                printf '%s\n%s\n' "$_tall" "$_sall" | awk -F'\t' 'NF && $2 !~ /^[0-9]+$/ { bad = 1 } END { exit bad }' || continue
                printf '%s\n' "$_bl" | grep -c '[^0-9]' >/dev/null && continue
                _ssnaps="$(printf '%s\n' "$_sall" | cut -f1 | grep "@${PREFIX}" | sed 's/.*@//')"
                # REV-20261111-B01 (found during F2): a medium that returns after the collector's
                # retention has pruned the snapshot it holds still shares the lineage, because a
                # source BOOKMARK carries that snapshot's GUID. The engine sends the increment
                # from it ("a bookmark still anchors an incremental"), and that bookmark is why
                # the anchor exists at all. Before this, the gate refused this medium as "a
                # DIFFERENT lineage". Measured on pve9 2026-11-11: with the gate bypassed, the
                # engine sent `-i src#tgt-...` and the copy succeeded.
                # So the set a target snapshot may match is the source's snapshot GUIDs
                # plus its bookmark GUIDs.
                _bg=" $(printf '%s\n' "$_sall" | cut -f2 | tr '\n' ' ') $(printf '%s\n' "$_bl" | tr '\n' ' ') "
                _common=no
                for _one in $(printf '%s\n' "$_tall" | cut -f2); do
                    case "$_bg" in *" $_one "*) _common=yes; break ;; esac
                done
                [ "$_common" = yes ] && continue
                say "REFUSING: '$_tgt' on this medium holds '$PREFIX' snapshots that '$_src' does not have, and they share none at all -- so this is a copy of a DIFFERENT lineage, not an older state of this one. The engine can neither send an increment (no common snapshot) nor seed over it (the target has snapshots), and would fail every run with a ZFS receive error."
                say "  the medium holds:  $(printf '%s' "$_tsnaps" | tail -1)"
                say "  the source is at:  $(printf '%s' "$_ssnaps" | tail -1)"
                say "  Decide, then act: KEEP that copy by pointing this replica at a different --dst, or DISCARD it with 'zfs destroy -r $_tgt' and let the next run seed afresh. This tool will not choose between somebody's two backups."
                # THE MARKER GOES ONLY IF THE EXPORT REALLY HAPPENED.
                #
                # REV-20260829-126 F2. This ran `bounded_export || :` and then
                # deleted $OURS unconditionally -- treating an ATTEMPT as a success.
                # When export fails or hits the timeout the pool stays imported
                # while the ownership evidence is gone, so the bracket's detach can
                # no longer prove this run imported it and must not export it. A
                # temporary failure became a permanently imported removable pool
                # with no retry path.
                #
                # Ownership evidence may be cleared only after export is KNOWN to
                # have succeeded; otherwise the marker stays, so detach can finish
                # the job, and the operator gets the same DO NOT UNPLUG warning
                # every other failed export emits.
                preflight_put_away "$_pf_own"
                emit lineage_mismatch; exit 2
            done
        fi

        # U183 (Site-A 2026-11-09): a first copy started onto a disk far too small for its
        # sources and ran until the owner killed it. Before the engine starts, a source with
        # no copy on this medium yet is a full send (first_copy_bytes, lib-backup-common.sh).
        # If the sum exceeds what the medium has free, refuse with both numbers -- rc 2, an
        # alert -- and put the disk away.
        # Unreadable numbers skip the check rather than block a copy on a guess.
        if [ "${#SOURCES[@]}" -gt 0 ] && [ -n "$DATASET" ]; then
            _need=0; _new=""; _ok=yes
            for _src in "${SOURCES[@]}"; do
                zfs list -H -o name "$DATASET/$_src" >/dev/null 2>&1 && continue
                _b="$(first_copy_bytes "$RECURSIVE" "$_src")" || { _ok=no; break; }
                _need=$(( _need + _b )); _new="$_new $_src"
            done
            _free="$(zfs get -H -p -o value available "$DATASET" 2>/dev/null)"
            case "$_free" in ''|*[!0-9]*) _ok=no ;; esac
            if [ "$_ok" = yes ] && [ -n "$_new" ] && [ "$_need" -gt "$_free" ]; then
                say "REFUSING: the first copy of$_new needs about $(iec_bytes "$_need") (zfs used on the source$([ "$RECURSIVE" = 1 ] && echo ", whole tree")), and '$DATASET' has $(iec_bytes "$_free") free. It cannot fit; not starting it. Use a bigger disk, or fewer sources for this replica."
                preflight_put_away "$_pf_own"
                emit medium_too_small; exit 2
            fi
        fi
    }

    if imported; then
        marker_is_ours; _own=$?
        case "$_own" in
            0)  # Our own interrupted run. The marker STAYS.
                check_dataset || exit $?
                mkdir -p "$STATE_DIR" 2>/dev/null && date '+%Y-%m-%d %H:%M:%S' > "$SEEN" 2>/dev/null || :
                media_preflight ours
                say "medium '$POOL' for '$LABEL' is already imported AND carries this package's ownership marker -- a previous run was interrupted before it could export. Keeping ownership; this run will export it when it is done."
                _mg="$(sed -n 's/^guid=//p' "$OURS" 2>/dev/null | head -n 1)"   # the marker's GUID, which marker_is_ours matched
                [ "$_mg" = "$_ag0" ] && attach_pin_ok "$_mg" || attach_pin_refuse "$_mg" ours
                disk_seen "$_mg"
                publish_guid "$_mg"
                emit present_ours_resumed; exit 0 ;;
            2)  # A marker exists and we cannot match it to the pool in the slot.
                say "REFUSING: '$LABEL' still holds an ownership marker for '$POOL', but this run cannot match it to the pool that is imported now (marker guid: $(sed -n 's/^guid=//p' "$OURS" 2>/dev/null | head -1 | sed 's/^$/none/'); pool guid: $(pool_guid | sed 's/^$/unreadable/')). Exporting could hit the wrong disk and clearing the marker would discard the only record that an export is still owed. A human is needed."
                emit ownership_ambiguous; exit 2 ;;
        esac
        # No marker at all: somebody else's import, and it stays that way.
        check_dataset || exit $?
        mkdir -p "$STATE_DIR" 2>/dev/null && date '+%Y-%m-%d %H:%M:%S' > "$SEEN" 2>/dev/null || :
        media_preflight theirs
        say "medium '$POOL' for '$LABEL' was ALREADY imported -- using it, and detach will leave it as it found it."
        attach_pin_ok "$_ag0" || attach_pin_refuse "$_ag0" theirs
        disk_seen "$_ag0"
        publish_guid "$_ag0"
        emit present_not_ours; exit 0
    fi


    # Before the import, so the first reads of the pool are not made at nr_requests=2.
    # usb_queue_raise (lib-backup-common.sh) scopes itself to USB whole disks below the
    # target depth -- before the import nobody knows which disk carries the pool. It can
    # only say "raised" or stay silent.
    while IFS= read -r _qd; do
        say "USB disk $_qd (usb-storage default is 2; lost at every unplug, so set at every attach)"
    done < <(usb_queue_raise)
    if ! _imp_err="$(zpool import ${IMPORT_DIRS[@]+"${IMPORT_DIRS[@]}"} "${IMPORT_ID:-$POOL}" 2>&1 >/dev/null)"; then
        # A-M1 (audit 2026-12-04): every failed import read as "not here, nothing is wrong"
        # (exit 1, no alarm). But the scan above SAW a pool of this name ($cand): a damaged
        # pool, a missing vdev or newer ZFS features look exactly like an unplugged disk, and
        # only the age monitor noticed, days later. A medium the scan sees and that will not
        # import is a FAILURE, said with ZFS's own words.
        if [ "${cand:-0}" -ge 1 ]; then
            say "FAILED: medium '$POOL' for '$LABEL' IS in the slot (the scan sees it), but 'zpool import' refused it: $(printf '%s' "$_imp_err" | head -2 | tr '\n' ' ')-- nothing was run. Check the disk: zpool import; dmesg. It is not just unplugged."
            emit failed; exit 2
        fi
        last="never"; [ -r "$SEEN" ] && last="$(cat "$SEEN" 2>/dev/null)"
        say "SKIPPED: medium '$POOL' for '$LABEL' is not here (last seen: $last). Nothing was run and nothing is wrong -- plug it in and the next run catches up."
        emit skipped_absent; exit 1
    fi

    # Who is under the name, read ONCE right after the import: the marker, the published pin and
    # every export below are tied to this GUID. Bound to the import (round 3 B1): allowed,
    # readable, and the id the disk was imported by when there was one. Otherwise the pool under
    # the name is not proved to be ours, so it is NOT exported (round 5 B1: the export by name
    # would put away somebody else's disk). The id that was imported is recorded as the export
    # owed (marker + record); a human decides.
    _ag="$(pool_guid)"
    case "$_ag" in ''|*[!0-9]*) _ag_bad=1 ;; *) _ag_bad="" ;; esac
    if [ -n "$_ag_bad" ] || ! guid_ok "$_ag" || { [ -n "$IMPORT_ID" ] && [ "$_ag" != "$IMPORT_ID" ]; }; then
        say "REFUSING: the pool imported as '$POOL' has guid ${_ag:-unreadable}, not the disk selected for '$LABEL' (${IMPORT_ID:-${ALLOWED_GUIDS:-any}}). It is NOT exported: it may be another disk. DO NOT UNPLUG until a human has looked at it (zpool list -o name,guid)."
        if [ -n "$IMPORT_ID" ]; then
            { mkdir -p "$STATE_DIR" && printf 'pool=%s\nguid=%s\n' "$POOL" "$IMPORT_ID" > "$OURS"; } 2>/dev/null \
                || say "and the marker of the import (guid $IMPORT_ID) could not be written to $STATE_DIR."
        fi
        export_record refused
        emit attach_identity_changed; exit 2
    fi
    if ! check_dataset; then
        # We imported it and cannot use it. Put it back the way we found it
        # rather than leaving a pool imported that nobody asked for.
        attach_put_back "$_ag"
        [ $? -ne 1 ] || say "and '$POOL' could NOT be exported again -- it is imported and unusable; DO NOT UNPLUG; look at it before pulling the disk."
        exit 2
    fi
    # RECORDING THAT WE IMPORTED IT IS NOT BEST-EFFORT.
    #
    # REV-20260829-123 F2. This whole write used to end in `|| :`, so an
    # unwritable state directory produced exit 0 and the message that this run
    # would export the pool again -- while leaving no marker. `detach` then read
    # the missing marker as "somebody else imported it", left the pool active,
    # and also exited 0. A successful bracket could therefore leave a pool
    # imported while the job reported success: exactly when an operator believes
    # the disk is safe to unplug.
    #
    # So a failure here is a hard error, and the error path first puts the
    # machine back the way it found it.
    if ! mkdir -p "$STATE_DIR" 2>/dev/null || ! printf 'pool=%s
guid=%s
' "$POOL" "$_ag" > "$OURS" 2>/dev/null; then
        say "could not record that this run imported '$POOL' (state dir: $STATE_DIR). Without that marker nothing would ever export it again, so this run will not proceed as if it had one."
        attach_put_back "$_ag"; _pb=$?
        if [ "$_pb" -eq 0 ]; then
            say "'$POOL' was exported again -- the machine is as it was before this run, and nothing was transferred."
            emit import_unrecorded
        else
            say "WARNING: could not export '$POOL' either. DO NOT UNPLUG THE DISK. The pool is imported, unrecorded, and this run cannot put it back -- export it manually."
            emit import_unrecorded_stuck
        fi
        exit 2
    fi
    # This run imported the medium, so whatever export a record said was owed has happened.
    rm -f "$EXPORTREC" 2>/dev/null || :
    date '+%Y-%m-%d %H:%M:%S' > "$SEEN" 2>/dev/null || :

    # failmode ON A DISK THAT LEAVES THE BUILDING.
    #
    # ZFS defaults to failmode=wait, which is right for a disk that is not going
    # anywhere and wrong for one whose whole purpose is to be unplugged. Measured
    # on the lab, 2026-08-29, on this exact shape:
    #
    #   * pulled between runs, pool exported      no harm
    #   * pulled with the pool imported, idle     `zpool export` hung in
    #                                             uninterruptible sleep, 11+ min,
    #                                             unkillable
    #   * pulled DURING a 300 MB write            the whole HOST went unreachable
    #                                             and needed a hard reset
    #
    # The third is not ZFS being fragile, it is arithmetic: zfs_txg_timeout is 5s
    # and zfs_dirty_data_max was 393 MB on that host, so the entire payload was
    # sitting in RAM with nowhere to go when the vdev vanished.
    #
    # WARNED, NOT CHANGED. failmode is a property of the administrator's pool and
    # silently rewriting it would be this tool deciding how someone else's data
    # behaves under failure. The command is right there.
    _fm="$(zpool get -H -o value failmode "$POOL" 2>/dev/null)"
    if [ "$_fm" = wait ]; then
        say "note: '$POOL' has failmode=wait, the ZFS default. On a disk that gets unplugged that turns a pull-while-imported into an unkillable hang rather than an error -- measured on the lab. Consider: zpool set failmode=continue $POOL"
    fi

    media_preflight new

    attach_pin_ok "$_ag" || attach_pin_refuse "$_ag" new
    disk_seen "$_ag"
    if [ "${MEDIA_OPERATOR:-0}" = 1 ]; then
        say "imported '$POOL' for '$LABEL' -- the operator's media-detach exports it again."
    else
        say "imported '$POOL' for '$LABEL' -- this run will export it again when it is done."
    fi
    say "medium in '$POOL': $(medium_desc "$_ag")"
    publish_guid "$_ag"
    emit imported; exit 0
    ;;

detach)
    if held_by_operator; then
        say "the operator holds '$LABEL' since $(held_since) -- '$POOL' stays as it is (zfs-backup.sh media-detach $LABEL exports it)"
        emit held; exit 0
    fi
    # ANOTHER RUN'S MEDIUM IS NOT OURS TO PUT AWAY (see RUNNING above): its
    # imported-by-us marker would match this pool's GUID, and exporting here
    # would pull the disk out from under that copy. This run's own record is
    # cleared on every way out.
    # A record that is there but cannot be read as one (not a regular file,
    # unreadable, garbage) cannot say whose the medium is, so it is not
    # exported on a guess (REV-20261106-189). No record at all is an unclaimed
    # medium -- a manual detach, a run from before this guard -- and the
    # imported-by-us marker below decides as it always has.
    _run=$(running_holder)
    if [ -n "$_run" ] && [ "${_run%% *}" != "$PPID" ]; then
        say "the copy onto '$LABEL' running since $(running_since "$_run") (pid ${_run%% *}) holds '$POOL' -- this run leaves it alone"
        emit busy; exit 0
    fi
    if [ -e "$RUNNING" ] || [ -L "$RUNNING" ]; then
        _p=""; _s=""; _t=""; _x=""
        { [ -f "$RUNNING" ] && read -r _p _s _t _x < "$RUNNING"; } 2>/dev/null
        # exactly three numeric fields, as attach writes them
        case "${_p:-x}/${_s:-x}/${_t:-x}/${_x}" in *[!0-9/]*|*[0-9])
            if imported; then
                say "$RUNNING is not a readable run record -- cannot tell which run holds '$POOL', so it is NOT exported. DO NOT UNPLUG: the pool is still imported. Check that no copy is running, remove $RUNNING, then run detach again."
                export_record failed   # B3: the age monitor keeps saying DO NOT UNPLUG
            else
                say "$RUNNING is not a readable run record -- '$POOL' is not imported; nothing was done."
            fi
            emit failed; exit 2 ;;
        esac
    fi
    trap clear_running EXIT

    # PRESENCE IS THE FIRST QUESTION, OWNERSHIP THE SECOND.
    #
    # Found on the lab, 2026-08-29. These two tests used to run the other way
    # round, so the commonest case of all -- the disk is in a safe, attach
    # skipped, and detach still runs because it sits outside the `if` -- was
    # answered with "leaving 'rotlab' imported: this run did not import it".
    # The pool was not imported. It was not there at all.
    #
    # That is the line an operator reads every single night a medium is out,
    # and it says the opposite of the truth: it describes a pool left active on
    # a disk, which is the one state that makes unplugging dangerous. Whoever
    # eventually meets a REAL "leaving imported" -- somebody else's import, mid
    # task -- will have been taught for months that it means nothing.
    if ! imported; then
        # A marker here means the medium went away while this package still
        # held it -- pulled without a detach, or the host went down mid-run.
        # Said out loud, because an unclean removal is exactly the event that
        # can leave the pool on that disk needing a scrub, and nothing else
        # would ever mention it. The marker is still cleared: the pool is gone
        # with the disk, there is nothing left to export, and keeping it would
        # fail every future run closed for a medium that no longer exists.
        if [ -f "$OURS" ]; then
            say "WARNING: '$POOL' is no longer imported, but this package still held it -- the medium was removed without a detach, or a run was cut short. Nothing can be exported now. If that disk was pulled while a transfer was running, check it before trusting the copy on it."
            rm -f "$OURS" 2>/dev/null || :
            emit gone_while_held; exit 0
        fi
        say "'$POOL' is not imported -- nothing to export."
        emit already_gone; exit 0
    fi

    # OWNERSHIP IS A MATCH, NOT THE PRESENCE OF A FILE.
    #
    # REV-20260829-124 follow-up. This asked only whether the marker EXISTED,
    # and `detach` runs outside the generated bracket's `if` -- on purpose, so a
    # failed transfer still puts the pool back. Put together, `attach` could
    # refuse a wrong same-named medium with exit 2 and this could export that
    # very medium two statements later, deleting the marker that recorded what
    # we actually still owe an export on. The refusal was undone by the line
    # that follows it.
    #
    # So the same three-way answer `attach` uses: ours and this pool, nobody's,
    # or a marker that cannot be matched to what is in the slot. Only the first
    # exports.
    marker_is_ours; _own=$?
    case "$_own" in
        1)  # A MEDIUM FOUND IMPORTED STILL GETS ITS RECORD (campaign 2026-10-22, pve10):
            # a disk left attached and imported -- the lab's file pools are the same case --
            # got every copy, and the record never advanced, because it was written only on
            # the export path below. F6 said "Kopia z: brak" and the age monitor warned for
            # ever. Whose import it was decides only whether to EXPORT; attach accepted this
            # medium and the engine succeeded on it, so what it now holds is just as proved.
            if [ "$ENGINE_RC" = 0 ] && [ "${#SOURCES[@]}" -gt 0 ] && has_family && empty_copy_said; then
                _now_guid="$(pool_guid)"
                # The copy itself proves the medium current; the skip record is extra.
                mark_current "$_now_guid"
                if { [ -z "$_now_guid" ] || ! record_write "$_now_guid"; } && skip_record_kept; then
                    say "note: could not record what '$POOL' now holds ($SYNCED) -- the next run will copy rather than skip on a record it does not have."
                fi
            fi
            say "leaving '$POOL' imported: this run did not import it, so putting it away is not this run's call."
            emit left_alone; exit 0 ;;
        2)  say "REFUSING to export '$POOL': this package holds an ownership marker that does not match the pool currently imported under that name (marker guid: $(sed -n 's/^guid=//p' "$OURS" 2>/dev/null | head -1 | sed 's/^$/none/'); pool guid: $(pool_guid | sed 's/^$/unreadable/')). Exporting would hit a disk this run never imported, and clearing the marker would discard the record that an export is still owed elsewhere. A human is needed."
            export_record refused; emit export_refused_ambiguous; exit 2 ;;
    esac
    # THE ONE FAILURE THAT MUST BE LOUD. An un-exported pool on a disk somebody
    # is about to unplug is how a replica gets corrupted, and this is the last
    # moment anything can say so.
    # Captured from the call itself. Reading $? after the `if` gives the status
    # of the COMPLETED if-statement -- zero when the branch was not taken -- so
    # the timeout could never be told apart from an ordinary refusal.
    # THE RECORD ADVANCES HERE, AND ONLY HERE.
    #
    # Written while the pool is still imported, because that is the only moment
    # its GUID can be read, and only when THIS run both owned the import and the
    # engine reported success. A run that skipped, failed, or was somebody else's
    # import leaves the record exactly as it was -- an unproved medium must never
    # be recorded as current.
    if [ "$ENGINE_RC" = 0 ] && [ "${#SOURCES[@]}" -gt 0 ] && has_family && empty_copy_said; then
        _now_guid="$(pool_guid)"
        # CURRENT IS THE COPY, NOT THE SKIP RECORD (campaign 2026-10-22, pve10): a whole-pool
        # replica names a container with no snapshot of its own (hdd/backups), so the
        # all-or-nothing skip record cannot be written -- and the "current" marker was tied
        # to it: F6 "Kopia z: brak" and the age monitor red on a medium every run had just
        # brought up. The engine's success proves the medium current; the record only lets
        # a later run SKIP, and stays all-or-nothing for that.
        mark_current "$_now_guid"
        if { [ -z "$_now_guid" ] || ! record_write "$_now_guid"; } && skip_record_kept; then
            say "note: could not record what '$POOL' now holds ($SYNCED) -- the next run will import it rather than skip on a record it does not have."
        fi
    fi

    # #R1: which disk is about to go back -- said here, BEFORE the identity checks below, so
    # that nothing slow sits between the last check and the bounded export (B06 round 2 F1).
    # medium_desc is bounded and reads the GUID itself.
    say "exporting the medium in '$POOL': $(medium_desc "")"
    _tree_ok=yes
    record_tree || { _tree_ok=""; say "note: the reading of what '$POOL' holds was not refreshed ($TREE) -- the list of copies no source feeds any more keeps its last reading."; }
    # #S3: the disk's space, and its newest snapshot from THIS reading only (a stale .tree may
    # be another disk's).
    _dg="$(pool_guid)"; guid_ok "$_dg" && disk_space "$_dg" "$_tree_ok"

    # The scrub window (owner note #29): only after a good copy, only on the path that exports
    # (this run imported the pool and owns it). A failed run exports at once, as before.
    # The identity proved by marker_is_ours above is pinned for the scrub and checked again
    # after it (REV-20261129-B02 B1): another medium under the same name in the meantime is
    # neither paused nor exported, and our marker stays as the record of the export owed.
    if [ "$ENGINE_RC" = 0 ]; then
        scrub_pin || { export_record refused; emit export_refused_identity; exit 2; }
        scrub_window; _swrc=$?
        marker_is_ours; _own=$?
        if [ "$_swrc" -ne 0 ] || [ "$_own" -ne 0 ]; then
            say "REFUSING to export '$POOL': the pool under that name is not the medium this run imported and scrubbed (guid $SCRUB_GUID, now $(pool_guid | sed 's/^$/unreadable/')). The ownership marker is kept. A human is needed."
            export_record refused; emit export_refused_identity; exit 2
        fi
    fi
    # The scrub-media button (B1): the GUID it read after its own attach must still be there.
    # Round 3: a pin that is set is required -- empty or malformed is refused like a mismatch.
    if [ "${MEDIA_SCRUB_GUID+set}" = set ]; then
        scrub_pin || { export_record refused; emit export_refused_identity; exit 2; }
        if ! same_medium; then
            say "REFUSING to export '$POOL': it is not the medium scrub-media attached (guid $MEDIA_SCRUB_GUID, now $(pool_guid | sed 's/^$/unreadable/')). The ownership marker is kept."
            export_record refused; emit export_refused_identity; exit 2
        fi
    fi
    bounded_export; _erc=$?
    if [ "$_erc" -eq 0 ]; then
        rm -f "$OURS" "$EXPORTREC" 2>/dev/null || :
        say "exported '$POOL' -- the disk can be unplugged."
        emit exported; exit 0
    fi
    export_record failed
    if [ "$_erc" -eq 124 ]; then
        say "WARNING: exporting '$POOL' did not finish within ${MEDIA_EXPORT_TIMEOUT}s and was abandoned. DO NOT UNPLUG THE DISK. This is what a medium pulled DURING a run looks like: ZFS is waiting for a device that is not coming back, and with failmode=wait that wait has no end. The pool is still imported. Reconnect the disk if it was removed, then export manually; if the export itself is stuck in uninterruptible sleep, only a reboot clears it."
        emit export_timeout; exit 2
    fi
    say "WARNING: could not export '$POOL'. DO NOT UNPLUG THE DISK. Something still holds the pool -- a mounted dataset, an open file, a running send. Find it (zpool export shows the reason above), then export manually."
    emit export_failed; exit 2
    ;;
esac
