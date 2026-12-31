#!/bin/bash
# r2pilot -- lab scenario, design A10: a replica on two disks in rotation, on real ZFS, with the
# scripts of THIS checkout.
#
# There is one replica module and every replica uses it from its install. After every turn the disk
# is read with ZFS itself, not with the product, and compared with the source by GUID:
# - the disk holds nothing that the source never had;
# - the newest snapshot of every source dataset is on the disk;
# - the datasets of the copy stay the same ones, so the runs are increments;
# - a mirror holds no snapshot that is gone from the source;
# - with vacuum, each dataset holds two of each family, or fewer if the disk never had two.
#
# It makes and removes no pool. Prepared beforehand by the operator (root, lab host only):
#   r2src            a pool for the sources (scratch datasets are made in it and stay there)
#   /root/r2/a, b    two files, each an exported pool called r2usb: the disks
# A disk is plugged in with losetup and taken out with losetup -d. The first run keeps an untouched
# copy of each file (a.0, b.0); every section starts from those.
# The crontab, the configs, the state and the logs are the scenario's own.
#
# Usage: ./test/remote-suite.sh r2pilot <ref> [only=mirror|second|own|both|insert|multi|late|fixed|account|faults|pull|after]
# By default the first ten, in turn. `pull` takes the disk out in the middle of a copy and is meant
# to be followed by a restart of the host; `after`, run after the restart, continues from there.
set -u
ONLY="${1:-${SUITE_ONLY:-}}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
D=/root/r2; PASS=0; FAIL=0
ok()  { echo "PASS $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; shift; printf '%s\n' "$@" | sed 's/^/     /' | head -25; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want: $2" "got:  $3"; fi; }
want() { [ -z "$ONLY" ] || [ "$ONLY" = "$1" ]; }
case "$ONLY" in ""|mirror|second|own|both|insert|multi|late|fixed|account|faults|pull|after) ;; *) echo "no such section: $ONLY"; exit 2 ;; esac
[ "$(id -u)" = 0 ] && [ -f "$D/a" ] && [ -f "$D/b" ] && zfs list r2src >/dev/null 2>&1 \
    || { echo "SKIP: no r2src pool or no disks in $D -- nothing was tested"; exit 3; }
zpool list r2usb >/dev/null 2>&1 && { echo "refusing: r2usb is imported"; exit 2; }
for x in a b; do [ -f "$D/$x.0" ] || cp --sparse=always "$D/$x" "$D/$x.0"; done

case "$ONLY" in
    pull|after) W="$D/w"; [ "$ONLY" = after ] || rm -rf "$W"; mkdir -p "$W" ;;     # survives the restart between them
    *) W="$(mktemp -d /tmp/r2pilot.XXXXXX)" ;;
esac
mkdir -p "$W/path" "$W/state" "$W/progress"
trap 'unplug; if [ "$FAIL" -ne 0 ] || [ "$W" = "$D/w" ]; then echo "kept: $W"; else rm -rf "$W"; fi' EXIT
export MEDIA_STATE_DIR="$W/state" ZFS_PROGRESS_DIR="$W/progress" LOCKDIR="$W" SCHEDULE_CONF_GLOB="$W/jobs.*.conf"
export REPO_DIR="$REPO" CRON_LOG="$W/cron.log" NOTIFY_SCRIPT="$W/alarm" WARN_SCRIPT="$W/alarm" ZFS_JOB_PROPAGATE_RC=1
export GEN_CRON_LOCKFILE="$W/gc.lock"
cat > "$W/path/crontab" <<E2
#!/bin/bash
if [ "\${1:-}" = -u ]; then [ "\$2" = root ] || { echo "no crontab for \$2" >&2; exit 1; }; shift 2; fi
case "\${1:-}" in -l) [ -f "$W/tab" ] || { echo "no crontab for root" >&2; exit 1; }; cat "$W/tab" ;; -) cat > "$W/tab" ;; *) cat "\$1" > "$W/tab" ;; esac
E2
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alarms"\n' "$W" > "$W/alarm"
chmod 755 "$W/path/crontab" "$W/alarm"; export PATH="$W/path:$PATH"
C="$W/jobs.lab.conf"; : > "$W/alarms"
zbk() { bash "$REPO/zfs-backup.sh" "$@" 2>&1; }

# ---- disks -------------------------------------------------------------------------------------
LOOP=""; FIX=""     # FIX: the dataset the copy lives under when the target stays in the server
plug()   { [ -z "$FIX" ] || return 0; LOOP=$(losetup -f --show "$D/$1") || { echo "losetup failed"; exit 2; }; udevadm settle; }
unplug() { [ -z "$LOOP" ] || { losetup -d "$LOOP"; udevadm settle; LOOP=""; }; }
fresh() {   # both disks as prepared, with the base dataset a replica must find
    local x; [ -z "$FIX" ] || return 0; unplug
    for x in a b; do
        cp --sparse=always "$D/$x.0" "$D/$x"; plug "$x"
        bash "$REPO/zfs-media-gate.sh" attach r2usb look --dataset r2usb > "$W/look.out" 2>&1
        zfs create r2usb/rnew || { cat "$W/look.out"; exit 2; }
        bash "$REPO/zfs-media-gate.sh" detach r2usb look --engine-rc 1 >> "$W/look.out" 2>&1
        unplug
    done
}

# ---- sources -----------------------------------------------------------------------------------
N=0; S2=""; TURN=0; HOW=""; MULTI=0
# S, and with MULTI=1 a second source S2 beside it; each has a child.
source_new() {
    local d; N=$((N+1)); S="r2src/s$$_$N"; S2=""; [ "${MULTI:-0}" = 0 ] || S2="${S}x"
    for d in "$S" $S2; do zfs create "$d" && { [ "$T" = late ] || zfs create "$d/kid"; } || exit 2; grant "$d"; done
}
data() { dd if=/dev/urandom of="/$1/$2" bs=1M count="$3" status=none || exit 2; }     # <dataset> <file> <MB>
snap() { local n d; for n in "$@"; do for d in "$S" $S2; do data "$d" "f$RANDOM" 1; data "$d/kid" f 2; zfs snapshot -r "$d@$n" || exit 2; done; sleep 1.1; done; }
drop() { local d; for d in "$S" $S2; do bash "$REPO/delsnaps.sh" -R "$d" "$1" "-M$2" > "$W/drop.out" 2>&1 || bad "the source's own prune ($1)" "$(cat "$W/drop.out")"; done; }

# ---- replicas ----------------------------------------------------------------------------------
section() { printf '\n[replica:%s]\n\tsource = %s\n\tdst = %s/r%s\n\tschedule = 30 2 * * *\n\tpassive = yes\n\trecursive = yes\n%b%b' "$1" "$S${S2:+,$S2}" "${FIX:-r2usb}" "$1" "$([ -n "$FIX" ] || printf '\tmedia = removable\n\tmedia_guids = %s\\n' "$GA,$GB")" "$2"; }
setup() {   # <options of the replica>
    source_new; fresh; rm -f "$W/tab" "$W"/held.*; : > "$W/hist"; rm -rf "$W/state"; mkdir "$W/state"
    { printf '[defaults]\n\thost_label = lab\n'; section new "$1"; } > "$C"
    o=$(bash "$REPO/gen-cron.sh" -c "$C" --install --replicas-locked 2>&1) || { bad "setup: install" "$o"; return 1; }
    # The command an operator uses makes the lock files, as root; the account only opens them.
    [ -z "$AS" ] || o=$(zbk add-replica new --notify=y --install --yes) || { bad "$T: the edit as root" "$(tail -12 <<< "$o")"; return 1; }
    grep -qF "run-replicas --name=new --inner" "$W/tab" || { bad "$T: the crontab does not run 'new'" "$(cat "$W/tab")"; return 1; }
}
# Found by the command, not by the label: an edit with --notify changes the label.
line() { grep -v "^#on-insert" "$W/tab" | grep -F "run-replicas --name=$1 --inner" | sed -E 's/^([^ ]+ ){5}//; s/\\%/%/g'; }
# AS: the account that runs the job. The locks stay in root's directory, as on a host.
AS=""
grant() { [ -z "$AS" ] || zfs allow -u "$AS" "$(sed -n 's/^ZFS_PERMS="\(.*\)"$/\1/p' "$REPO/deploy.sh")" "$1" || exit 2; }
as() { if [ -n "$AS" ]; then chown -R "$AS" "$W"; chown -R root "$W/state"; chmod 755 "$W/state"; runuser -u "$AS" -- "$@"; else "$@"; fi; }
run() { : > "$W/alarms"; : > "$W/cron.log"; as /bin/sh -c "$(line "$1")" >> "$W/run.out" 2>&1; RC=$?; }
# The disk is put in: the command of the udev rule (install-media-trigger), started by systemd as
# there. A loop device gives no "add" event, so the rule itself is not what is tested.
inserted() {   # -> RC, and RN: how the job of the replica ended
    : > "$W/alarms"; : > "$W/cron.log"; local v e=()
    for v in MEDIA_STATE_DIR ZFS_PROGRESS_DIR LOCKDIR SCHEDULE_CONF_GLOB REPO_DIR CRON_LOG NOTIFY_SCRIPT WARN_SCRIPT GEN_CRON_LOCKFILE PATH; do e+=("--setenv=$v=${!v}"); done
    systemd-run --quiet --wait --pipe --collect --unit="r2pilot-insert-$$" --setenv=HOME=/root --setenv=REPLICA_INSERT_WAIT="${WAIT:-1}" "${e[@]}" \
        "$REPO/zfs-backup.sh" run-replicas --on-insert --device="${LOOP#/dev/}" --config="$C" > "$W/ins.out" 2>&1; RC=$?
    RN=$(ended new)
}
ended() { sed -n "s/.*ZFS-JOB END lab replica copy ($1) rc=//p" "$W/cron.log" | paste -sd, -; }   # one number: it ran once
# What a copy holds: read with the gate, which attaches the disk and puts it away again.
look() {   # -> $W/see.new: dataset, snapshot, guid; $W/ds.new: guid of each dataset
    local d="${FIX:-r2usb}"; rm -f "$W"/see.* "$W"/ds.*; [ -n "$FIX" ] || bash "$REPO/zfs-media-gate.sh" attach r2usb look --dataset r2usb > "$W/look.out" 2>&1
    [ -n "$FIX" ] || zpool list r2usb >/dev/null 2>&1 || { bad "$T: the disk cannot be read" "$(cat "$W/look.out")"; return 1; }
    zfs list -H -r -t snapshot -o name,guid "$d/rnew" 2>/dev/null | sed "s,^$d/rnew/,," | LC_ALL=C sort > "$W/see.new"
    zfs list -H -r -t filesystem,volume -o name,guid "$d/rnew" 2>/dev/null | sed "s,^$d/rnew,," > "$W/ds.new"
    [ -z "$FIX" ] || return 0
    bash "$REPO/zfs-media-gate.sh" detach r2usb look --engine-rc 1 >> "$W/look.out" 2>&1
    ! zpool list r2usb >/dev/null 2>&1 || bad "$T: the disk was not put away" "$(tail -3 "$W/look.out")"
}
names() { sed -n "s,^$S@\([^	]*\).*,\1,p" "$W/see.$1" | tr '\n' ' '; }
# The snapshots of the source that the replica takes, read with ZFS: name, guid. The late type
# leaves __replicate_ out by its flags, as mirrors() does.
left_out() { if [ "$T" = late ]; then echo '@__replicate_'; else echo '^$'; fi; }
srcs() { zfs list -H -r -t snapshot -o name,guid "$S" $S2 | grep -v "$(left_out)" | LC_ALL=C sort; }
# How many snapshots of each family each dataset has in <file>, counted up to <cap>. prev_ and other
# prefixes are not counted.
families() { awk -F'\t' -v cap="$2" '{ split($1, a, "@"); if (match(a[2], /^automated_(daily|weekly)_/)) n[a[1] " " substr(a[2], 1, RLENGTH)]++ } END { for (k in n) print k, (n[k] > cap ? cap : n[k]) }' "$1" | LC_ALL=C sort; }
# The disk against the source and against what this disk has held before (#disk: a or b).
oracle() {   # <disk> <what>
    local d n c=0 lost="" t="$T: $2, disk $1"
    eq "$t: nothing on the disk that the source never had" "" "$(LC_ALL=C comm -23 "$W/see.new" "$W/hist")"
    for d in $(zfs list -H -r -t filesystem,volume -o name "$S" $S2); do
        n=$(zfs list -H -d 1 -t snapshot -o name,guid -s createtxg "$d" | grep -v "$(left_out)" | tail -1)
        [ -n "$n" ] || continue
        c=$((c+1)); grep -qxF "$n" "$W/see.new" || lost="$lost$n"$'\n'
    done
    if [ "$c" -gt 0 ] && [ -z "$lost" ]; then ok "$t: the newest snapshot of every source dataset is there, by GUID ($(names new))"
    else bad "$t: a newest snapshot is not on the disk ($c datasets looked at)" "$lost" "$(cat "$W/see.new")"; fi
    case "$T" in
        mirror|second|insert) eq "$t: nothing on the disk that is gone from the source" "" "$(LC_ALL=C comm -23 "$W/see.new" "$W/src.now")" ;;
        own|both|multi|fixed|account)
            touch "$W/held.$1"; LC_ALL=C sort -u -o "$W/held.$1" "$W/held.$1" "$W/see.new"
            eq "$t: the vacuum leaves two of each family, or all the disk ever had" "$(families "$W/held.$1" 2)" "$(families "$W/see.new" 999999)" ;;
    esac
}
# One turn: the disk goes in, the replica runs, it comes out; the copy is checked.
turn() {   # <disk> <what> [insert]
    local rn how="${3:-}" log=/dev/null; TURN=$((TURN+1)); plug "$1"
    case "${HOW:-}" in insert) how=insert ;; mixed) [ $((TURN % 2)) = 0 ] || how=insert ;; esac
    srcs > "$W/src.now"; LC_ALL=C sort -u -o "$W/hist" "$W/hist" "$W/src.now"
    if [ "$how" = insert ]; then inserted; eq "$T: $2, disk $1: started by the insertion" 0 "$RC"; rn=$RN; log="$W/ins.out"
    else run new; rn=$RC; fi
    eq "$T: $2, disk $1: the run ends well" 0 "$rn"
    [ "$rn" = 0 ] || bad "$T: log" "$(tail -12 "$log")" "$(tail -12 "$W/cron.log")"
    look; unplug
    oracle "$1" "$2"
    if [ -f "$W/keep.$1" ]; then
        if cmp -s "$W/keep.$1" "$W/ds.new"; then ok "$T: $2, disk $1: increments (the datasets of the copy are the same ones)"
        else bad "$T: $2, disk $1: a copy was made anew" "$(diff "$W/keep.$1" "$W/ds.new")"; fi
    fi
    cp "$W/ds.new" "$W/keep.$1"
}
guid_of() { plug "$1"; G=$(blkid -p -o value -s UUID "$LOOP"); unplug; }
guid_of a; GA="$G"; guid_of b; GB="$G"
[ -n "$GA" ] && [ -n "$GB" ] && [ "$GA" != "$GB" ] || { echo "refusing: the disks have no two GUIDs ($GA, $GB)"; exit 2; }

rotation() {   # <type> <options> <what the first copy holds>
    T="$1"; rm -f "$W"/keep.*; TURN=0; setup "$2" || return
    snap automated_weekly_1 automated_weekly_2 automated_daily_1 automated_weekly_3
    turn a "first copy"; eq "$T: the first copy holds" "$3" "$(names new)"
    snap automated_daily_2; turn b "first copy"
    snap automated_daily_3 automated_daily_4; drop automated_weekly 1; turn a "second turn"
    # The disk's base is gone from the source: only its bookmark is left.
    snap automated_daily_5 automated_daily_6; drop automated_daily 1; turn b "back, its base snapshot deleted"
    snap automated_daily_7; turn a "third turn"
    snap automated_daily_8; turn b "third turn"
    snap automated_daily_9; turn a "fourth turn"
}
if want mirror; then rotation mirror "" "automated_weekly_3 "; fi
if want second; then rotation second "\tfirst_copy = second-oldest\n" "automated_daily_1 automated_weekly_2 automated_weekly_3 "; fi
if want own; then rotation own "\tvacuum = automated_daily:2 automated_weekly:2\n" "automated_weekly_3 "; fi
if want both; then rotation both "\tfirst_copy = second-oldest\n\tvacuum = automated_daily:2 automated_weekly:2\n" "automated_daily_1 automated_weekly_2 automated_weekly_3 "; fi

# The disk is put in and the copy starts by itself (on_insert = yes, beside the schedule).
if want insert; then
HOW=insert; rotation insert "\tfirst_copy = second-oldest\n\ton_insert = yes\n" "automated_daily_1 automated_weekly_2 automated_weekly_3 "; HOW=""
T=collide; MULTI=0; setup "\ton_insert = yes\n" || { echo; echo "$PASS passed, $FAIL failed"; exit 1; }
snap automated_daily_1; plug a; inserted; eq "$T: the first copy" "0 0" "$RC $RN"; look; unplug; cp "$W/see.new" "$W/good"
# Out again before anything touched it.
plug a; d="$LOOP"; ( WAIT=4; inserted; echo "$RC:$RN:$(wc -l < "$W/alarms")" > "$W/rc" ) & p=$!
sleep 1.5; unplug; wait $p; eq "$T: taken out again at once: nothing runs, no alarm" "0::0" "$(cat "$W/rc")"
# Inserted at the minute of the schedule: both starts at once.
data "$S" big 60; snap automated_daily_2; plug a; s=$(line new)
( WAIT=0; inserted; echo "$RC $RN" > "$W/rc" ) & p=$!
for _ in $(seq 400); do grep -q 'ZFS-JOB BEGIN' "$W/cron.log" && break; sleep 0.02; done
/bin/sh -c "$s" > "$W/run.out" 2>&1; r2=$?; wait $p
echo "NOTE $T: the insertion ended with (run, jobs) $(cat "$W/rc"), the scheduled one with $r2; alarms: $(wc -l < "$W/alarms")"
if [[ "$(cat "$W/rc") $r2" == *75* ]]; then ok "$T: ...they met: one of the two starts was skipped (75)"; else bad "$T: the two starts did not meet, nothing was shown" "$(cat "$W/rc") $r2" "$(tail -20 "$W/cron.log")"; fi
if grep -q 'ZFS-JOB END .* rc=0' "$W/cron.log"; then ok "$T: the schedule and the insertion at once: a run copied"; else bad "$T: no run copied" "$(tail -20 "$W/cron.log")"; fi
if ! zpool list r2usb >/dev/null 2>&1; then ok "$T: ...the disk is put away"; else bad "$T: r2usb is still imported" "$(tail -20 "$W/cron.log")"; fi
look; eq "$T: ...every earlier snapshot is on the disk" "" "$(LC_ALL=C comm -23 "$W/good" "$W/see.new")"
eq "$T: ...the new snapshot is there, by GUID, parent and child" "$(zfs list -H -r -t snapshot -o guid "$S" | sort)" "$(cut -f2 "$W/see.new" | sort)"; unplug
# A ZFS disk that is not on the replica's list.
sed -i "s/media_guids = .*/media_guids = $GA/" "$C"; plug b; inserted
eq "$T: another ZFS disk inserted: nothing runs, no alarm" "0::0" "$RC:$RN:$(wc -l < "$W/alarms")"
if grep -q "not a disk of replica" "$W/ins.out"; then ok "$T: ...and the log says why"; else bad "$T: the log is silent" "$(cat "$W/ins.out")"; fi
unplug
fi

# Two sources, each with a child; every other turn is started by the insertion.
if want multi; then
MULTI=1; HOW=mixed; rotation multi "\tvacuum = automated_daily:2 automated_weekly:2\n\ton_insert = yes\n" "automated_weekly_3 "; HOW=""
eq "$T: both sources and their children are on the disk" "$S $S/kid $S2 $S2/kid" "$(sed 's/@.*//' "$W/see.new" | LC_ALL=C sort -u | paste -sd' ')"
# One source cannot be read: the others are copied, and the run says that it failed.
s2="$S2"; S0=$(stat -c %y "$W/state/new.current"); zfs rename "$s2" "$s2.away" || exit 2; S2=""; snap automated_daily_10; plug b; inserted
eq "$T: a source is missing: the run fails and alarms" "yes yes" "$([ "${RN:-0}" != 0 ] && echo yes) $([ -s "$W/alarms" ] && echo yes)"
echo "NOTE $T: a source is missing: rc $RN; $(head -1 "$W/alarms" | cut -c1-140)"
eq "$T: ...the disk does not count as fresh" "$S0" "$(stat -c %y "$W/state/new.current")"
if ! zpool list r2usb >/dev/null 2>&1; then ok "$T: ...and is put away"; else bad "$T: r2usb is still imported"; fi
look
if grep -q "^$S@automated_daily_10	" "$W/see.new"; then ok "$T: ...the other source was copied"; else bad "$T: the other source was not copied" "$(tail -15 "$W/cron.log")"; fi
if grep -q "^$s2@" "$W/see.new"; then ok "$T: ...the copy of the missing one is kept"; else bad "$T: the copy of the missing source is gone" "$(cat "$W/see.new")"; fi
unplug
zfs rename "$s2.away" "$s2" || exit 2; S2="$s2"; rm -f "$W/keep.b"; snap automated_daily_11; turn b "the missing source is back" insert
MULTI=0
fi

# A disk that stayed away far longer than its turn (#M3). The source is itself a copy, received the way
# Proxmox storage replication does it (ZFSPoolPlugin volume_export / volume_import: send -RpvU, recv -F),
# so a snapshot deleted at the origin goes from the source with the next replication.
# Time is not what breaks a chain, deleted snapshots and bookmarks are: they are deleted here at once.
if want late; then
T=late; TURN=0; LAST=""; rm -f "$W"/keep.*
OPT="\tflags = -E __replicate_ -E vzdump -E __migration__\n"; setup "$OPT" || { echo; echo "$PASS passed, $FAIL failed"; exit 1; }
O="$S.origin"; zfs create "$O" && zfs create "$O/fs" && zfs create -s -V 64M "$O/vol" || exit 2; udevadm settle
osnap() { local n; for n in "$@"; do data "$O/fs" f 2; dd if=/dev/urandom of="/dev/zvol/$O/vol" bs=1M count=2 conv=notrunc,fsync status=none || exit 2; zfs snapshot "$O/fs@$n" "$O/vol@$n" || exit 2; sleep 1.1; done; }
# Unlike Proxmox, the earlier __replicate_ snapshots stay; the replica leaves them out by its flags.
pvesr() {
    local v n; R=$((${R:-0}+1)); n="__replicate_100-0_$(date +%s)$R""__"
    for v in fs vol; do
        zfs snapshot "$O/$v@$n" || exit 2
        zfs send -RpU ${LAST:+-I "$LAST"} -- "$O/$v@$n" | zfs recv -F -x encryption -- "$S/$v" || { bad "$T: the emulated replication"; exit 2; }
    done; LAST="$n"; udevadm settle
}
odrop() { bash "$REPO/delsnaps.sh" -R "$O" "$1" "-M$2" > "$W/drop.out" 2>&1 || bad "$T: the origin's prune ($1)" "$(cat "$W/drop.out")"; }
marks() { zfs list -H -r -t bookmark -o name "$S" | grep -c "#$1"; }
# One turn of the other disk: new snapshots, the origin keeps one of each kind, replication, and every
# bookmark that the clean-up would once remove goes now.
passes() { osnap "automated_weekly_$1" "automated_daily_$1"; odrop automated_weekly 1; odrop automated_daily 1; pvesr
           turn "$2" "turn $1, the other disk away"; bash "$REPO/delsnaps.sh" -B -R "$S" tgt- -h0 > "$W/b.out" 2>&1 || bad "$T: the bookmark clean-up" "$(tail -5 "$W/b.out")"; }
# A mirror: the disk holds the snapshots of the source, no more and no less.
mirrors() { eq "$T: $1: the disk holds exactly the snapshots of the source" "$(zfs list -H -r -t snapshot -o name,guid "$S" | grep -v "@__replicate_" | cut -f2 | sort)" "$(cut -f2 "$W/see.new" | sort)"; }
shared() { zfs list -H -r -t snapshot -o guid "$S" | sort > "$W/s.guids"; cut -f2 "$W/on.$1" | sort | comm -12 - "$W/s.guids" | wc -l; }
osnap automated_weekly_1 automated_daily_1; pvesr; turn a "first copy"; cp "$W/see.new" "$W/on.a"
osnap automated_daily_2; pvesr; turn b "first copy"
for i in 3 4 5; do passes $i b; done; cp "$W/see.new" "$W/on.b"; cp "$W/ds.new" "$W/b.new"
eq "$T: disk a and the source share no snapshot any more" 0 "$(shared a)"; echo "NOTE $T: anchors on the source: med- $(marks med-), tgt- $(marks tgt-)"
osnap automated_daily_7; pvesr; turn a "back after three turns away"
mirrors "back after three turns away"
# The same for b, and then a clean-up aimed at the disks' anchors: it leaves them.
passes 8 a; eq "$T: disk b and the source share no snapshot any more" 0 "$(shared b)"
m0=$(marks med-); bash "$REPO/delsnaps.sh" -B -R "$S" med- -h0 > "$W/b.out" 2>&1
eq "$T: a clean-up aimed at med- leaves the anchors" "$m0" "$(marks med-)"
plug b
run new; echo "NOTE $T: disk b after it: rc $RC; $(head -1 "$W/alarms" | cut -c1-200)"; grep -a -i 'common\|full copy\|lineage' "$W/cron.log" | head -3 | cut -c1-260 | sed 's/^/     /'
if [ "$RC" = 0 ] || [ -s "$W/alarms" ]; then ok "$T: disk b after it: copied, or an alarm"; else bad "$T: disk b after it: rc $RC in silence" "$(tail -8 "$W/cron.log")"; fi
look; unplug; mirrors "disk b after it"
if cmp -s "$W/b.new" "$W/ds.new"; then ok "$T: the replica kept its anchor and went on with an increment"; else bad "$T: the replica made the copy anew" "$(diff "$W/b.new" "$W/ds.new")"; fi
fi

# A target that stays in the server (media = fixed, the default): no gate, no disk to put in. The
# same turns, on datasets of the source pool; the return and a second run at the same time too.
if want fixed; then
FIX="r2src/f$$"; zfs create "$FIX" && zfs create "$FIX/rnew" || exit 2
rotation fixed "\tfirst_copy = second-oldest\n\tvacuum = automated_daily:2 automated_weekly:2\n" "automated_daily_1 automated_weekly_2 automated_weekly_3 "
# An edit straight after a run: the lock of the run that has just ended is waited for.
run new; o=$(zbk add-replica new --notify=x --install --yes); rc=$?
eq "$T: an edit straight after a run" 0 "$rc"; [ "$rc" = 0 ] || bad "$T: the edit's output" "$(tail -12 <<< "$o")"
eq "$T: parent and child are in the copy" "$S $S/kid" "$(sed 's/@.*//' "$W/see.new" | LC_ALL=C sort -u | paste -sd' ')"
# Two runs of the one replica at once: a fixed target has no gate, the module's own lock decides.
data "$S" big 60; snap automated_daily_20; s=$(line new); : > "$W/alarms"; : > "$W/cron.log"
( /bin/sh -c "$s" > "$W/run.1" 2>&1; echo $? > "$W/rc" ) & p=$!
for _ in $(seq 400); do grep -q 'ZFS-JOB BEGIN' "$W/cron.log" && break; sleep 0.02; done
/bin/sh -c "$s" > "$W/run.2" 2>&1; r2=$?; wait $p
echo "NOTE $T: two runs at once ended with $(cat "$W/rc") and $r2; alarms: $(wc -l < "$W/alarms")"
if [[ "$(cat "$W/rc") $r2" == *75* ]]; then ok "$T: ...they met: one of the two starts was skipped (75)"; else bad "$T: the two starts did not meet, nothing was shown" "$(cat "$W/rc") $r2" "$(tail -20 "$W/cron.log")"; fi
if grep -q 'ZFS-JOB END .* rc=0' "$W/cron.log"; then ok "$T: two runs at once: one copied"; else bad "$T: no run copied" "$(tail -20 "$W/cron.log")"; fi
look; eq "$T: ...the new snapshot is in the copy, once" "1" "$(grep -c "^$S@automated_daily_20	" "$W/see.new")"
# The source goes away: the run fails and alarms, the copy stays.
cp "$W/see.new" "$W/good"; zfs rename "$S" "$S.away" || exit 2; run new; r=$RC; zfs rename "$S.away" "$S" || exit 2
eq "$T: the source is missing: the run fails and alarms" "yes yes" "$([ "$r" != 0 ] && echo yes) $([ -s "$W/alarms" ] && echo yes)"
look; eq "$T: ...and the copy is as it was" "" "$(diff "$W/good" "$W/see.new")"
FIX=""
fi

# The job on the delegated account, with the rights deploy.sh gives and no others.
if want account; then
AS=zfsbackup; id "$AS" >/dev/null || exit 2
FIX="r2src/f$$a"; zfs create "$FIX" && zfs create "$FIX/rnew" || exit 2; grant "$FIX"
rotation account "\tfirst_copy = second-oldest\n\tvacuum = automated_daily:2 automated_weekly:2\n" "automated_daily_1 automated_weekly_2 automated_weekly_3 "
eq "$T: parent and child are in the copy" "$S $S/kid" "$(sed 's/@.*//' "$W/see.new" | LC_ALL=C sort -u | paste -sd' ')"
# Only root can attach a pool: a removable disk on the account must fail aloud, not pass as absent.
FIX=""; T="account, removable"; setup "" && { snap automated_daily_1; plug a; run new; unplug
eq "$T: the run fails and alarms" "yes yes" "$([ "$RC" != 0 ] && echo yes) $([ -s "$W/alarms" ] && echo yes)"; echo "NOTE $T: rc $RC"; tail -5 "$W/cron.log"; }
AS=""
fi

if want faults; then
T=faults; rm -f "$W"/keep.*; setup "\tvacuum = automated_daily:4\n" || { echo; echo "$PASS passed, $FAIL failed"; exit 1; }
# When the disk was last proved current: what the "getting stale" alarm counts from. (<label>.synced
# is a point of the source, read only by a skip, and a passive replica never skips.)
current() { stat -c %y "$W/state/new.current" 2>/dev/null; }
frun() { S0=$(current); run new; }
intact() {
    local lost; look || return; lost=$(LC_ALL=C comm -23 "$W/good" "$W/see.new")
    if [ -z "$lost" ]; then ok "$T: $1: every earlier snapshot is on the disk"; else bad "$T: $1: snapshots lost" "$lost"; fi
}
alarmed() {
    if [ "$RC" -ne 0 ] && [ -s "$W/alarms" ]; then ok "$T: $1: the run fails and alarms (rc $RC: $(head -1 "$W/alarms" | cut -c1-140))"
    else bad "$T: $1: rc $RC" "alarms: $(cat "$W/alarms")" "$(tail -8 "$W/cron.log")"; fi
    eq "$T: $1: the disk does not count as fresh" "$S0" "$(current)"
}
has() { if grep -q "^$S@$2	" "$W/see.new"; then ok "$T: $1"; else bad "$T: $1: no $2" "$(cat "$W/see.new")"; fi; }

snap automated_daily_1; plug a; frun; eq "$T: the first copy" 0 "$RC"; look; unplug; cp "$W/see.new" "$W/good"; has "...it is there" automated_daily_1
# The wrong disk: the right name, not on the list.
zbk add-replica new --replace --source="$S" --dst=r2usb/rnew --schedule='30 2 * * *' --passive --removable --media-guid="$GA" --vacuum='automated_daily:4' --install --yes > "$W/o" 2>&1 || bad "$T: a list of one disk" "$(tail -5 "$W/o")"
eq "$T: the list has one disk" "$GA" "$(awk '$1=="media_guids"{print $3}' "$C")"
plug b; frun; alarmed "a disk that is not on the list"; look; unplug; eq "$T: ...nothing was written on it" "" "$(cat "$W/see.new")"
frun; eq "$T: no disk: a quiet skip" "0 0" "$RC $(wc -l < "$W/alarms")"
# The config cannot be read as a config.
cp "$C" "$W/c.keep"; printf '\n[replica:broken]\n\tcolour = red\n' >> "$C"; plug a; frun; alarmed "a config that cannot be read"; cp "$W/c.keep" "$C"; intact "...then"; unplug
# The config changes, by a plain editor, while the disk is being attached.
snap automated_daily_2; plug a; ( /bin/sh -c "$(line new)" > "$W/run.out" 2>&1; echo $? > "$W/rc" ) & p=$!
for _ in $(seq 600); do zpool list r2usb >/dev/null 2>&1 && break; sleep 0.05; done; sed -i 's/automated_daily:4/automated_daily:3/' "$C"; wait $p
rc=$(cat "$W/rc")
case "$rc" in
    75) ok "$T: the config changed during the start: nothing copied, rc 75" ;;
    0)  echo "NOTE $T: the edit came after the second reading of the config; not shown here" ;;
    *)  bad "$T: config changed during the start: rc $rc" "$(tail -8 "$W/cron.log")" ;;
esac
cp "$W/c.keep" "$C"; intact "a config changed during the start"; unplug
# The collector dies in the middle of a copy: every process of the run is killed.
data "$S" big 350; zfs snapshot -r "$S@automated_daily_3"; plug a; S0=$(current)
setsid /bin/sh -c "$(line new)" > "$W/run.out" 2>&1 & p=$!
for _ in $(seq 600); do pgrep -f "zfs (recv|receive).* r2usb/rnew" >/dev/null && break; sleep 0.05; done; sleep 0.5
o=$(zbk add-replica new --notify=x --install --yes); rc=$?
if [ "$rc" -ne 0 ] && [[ "$o" == *"is running now"* ]]; then ok "$T: no edit while it copies"; else bad "$T: an edit while it copies: rc $rc" "$(tail -5 <<< "$o")"; fi
{ pkill -KILL -s "$p"; wait $p; } 2>/dev/null
# A receive that was killed ends only when the kernel has finished with it; it holds the run's lock.
t0=$(date +%s%N); left=""
for _ in $(seq 300); do
    l=$(pgrep -a -f "r2usb/rnew|--name=new" | cut -c1-120); [ -n "$l" ] || break
    left="$l"; sleep 0.1
done
echo "NOTE $T: after the kill processes stayed $(( ($(date +%s%N) - t0) / 1000000 )) ms: ${left:-none}"
eq "$T: nothing of the killed run is left" "" "$l"
eq "$T: killed in the middle: the disk does not count as fresh" "$S0" "$(current)"
zfs snapshot -r "$S@automated_daily_4"     # taken after the interruption
frun; eq "$T: ...the next run completes the copy" 0 "$RC"; [ "$RC" = 0 ] || bad "$T: log" "$(tail -15 "$W/cron.log")"
if ! zpool list r2usb >/dev/null 2>&1; then ok "$T: ...and the disk is put away"; else bad "$T: r2usb is still imported"; fi
intact "...killed"; has "...the interrupted snapshot is there" automated_daily_3
grep -q "^$S@automated_daily_4	" "$W/see.new" || echo "NOTE $T: known: the run that completes an interrupted copy leaves the newer snapshot to the next run"
frun; eq "$T: ...the run after it" 0 "$RC"; look; has "...has the newer snapshot too" automated_daily_4; unplug
# A full disk: 1 GB, and more than that to copy.
cp "$W/see.new" "$W/good"; data "$S" big2 900; zfs snapshot -r "$S@automated_daily_5"
plug a; frun; alarmed "a full disk"; intact "a full disk"; unplug
fi

if [ "$ONLY" = pull ]; then
T=pull; setup "" || { echo; echo "$PASS passed, $FAIL failed"; exit 1; }
snap automated_daily_1; plug a; run new; eq "$T: the first copy" 0 "$RC"; look; unplug; cp "$W/see.new" "$W/good"
data "$S" big 350; zfs snapshot -r "$S@automated_daily_2"
# The disk behind a device-mapper name, so that it can fail as a pulled one does.
plug a; sz=$(blockdev --getsz "$LOOP"); dmsetup create r2pull --table "0 $sz linear $LOOP 0" || exit 2; udevadm settle
stat -c %y "$W/state/new.current" > "$W/fresh"; : > "$W/alarms"; : > "$W/cron.log"; rm -f "$W/rc"
( /bin/sh -c "$(line new)" > "$W/run.out" 2>&1; echo $? > "$W/rc" ) &
for _ in $(seq 600); do pgrep -f "zfs (recv|receive).* r2usb/rnew" >/dev/null && break; sleep 0.05; done; sleep 0.5
echo "NOTE $T: the pool is on $(zpool status -LP r2usb | awk '$1 ~ "^/dev/" {print $1}')"
dmsetup wipe_table --force --noflush r2pull; t0=$(date +%s)
for _ in $(seq 20); do [ -s "$W/rc" ] && break; sleep 1; done
echo "NOTE $T: $(( $(date +%s) - t0 )) s after the pull the run is: $( [ -s "$W/rc" ] && echo "ended, rc $(cat "$W/rc")" || echo "still there: $(pgrep -a -f 'r2usb/rnew|--name=new|zpool export' | cut -c1-90)")"
# ZFS suspends the pool and the receive may hang until the restart, failmode=continue or not; then
# the freshness monitor has to say so (its thresholds, 1 h and 6 h, shortened here).
m=""; [ -s "$W/rc" ] || for _ in 1 2; do m=$(ZFS_STALL_WARN=15 ZFS_STALL_CRIT=9999 bash "$REPO/zfs-media-gate.sh" age r2usb new --warn 2d --crit 4d 2>&1); sleep 17; done
if [ -s "$W/rc" ] && [ "$(cat "$W/rc")" != 0 ] && [ -s "$W/alarms" ]; then ok "$T: the run ends and alarms ($(head -1 "$W/alarms" | cut -c1-140))"
elif [[ "$m" == *STALLED* ]]; then ok "$T: the run hangs in ZFS and the monitor says so ($(cut -c1-150 <<< "$m"))"
else bad "$T: no end and no alarm" "$m" "$(cat "$W/alarms")" "$(tail -8 "$W/cron.log")"; fi
eq "$T: the disk does not count as fresh" "$(cat "$W/fresh")" "$(stat -c %y "$W/state/new.current")"
echo "$S" > "$W/source"; LOOP=""     # the loop device stays until the restart
echo "NOTE $T: restart the host, then run only=after"
fi
if [ "$ONLY" = after ]; then
T=after; [ -s "$W/source" ] && ! zpool list r2usb >/dev/null 2>&1 || { echo "refusing: run only=pull and restart the host first"; exit 2; }
S=$(cat "$W/source"); plug a; run new; eq "$T: with the disk back after the restart, the run ends well" 0 "$RC"; [ "$RC" = 0 ] || bad "$T: log" "$(tail -15 "$W/cron.log")"
look; eq "$T: every earlier snapshot is on the disk" "" "$(LC_ALL=C comm -23 "$W/good" "$W/see.new")"
if grep -q "^$S@automated_daily_2	" "$W/see.new"; then ok "$T: the interrupted snapshot is there"; else bad "$T: the interrupted snapshot is missing" "$(cat "$W/see.new")"; fi
unplug
fi

echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
