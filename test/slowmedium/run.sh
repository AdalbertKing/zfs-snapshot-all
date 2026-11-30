#!/bin/bash
# slowmedium -- lab scenario for owner note #48: a replica onto a SLOW medium while the
# collector keeps pruning and pvesr keeps receiving under it.
#
# What it proves, on real ZFS with the scripts of THIS checkout (not the installed ones):
#   flow  -- while two throttled copies run (R1: the production pve0 shape, media-gate
#            attach + snapget -e -M -R -b from a pvesr target; R2: snapget -e -M -b from a
#            dataset the collector prunes directly):
#              * delsnaps on the pruned dataset exits 0 and SKIPS the snapshot in flight
#                ("in-flight") instead of failing or destroying it;
#              * a pvesr-like tick (send -R -I | recv -F into R1's source) exits 0;
#              * the media-gate age monitor never says STALLED while bytes are moving,
#                even with a stall threshold shorter than the run;
#            and both copies end rc 0, with the replica's newest snapshot the same GUID
#            as its source.
#   stall -- the same copy frozen with kill -STOP on its mbuffer (the pipe's middle): the
#            age monitor says WARNING ... STALLED once the threshold passes; kill -CONT
#            and the copy still finishes.
#
# Usage (root, lab host only -- it creates and destroys pools):
#   ./test/slowmedium/run.sh [--parent <pool/dataset>] [--medium-dir <dir>]
#   drop  -- (only with SM_ONLY=drop) the known limit, #61/#62: the source's retention drops
#            the very snapshot R1 is sending. Measured 2026-11-30: recv -F then renames it
#            (@recv-...) and returns 1. The copy must then either leave a common point on the
#            source (snapshot or bookmark, by GUID) or fail with "Unanchored" -- never rc 0
#            with neither.
#   stop  -- (only with SM_ONLY=stop) media-gate stop during the first of TWO sources: rc 0,
#            nothing of the run is left, the second source is not started, the job detaches as
#            failed, the medium keeps its resume point, and the next run resumes and completes.
#   SM_ONLY=flow|stall|drop|stop   one section (default: flow and stall; setup and end always run)
#   SM_SIZE_MB=160       data per source dataset (the run takes ~SIZE/RATE seconds)
#   SM_RATE=1M           the copies' -b throttle
#   SM_STALL_WARN=45     the age monitor's WARN threshold for this run, in seconds
#
# THE MEDIUM is a file-backed pool on tmpfs or ext4 (default /dev/shm), never on this
# host's own ZFS: a zvol or a file in a dataset under a test pool hung pve11 (E126) and
# pve9 (2026-11-29). The sources live under <parent>/sm<PID> (default hdd), refused if
# it exists, and an EXIT trap removes everything it made.

set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
GATE="$REPO/zfs-media-gate.sh"; SNAPGET="$REPO/snapget.sh"; DELSNAPS="$REPO/delsnaps.sh"

PARENT=hdd; MDIR=/dev/shm
while [ $# -gt 0 ]; do
    case "$1" in
        --parent) PARENT="$2"; shift 2 ;;
        --medium-dir) MDIR="$2"; shift 2 ;;
        *) echo "usage: $0 [--parent <pool/dataset>] [--medium-dir <dir>]" >&2; exit 2 ;;
    esac
done
ONLY="${SM_ONLY:-}"; SIZE="${SM_SIZE_MB:-160}"; RATE="${SM_RATE:-1M}"; WARN="${SM_STALL_WARN:-45}"
case "$ONLY" in ''|flow|stall|drop|stop) ;; *) echo "SM_ONLY must be flow, stall, drop or stop" >&2; exit 2 ;; esac

PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); echo "PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; [ -n "${2:-}" ] && printf '      %s\n' "$2" | head -n 8; }
skip_all() { echo "SKIP: $1 -- nothing was tested"; exit 3; }   # rc 3: a skip must not read as a pass

[ "$(id -u)" = 0 ] || skip_all "needs root"
command -v zfs >/dev/null && command -v zpool >/dev/null || skip_all "needs zfs"
command -v mbuffer >/dev/null || skip_all "needs mbuffer (-b)"
zfs list -H -o name "$PARENT" >/dev/null 2>&1 || skip_all "no parent dataset $PARENT"
case "$(df --output=fstype "$MDIR" 2>/dev/null | tail -n 1 | tr -d ' ')" in
    tmpfs|ext4) ;;
    *) echo "refusing: $MDIR is not tmpfs/ext4 -- the medium never goes on this host's ZFS" >&2; exit 2 ;;
esac

ID=sm$$
B="$PARENT/$ID"; A="$B/pa"; P="$B/pb"; C="$B/pc"; R2="$B/r2"
MED="${ID}med"; IMG="$MDIR/$ID.img"; LABEL="$ID"
W="$(mktemp -d /tmp/$ID.XXXX)"
zfs list -H -o name "$B" >/dev/null 2>&1 && { echo "refusing: $B exists" >&2; exit 2; }
export MEDIA_STATE_DIR="$W/media" ZFS_PROGRESS_DIR="$W/progress"
mkdir -p "$MEDIA_STATE_DIR" "$ZFS_PROGRESS_DIR"
R1PID=""; R2PID=""; LOOP=""

tree_of() {   # every descendant of $1 (not $1 itself)
    local c; for c in $(pgrep -P "$1" 2>/dev/null); do echo "$c"; tree_of "$c"; done
}
cleanup() {
    local p
    for p in $R1PID $R2PID; do
        [ -n "$p" ] || continue
        kill -CONT $(tree_of "$p") 2>/dev/null; kill $(tree_of "$p") "$p" 2>/dev/null
    done
    sleep 2
    zpool destroy -f "$MED" 2>/dev/null
    [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null
    rm -f "$IMG"
    # A copy cut short keeps its in-flight hold on purpose; the scratch snapshots are ours.
    for p in $(zfs list -H -t snapshot -o name -r "$B" 2>/dev/null); do
        zfs release zfssnapall_inflight "$p" 2>/dev/null
    done
    zfs destroy -r "$B" || echo "NOTE: $B could not be destroyed" >&2
    rm -rf "$W"
}
trap cleanup EXIT

age() { ZFS_STALL_WARN="$WARN" ZFS_STALL_CRIT=999999 ZFS_STALL_STOP=0 \
        "$GATE" age "$MED" "$LABEL" --warn 2d --crit 4d 2>&1; }

pvesr_tick() {   # as pvesr does: new __replicate_, send -R -I prev..new | recv -F, drop prev
    local prev new rc
    prev=$(zfs list -H -t snapshot -o name -s createtxg -d 1 "$A" | grep '@__replicate_sm_' | tail -n 1)
    new="$A@__replicate_sm_$(date +%s%N)"
    zfs snapshot "$new" || return 1
    zfs send -R -I "$prev" "$new" 2>>"$W/pvesr.err" | zfs recv -F "$P" 2>>"$W/pvesr.err"
    rc=$?
    [ "$rc" -eq 0 ] && zfs destroy "$prev" && zfs destroy "$P@${prev#*@}" 2>/dev/null
    return "$rc"
}

# ---- setup ------------------------------------------------------------------------------
echo "setup: $SIZE MB per source, rate $RATE, medium $IMG, stall warn ${WARN}s"
zfs create "$B" || exit 1
for d in "$A" "$C"; do
    zfs create -s -V "$((SIZE + 64))M" -o volblocksize=16K -o compression=off "$d" || exit 1
done
udevadm settle 2>/dev/null
for d in "$A" "$C"; do
    dd if=/dev/urandom of="/dev/zvol/$d" bs=1M count="$SIZE" oflag=direct status=none || exit 1
done
zfs snapshot "$A@__replicate_sm_0" || exit 1
zfs send -R "$A@__replicate_sm_0" | zfs recv "$P" || exit 1
for i in 1 2 3; do zfs snapshot "$A@automated_hourly_sm_$i"; zfs snapshot "$C@automated_hourly_sm_$i"; done
pvesr_tick || { echo "setup: first pvesr tick failed: $(tail -n 2 "$W/pvesr.err")"; exit 1; }
truncate -s "$((SIZE * 5 + 512))M" "$IMG" || exit 1
LOOP=$(losetup -f --show "$IMG") || exit 1
zpool create -o ashift=12 "$MED" "$LOOP" || exit 1
zfs create "$MED/replica" || exit 1
zfs get -H -o name,value -t snapshot -r guid "$P" > "$W/guids"
G=$(zpool get -H -o value guid "$MED")

# ---- the two copies ----------------------------------------------------------------------
job() {   # the cron line's shape: attach, the engine per source, detach
    local a m r src srcs="$P"
    [ "$ONLY" = stop ] && srcs="$C $P"   # first a source that is no pvesr target (design, point 6)
    rm -f "$W/R1.rc"
    "$GATE" attach "$MED" "$LABEL" --dataset "$MED/replica" --source "${srcs// /,}" --prefix -         --guids "$G" --recursive > "$W/R1.log" 2>&1
    a=$?; m=$a
    if [ "$a" -eq 0 ]; then
        m=0
        for src in $srcs; do
            "$SNAPGET" -e -M -R -b "$RATE" -E __replicate_ -E vzdump -E __migration__                 "$src" "$MED/replica" >> "$W/R1.log" 2>&1
            r=$?; [ "$m" -eq 0 ] && m=$r
        done
    fi
    "$GATE" detach "$MED" "$LABEL" --source "${srcs// /,}" --engine-rc "$m" >> "$W/R1.log" 2>&1
    echo "$a $m $?" > "$W/R1.rc"
}
job &
R1PID=$!
( "$SNAPGET" -e -M -b "$RATE" "$C" "$R2" > "$W/R2.log" 2>&1; echo $? > "$W/R2.rc" ) &
R2PID=$!

# wait until R1 is really moving bytes: the age line names its progress
moving=""
for _ in $(seq 1 60); do
    a=$(age); case "$a" in *"a copy is running"*", now "*) moving=1; break ;; esac
    sleep 2
done
[ -n "$moving" ] && pass "R1 is running and its progress is visible to the age monitor" \
    || fail "R1 never showed progress to the age monitor" "$a"

# ---- flow --------------------------------------------------------------------------------
if [ -z "$ONLY" ] || [ "$ONLY" = flow ]; then
    zfs snapshot "$A@automated_hourly_sm_4"; zfs snapshot "$C@automated_hourly_sm_4"
    out=$("$DELSNAPS" "$C" automated_hourly_ -H1 2>&1); rc=$?
    [ "$rc" -eq 0 ] && pass "delsnaps on the pruned dataset (R2's source) exits 0 during the copy" \
        || fail "delsnaps on R2's source exited $rc" "$out"
    case "$out" in *in-flight*) pass "...and skips the snapshot in flight" ;;
        *) fail "delsnaps did not report the in-flight snapshot" "$out" ;; esac
    out=$("$DELSNAPS" "$A" automated_hourly_ -H2 2>&1); rc=$?
    [ "$rc" -eq 0 ] && pass "delsnaps on the pvesr source exits 0 during the copy" \
        || fail "delsnaps on the pvesr source exited $rc" "$out"
    if pvesr_tick; then pass "a pvesr tick (recv -F into R1's source) exits 0 during the copy"
    else fail "the pvesr tick failed during the copy" "$(tail -n 4 "$W/pvesr.err")"; fi
    # moving bytes are never STALLED, though the threshold is shorter than this window
    st=""; n=0; t0=$(date +%s)
    while [ $(( $(date +%s) - t0 )) -lt $(( WARN * 2 )) ]; do
        [ -s "$W/R1.rc" ] && break
        a=$(age); n=$((n + 1))
        case "$a" in *STALLED*) st="$a"; break ;; esac
        sleep 10
    done
    if [ -n "$st" ]; then fail "the age monitor said STALLED on a moving copy" "$st"
    elif [ -s "$W/R1.rc" ]; then fail "R1 ended before the no-stall window closed -- raise SM_SIZE_MB"
    else pass "no STALLED over $(( $(date +%s) - t0 ))s of a moving copy ($n age runs, warn ${WARN}s)"; fi
fi

# ---- stop: the whole run of a replica of two sources, with the real engine ----------------
if [ "$ONLY" = stop ]; then
    kill $(tree_of "$R2PID") "$R2PID" 2>/dev/null; R2PID=""
    t0=$(date +%s); out=$("$GATE" stop "$MED" "$LABEL" 2>&1); rc=$?; el=$(( $(date +%s) - t0 ))
    [ "$rc" -eq 0 ] && pass "stop during the first of two sources: rc 0 in ${el}s" || fail "stop rc $rc after ${el}s" "$out"
    sleep 2
    left=$(pgrep -af "$B" | grep -E 'snapget|zfs (send|recv)' | head -n 3)
    [ -z "$left" ] && pass "no engine, send or recv of this run is left" || fail "something of the run is still there" "$left"
    for _ in $(seq 1 20); do [ -s "$W/R1.rc" ] && break; sleep 1; done
    read -r ra rm rd < "$W/R1.rc" 2>/dev/null
    { [ "${ra:-}" = 0 ] && [ "${rm:-0}" -ne 0 ] && [ "${rd:-}" = 0 ]; } \
        && pass "the job went on to its detach and ended as failed (engine rc $rm)" \
        || fail "job rc attach=${ra:-?} engine=${rm:-?} detach=${rd:-?}" "$(tail -n 8 "$W/R1.log")"
    zfs list -H -o name "$MED/replica/$P" >/dev/null 2>&1 \
        && fail "the second source was started after the stop" "$(tail -n 8 "$W/R1.log")" \
        || pass "the second source was not copied"
    grep -l '"state":"interrupted"' "$ZFS_PROGRESS_DIR"/*.json >/dev/null 2>&1 \
        && pass "the progress record says interrupted" || fail "no interrupted progress record" "$(cat "$ZFS_PROGRESS_DIR"/*.json | tail -n 2)"
    tok=$(zfs get -H -o value -r receive_resume_token "$MED/replica" 2>/dev/null | grep -v '^-$' | head -n 1)
    [ -n "$tok" ] && pass "the medium keeps its resume point" || fail "no receive_resume_token on the medium"
    ! grep -q '^[0-9]' "$MEDIA_STATE_DIR/$LABEL.current" 2>/dev/null \
        && pass "the medium is not recorded as current" || fail "a stopped run marked the medium current"
    RATE=500M; job > /dev/null 2>&1 & R1PID=$!
    wait "$R1PID"
    read -r ra rm rd < "$W/R1.rc"
    [ "$ra $rm $rd" = "0 0 0" ] && pass "the next run resumes and completes both sources" \
        || fail "next run rc attach=$ra engine=$rm detach=$rd" "$(tail -n 10 "$W/R1.log")"
    grep -q -i 'resum' "$W/R1.log" && pass "...and its log says it resumed" || fail "no resume in the next run's log" "$(tail -n 10 "$W/R1.log")"
    echo "PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ]; exit
fi

# ---- drop: the sent snapshot is pruned under the copy (known limit) ---------------------
if [ "$ONLY" = drop ]; then
    zfs snapshot "$A@automated_hourly_sm_4"
    "$DELSNAPS" "$A" automated_hourly_ -H1 >/dev/null 2>&1
    pvesr_tick; tick=$?
    [ "$tick" -ne 0 ] && pass "the tick that drops the sent snapshot fails (rc $tick), as pvesr would" \
        || fail "the tick dropped the sent snapshot and said nothing"
fi

# ---- stall -------------------------------------------------------------------------------
if [ -z "$ONLY" ] || [ "$ONLY" = stall ]; then
    if [ -s "$W/R1.rc" ]; then fail "R1 ended before the stall section -- raise SM_SIZE_MB"
    else
        # mbuffer only: a real medium stalls the middle of the pipe. STOP+CONT on `zfs send`/
        # `zfs recv` themselves ended the copy (EINTR, "signal received", pve10 2026-11-30).
        frozen=""
        for p in $(tree_of "$R1PID"); do
            [ "$(cat "/proc/$p/comm" 2>/dev/null)" = mbuffer ] && frozen="$frozen $p"
        done
        [ -n "$frozen" ] || fail "no mbuffer under R1 to freeze"
        kill -STOP $frozen 2>/dev/null
        st=""; t0=$(date +%s)
        while [ $(( $(date +%s) - t0 )) -lt $(( WARN * 3 + 60 )) ]; do
            a=$(age); case "$a" in *STALLED*) st="$a"; break ;; esac
            sleep 10
        done
        el=$(( $(date +%s) - t0 ))
        kill -CONT $frozen 2>/dev/null
        case "$st" in
            WARNING*STALLED*) pass "frozen copy: the age monitor says WARNING ... STALLED after ${el}s" ;;
            '') fail "frozen copy: no STALLED within ${el}s" "$a" ;;
            *) fail "frozen copy: STALLED, but not as a WARNING" "$st" ;;
        esac
    fi
fi

# ---- end: both copies finish, the replica is the source's --------------------------------
lim=$(( SIZE * 3 + 300 )); t0=$(date +%s)
while { [ ! -s "$W/R1.rc" ] || [ ! -s "$W/R2.rc" ]; } && [ $(( $(date +%s) - t0 )) -lt "$lim" ]; do sleep 5; done
if [ -s "$W/R1.rc" ]; then
    read -r ra rm rd < "$W/R1.rc"
    if [ "$ONLY" = drop ]; then
        # Which way it goes depends on the moment (pve10, 2026-11-30: both seen), so the check
        # is the invariant: rc 0 only with a common point left on the source, else a loud error.
        mg=$(zfs list -H -t snapshot -o guid -s createtxg -r "$MED/replica" 2>/dev/null | tail -n 1)
        if [ "$rm" -ne 0 ]; then
            if grep -q Unanchored "$W/R1.log"; then pass "R1 fails loudly (snapget rc $rm, Unanchored in its log)"
            else fail "R1 rc $rm without saying Unanchored" "$(tail -n 8 "$W/R1.log")"; fi
        elif [ -n "$mg" ] && zfs list -H -t snapshot,bookmark -o guid -r "$P" 2>/dev/null | grep -qx "$mg"; then
            pass "R1 rc 0 and the source still has the medium's point (GUID $mg)"
        else fail "R1 says rc 0, but the source has no snapshot or bookmark with GUID '$mg'" "$(tail -n 8 "$W/R1.log")"; fi
    elif [ "$ra $rm $rd" = "0 0 0" ]; then pass "R1: attach, snapget and detach all rc 0"
    else fail "R1 rc attach=$ra snapget=$rm detach=$rd" "$(tail -n 8 "$W/R1.log")"; fi
else fail "R1 did not finish within ${lim}s" "$(tail -n 4 "$W/R1.log")"; fi
if [ -s "$W/R2.rc" ]; then
    [ "$(cat "$W/R2.rc")" = 0 ] && pass "R2: snapget rc 0" || fail "R2 rc $(cat "$W/R2.rc")" "$(tail -n 8 "$W/R2.log")"
else fail "R2 did not finish within ${lim}s" "$(tail -n 4 "$W/R2.log")"; fi
zpool import -d "$MDIR" "$MED" >/dev/null 2>&1 || zpool import -d /dev "$MED" >/dev/null 2>&1
[ "$ONLY" = drop ] && { echo "PASS=$PASS FAIL=$FAIL"; [ "$FAIL" -eq 0 ]; exit; }
dst=$(zfs list -H -t snapshot -o name -s createtxg -r "$MED/replica" 2>/dev/null | grep -v -e '__replicate_' -e '@recv-' | tail -n 1)
if [ -n "$dst" ]; then
    sg=$(grep -F -- "$P@${dst#*@}	" "$W/guids" | cut -f2); dg=$(zfs get -H -o value guid "$dst")
    [ -n "$sg" ] && [ "$sg" = "$dg" ] && pass "replica's newest ($dst) has its source's GUID" \
        || fail "replica GUID $dg != source GUID '${sg:-<source snapshot gone>}' for $dst"
else fail "no snapshot on the medium after R1"; fi

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
