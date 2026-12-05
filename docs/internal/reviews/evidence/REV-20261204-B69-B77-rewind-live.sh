#!/bin/bash
# B69/B77 real-ZFS proof (lab, disposable pool on /dev/shm). Drives the product's own
# restore_remote_rewind_plan + restore_remote_rewind (lifted from the tree in $TREE), over a
# real ssh to this host, against a real pool. Nothing outside pool $P is touched.
# Implementer live evidence for REV-20261204-B69 and -B77, run by hand on the lab host pve9
# only (root): bash docs/internal/reviews/evidence/REV-20261204-B69-B77-rewind-live.sh
# It adds a throwaway key (from="127.0.0.1") to /root/.ssh/authorized_keys and removes it on
# exit. Not a suite; never run in CI or on a production host.
set -u
TREE="${TREE:-$(cd "$(dirname "$0")/../../../.." && pwd)}"
P=b69lab; F=/dev/shm/b69lab.img
echo "== $(hostname) $(zfs version | head -1); tree $(git -C "$TREE" log --oneline -1)"
echo "zfs-restore.sh sha256: $(sha256sum "$TREE/zfs-restore.sh" | cut -c1-16)"
zpool destroy $P 2>/dev/null; rm -f $F
truncate -s 512M $F && zpool create -O mountpoint=none $P $F || exit 1
. "$TREE/test/harness.sh"
for f in restore_remote_rewind_plan restore_remote_rewind restore_copy_has; do
    eval "$(product_fn "$TREE/zfs-restore.sh" "$f")" || { echo "cannot lift $f"; exit 1; }
done
log() { shift; printf '   log: %s\n' "$*"; }
PEER=root@127.0.0.1
# this host's own key, read from its own file: strict checking stays on
KD=$(mktemp -d); printf '127.0.0.1 %s\n' "$(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)" > "$KD/kh"
# a throwaway key, accepted only from 127.0.0.1, removed on exit (lab only)
ssh-keygen -q -t ed25519 -N '' -C b69lab-tmp -f "$KD/id" || exit 1
AK=/root/.ssh/authorized_keys; cp -p "$AK" "$KD/ak.bak"
printf 'from="127.0.0.1" %s\n' "$(cat "$KD/id.pub")" >> "$AK"
cleanup() { grep -v 'b69lab-tmp' "$AK" > "$KD/ak.new" && cat "$KD/ak.new" > "$AK"; cmp -s "$AK" "$KD/ak.bak" && echo "== authorized_keys restored" || echo "== authorized_keys DIFFERS from backup $KD/ak.bak"; zpool destroy $P 2>/dev/null; rm -f $F; }
trap cleanup EXIT
SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$KD/kh" -o IdentitiesOnly=yes -i "$KD/id")
ssh -n "${SSH_OPTS[@]}" $PEER true || { echo "ssh to $PEER does not work -- stop"; exit 1; }
w() { dd if=/dev/urandom of="$1" bs=64k count=4 status=none; }
inv() { zfs list -H -p -t snapshot,bookmark -o name,createtxg,guid -r "$1" | sort; }
mnt() { zfs set mountpoint=/mnt/$1 $1; }

echo; echo "######## SCENARIO 1: valid older base p1; the target went on (same-second snapshot, bookmark, child newer, a child not in the copy)"
zfs create $P/t; mnt $P/t; zfs create $P/t/a; zfs create $P/t/b
w /mnt/$P/t/f0; zfs snapshot -r $P/t@p0; zfs bookmark $P/t@p0 $P/t#b0
w /mnt/$P/t/f1; w /mnt/$P/t/a/f1; zfs snapshot -r $P/t@p1; zfs snapshot $P/t@p1s
zfs send -R $P/t@p1 | zfs recv -u $P/c                       # the copy: t, a, b at p1 (same GUIDs)
zfs create $P/t/x; w /mnt/$P/t/x/fx; zfs snapshot $P/t/x@xs  # not in the copy, no p1
w /mnt/$P/t/f2; zfs snapshot $P/t@q1; zfs bookmark $P/t@q1 $P/t#bq; w /mnt/$P/t/f3; zfs snapshot $P/t@q2
w /mnt/$P/t/a/f2; zfs snapshot $P/t/a@q1
echo "creation p1 / p1s: $(zfs get -H -p -o value creation $P/t@p1) / $(zfs get -H -p -o value creation $P/t@p1s); createtxg p1 / p1s: $(zfs get -H -p -o value createtxg $P/t@p1) / $(zfs get -H -p -o value createtxg $P/t@p1s)"
echo "-- target before:"; inv $P/t | sed 's/^/   /'
before_x=$(inv $P/t/x); before_b=$(inv $P/t/b); xsum=$(sha256sum /mnt/$P/t/x/fx | cut -c1-16)
plan="$(restore_remote_rewind_plan $PEER $P/t $P/c p1 "")"; prc=$?
echo "-- plan rc=$prc:"; printf '%s\n' "$plan" | sed 's/^/   /'
list="$(printf '%s\n' "$plan" | awk -F'\t' '$1 == "ROLL" { print $2 }')"
loss="$(printf '%s\n' "$plan" | awk -F'\t' '$1 == "LOSS" { print $2 }' | sort)"
RESTORE_ROLLBACK_TO=p1; RESTORE_ONE_CHANGED=0; point=p1
pre="$(inv $P/t | cut -f1 | sort)"
[ "$prc" -eq 0 ] && restore_remote_rewind "$PEER:$P/t" $PEER $P/t $P/c "$list"; rrc=$?
post="$(inv $P/t | cut -f1 | sort)"
gone="$(comm -23 <(printf '%s\n' "$pre") <(printf '%s\n' "$post"))"
echo "-- rewind rc=$rrc; target after:"; inv $P/t | sed 's/^/   /'
echo "-- destroyed by the rollback:"; printf '   %s\n' $gone
echo "-- plan's loss set:";           printf '   %s\n' $loss
[ "$gone" = "$loss" ] && echo "RESULT 1a: destroyed == plan's loss set -- YES" || echo "RESULT 1a: destroyed == plan's loss set -- NO"
for o in $P/t@p0 $P/t#b0 $P/t@p1 $P/t/a@p1 $P/t/x@xs; do zfs list -H -t all "$o" >/dev/null 2>&1 && echo "   kept: $o" || echo "   MISSING: $o"; done
[ "$(inv $P/t/x)" = "$before_x" ] && [ "$(sha256sum /mnt/$P/t/x/fx | cut -c1-16)" = "$xsum" ] && echo "RESULT 1b: child x (not in the copy) untouched -- YES" || echo "RESULT 1b: child x untouched -- NO"
[ "$(inv $P/t/b)" = "$before_b" ] && echo "RESULT 1c: child b (at p1, nothing newer) unchanged -- YES" || echo "RESULT 1c: child b unchanged -- NO"
printf '%s\n' "$plan" | grep -q "^LOSS.$P/t/x" && echo "RESULT 1d: x in the loss set -- YES (wrong)" || echo "RESULT 1d: nothing of x in the loss set -- YES"

echo; echo "######## SCENARIO 2: child a's p1 on the target is ANOTHER snapshot than the copy's (other GUID)"
zfs destroy -r $P/t; zfs destroy -r $P/c
zfs create $P/t; mnt $P/t; zfs create $P/t/a; w /mnt/$P/t/f1; w /mnt/$P/t/a/f1
zfs snapshot -r $P/t@p1
zfs send -R $P/t@p1 | zfs recv -u $P/c
zfs destroy $P/t/a@p1; w /mnt/$P/t/a/f2; zfs snapshot $P/t/a@p1       # same name, new GUID
w /mnt/$P/t/a/f3; zfs snapshot $P/t/a@q1; w /mnt/$P/t/f2; zfs snapshot $P/t@q1
echo "guid a@p1 target / copy: $(zfs get -H -p -o value guid $P/t/a@p1) / $(zfs get -H -p -o value guid $P/c/a@p1)"
pre="$(inv $P/t)"
plan="$(restore_remote_rewind_plan $PEER $P/t $P/c p1 "")"; prc=$?
echo "-- plan rc=$prc:"; printf '%s\n' "$plan" | sed 's/^/   /'
# the caller's order (restore_one): the rewind runs only on rc 0
[ "$prc" -eq 0 ] && restore_remote_rewind "$PEER:$P/t" $PEER $P/t $P/c "$(printf '%s\n' "$plan" | awk -F'\t' '$1 == "ROLL" { print $2 }')"
[ "$prc" -eq 1 ] && printf '%s\n' "$plan" | grep -q "^REFUSE.*'$P/t/a@p1' on the target is not the copy's p1" && echo "RESULT 2a: refused, naming the divergent child -- YES" || echo "RESULT 2a: refused, naming the child -- NO"
[ "$(inv $P/t)" = "$pre" ] && echo "RESULT 2b: nothing rolled back (root included) -- YES" || echo "RESULT 2b: nothing rolled back -- NO"

rmdir /mnt/$P/t/a /mnt/$P/t/b /mnt/$P/t/x /mnt/$P/t /mnt/$P 2>/dev/null
echo "== pool destroyed"
