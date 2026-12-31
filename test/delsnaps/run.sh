#!/bin/bash
# Integration tests for delsnaps.sh, run against a REAL, throwaway ZFS pool
# backed by a sparse file.
#
# Why a real pool instead of a mocked `zfs` binary: the failure mode that
# actually costs data here is "delsnaps built a destroy command that removed
# more than it should have". A mock only proves the script called what the mock
# expected -- it re-asserts the implementation, not the outcome. Creating real
# snapshots and then checking WHICH ONES SURVIVED tests the thing we care about.
#
# Requires: root + zfs (so: run this on a PVE host, not the dev machine).
#
# SAFETY -- this suite never touches anything outside the pool it creates:
#   - the pool name carries this shell's PID and the run aborts if a pool by
#     that name somehow already exists;
#   - every delsnaps.sh invocation is scoped to "$POOL/...";
#   - STATS_LOG and LOCKDIR are redirected into a temp dir, so a test run leaves
#     production's /root/scripts/zfs-snapshot-stats.log and /var/run untouched;
#   - an EXIT trap destroys the pool and removes the backing file even if a
#     test fails midway.
#
# Usage: ./run.sh            (from anywhere; paths are resolved relative to it)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Defaults to the delsnaps.sh two levels up (the repo root). Override with
# DELSNAPS=/path/to/delsnaps.sh to test a copy staged somewhere else.
DELSNAPS="${DELSNAPS:-$(cd "$SCRIPT_DIR/../.." && pwd)/delsnaps.sh}"

[ -x "$DELSNAPS" ] || { echo "cannot find executable delsnaps.sh at $DELSNAPS" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo "must run as root (creates a zpool)" >&2; exit 1; }
command -v zpool >/dev/null || { echo "zpool not found -- run this on a host with ZFS" >&2; exit 1; }

POOL="delsnaptest$$"
TMPD="$(mktemp -d)"
IMG="$TMPD/pool.img"

zpool list -H -o name 2>/dev/null | grep -qx "$POOL" && {
    echo "refusing to run: a pool named '$POOL' already exists" >&2; exit 1; }

cleanup() {
    zpool destroy -f "$POOL" 2>/dev/null
    rm -rf "$TMPD"
}
trap cleanup EXIT

truncate -s 256M "$IMG"
# mountpoint=none: nothing from this pool ever appears in the filesystem tree,
# which keeps the test invisible to the host and lets clones be destroyed
# without an unmount step.
zpool create -f -m none "$POOL" "$IMG" || { echo "zpool create failed" >&2; exit 1; }

# delsnaps.sh writes stats and takes a flock; point both at the temp dir so a
# test run cannot pollute or block production.
export STATS_LOG="$TMPD/stats.log"
export LOCKDIR="$TMPD"
# Alerting must NEVER touch the host's real queue. Any script under test that
# hits a pool-health problem calls $NOTIFY_SCRIPT, which by default queues into
# /var/lib/zfs-snapshot-all/alert-queue.log -- and the 07:00 digest then mails
# it as if it were production. That happened for real on 2026-07-26: this
# suite's deliberately-broken-ssh cases made pool_health return UNKNOWN (an
# unreachable host genuinely IS unknown), and 12 such alerts reached the
# operator's inbox the next morning. Redirect both the queue and the notify
# script itself; env beats the config file since notify-fail v9.
export ZFS_ALERT_QUEUE="$TMPD/alert-queue.log"
export ZFS_ALERT_CONF="$TMPD/zfs-alert.conf"
cat > "$ZFS_ALERT_CONF" <<CONFEOF
ZFS_ALERT_MODE=daily
ZFS_WARN_MODE=daily
ZFS_ALERT_QUEUE=$TMPD/alert-queue.log
CONFEOF
export NOTIFY_SCRIPT="$TMPD/notify-fail-stub.sh"
printf '#!/bin/bash
printf "%%s\t%%s\n" "$1" "$2" >> "%s/alerts-seen.log"
' "$TMPD" > "$NOTIFY_SCRIPT"
chmod +x "$NOTIFY_SCRIPT"

PASS=0
FAIL=0

# --- helpers ----------------------------------------------------------------

# mkds <name...> -- create datasets under the test pool.
mkds() {
    local d
    for d in "$@"; do zfs create -p "$POOL/$d" || exit 1; done
}

# mksnaps <dataset> <snapname...> -- create snapshots in the given order.
#
# The 1s sleep is not padding: delsnaps.sh orders candidates with
# `zfs list -s creation`, and the creation property has one-second resolution.
# Snapshots made inside the same second would sort ambiguously and make
# count-mode assertions flaky for reasons that have nothing to do with the code
# under test.
mksnaps() {
    local ds="$1"; shift
    local first=1 s
    for s in "$@"; do
        [ "$first" -eq 1 ] || sleep 1
        first=0
        zfs snapshot "$POOL/$ds@$s" || exit 1
    done
}

# snaps_of <dataset> -- surviving snapshot names, oldest first, space separated.
snaps_of() {
    zfs list -H -o name -s creation -t snapshot "$POOL/$1" 2>/dev/null \
        | sed 's/.*@//' | tr '\n' ' ' | sed 's/ $//'
}

# check <label> <expected> <actual>
check() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "PASS $label"
        PASS=$((PASS + 1))
    else
        echo "FAIL $label"
        echo "     expected: [$expected]"
        echo "     actual:   [$actual]"
        FAIL=$((FAIL + 1))
    fi
}

# run_del <args...> -- invoke delsnaps.sh quietly, remember its exit code.
RC=0
run_del() {
    "$DELSNAPS" "$@" >/dev/null 2>&1
    RC=$?
}

echo "=== delsnaps.sh integration tests (pool: $POOL) ==="

# --- count mode -------------------------------------------------------------

mkds keepn
mksnaps keepn auto_1 auto_2 auto_3 auto_4 auto_5
run_del "$POOL/keepn" "auto_" -H3
check "count: keeps the 3 newest, deletes the 2 oldest" \
      "auto_3 auto_4 auto_5" "$(snaps_of keepn)"
check "count: exit code 0 on success" "0" "$RC"

# --- structured (JSON-lines) stats log ---------------------------------------
# STATS_LOG moved from "key=value" free text to one JSON object per line so it
# can be queried with `jq` instead of regexed. Pin: valid JSON, and that
# duration_s/deleted/kept keep JSON-native numeric types.
STATS_LAST="$(tail -1 "$STATS_LOG")"
if command -v jq >/dev/null 2>&1; then
    check "stats log: latest line is valid JSON" "0" \
          "$(echo "$STATS_LAST" | jq -e . >/dev/null 2>&1; echo $?)"
    check "stats log: deleted/kept round-trip the count-mode prune" "2 3" \
          "$(echo "$STATS_LAST" | jq -r '"\(.deleted) \(.kept)"')"
    check "stats log: deleted is a JSON number, not a quoted string" "number" \
          "$(echo "$STATS_LAST" | jq -r '.deleted | type')"
else
    echo "SKIP stats log JSON checks (jq not installed)"
fi

mkds keepall
mksnaps keepall auto_1 auto_2
run_del "$POOL/keepall" "auto_" -H10
check "count: keep-count above total deletes nothing" \
      "auto_1 auto_2" "$(snaps_of keepall)"

mkds keepzero
mksnaps keepzero auto_1 auto_2
run_del "$POOL/keepzero" "auto_" -H0
check "count: keep 0 deletes every match" "" "$(snaps_of keepzero)"

# REV-20261129-B01 B1: a count bash cannot hold wrapped to a negative keep, clamped to 0,
# and destroyed every match (measured on pve10 with the old delsnaps: 3 -> 0, rc 0). A value
# that is not 0-999999 now refuses the run before anything is listed or destroyed.
mkds keephuge
mksnaps keephuge auto_1 auto_2 auto_3
run_del "$POOL/keephuge" "auto_" -M9223372036854775808
check "count: a 19-digit keep is refused (rc 1) and destroys nothing" \
      "1|auto_1 auto_2 auto_3" "$RC|$(snaps_of keephuge)"
run_del "$POOL/keephuge" "auto_" -Habc
check "count: a non-numeric keep is refused (rc 1) and destroys nothing" \
      "1|auto_1 auto_2 auto_3" "$RC|$(snaps_of keephuge)"

# A-S1 (audit 2026-12-04): a leading zero was read as OCTAL. -H08 is no octal number, the
# keep came out empty and the count branch destroyed every match with rc 0. 08 is eight.
mkds keepoct
mksnaps keepoct auto_1 auto_2 auto_3
run_del "$POOL/keepoct" "auto_" -H08
check "count: -H08 is eight, not octal -- keeps all 3 (rc 0)" \
      "0|auto_1 auto_2 auto_3" "$RC|$(snaps_of keepoct)"
run_del "$POOL/keepoct" "auto_" -D02
check "count: -D02 keeps 2" \
      "0|auto_2 auto_3" "$RC|$(snaps_of keepoct)"
# The audit's two more: -H010 is TEN (as octal it is eight) -- nine snapshots, all stay;
# -H00 is zero -- every match goes, rc 0, as -H0 above.
mkds keepoct10
mksnaps keepoct10 auto_1 auto_2 auto_3 auto_4 auto_5 auto_6 auto_7 auto_8 auto_9
run_del "$POOL/keepoct10" "auto_" -H010
check "count: -H010 is ten, not octal eight -- keeps all 9 (rc 0)" \
      "0|9" "$RC|$(snaps_of keepoct10 | wc -w)"
mkds keepzz
mksnaps keepzz auto_1 auto_2
run_del "$POOL/keepzz" "auto_" -H00
check "count: -H00 is zero -- deletes every match (rc 0)" "0|" "$RC|$(snaps_of keepzz)"

# Retention flags are slots that SUM into one keep-count -- -D1 -H2 means keep
# 3, not "1 daily and 2 hourly". Worth pinning: reading them as independent
# per-tier budgets is the obvious wrong assumption.
mkds sumslots
mksnaps sumslots auto_1 auto_2 auto_3 auto_4 auto_5
run_del "$POOL/sumslots" "auto_" -D1 -H2
check "count: -D1 -H2 sums to keep 3" \
      "auto_3 auto_4 auto_5" "$(snaps_of sumslots)"

# --- pattern matching -------------------------------------------------------

mkds patt
mksnaps patt auto_1 manual_1 auto_2 manual_2 auto_3
run_del "$POOL/patt" "auto_" -H1
check "pattern: non-matching snapshots are never candidates" \
      "manual_1 manual_2 auto_3" "$(snaps_of patt)"

# delsnaps matches by literal string PREFIX, so a short pattern silently
# swallows every longer tier that starts with it. This is the exact behaviour
# gen-cron.sh's same-scope overlap check exists to prevent in generated configs.
mkds prefix
mksnaps prefix automated_hourly_1 automated_daily_1 automated_hourly_2
run_del "$POOL/prefix" "automated_" -H1
check "pattern: is a prefix match, so 'automated_' also eats 'automated_daily_'" \
      "automated_hourly_2" "$(snaps_of prefix)"

# --- Proxmox-reserved snapshots (the guard that protects pvesr) --------------

# These must survive even though the pattern matches them: pruning one out from
# under pvesr/migration/vzdump breaks the replication chain irreparably.
mkds protected
mksnaps protected __replicate_101-0_1 __migration__1 vzdump_1 auto_1 auto_2
run_del "$POOL/protected" "" -H0
check "protected: __replicate_/__migration__/vzdump survive an empty pattern + keep 0" \
      "__replicate_101-0_1 __migration__1 vzdump_1" "$(snaps_of protected)"

# --- -P: protect only the N newest reserved snapshots, per dataset ----------
# Absolute protection makes reserved snapshots immortal, which is right on a
# live source (pvesr owns them) but wrong on a backup target that received a
# replication stream: -r/-I carry every snapshot, nothing prunes them, and only
# the newest has any value for a future incremental.

mkds keepnewest
mksnaps keepnewest __replicate_1 __replicate_2 __replicate_3 __replicate_4
run_del -P "__replicate_:1" "$POOL/keepnewest" "__replicate_" -H0
check "-P keep 1: only the NEWEST reserved snapshot survives" \
      "__replicate_4" "$(snaps_of keepnewest)"

mkds keeptwo
mksnaps keeptwo __replicate_1 __replicate_2 __replicate_3 __replicate_4
run_del -P "__replicate_:2" "$POOL/keeptwo" "__replicate_" -H0
check "-P keep 2: the two newest survive" \
      "__replicate_3 __replicate_4" "$(snaps_of keeptwo)"

# A prefix NOT named by -P keeps its default (absolute) protection -- so
# relaxing one reserved prefix must not quietly unprotect the others.
mkds keepother
mksnaps keepother __replicate_1 __replicate_2 __migration__1 vzdump_1
run_del -P "__replicate_:1" "$POOL/keepother" "" -H0
check "-P on one prefix leaves the others absolutely protected" \
      "__replicate_2 __migration__1 vzdump_1" "$(snaps_of keepother)"

# keep 0 = no protection at all for that prefix.
mkds keepzero2
mksnaps keepzero2 __replicate_1 __replicate_2
run_del -P "__replicate_:0" "$POOL/keepzero2" "__replicate_" -H0
check "-P keep 0: no protection for that prefix" "" "$(snaps_of keepzero2)"

# The keep-count is per DATASET, not global: each dataset carries its own
# replication chain, so "the newest" only means anything within one.
mkds perds perds/a perds/b
mksnaps perds/a __replicate_a1 __replicate_a2
mksnaps perds/b __replicate_b1 __replicate_b2
run_del -R -P "__replicate_:1" "$POOL/perds" "__replicate_" -H0
check "-P is per-dataset: child a keeps its own newest" "__replicate_a2" "$(snaps_of perds/a)"
check "-P is per-dataset: child b keeps its own newest" "__replicate_b2" "$(snaps_of perds/b)"

# The guard only stops a DELIBERATE prune of reserved snapshots. Even with
# protection fully off, a routine run whose pattern doesn't match them leaves
# them alone -- which is why a normal hourly job can never touch pvesr's state.
mkds routine
mksnaps routine __replicate_1 auto_1 auto_2
run_del -P "__replicate_:0" "$POOL/routine" "auto_" -H0
check "an unrelated pattern never reaches reserved snapshots, protection or not" \
      "__replicate_1" "$(snaps_of routine)"

# A malformed -P must fail before anything is destroyed.
mkds badspec
mksnaps badspec auto_1
run_del -P "no-colon" "$POOL/badspec" "auto_" -H0
check "-P without a colon is rejected" "1" "$RC"
run_del -P "__replicate_:banana" "$POOL/badspec" "auto_" -H0
check "-P with a non-numeric keep is rejected" "1" "$RC"
check "a rejected -P destroys nothing" "auto_1" "$(snaps_of badspec)"

# --- dry run ----------------------------------------------------------------

mkds dry
mksnaps dry auto_1 auto_2 auto_3
run_del -n "$POOL/dry" "auto_" -H1
check "dry-run: destroys nothing" "auto_1 auto_2 auto_3" "$(snaps_of dry)"
check "dry-run: exit code 0" "0" "$RC"

# --- recursion --------------------------------------------------------------

# -R must apply the rule to each dataset SEPARATELY (every child keeps its own
# newest N), not pool the snapshots and keep N across the whole subtree.
mkds tree tree/a tree/b
mksnaps tree auto_p1 auto_p2 auto_p3
mksnaps tree/a auto_a1 auto_a2 auto_a3
mksnaps tree/b auto_b1 auto_b2 auto_b3
run_del -R "$POOL/tree" "auto_" -H2
check "recursive: parent keeps its own newest 2" "auto_p2 auto_p3" "$(snaps_of tree)"
check "recursive: child a keeps its own newest 2" "auto_a2 auto_a3" "$(snaps_of tree/a)"
check "recursive: child b keeps its own newest 2" "auto_b2 auto_b3" "$(snaps_of tree/b)"

mkds tree2 tree2/a
mksnaps tree2 auto_p1 auto_p2 auto_p3
mksnaps tree2/a auto_a1 auto_a2 auto_a3
run_del "$POOL/tree2" "auto_" -H1
check "non-recursive: parent pruned" "auto_p3" "$(snaps_of tree2)"
check "non-recursive: child left completely untouched" \
      "auto_a1 auto_a2 auto_a3" "$(snaps_of tree2/a)"

# --- age mode ---------------------------------------------------------------

# Age mode can only be exercised at its boundaries here: snapshot creation
# times cannot be backdated on a real pool. -h1 puts the threshold an hour in
# the past (nothing is that old yet), -h0 puts it at "now" (everything just
# created is older).
mkds age
mksnaps age auto_1 auto_2
run_del "$POOL/age" "auto_" -h1
check "age: threshold in the past deletes nothing" "auto_1 auto_2" "$(snaps_of age)"

# The comparison is strict (creation < threshold), so a snapshot taken in the
# same second as the threshold survives. Sleep past that boundary before
# asserting, otherwise the newest snapshot's fate depends on how fast the
# preceding run finished.
sleep 2
run_del "$POOL/age" "auto_" -h0
check "age: threshold at now deletes everything strictly older" "" "$(snaps_of age)"

# --- mode mixing is rejected ------------------------------------------------

mkds mixed
mksnaps mixed auto_1 auto_2 auto_3
run_del "$POOL/mixed" "auto_" -H1 -d7
check "mixing age and count flags exits 1" "1" "$RC"
check "mixing age and count flags destroys nothing" \
      "auto_1 auto_2 auto_3" "$(snaps_of mixed)"

# --- -G: cascading GFS ladder -------------------------------------------------
# See the "GFS LADDER" block in delsnaps.sh's own header for the full design.
# Real snapshot creation times cannot be backdated on a live pool (same
# constraint the age-mode tests above already work around), so most of what
# follows either stays within a single bucket (burst selection, provable with
# ordinary few-second gaps) or uses the GFS_NOW environment override to shift
# the ladder's ANCHOR forward instead of the snapshots backward -- a snapshot
# created moments ago can be made to look, say, 26 real hours old to the
# ladder without waiting. GFS_NOW always defaults to the real clock; only
# these tests ever set it.

# Burst: several snapshots seconds apart all land in the SAME hourly bucket
# (H#1) -- only the newest one should survive it, everyone else in that
# bucket is a loser, not a keeper.
# Buckets are calendar hours: do not start a burst that the next hour would split.
gfs_hour_room() { [ $(( $(date +%s) % 3600 )) -lt 3540 ] || sleep 65; }
gfs_hour_room
mkds gfsburst
mksnaps gfsburst auto_1 auto_2 auto_3 auto_4
run_del -G "$POOL/gfsburst" "auto_" -H24
check "-G burst: only the newest snapshot in the shared bucket survives" \
      "auto_4" "$(snaps_of gfsburst)"
check "-G burst: exit code 0" "0" "$RC"

# Cascade boundary: shift the anchor so this cluster looks ~26h old -- outside
# the 24h hourly window entirely, so H must end up with ZERO survivors and the
# cluster's newest must land in a DAILY bucket instead (D starts exactly where
# H's range ends). Proves the cascade actually starts the next tier
# where the previous one stops, not independently from "now".
mkds gfscascade
mksnaps gfscascade auto_1 auto_2 auto_3
GFS_NOW=$(( $(date +%s) + 26*3600 )) run_del -G "$POOL/gfscascade" "auto_" -H24 -D7
check "-G cascade: a 26h-old cluster is NOT kept by the hourly tier" \
      "auto_3" "$(snaps_of gfscascade)"
check "-G cascade: exit code 0" "0" "$RC"

# Older than every requested rung entirely (here: past H24+D7+W4's combined
# ~36-day reach) falls outside all buckets and must be deleted outright, not
# quietly kept for lack of a matching rung.
mkds gfsoutside
mksnaps gfsoutside auto_1
GFS_NOW=$(( $(date +%s) + 40*86400 )) run_del -G "$POOL/gfsoutside" "auto_" -H24 -D7 -W4
check "-G outside every rung: deleted, not silently kept" "" "$(snaps_of gfsoutside)"

# -R: parent and child each get their OWN independent ladder, same as every
# other retention mode already does under -R.
gfs_hour_room
mkds gfsr gfsr/child
mksnaps gfsr p1 p2 p3
mksnaps gfsr/child c1 c2 c3
run_del -G -R "$POOL/gfsr" "" -H24
check "-G -R: parent's own ladder keeps only its newest" "p3" "$(snaps_of gfsr)"
check "-G -R: child's own ladder keeps only its newest" "c3" "$(snaps_of gfsr/child)"

# Hold guard: a snapshot that LOSES its bucket but is still held must be
# skipped, not destroyed -- same protection every other mode already gets.
gfs_hour_room
mkds gfshold
mksnaps gfshold auto_1 auto_2
zfs hold zfssnapall_inflight "$POOL/gfshold@auto_1" || exit 1
run_del -G "$POOL/gfshold" "auto_" -H24
check "-G hold guard: a held loser survives anyway" \
      "auto_1 auto_2" "$(snaps_of gfshold)"
check "-G hold guard: not reported as a failure" "0" "$RC"
zfs release zfssnapall_inflight "$POOL/gfshold@auto_1" 2>/dev/null

# --- -G over many runs: the ladder must FILL (#49, 2026-11-30) ------------------
# One run cannot show it: the old ladder was right on any single input and emptied
# itself over a month of daily runs. A stub zfs keeps the snapshots in a file (name,
# creation epoch), so a season of "snapshot, then prune" takes seconds. Times are
# Warsaw local, the range crosses the end of DST (2026-10-25).
GSIM="$(mktemp -d)"; mkdir "$GSIM/bin"
cat > "$GSIM/bin/zfs" <<SIM
#!/bin/bash
last="\${!#}"
case "\$1" in
    list)    case " \$* " in *" snapshot "*) sort -k2,2n "$GSIM/state" | sed 's/ .*//' ;; *) echo sim/d ;; esac ;;
    get)     case " \$* " in *" creation "*) sed -n "s|^\$last ||p" "$GSIM/state" ;; *) echo - ;; esac ;;
    destroy) grep -v "^\$last " "$GSIM/state" > "$GSIM/new"; mv "$GSIM/new" "$GSIM/state" ;;
esac
exit 0
SIM
chmod +x "$GSIM/bin/zfs"
gsim() {   # <local "YYYY-MM-DD HH:MM" of the run> <ladder...>: prune at that moment
    local at; at=$(TZ=Europe/Warsaw date -d "$1" +%s); shift
    TZ=Europe/Warsaw GFS_NOW=$at PATH="$GSIM/bin:$PATH" "$DELSNAPS" -G sim/d a_ "$@" >"$GSIM/out" 2>&1 || GSIM_RC=$?
}
gsim_add() { printf 'sim/d@a_%s %s\n' "$2" "$(TZ=Europe/Warsaw date -d "$1" +%s)" >> "$GSIM/state"; }
gsim_names() { sort -k2,2n "$GSIM/state" | sed 's/.*@a_//; s/ .*//' | paste -sd' ' -; }
GSIM_RC=0; : > "$GSIM/state"
for ((gd = 0; gd < 113; gd++)); do
    gday=$(date -u -d "2026-08-10 12:00 UTC + $gd days" +%Y-%m-%d)
    gsim_add "$gday 01:11" "${gday//-/}"
    gsim "$gday 01:31" -D5 -W4 -M2
done
check "-G, 113 daily runs of -D5 -W4 -M2: five days, four weeks, two months are really there" \
      "20261025 20261101 20261108 20261115 20261122 20261125 20261126 20261127 20261128 20261129 20261130" "$(gsim_names)"
# A rung left out: hours straight to weeks, a snapshot every six hours.
: > "$GSIM/state"
for ((gd = 0; gd < 144; gd++)); do
    gday=$(date -u -d "2026-06-01 00:00 UTC + $(( gd * 6 )) hours" '+%Y-%m-%d %H:%M')
    gsim_add "$gday" "$(printf '%s' "$gday" | tr -d -- '-: ')"
    gsim "$gday" -H24 -W3
done
check "-G -H24 -W3 (no days), a snapshot every six hours: the last day, then Sunday's last of each week" \
      "202606211800 202606281800 202607051800 202607060000 202607060600 202607061200 202607061800" \
      "$(gsim_names)"
# One rung of months, a snapshot on the 1st: February 1st and March 1st are 28 days apart
# and shared one 30-day bucket; a calendar month holds one.
: > "$GSIM/state"
for ((gd = 0; gd < 20; gd++)); do
    gday=$(date -u -d "2025-01-01 12:00 UTC + $gd months" +%Y-%m-%d)
    gsim_add "$gday 03:31" "${gday//-/}"
    gsim "$gday 03:51" -M12
    gsim "$(date -u -d "$gday 12:00 UTC + 14 days" +%Y-%m-%d) 03:51" -M12
done
check "-G -M12, monthly snapshots on the 1st: the last twelve, none shared a bucket" \
      "20250901 20251001 20251101 20251201 20260101 20260201 20260301 20260401 20260501 20260601 20260701 20260801" "$(gsim_names)"
# The night the clock goes back 02:xx happens twice: both hourly snapshots stay.
printf 'sim/d@a_first %s\nsim/d@a_second %s\n' "$(date -d '2026-10-25 00:30 UTC' +%s)" "$(date -d '2026-10-25 01:30 UTC' +%s)" > "$GSIM/state"
gsim "2026-10-25 06:00" -H24
check "-G, the repeated hour at the end of DST: two hourly snapshots, two buckets" "first second" "$(gsim_names)"
# Newer than the run's own "now": another job's snapshot is kept, not swept as "in no bucket".
printf 'sim/d@a_old %s\nsim/d@a_new %s\nsim/d@a_ahead %s\n' "$(date -d '2026-11-30 10:05 UTC' +%s)" "$(date -d '2026-11-30 10:20 UTC' +%s)" "$(date -d '2026-11-30 10:31 UTC' +%s)" > "$GSIM/state"
gsim "2026-11-30 11:30" -H24
check "-G, a snapshot newer than the run: kept, and it does not displace this hour's survivor" "new ahead" "$(gsim_names)"
# A prune ahead of the unit's first snapshot: the empty current hour/day/week/month/year is
# not counted, so a lone -X1 keeps the newest instead of destroying everything.
gempty() {   # <run at> <ladder> <name=local time>... -> names left
    local at="$1" lad="$2" kv; shift 2; : > "$GSIM/state"
    for kv in "$@"; do gsim_add "${kv#*=}" "${kv%%=*}"; done
    gsim "$at" $lad; gsim_names
}
check "-G -H1 before the hour's first snapshot" "b" "$(gempty '2026-11-30 10:05' -H1 'a=2026-11-30 08:45' 'b=2026-11-30 09:45')"
check "-G -D1 after midnight" "b" "$(gempty '2026-11-30 01:00' -D1 'a=2026-11-28 23:00' 'b=2026-11-29 23:00')"
check "-G -W1 on Monday morning" "c" "$(gempty '2026-11-30 00:30' -W1 'a=2026-11-23 12:00' 'b=2026-11-26 12:00' 'c=2026-11-29 12:00')"
check "-G -M1 on the 1st" "c" "$(gempty '2026-12-01 00:30' -M1 'a=2026-11-10 12:00' 'b=2026-11-20 12:00' 'c=2026-11-30 12:00')"
check "-G -Y1 on New Year's night" "b" "$(gempty '2027-01-01 00:10' -Y1 'a=2026-12-30 12:00' 'b=2026-12-31 12:00')"
check "-G -H1 -D1 after midnight: hour and day both kept" "a b" "$(gempty '2026-11-30 00:05' '-H1 -D1' 'a=2026-11-29 22:45' 'b=2026-11-29 23:45')"
check "-G -D3 after midnight: still three days" "b c d" "$(gempty '2026-11-30 01:00' -D3 'a=2026-11-26 23:00' 'b=2026-11-27 23:00' 'c=2026-11-28 23:00' 'd=2026-11-29 23:00')"
check "-G -D1, the source stopped a week ago: it ages out as before" "" "$(gempty '2026-11-30 01:00' -D1 'a=2026-11-22 23:00')"
check "-G, every simulated run above ended 0" "0" "$GSIM_RC"
# A half-hour zone behind UTC (POSIX form, no tzdata needed): a day is the host's own day.
: > "$GSIM/state"
for kv in 'a=2026-11-28 00:30' 'b=2026-11-28 23:40' 'c=2026-11-29 00:10' 'd=2026-11-29 23:50'; do
    printf 'sim/d@a_%s %s\n' "${kv%%=*}" "$(TZ=XNT3:30 date -d "${kv#*=}" +%s)" >> "$GSIM/state"
done
TZ=XNT3:30 GFS_NOW=$(TZ=XNT3:30 date -d '2026-11-29 23:55' +%s) PATH="$GSIM/bin:$PATH" "$DELSNAPS" -G sim/d a_ -D7 >/dev/null 2>&1
check "-G, a half-hour zone behind UTC: one per local day" "b d" "$(gsim_names)"
# Not an epoch; a creation time no integer holds: refused, nothing destroyed.
printf 'sim/d@a_1 1764500000\nsim/d@a_2 1764500100\n' > "$GSIM/state"
GFS_NOW=abc PATH="$GSIM/bin:$PATH" "$DELSNAPS" -G sim/d a_ -D7 >/dev/null 2>&1; grc=$?
check "-G, GFS_NOW not a number: refused, nothing destroyed" "1|1 2" "$grc|$(gsim_names)"
printf 'sim/d@a_1 99999999999999999999\nsim/d@a_2 1764500100\n' > "$GSIM/state"
PATH="$GSIM/bin:$PATH" "$DELSNAPS" -G sim/d a_ -D7 >/dev/null 2>&1; grc=$?
check "-G, a creation time no integer holds: refused, nothing destroyed" "1|2" "$grc|$(grep -c . "$GSIM/state")"
# An unreadable UTC offset, in the whole script (BASH_ENV puts a printf in front of the builtin that
# fails for ONE epoch): the run's now, a snapshot's, and the start of the hour rung alone -- the epoch no
# snapshot has (REV-20261130-B05 B1: a stale value moved the daily rung and lost auto_a).
cat > "$GSIM/env" <<'ENV'
printf() { if [ "$1" = -v ] && [ "$3" = '%(%z)T' ] && [ "$4" = "$GOFF_BAD" ]; then return 1; fi; builtin printf "$@"; }
ENV
goff() {   # <epoch whose offset cannot be read> -> "rc|names left|named"
    local rc=0
    builtin printf 'sim/d@a_a %s\nsim/d@a_b %s\nsim/d@a_c %s\n' "$GO_A" "$GO_B" "$GO_C" > "$GSIM/state"
    TZ=UTC GOFF_BAD="$1" BASH_ENV="$GSIM/env" GFS_NOW=$GO_NOW PATH="$GSIM/bin:$PATH" "$DELSNAPS" -G sim/d a_ -H1 -D1 >"$GSIM/out" 2>&1 || rc=$?
    builtin printf '%s|%s|%s' "$rc" "$(gsim_names)" "$(grep -c 'UTC offset at .* is unreadable' "$GSIM/out")"
}
GO_NOW=$(date -d '2026-11-30 00:30 UTC' +%s); GO_A=$(date -d '2026-11-29 23:45 UTC' +%s)
GO_B=$(date -d '2026-11-30 00:05 UTC' +%s); GO_C=$(date -d '2026-11-30 00:10 UTC' +%s)
check "-G -H1 -D1, every offset readable: the hour and the day before it" "0|a c|0" "$(goff none)"
check "-G, the offset of the hour rung's start unreadable: refused, no destroy" "1|a b c|1" "$(goff "$(date -d '2026-11-30 00:00 UTC' +%s)")"
check "-G, the offset of now unreadable: refused, no destroy" "1|a b c|1" "$(goff "$GO_NOW")"
check "-G, the offset of a snapshot unreadable: refused, no destroy" "1|a b c|1" "$(goff "$GO_A")"
check "-G, the offset of the newest snapshot unreadable: refused, no destroy" "1|a b c|1" "$(goff "$GO_C")"
# The integer calendar against date(1): every month from 1999 to 2101, first and last day.
gcal=$(eval "$(sed -n '/^gfs_month_of()/,/^}/p; /^gfs_month_day()/,/^}/p' "$DELSNAPS")"
       for ((gm = 1999 * 12; gm < 2102 * 12; gm++)); do
           gfs_month_day "$gm"; printf '%s %s\n' "$gm" "$GFS_DAY"
           gfs_month_of "$GFS_DAY"; [ "$GFS_MONTH" -eq "$gm" ] || echo "BAD $gm first"
           gfs_month_of $(( GFS_DAY - 1 )); [ "$GFS_MONTH" -eq $(( gm - 1 )) ] || echo "BAD $gm last"
       done)
gwant=$(for ((gm = 1999 * 12; gm < 2102 * 12; gm++)); do printf '%04d-%02d-01\n' $(( gm / 12 )) $(( gm % 12 + 1 )); done \
        | date -u -f - +%s | awk '{ print 1999 * 12 + NR - 1, $1 / 86400 }')
check "-G calendar: month starts agree with date(1), 1999-2101, and the day before belongs to the month before" "$gwant" "$gcal"
rm -rf "$GSIM"

# --- -G validation ------------------------------------------------------------

mkds gfsage
mksnaps gfsage auto_1
run_del -G "$POOL/gfsage" "auto_" -h24
check "-G rejects age-based flags: exit 1" "1" "$RC"
check "-G rejects age-based flags: destroys nothing" "auto_1" "$(snaps_of gfsage)"

mkds gfsbook
mksnaps gfsbook auto_1
run_del -G -B "$POOL/gfsbook" "tgt-" -H24
check "-G rejects bookmark mode: exit 1" "1" "$RC"

mkds gfsempty
mksnaps gfsempty auto_1
run_del -G "$POOL/gfsempty" "auto_"
check "-G with no H/D/W/M/Y at all: exit 1" "1" "$RC"
check "-G with no H/D/W/M/Y at all: destroys nothing" "auto_1" "$(snaps_of gfsempty)"

# --- clone dependency guard -------------------------------------------------

# A plain `zfs destroy` refuses a snapshot that has a dependent clone (a
# Proxmox linked clone is exactly this). delsnaps must report the failure and
# exit non-zero rather than reaching for -R and taking the clone down with it.
mkds cloned
mksnaps cloned auto_1 auto_2
zfs clone "$POOL/cloned@auto_1" "$POOL/theclone" || exit 1
run_del "$POOL/cloned" "auto_" -H1
check "clone guard: cloned snapshot survives a plain destroy" \
      "auto_1 auto_2" "$(snaps_of cloned)"
check "clone guard: failure is reported as exit 1" "1" "$RC"

# -F is the documented opt-out and must actually cascade.
run_del -F "$POOL/cloned" "auto_" -H1
check "clear-cut: -F removes the cloned snapshot" "auto_2" "$(snaps_of cloned)"

# --- hold-based protection for in-flight snapshots --------------------------
# snapsend.sh/snapget.sh place a `zfs hold zfssnapall_inflight` on a snapshot
# for the duration of a transfer (see lib-zfs-snap.sh), so a delsnaps.sh run
# landing in the same window cannot prune it. Unlike the clone-dependency
# guard above, this must NOT be reported as a failure requiring -F -- it is
# expected, temporary, and resolves itself once the hold comes off.

mkds held
mksnaps held auto_1 auto_2 auto_3
zfs hold zfssnapall_inflight "$POOL/held@auto_1" || exit 1
run_del "$POOL/held" "auto_" -H1
check "hold guard: the held snapshot survives count-based pruning" \
      "auto_1 auto_3" "$(snaps_of held)"
check "hold guard: unlike the clone guard, this is NOT reported as a failure" \
      "0" "$RC"

# Once the hold comes off, the snapshot is prunable again on the very next run
# -- the protection is temporary, not a permanent retention override.
zfs release zfssnapall_inflight "$POOL/held@auto_1" || exit 1
run_del "$POOL/held" "auto_" -H1
check "hold guard: releasing the hold lets the next run prune it normally" \
      "auto_3" "$(snaps_of held)"

# Same guard, age-based mode.
mkds heldage
mksnaps heldage auto_1 auto_2
zfs hold zfssnapall_inflight "$POOL/heldage@auto_1" || exit 1
sleep 2
run_del "$POOL/heldage" "auto_" -h0
check "hold guard (age mode): the held snapshot survives" \
      "auto_1" "$(snaps_of heldage)"
check "hold guard (age mode): not reported as a failure" "0" "$RC"
zfs release zfssnapall_inflight "$POOL/heldage@auto_1" || exit 1

# -F (clear-cut) must NOT override a hold -- holds block destroy regardless of
# -R, unlike a dependent clone. If this ever changed it would be a real way to
# lose data mid-transfer, so pin it explicitly rather than just asserting the
# plain-destroy case above.
mkds heldforce
mksnaps heldforce auto_1 auto_2
zfs hold zfssnapall_inflight "$POOL/heldforce@auto_1" || exit 1
run_del -F "$POOL/heldforce" "auto_" -H1
check "hold guard: -F does not override a hold either" \
      "auto_1 auto_2" "$(snaps_of heldforce)"
zfs release zfssnapall_inflight "$POOL/heldforce@auto_1" || exit 1

# #47 (pve9b 2026-11-27): a running `zfs send -I` keeps its whole range busy and holds it
# with its own temporary ".send-<pid>-<n>" tags (a full send: busy, no hold). The prune
# skips such a snapshot with a line and rc 0 and takes it next run. On main: rc 1,
# "dataset is busy". Control: a foreign hold is still an error. The send is held open by
# a reader that does not read until told to -- the pipe fills, the send blocks mid-range.
# The pool is mountpoint=none; this one dataset is mounted under the test's temp dir, so the
# snapshots carry real data and the stream is far bigger than the pipe (else the send ends at once).
_bm="$TMPD/busymnt"
zfs create -o mountpoint="$_bm" "$POOL/busy" || exit 1
for s in auto_1 auto_2 auto_3 auto_4; do
    dd if=/dev/urandom of="$_bm/$s" bs=1M count=2 status=none; sync
    zfs snapshot "$POOL/busy@$s" || exit 1
done
_bf=$(mktemp -u); mkfifo "$_bf"
( zfs send -I "$POOL/busy@auto_1" "$POOL/busy@auto_4" > "$_bf" 2>/dev/null ) & _bsp=$!
exec 7<"$_bf"
for _i in $(seq 1 40); do zfs holds -H "$POOL/busy@auto_1" 2>/dev/null | grep -q '\.send-' && break; sleep 0.25; done
"$DELSNAPS" "$POOL/busy" "auto_" -M1 >"$TMPD/busy.out" 2>&1; RC=$?
check "#47: prune during a running send -I: rc 0, not an error" "0" "$RC"
check "#47: ...the snapshots in the send's range survive" "auto_1 auto_2 auto_3 auto_4" "$(snaps_of busy)"
check "#47: ...and each says it is in use by a send" "3" "$(grep -c 'in use by a running zfs send' "$TMPD/busy.out")"
exec 7<&-; wait "$_bsp" 2>/dev/null; rm -f "$_bf"
run_del "$POOL/busy" "auto_" -M1
check "#47: the next run, the send gone, prunes them" "auto_4" "$(snaps_of busy)"
mksnaps busy auto_5
zfs hold obcy "$POOL/busy@auto_4" || exit 1
run_del "$POOL/busy" "auto_" -M1
check "#47 control: a foreign hold is still an error" "1" "$RC"
zfs release obcy "$POOL/busy@auto_4" || exit 1

# REV-20261127-B01 F2: under -F (`destroy -R`) "dataset is busy" can come from a DEPENDENT
# CLONE, not from the snapshot itself -- here a send reads the clone's own snapshot. The
# snapshot pruned has no hold, so the #47 deferral must not call it "in use by a send": a
# snapshot with clones under -F stays an error (rc 1), and snapshot and clone survive.
# On 2d4d0e78: rc 0 and a "running zfs send" line for auto_2.
_cm="$TMPD/clonemnt"
zfs create -o mountpoint="$_cm" "$POOL/cbusy" || exit 1
for s in auto_1 auto_2; do
    dd if=/dev/urandom of="$_cm/$s" bs=1M count=2 status=none; sync
    zfs snapshot "$POOL/cbusy@$s" || exit 1
done
zfs clone -o mountpoint=none "$POOL/cbusy@auto_1" "$POOL/cbusyclone" || exit 1
zfs snapshot "$POOL/cbusyclone@c1" || exit 1
_cf=$(mktemp -u); mkfifo "$_cf"
( zfs send "$POOL/cbusyclone@c1" > "$_cf" 2>/dev/null ) & _csp=$!
exec 8<"$_cf"; sleep 1
"$DELSNAPS" -F "$POOL/cbusy" "auto_" -M1 >"$TMPD/cbusy.out" 2>&1; RC=$?
check "B01-F2: -F, busy dependent clone: an error, not a deferral" "1" "$RC"
check "B01-F2: ...not reported as in use by a send" "0" "$(grep -c 'in use by a running zfs send' "$TMPD/cbusy.out")"
check "B01-F2: ...the clone's origin survives" "auto_1 auto_2" "$(snaps_of cbusy)"
exec 8<&-; wait "$_csp" 2>/dev/null; rm -f "$_cf"
zfs destroy -r "$POOL/cbusyclone" || exit 1
# ...and the same for a clone of a CHILD's same-named snapshot: `destroy -R` on the parent's
# snapshot reaches the child's (measured, OpenZFS 2.1.11), so its busy clone must not be
# called a send on the parent's snapshot, which itself has no clone and no hold.
mkds kbusy
zfs create "$POOL/kbusy/kid" || exit 1
zfs snapshot -r "$POOL/kbusy@auto_1" && zfs snapshot -r "$POOL/kbusy@auto_2" || exit 1
zfs clone -o mountpoint="$TMPD/kcm" "$POOL/kbusy/kid@auto_1" "$POOL/kidclone" || exit 1
dd if=/dev/urandom of="$TMPD/kcm/fill" bs=1M count=4 status=none; sync
zfs snapshot "$POOL/kidclone@c1" || exit 1
_kf=$(mktemp -u); mkfifo "$_kf"
( zfs send "$POOL/kidclone@c1" > "$_kf" 2>/dev/null ) & _ksp=$!
exec 8<"$_kf"; sleep 1
"$DELSNAPS" -F "$POOL/kbusy" "auto_" -M1 >"$TMPD/kbusy.out" 2>&1; RC=$?
check "B01-F2: -F, busy clone of a child's same-named snapshot: an error" "1" "$RC"
check "B01-F2: ...not reported as in use by a send" "0" "$(grep -c 'in use by a running zfs send' "$TMPD/kbusy.out")"
check "B01-F2: ...the parent's snapshots survive" "auto_1 auto_2" "$(snaps_of kbusy)"
exec 8<&-; wait "$_ksp" 2>/dev/null; rm -f "$_kf"
zfs destroy -r "$POOL/kidclone" || exit 1

# --- local dataset names containing ':' -------------------------------------

# ZFS allows ':' in dataset names, so "remote" cannot simply mean "has a
# colon". A local name like pool/data:backup must NOT be mistaken for an ssh
# target -- if it were, delsnaps would try to reach a host named "$POOL" and
# silently prune nothing.
zfs create -p "$POOL/data:backup" || exit 1
mksnaps "data:backup" auto_1 auto_2 auto_3
run_del "$POOL/data:backup" "auto_" -H1
check "colon in a local dataset name is not treated as a remote host" \
      "auto_3" "$(snaps_of "data:backup")"

# --- no matches is not an error ---------------------------------------------

mkds nomatch
mksnaps nomatch manual_1
run_del "$POOL/nomatch" "auto_" -H1
check "no matching snapshots leaves them alone" "manual_1" "$(snaps_of nomatch)"
check "no matching snapshots is exit 0, not an error" "0" "$RC"

# --- bookmark mode (-B) ------------------------------------------------------
# snapsend.sh/snapget.sh leave a "tgt-<hash>" bookmark per target on the
# source, refreshed on every successful transfer. -B prunes those by age --
# see the "BOOKMARK PRUNING" header comment in delsnaps.sh for why age (not
# count) is the only mode that makes sense here.

# marks_of <dataset> -- surviving bookmark names (after '#'), space separated.
marks_of() {
    zfs list -H -o name -t bookmark "$POOL/$1" 2>/dev/null \
        | sed 's/.*#//' | tr '\n' ' ' | sed 's/ $//'
}

mkds bm
mksnaps bm seed_1
zfs bookmark "$POOL/bm@seed_1" "$POOL/bm#tgt-aaa1111" || exit 1
run_del -B "$POOL/bm" "tgt-" -h1
check "bookmark age: threshold in the past keeps the bookmark" \
      "tgt-aaa1111" "$(marks_of bm)"

# Same strict-inequality boundary as snapshot age mode: sleep past "now"
# before asserting deletion, otherwise this depends on how fast the
# preceding command ran.
sleep 2
run_del -B "$POOL/bm" "tgt-" -h0
check "bookmark age: threshold at now deletes it" "" "$(marks_of bm)"
check "bookmark age: exit code 0" "0" "$RC"

# Pattern matching applies to the bookmark name (after '#'), same prefix
# semantics as snapshot mode -- a bookmark not matching the pattern must
# survive regardless of age.
mkds bmpat
mksnaps bmpat seed_1
zfs bookmark "$POOL/bmpat@seed_1" "$POOL/bmpat#tgt-bbb2222" || exit 1
zfs bookmark "$POOL/bmpat@seed_1" "$POOL/bmpat#manual-keep" || exit 1
sleep 2
run_del -B "$POOL/bmpat" "tgt-" -h0
check "bookmark pattern: only the matching bookmark is a candidate" \
      "manual-keep" "$(marks_of bmpat)"

# -B only supports age-based flags -- count-based retention is meaningless
# for bookmarks (exactly one exists per target at a time by design).
mkds bmcount
mksnaps bmcount seed_1
zfs bookmark "$POOL/bmcount@seed_1" "$POOL/bmcount#tgt-ccc3333" || exit 1
run_del -B "$POOL/bmcount" "tgt-" -H1
check "bookmark mode rejects count-based flags: exit 1" "1" "$RC"
check "bookmark mode rejects count-based flags: destroys nothing" \
      "tgt-ccc3333" "$(marks_of bmcount)"

# -F is meaningless for bookmarks (no clones/dependents) -- confirm it's
# accepted as a no-op rather than breaking the run.
mkds bmforce
mksnaps bmforce seed_1
zfs bookmark "$POOL/bmforce@seed_1" "$POOL/bmforce#tgt-ddd4444" || exit 1
sleep 2
run_del -B -F "$POOL/bmforce" "tgt-" -h0
check "bookmark mode: -F is accepted as a no-op, deletion still happens" \
      "" "$(marks_of bmforce)"

# -R must prune bookmarks on every descendant dataset too, same as snapshots.
mkds bmtree bmtree/a
mksnaps bmtree seed_1
mksnaps bmtree/a seed_1
zfs bookmark "$POOL/bmtree@seed_1" "$POOL/bmtree#tgt-eee5555" || exit 1
zfs bookmark "$POOL/bmtree/a@seed_1" "$POOL/bmtree/a#tgt-fff6666" || exit 1
sleep 2
run_del -B -R "$POOL/bmtree" "tgt-" -h0
check "bookmark recursive: parent bookmark pruned" "" "$(marks_of bmtree)"
check "bookmark recursive: child bookmark pruned" "" "$(marks_of bmtree/a)"

# --- a dataset argument that looks like a flag must fail loudly -------------
# A malformed invocation (an unrecognized flag like the lowercase "-r", which
# does not exist in this script, shifted by mistake into the dataset-list
# position) used to be silently reinterpreted by zfs's OWN parser -- without
# a `--` separator, `zfs list ... "-r"` doesn't mean "dataset named -r", it
# means "recurse" to zfs itself, with no target, so it lists every dataset on
# the host. That returns a real (if useless) result, so the "no matches"
# path reported quiet success instead of ever reaching the dataset the
# caller meant. Pinning both a real flag-shaped dataset and the exact
# scenario that found this: "-r" is not a delsnaps.sh flag, so it lands in
# the dataset-list slot by accident, same as a typo would.
run_del "-r" "auto_" -H3
check "a dataset value shaped like a flag fails loudly, not silent success" \
      "1" "$RC"

# --- -G, creation time unreadable: fail closed (REV-20261028-182) -------------
# A shim zfs first on PATH breaks `get -H -p -o value creation` for ONE named
# snapshot (fails / empty / not a number / negative) and passes every other call
# (SHIM_* names: delsnaps.sh sets its own GFS_MODE, which shadowed GFS_MODE here)
# to the real zfs, recording each destroy. Every case: nonzero, the snapshot named
# on stderr, no destroy at all, all snapshots still there -- even the ones whose
# creation was readable (no partial ladder). The real ladder cases above stay.
GSHIM="$(mktemp -d)"; GREAL="$(command -v zfs)"
cat > "$GSHIM/zfs" <<SHIM
#!/bin/bash
if [ "\$1" = destroy ]; then echo "destroy \$*" >> "$GSHIM/destroys"; fi
last="\${!#}"   # the name is the LAST argument: run_zfs puts -- before it
if [ "\$1 \$2 \$3 \$4 \$5 \$6" = "get -H -p -o value creation" ] && [ -n "\${SHIM_BAD:-}" ] && [ "\${last##*@}" = "\$SHIM_BAD" ]; then
    case "\$SHIM_MODE" in
        fail)  echo "cannot open '\$last': permission denied" >&2; exit 1 ;;
        empty) exit 0 ;;
        text)  echo "-"; exit 0 ;;
        neg)   echo "-5"; exit 0 ;;
    esac
fi
exec "$GREAL" "\$@"
SHIM
chmod +x "$GSHIM/zfs"
gfs_bad_case() {   # <dataset> <bad snapshot> <mode> -> "rc|destroys|snaps|named"
    : > "$GSHIM/destroys"
    local err
    err=$(SHIM_BAD="$2" SHIM_MODE="$3" GFS_NOW=$(( $(date +%s) + 3600 )) PATH="$GSHIM:$PATH" "$DELSNAPS" -G "$POOL/$1" "auto_" -H24 2>&1 >/dev/null); RC=$?
    printf '%s|%s|%s|%s' "$RC" "$(grep -c . "$GSHIM/destroys")" "$(snaps_of "$1")" \
        "$(printf '%s' "$err" | grep -c "creation time unreadable for $POOL/$1@$2")"
}
mkds gfsbad
mksnaps gfsbad auto_1 auto_2 auto_3
check "-G, creation read fails for one of three: rc 1, named, no destroy, all kept" \
      "1|0|auto_1 auto_2 auto_3|1" "$(gfs_bad_case gfsbad auto_2 fail)"
check "-G, creation read empty: rc 1, named, no destroy" \
      "1|0|auto_1 auto_2 auto_3|1" "$(gfs_bad_case gfsbad auto_3 empty)"
check "-G, creation not a number: rc 1, named, no destroy" \
      "1|0|auto_1 auto_2 auto_3|1" "$(gfs_bad_case gfsbad auto_1 text)"
check "-G, creation negative: rc 1, named, no destroy" \
      "1|0|auto_1 auto_2 auto_3|1" "$(gfs_bad_case gfsbad auto_1 neg)"
# Positive control through the SAME shim with nothing broken: the ladder runs and
# deletes as the burst case above does (one survivor per hourly bucket).
# Its own dataset: on an engine without the fix the negative cases above have
# already destroyed snapshots of gfsbad.
mkds gfsok
mksnaps gfsok auto_1 auto_2 auto_3
check "-G through the shim, nothing broken: ladder runs, keeps the newest of the burst" \
      "0|2|auto_3|0" "$(gfs_bad_case gfsok none fail)"
rm -rf "$GSHIM"

# --- -G over the REMOTE path (run_zfs -> ssh), REV-20261028-182 round 2 -------
# The reviewer: the cases above only put a local zfs first on PATH and never take
# the ssh branch of run_zfs. Here the dataset entry is remote (root@shimhost:...),
# and a shim `ssh` runs the command run_zfs built -- `zfs '-H' ... -- 'name'` --
# through bash, as the remote shell would, against a shim zfs. Status and output
# of every call travel back exactly as over a real connection. The shim zfs can
# fake creation times (RS_CRE "snap=epoch,...") so the ladder is exact, break the
# creation read for a LIST of snapshots (RS_BAD, partial failure), and the shim
# ssh can fail the transport itself (RS_SSH_FAIL: exit 255 on `get`).
RSHIM="$(mktemp -d)"
cat > "$RSHIM/zfs" <<SHIM
#!/bin/bash
if [ "\$1" = destroy ]; then echo "destroy \$*" >> "$RSHIM/destroys"; fi
last="\${!#}"; snap="\${last##*@}"
if [ "\$1 \$2 \$3 \$4 \$5 \$6" = "get -H -p -o value creation" ]; then
    case ",\${RS_BAD:-}," in
        *",\$snap,"*)
            case "\$RS_MODE" in
                fail)  echo "cannot open '\$last': permission denied" >&2; exit 1 ;;
                empty) exit 0 ;;
                text)  echo "-"; exit 0 ;;
                neg)   echo "-5"; exit 0 ;;
            esac ;;
    esac
    for kv in \${RS_CRE//,/ }; do
        [ "\${kv%%=*}" = "\$snap" ] && { echo "\${kv#*=}"; exit 0; }
    done
fi
exec "$GREAL" "\$@"
SHIM
cat > "$RSHIM/ssh" <<SHIM
#!/bin/bash
cmd="\${!#}"
printf '%s\n' "\$cmd" >> "$RSHIM/ssh.log"
case "\$cmd" in *"'get'"*"'creation'"*) [ -n "\${RS_SSH_FAIL:-}" ] && { echo "ssh: connect to host shimhost port 22: Connection refused" >&2; exit 255; } ;; esac
PATH="$RSHIM:\$PATH" exec bash -c "\$cmd"
SHIM
chmod +x "$RSHIM/zfs" "$RSHIM/ssh"
rs_case() {   # <dataset> <entry prefix: "" local | "root@shimhost:" remote> <tiers...> -> "rc|destroys|snaps|ssh calls|named"
    local ds="$1" pre="$2"; shift 2
    : > "$RSHIM/destroys"; : > "$RSHIM/ssh.log"
    local err
    err=$(PATH="$RSHIM:$PATH" "$DELSNAPS" -G "$pre$POOL/$ds" "auto_" "$@" 2>&1 >/dev/null); RC=$?
    printf '%s|%s|%s|%s|%s' "$RC" "$(grep -c . "$RSHIM/destroys")" "$(snaps_of "$ds")" \
        "$(grep -c . "$RSHIM/ssh.log")" "$(printf '%s' "$err" | grep -c "creation time unreadable for")"
}
# quarter to the hour: the buckets are calendar hours, a burst at RT-30m stays in one
RT=$(( ($(date +%s) + 7200) / 3600 * 3600 + 2700 ))
# Positive, single tier: three snapshots in one hour bucket (faked creation, so no
# bucket edge can split the burst) -> the newest survives, two go.
mkds rsone
mksnaps rsone auto_1 auto_2 auto_3
RSONE="$(RS_CRE="auto_1=$(( RT - 1820 )),auto_2=$(( RT - 1810 )),auto_3=$(( RT - 1800 ))" GFS_NOW=$RT rs_case rsone root@shimhost: -H24)"
check "-G remote (ssh shim), single tier: keeps the newest of the burst, deletes two, all through ssh" \
      "0|2|auto_3|0" "$(printf '%s' "$RSONE" | cut -d'|' -f1-3,5)"
[ "$(printf '%s' "$RSONE" | cut -d'|' -f4)" -gt 0 ] && rs_ssh=yes || rs_ssh=no
check "-G remote: the calls really went through ssh" "yes" "$rs_ssh"
# Positive, multi tier, exact ladder from faked creation times (GFS_NOW = T):
# a1 T-40d (outside H24+D7: deleted), a2 T-3d (a daily bucket), a3 T-5h-100s and
# a4 T-30m (two hourly buckets). Survivors a2 a3 a4, one destroy -- the same
# remote and local.
mkds rsmulti
mksnaps rsmulti auto_a1 auto_a2 auto_a3 auto_a4
RSCRE="auto_a1=$(( RT - 40*86400 )),auto_a2=$(( RT - 3*86400 )),auto_a3=$(( RT - 5*3600 - 100 )),auto_a4=$(( RT - 1800 ))"
check "-G remote, multi tier (H24 D7): exact survivors a2 a3 a4, one destroy (a1)" \
      "0|1|auto_a2 auto_a3 auto_a4|0" "$(RS_CRE="$RSCRE" GFS_NOW=$RT rs_case rsmulti root@shimhost: -H24 -D7 | cut -d'|' -f1-3,5)"
mkds rsmultil
mksnaps rsmultil auto_a1 auto_a2 auto_a3 auto_a4
check "-G local, the same multi-tier input: the same survivors as remote" \
      "0|1|auto_a2 auto_a3 auto_a4|0" "$(RS_CRE="$RSCRE" GFS_NOW=$RT rs_case rsmultil "" -H24 -D7 | cut -d'|' -f1-3,5)"
# Fail closed over ssh: failed / empty / not a number / negative / partial (two of
# four) creation reads, and a transport failure on the read. Every case: rc 1, no
# destroy, every snapshot kept, the unreadable ones named.
mkds rsbad
mksnaps rsbad auto_1 auto_2 auto_3 auto_4
for m in fail empty text neg; do
    check "-G remote, creation read '$m' for one of four: rc 1, no destroy, all kept, named" \
          "1|0|auto_1 auto_2 auto_3 auto_4|1" "$(RS_BAD=auto_2 RS_MODE=$m GFS_NOW=$RT rs_case rsbad root@shimhost: -H24 | cut -d'|' -f1-3,5)"
done
check "-G remote, partial: two of four unreadable -> rc 1, no destroy, all kept (one error line names both)" \
      "1|0|auto_1 auto_2 auto_3 auto_4|1" "$(RS_BAD=auto_1,auto_3 RS_MODE=fail GFS_NOW=$RT rs_case rsbad root@shimhost: -H24 | cut -d'|' -f1-3,5)"
check "-G remote, ssh transport fails on the creation read (rc 255): rc 1, no destroy, all kept" \
      "1|0|auto_1 auto_2 auto_3 auto_4|1" "$(RS_SSH_FAIL=1 GFS_NOW=$RT rs_case rsbad root@shimhost: -H24 | cut -d'|' -f1-3,5)"
rm -rf "$RSHIM"

# --- #D15: a read dropped before the ssh version exchange is retried ------------
# sshd past MaxStartups closes the connection with kex_exchange_identification. The shim
# ssh fails the first D15_N calls whose command holds D15_ON, with D15_ERR (and D15_OUT
# on stdout first); a shim sleep makes the waits free. "calls" counts the D15_ON calls.
D15="$(mktemp -d)"
cat > "$D15/ssh" <<SHIM
#!/bin/bash
cmd="\${!#}"
case "\$cmd" in *"\$D15_ON"*)
    echo x >> "$D15/calls"
    if [ "\$(grep -c . "$D15/calls")" -le "\$D15_N" ]; then
        [ -z "\${D15_OUT:-}" ] || printf '%s\n' "\$D15_OUT"
        printf '%s\n' "\$D15_ERR" >&2; exit 255
    fi ;;
esac
exec bash -c "\$cmd"
SHIM
printf '#!/bin/bash\necho s >> "%s/sleeps"\n' "$D15" > "$D15/sleep"
chmod +x "$D15/ssh" "$D15/sleep"
D15_KEX='kex_exchange_identification: read: Connection reset by peer'
d15() {   # <dataset> <D15_ON> <D15_N> <D15_ERR> [D15_OUT] -> "rc|calls|sleeps|snapshots left|the reason is in the error"
    local ds="$1" err rc; : > "$D15/calls"; : > "$D15/sleeps"
    mkds "$ds"; mksnaps "$ds" auto_1 auto_2 auto_3
    err=$(PATH="$D15:$PATH" D15_ON="$2" D15_N="$3" D15_ERR="$4" D15_OUT="${5:-}" \
        "$DELSNAPS" "root@shimhost:$POOL/$ds" "auto_" "-M${D15_KEEP:-1}" 2>&1 >/dev/null); rc=$?
    printf '%s|%s|%s|%s|%s' "$rc" "$(grep -c . "$D15/calls")" "$(grep -c . "$D15/sleeps")" "$(snaps_of "$ds")" \
        "$(printf '%s\n' "$err" | grep 'could not list snapshots' | grep -cF -- "it said: $4")"
}
D15_LIST="'-t' 'snapshot'"
check "#D15 the listing is dropped once: retried, the prune is done" \
      "0|2|1|auto_3|0" "$(d15 d15a "$D15_LIST" 1 "$D15_KEX")"
check "#D15 dropped every time: 3 attempts, rc 1, nothing deleted, ssh's reason in the error" \
      "1|3|2|auto_1 auto_2 auto_3|1" "$(d15 d15b "$D15_LIST" 9 "$D15_KEX")"
check "#D15 a refused connection is not retried (control), its reason is in the error" \
      "1|1|0|auto_1 auto_2 auto_3|1" "$(d15 d15c "$D15_LIST" 9 'ssh: connect to host shimhost port 22: Connection refused')"
check "#D15 a connection reset half way through the listing is not retried: rc 1, nothing deleted" \
      "1|1|0|auto_1 auto_2 auto_3|1" "$(d15 d15d "$D15_LIST" 9 'client_loop: send disconnect: Connection reset by peer' "$POOL/d15d@auto_1")"
# Part of a listing must never stand before a second listing (REV-20261231-B53 F1).
check "#D15 dropped once with part of the listing printed: not retried, rc 1, the two newest stay" \
      "1|1|0|auto_1 auto_2 auto_3|1" "$(D15_KEEP=2 d15 d15f "$D15_LIST" 1 "$D15_KEX" "$POOL/d15f@auto_1"$'\n'"$POOL/d15f@auto_2")"
D15_R="$(d15 d15e "'destroy'" 1 "$D15_KEX")"
check "#D15 a dropped destroy is not sent again: no wait, rc 1" "1|0" "$(printf '%s' "$D15_R" | cut -d'|' -f1,3)"
rm -rf "$D15"

# --- REV-20261104-186 F2/F3: unreadable creation time, failed -R walk ---------
# A shim zfs first on PATH (the -G shim's shape) breaks ONE thing and passes the rest
# to the real zfs, recording each destroy:
#   F2: `get ... creation` for the object whose name ends in @/# + $F_BAD (fail/empty/text);
#   F3: `list ... -r <root>` -- fail (rc 1 after printing the root and one child),
#       noroot (rc 0, children only), outside (rc 0, a dataset from another tree too).
FSHIM="$(mktemp -d)"; FREAL="$(command -v zfs)"
cat > "$FSHIM/zfs" <<SHIM
#!/bin/bash
if [ "\$1" = destroy ]; then echo "destroy \$*" >> "$FSHIM/destroys"; fi
last="\${!#}"
if [ "\$1 \$2 \$3 \$4 \$5 \$6" = "get -H -p -o value creation" ] && [ -n "\${F_BAD:-}" ]; then
    case "\$last" in *"@\$F_BAD"|*"#\$F_BAD")
        case "\$F_MODE" in
            fail)  echo "cannot open '\$last': permission denied" >&2; exit 1 ;;
            empty) exit 0 ;;
            text)  echo "-"; exit 0 ;;
        esac ;;
    esac
fi
if [ "\$1" = list ] && [ -n "\${F_WALK:-}" ] && printf '%s ' "\$@" | grep -q -- ' -r '; then
    case "\$F_WALK" in
        fail)    printf '%s\n%s\n' "\$last" "\$last/c1"; echo "cannot iterate: I/O error" >&2; exit 1 ;;
        emptyfail) echo "cannot iterate: I/O error" >&2; exit 1 ;;
        noroot)  printf '%s\n' "\$last/c1"; exit 0 ;;
        outside) printf '%s\n%s\n' "\$last" "${POOL}-other/x"; exit 0 ;;
        big)     "$FREAL" "\$@" || exit; yes "\$last" | head -n 4000; exit 0 ;;
    esac
fi
exec "$FREAL" "\$@"
SHIM
chmod +x "$FSHIM/zfs"
# Fake ssh for the remote -R case: runs the command locally through bash (the shim zfs
# stays first on PATH); with F_SSH255 set, a `list ... -r` call dies as a dead connection.
cat > "$FSHIM/ssh" <<SHIM
#!/bin/bash
cmd="\${!#}"
if [ -n "\${F_SSH255:-}" ]; then
    case "\$cmd" in *"'list'"*"'-r'"*) echo "ssh: connect to host shimhost port 22: Connection refused" >&2; exit 255 ;; esac
fi
PATH="$FSHIM:\$PATH" exec bash -c "\$cmd"
SHIM
chmod +x "$FSHIM/ssh"
f_run() {   # <args...> -> "rc|destroys"; stderr kept in $FSHIM/err
    : > "$FSHIM/destroys"
    PATH="$FSHIM:$PATH" "$DELSNAPS" "$@" >/dev/null 2>"$FSHIM/err"; RC=$?
    printf '%s|%s' "$RC" "$(grep -c . "$FSHIM/destroys")"
}

# F2, snapshot age mode: three old enough (-h0 after a 2 s sleep); the creation read of
# the middle one fails / is empty / is not a number -> the other two go, it stays,
# it is named, rc 1. On the old engine: rc 0 and the unreadable one silently "kept".
for m in fail empty text; do
    mkds "f2s$m"; mksnaps "f2s$m" auto_1 auto_2 auto_3; sleep 2
    r=$(F_BAD=auto_2 F_MODE=$m f_run "$POOL/f2s$m" "auto_" -h0)
    check "F2 age '$m': rc 1, two deleted, the unreadable kept and named" \
          "1|2|auto_2|1" "$r|$(snaps_of "f2s$m")|$(grep -c "creation time unreadable for snapshot $POOL/f2s$m@auto_2" "$FSHIM/err")"
done
# F2, bookmark mode: the same contract.
mkds f2b; mksnaps f2b seed_1
zfs bookmark "$POOL/f2b@seed_1" "$POOL/f2b#tgt-bad1" || exit 1
zfs bookmark "$POOL/f2b@seed_1" "$POOL/f2b#tgt-ok1" || exit 1
sleep 2
r=$(F_BAD=tgt-bad1 F_MODE=fail f_run -B "$POOL/f2b" "tgt-" -h0)
check "F2 bookmark: rc 1, the readable one deleted, the unreadable kept and named" \
      "1|1|tgt-bad1|1" "$r|$(marks_of f2b)|$(grep -c "creation time unreadable for bookmark $POOL/f2b#tgt-bad1" "$FSHIM/err")"
# Bookmark mode, empty and non-numeric creation reads (the snapshot loop has them too).
for m in empty text; do
    mkds "f2b$m"; mksnaps "f2b$m" seed_1
    zfs bookmark "$POOL/f2b$m@seed_1" "$POOL/f2b$m#tgt-bad1" || exit 1
    zfs bookmark "$POOL/f2b$m@seed_1" "$POOL/f2b$m#tgt-ok1" || exit 1
    sleep 2
    r=$(F_BAD=tgt-bad1 F_MODE=$m f_run -B "$POOL/f2b$m" "tgt-" -h0)
    check "F2 bookmark '$m': rc 1, the readable one deleted, the unreadable kept and named" \
          "1|1|tgt-bad1|1" "$r|$(marks_of "f2b$m")|$(grep -c "creation time unreadable for bookmark $POOL/f2b$m#tgt-bad1" "$FSHIM/err")"
done
# Positive control through the SAME shim, nothing broken: rc 0, all deleted.
mkds f2ok; mksnaps f2ok auto_1 auto_2; sleep 2
check "F2 control: shim, nothing broken -> rc 0, both deleted" \
      "0|2|" "$(f_run "$POOL/f2ok" "auto_" -h0)|$(snaps_of f2ok)"

# F3, -R walk: root + child c1, three snapshots each, keep 1 (-H1). A failed, rootless or
# out-of-tree listing prunes NOTHING (not even the root) and ends rc 1, named.
for w in fail noroot outside; do
    mkds "f3$w/c1"; mksnaps "f3$w" auto_1 auto_2 auto_3; mksnaps "f3$w/c1" auto_1 auto_2 auto_3
    r=$(F_WALK=$w f_run -R "$POOL/f3$w" "auto_" -H1)
    check "F3 -R walk '$w': rc 1, nothing deleted, all kept, named" \
          "1|0|auto_1 auto_2 auto_3|auto_1 auto_2 auto_3|1" \
          "$r|$(snaps_of "f3$w")|$(snaps_of "f3$w/c1")|$(grep -c -- "-R on $POOL/f3$w:" "$FSHIM/err")"
done
# F3, the walk fails (rc 1) with NO output at all: an empty list is not "no children".
mkds f3ef/c1; mksnaps f3ef auto_1 auto_2 auto_3; mksnaps f3ef/c1 auto_1 auto_2 auto_3
r=$(F_WALK=emptyfail f_run -R "$POOL/f3ef" "auto_" -H1)
check "F3 -R walk fails with no output: rc 1, nothing deleted, all kept, named" \
      "1|0|auto_1 auto_2 auto_3|auto_1 auto_2 auto_3|1" \
      "$r|$(snaps_of "f3ef")|$(snaps_of "f3ef/c1")|$(grep -c -- "-R on $POOL/f3ef:" "$FSHIM/err")"
# F3 over the REMOTE path: the walk's ssh dies (255) before printing anything.
mkds f3rm/c1; mksnaps f3rm auto_1 auto_2 auto_3; mksnaps f3rm/c1 auto_1 auto_2 auto_3
r=$(F_SSH255=1 f_run -R "root@shimhost:$POOL/f3rm" "auto_" -H1)
check "F3 -R remote, ssh 255 on the walk: rc 1, nothing deleted, all kept, named" \
      "1|0|auto_1 auto_2 auto_3|auto_1 auto_2 auto_3|1" \
      "$r|$(snaps_of "f3rm")|$(snaps_of "f3rm/c1")|$(grep -c -- "-R on root@shimhost:$POOL/f3rm:" "$FSHIM/err")"
# Control: the same remote tree through the same ssh shim, connection fine -> pruned to one.
mkds f3rok/c1; mksnaps f3rok auto_1 auto_2 auto_3; mksnaps f3rok/c1 auto_1 auto_2 auto_3
check "F3 remote control: ssh shim, walk intact -> rc 0, root and child keep the newest" \
      "0|4|auto_3|auto_3" "$(f_run -R "root@shimhost:$POOL/f3rok" "auto_" -H1)|$(snaps_of f3rok)|$(snaps_of f3rok/c1)"
# Positive control: the same tree through the shim, walk intact -> both pruned to one.
mkds f3ok/c1; mksnaps f3ok auto_1 auto_2 auto_3; mksnaps f3ok/c1 auto_1 auto_2 auto_3
check "F3 control: shim, walk intact -> rc 0, root and child keep the newest" \
      "0|4|auto_3|auto_3" "$(f_run -R "$POOL/f3ok" "auto_" -H1)|$(snaps_of f3ok)|$(snaps_of f3ok/c1)"
# U149: a COMPLETE walk longer than a pipe buffer (the real listing, then the root's
# line 4000 times, ~90 KiB). `printf | grep -q` took SIGPIPE after the first line and
# pipefail read the root as missing: rc 1, nothing pruned. Must prune like the control.
mkds f3big/c1; mksnaps f3big auto_1 auto_2 auto_3; mksnaps f3big/c1 auto_1 auto_2 auto_3
check "F3 U149: a complete walk over 64 KiB -> rc 0, root and child keep the newest" \
      "0|4|auto_3|auto_3" "$(F_WALK=big f_run -R "$POOL/f3big" "auto_" -H1)|$(snaps_of f3big)|$(snaps_of f3big/c1)"
rm -rf "$FSHIM"

# --- A-L8 (lab pve10, 2026-12-04): a relationship's prune before its first copy ---------
# The copy target does not exist yet. With -L (a relationship's cron job) ZFS's own
# "dataset does not exist" is a skip (rc 0, SKIPPED named) -- recursive and flat. Without
# -L (by hand) it stays an error. An existing dataset with -L is pruned as before.
AL8_RD="$(mktemp -d)"
al8() { RELATIONSHIPS_DIR="$AL8_RD" "$DELSNAPS" "$@" 2>&1 >/dev/null; echo "rc=$?"; }
r=$(al8 -R -L al8rel "$POOL/al8-nope" "auto_" -H24)
check "A-L8 -R -L, target absent: rc 0, SKIPPED names it" \
      "rc=0|1" "$(printf '%s' "$r" | tail -1)|$(printf '%s' "$r" | grep -c "SKIPPED: $POOL/al8-nope does not exist")"
r=$(al8 -L al8rel "$POOL/al8-nope" "auto_" -H24)
check "A-L8 flat -L, target absent: rc 0, SKIPPED names it" \
      "rc=0|1" "$(printf '%s' "$r" | tail -1)|$(printf '%s' "$r" | grep -c "SKIPPED: $POOL/al8-nope does not exist")"
r=$(al8 -R "$POOL/al8-nope" "auto_" -H24)
check "A-L8 control: without -L (by hand) an absent dataset is still an error" \
      "rc=1|0" "$(printf '%s' "$r" | tail -1)|$(printf '%s' "$r" | grep -c SKIPPED)"
mkds al8ok; mksnaps al8ok auto_1 auto_2 auto_3
r=$(al8 -L al8rel "$POOL/al8ok" "auto_" -H1)
check "A-L8 control: -L on an existing dataset prunes as before (keeps the newest)" \
      "rc=0|auto_3" "$(printf '%s' "$r" | tail -1)|$(snaps_of al8ok)"
rm -rf "$AL8_RD"

# --- #99 (a firm's first replica run, 2026-12-03): -A, the replica medium's prune -----
# A copy with nothing to send left <medium>/<source> uncreated; the prune's listing failed
# and the whole replica run was rc=1. -A (what gen-cron gives a replica's prune) skips an
# absent dataset like -L does, in the -M count mode the replica uses. Controls: an existing
# dataset is pruned as before; without -A the absent dataset is still an error.
r=$(al8 -A -R "$POOL/r99-nope" "replica_" -M12)
check "#99 -A -R, medium dataset absent: rc 0, SKIPPED names it" \
      "rc=0|1" "$(printf '%s' "$r" | tail -1)|$(printf '%s' "$r" | grep -c "SKIPPED: $POOL/r99-nope does not exist")"
r=$(al8 -A "$POOL/r99-nope" "replica_" -M12)
check "#99 flat -A, medium dataset absent: rc 0, SKIPPED names it" \
      "rc=0|1" "$(printf '%s' "$r" | tail -1)|$(printf '%s' "$r" | grep -c "SKIPPED: $POOL/r99-nope does not exist")"
mkds r99ok; mksnaps r99ok replica_1 replica_2 replica_3
r=$(al8 -A -R "$POOL/r99ok" "replica_" -M1)
check "#99 control: -A on an existing dataset prunes as before (keeps the newest)" \
      "rc=0|replica_3" "$(printf '%s' "$r" | tail -1)|$(snaps_of r99ok)"
r=$(al8 -R "$POOL/r99-nope" "replica_" -M12)
check "#99 control: the same prune without -A is still an error" \
      "rc=1|0" "$(printf '%s' "$r" | tail -1)|$(printf '%s' "$r" | grep -c SKIPPED)"

# --- #163 (owner 2026-12): log noise -----------------------------------------------
# zfs's own "cannot open ...: dataset does not exist" no longer precedes the SKIPPED line
# that says the same; without -A (a real error) it is still shown. A dataset with nothing of
# the family is a debug line (-v), not one log line per dataset and tier on every run.
r=$(al8 -A -R "$POOL/r163-nope" "replica_" -M12)
check "#163 -A -R, absent: SKIPPED only, no raw 'cannot open'" \
      "rc=0|1|0" "$(printf '%s' "$r" | tail -1)|$(printf '%s' "$r" | grep -c SKIPPED)|$(printf '%s' "$r" | grep -c 'cannot open')"
r=$(al8 -R "$POOL/r163-nope" "replica_" -M12)
check "#163 control: without -A the zfs message is still in the log" \
      "rc=1|1" "$(printf '%s' "$r" | tail -1)|$(printf '%s' "$r" | grep -c "cannot open '$POOL/r163-nope'")"
mkds r163none; mksnaps r163none other_1
r=$(al8 "$POOL/r163none" "replica_" -M1)
check "#163 nothing of the family: no log line" \
      "rc=0|0" "$(printf '%s' "$r" | tail -1)|$(printf '%s' "$r" | grep -c 'No snapshots found')"
r=$(al8 -v "$POOL/r163none" "replica_" -M1)
check "#163 control: -v still says it" \
      "rc=0|1" "$(printf '%s' "$r" | tail -1)|$(printf '%s' "$r" | grep -c 'No snapshots found for dataset')"

# --- summary ----------------------------------------------------------------

echo "--------------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
