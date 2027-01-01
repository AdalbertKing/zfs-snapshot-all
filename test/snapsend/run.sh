#!/bin/bash
# Integration tests for snapsend.sh / snapget.sh, run against REAL throwaway
# ZFS pools backed by sparse files.
#
# Scope: LOCAL mode only. The remote (ssh) path cannot be exercised on one
# machine by design -- validate_remote_host() aborts when the far end reports
# the same /etc/machine-id, which is exactly what an ssh-to-localhost test
# would hit. That guard is deliberate (it prevents a loopback "replication"
# that would silently overwrite the source), so these tests cover the transfer
# and selection logic that local mode shares with remote mode, and leave the
# ssh plumbing to live use.
#
# Requires: root + zfs + mbuffer (so: run on a PVE host, not the dev machine).
#
# SAFETY -- identical posture to test/delsnaps/run.sh: PID-suffixed pool name,
# abort if it already exists, STATS_LOG/LOCKDIR redirected to a temp dir, and
# an EXIT trap that destroys the pool even if a test fails midway.
#
# Usage: ./run.sh     (override the scripts under test with SNAPSEND=/SNAPGET=)
#        SUITE_ONLY=W5 ./run.sh   (one group of sections -- see below)

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${SUITE_REPO:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
SNAPSEND="${SNAPSEND:-$REPO/snapsend.sh}"
SNAPGET="${SNAPGET:-$REPO/snapget.sh}"

# SUITE_ONLY=<word>: run the preamble, the helpers, every section whose
# "# --- " header contains <word> (case-insensitive) and the summary -- nothing
# else. Measured on pve9 2026-11-13, with ZFS_PROGRESS_DIR isolated (below):
# SUITE_ONLY=W5 101 s for 31 checks, the whole suite 7m46s for 468. Use it
# while a change is being worked on; the
# whole suite still runs once on the final head before the PR. A section that
# reads state an earlier section left behind fails here and not in the full
# run: that is the section's defect, not the selector's.
if [ -n "${SUITE_ONLY:-}" ] && [ -z "${SUITE_FILTERED:-}" ]; then
    case "$SUITE_ONLY" in
        [!A-Za-z0-9]*|*[!A-Za-z0-9_.-]*) echo "SUITE_ONLY: a plain word starting with a letter or digit, not '$SUITE_ONLY'" >&2; exit 2 ;;
    esac
    only_f="$(mktemp)"
    # The word is matched against the header TITLE (after "# --- "), so it cannot
    # match the prefix every header shares; helpers and summary are always kept and
    # do not count as a match.
    awk -v w="$SUITE_ONLY" '
        /^# --- / { h = tolower(substr($0, 7)); keep = (h ~ /^(helpers|summary) /) || index(h, tolower(w)) > 0
                    if (keep && h !~ /^(helpers|summary) /) hit++ }
        !seen && /^# --- / { seen = 1 }
        !seen || keep
        END { if (!hit) exit 3 }' "${BASH_SOURCE[0]}" > "$only_f" \
        || { echo "SUITE_ONLY: no section header contains '$SUITE_ONLY'" >&2; rm -f "$only_f"; exit 2; }
    echo "SUITE_ONLY=$SUITE_ONLY: $(grep -c '^# --- ' "$only_f") of $(grep -c '^# --- ' "${BASH_SOURCE[0]}") sections (helpers and summary included)"
    SUITE_FILTERED=1 SUITE_REPO="$REPO" bash "$only_f"; only_rc=$?
    rm -f "$only_f"
    exit "$only_rc"
fi

[ -x "$SNAPSEND" ] || { echo "cannot find executable snapsend.sh at $SNAPSEND" >&2; exit 1; }
[ -x "$SNAPGET" ]  || { echo "cannot find executable snapget.sh at $SNAPGET" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo "must run as root (creates a zpool)" >&2; exit 1; }
command -v zpool   >/dev/null || { echo "zpool not found -- run this on a host with ZFS" >&2; exit 1; }
command -v mbuffer >/dev/null || { echo "mbuffer not found -- snapsend.sh refuses to run without it" >&2; exit 1; }

POOL="sendtest$$"
TMPD="$(mktemp -d)"
IMG="$TMPD/pool.img"

zpool list -H -o name 2>/dev/null | grep -qx "$POOL" && {
    echo "refusing to run: a pool named '$POOL' already exists" >&2; exit 1; }

# Named up here, not where it is created: the trap has to know about it even if
# the suite dies before reaching the compressed-send block, or an aborted run
# leaves a stray pool on a production host.
NOLZ4="nolz4test$$"

cleanup() {
    zpool destroy -f "$POOL" 2>/dev/null
    zpool destroy -f "$NOLZ4" 2>/dev/null
    zpool destroy -f "b42med$$" 2>/dev/null; zpool destroy -f "b42src$$" 2>/dev/null
    rm -rf "$TMPD"
}
trap cleanup EXIT

# The images are sparse. When the host's disk fills up under them the pools are SUSPENDED and a
# receive waits for ever (lab, 2026-12-22): refuse now instead.
free_mb=$(df -Pm "$TMPD" | awk 'NR == 2 { print $4 }')
[ "${free_mb:-0}" -ge 900 ] || { echo "refusing to run: ${free_mb:-?} MB free under $TMPD, the pool images need 900" >&2; exit 1; }
truncate -s 512M "$IMG"
zpool create -f -m none "$POOL" "$IMG" || { echo "zpool create failed" >&2; exit 1; }

export STATS_LOG="$TMPD/stats.log"
export LOCKDIR="$TMPD"
# Progress records too. Every transfer (snapget.sh/snapsend.sh transfer_data)
# reaps the progress directory with a
# grep and a stat per file, and every run of this suite used to leave ~80 new
# records (fresh pool name, fresh keys) in the host's real directory. On pve9
# that reached 2999 files: 9.7 s per engine call instead of 0.4 s, which made
# this suite 25-40 minutes long (measured 2026-11-13).
export ZFS_PROGRESS_DIR="$TMPD/progress"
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

# snapsend.sh builds target paths as "<TARGET_BASE>/<source dataset>", which is
# why production ends up with names like hdd/backups/pve1/rpool/data. Mirror
# that nesting here rather than inventing a flatter layout the script never
# actually produces.
BK="$POOL/bk"
tgt_of() { echo "$BK/$POOL/$1"; }

snaps_of() {
    zfs list -H -o name -s creation -t snapshot "$1" 2>/dev/null \
        | sed 's/.*@//' | tr '\n' ' ' | sed 's/ $//'
}

count_snaps() {
    zfs list -H -o name -t snapshot "$1" 2>/dev/null | wc -l
}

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

RC=0
run_send() { "$SNAPSEND" "$@" >/dev/null 2>&1; RC=$?; }
run_get()  { "$SNAPGET"  "$@" >/dev/null 2>&1; RC=$?; }

# Captured variants, only for the cases that need to inspect what a run
# actually PRINTED (a warning), not just its exit code or the resulting ZFS
# state -- every other case in this suite only needs the latter, hence two
# separate helpers rather than changing run_send/run_get themselves.
OUT=""
run_send_out() { OUT="$("$SNAPSEND" "$@" 2>&1)"; RC=$?; }
run_get_out()  { OUT="$("$SNAPGET"  "$@" 2>&1)"; RC=$?; }

# snapshot names are built from `date +%Y-%m-%d_%H-%M-%S`, so two runs inside
# the same second would collide on an identical name. Space them out.
tick() { sleep 1; }

echo "=== snapsend.sh / snapget.sh integration tests (pool: $POOL) ==="

# --- full send, then incremental --------------------------------------------

zfs create -p "$POOL/src" || exit 1
run_send -m "auto_" "$POOL/src" "$BK"
T="$(tgt_of src)"
check "full send: target dataset is created" "yes" \
      "$(zfs list -H -o name "$T" >/dev/null 2>&1 && echo yes || echo no)"
check "full send: exactly one snapshot lands on the target" "1" "$(count_snaps "$T")"
check "full send: exit 0" "0" "$RC"
check "full send: source and target hold the same snapshot" \
      "$(snaps_of "$POOL/src")" "$(snaps_of "$T")"

# A freshly created target must be canmount=noauto -- that is what keeps it
# unmounted across receive's mount/unmount cycle and makes non-root delegated
# receive possible at all.
check "full send: target is created with canmount=noauto" "noauto" \
      "$(zfs get -H -o value canmount "$T")"

# --- structured (JSON-lines) stats log ---------------------------------------
# STATS_LOG moved from "key=value" free text to one JSON object per line so it
# can be queried with `jq` instead of regexed. Pin: valid JSON, and that
# duration_s/resumed keep JSON-native types (number/boolean) rather than
# becoming quoted strings that would need re-parsing anyway.
STATS_LAST="$(tail -1 "$STATS_LOG")"
if command -v jq >/dev/null 2>&1; then
    check "stats log: latest line is valid JSON" "0" \
          "$(echo "$STATS_LAST" | jq -e . >/dev/null 2>&1; echo $?)"
    check "stats log: dataset field round-trips the full send" "$POOL/src" \
          "$(echo "$STATS_LAST" | jq -r .dataset)"
    check "stats log: status field round-trips" "success" \
          "$(echo "$STATS_LAST" | jq -r .status)"
    check "stats log: duration_s is a JSON number, not a quoted string" "number" \
          "$(echo "$STATS_LAST" | jq -r '.duration_s | type')"
    check "stats log: resumed is a JSON boolean, not the string yes/no" "boolean" \
          "$(echo "$STATS_LAST" | jq -r '.resumed | type')"
else
    echo "SKIP stats log JSON checks (jq not installed)"
fi

tick
run_send -m "auto_" "$POOL/src" "$BK"
check "incremental: second run adds the new snapshot" "2" "$(count_snaps "$T")"
check "incremental: target still matches source exactly" \
      "$(snaps_of "$POOL/src")" "$(snaps_of "$T")"

# --- incrementals carry intermediate snapshots ------------------------------

# This is the property pve0's whole archive design leans on: when a common base
# exists, snapsend sends `zfs send -I <base> <newest>`, which drags along EVERY
# snapshot in between -- so tiers created on the source between two runs (daily,
# weekly, ...) still reach the archive even though only the newest is named.
#
# The naming trap this used to have: the CLI's -I *flag* did NOT control this
# -- it selected -R full-history behaviour on a FULL send, while incrementals
# used -I unconditionally regardless of the flag. Resolved: that flag is now
# -H, and -i has the literal zfs meaning instead -- pass -i to get
# `zfs send -i` (diff only) on an incremental, exactly like the real command.
# No flag at all still means -I (all intermediates), same as always.
zfs create -p "$POOL/mid" || exit 1
run_send -m "auto_" "$POOL/mid" "$BK"
TM="$(tgt_of mid)"
tick; zfs snapshot "$POOL/mid@tier_daily"
tick; zfs snapshot "$POOL/mid@tier_weekly"
tick
run_send -m "auto_" "$POOL/mid" "$BK"
check "incremental: intermediate tier snapshots ride along" "yes" \
      "$(zfs list -H -o name -t snapshot "$TM" | grep -q '@tier_daily' \
         && zfs list -H -o name -t snapshot "$TM" | grep -q '@tier_weekly' \
         && echo yes || echo no)"

# --- -i : skip intermediates, send only the diff to newest ------------------
# The mirror image of the test above: same setup, but -i must NOT carry the
# intermediate tier snapshots -- only the base (already on the target from the
# first send) and the newest land.
zfs create -p "$POOL/skipmid" || exit 1
run_send -m "auto_" "$POOL/skipmid" "$BK"
TSM="$(tgt_of skipmid)"
tick; zfs snapshot "$POOL/skipmid@tier_daily"
tick; zfs snapshot "$POOL/skipmid@tier_weekly"
tick; zfs snapshot "$POOL/skipmid@tier_final"
run_send -i -e "$POOL/skipmid" "$BK"
check "-i: exit code 0" "0" "$RC"
check "-i: intermediate tiers do NOT ride along" "no" \
      "$(zfs list -H -o name -t snapshot "$TSM" | grep -q '@tier_daily' \
         && echo yes || echo no)"
check "-i: the newest still lands" "yes" \
      "$(zfs list -H -o name -t snapshot "$TSM" | grep -q '@tier_final' && echo yes || echo no)"

# -i combined with -r: one atomic recursive stream, and the SAME elision
# applies tree-wide -- base and newest on every dataset in the subtree,
# intermediates on none. (Live-verified once already during design; pinned
# here so it stays true.)
zfs create -p "$POOL/skiprec" || exit 1
zfs create -p "$POOL/skiprec/child" || exit 1
run_send -r -m "auto_" "$POOL/skiprec" "$BK"
TSR="$(tgt_of skiprec)"
tick; zfs snapshot -r "$POOL/skiprec@mid"
tick; zfs snapshot -r "$POOL/skiprec@newest"
run_send -r -i -e "$POOL/skiprec" "$BK"
check "-i -r: parent skips the intermediate" "no" \
      "$(zfs list -H -o name -t snapshot "$TSR" | grep -q '@mid' && echo yes || echo no)"
check "-i -r: child skips the intermediate too" "no" \
      "$(zfs list -H -o name -t snapshot "$TSR/child" | grep -q '@mid' && echo yes || echo no)"
check "-i -r: parent still gains the newest" "yes" \
      "$(zfs list -H -o name -t snapshot "$TSR" | grep -q '@newest' && echo yes || echo no)"
check "-i -r: child still gains the newest" "yes" \
      "$(zfs list -H -o name -t snapshot "$TSR/child" | grep -q '@newest' && echo yes || echo no)"

# --- -T : auto-catch-up threshold --------------------------------------------
# The mechanism measures elapsed time against the dataset's OWN observed
# interval, so it is unit-agnostic -- a real gap of a couple of seconds
# between snapshots stands in for "hours" exactly as well as an actual hour
# would, letting this run in a normal test suite instead of waiting.
zfs create -p "$POOL/thresh" || exit 1
run_send -m "auto_" "$POOL/thresh" "$BK"
TT="$(tgt_of thresh)"
tick; zfs snapshot "$POOL/thresh@t2"
tick; zfs snapshot "$POOL/thresh@t3"
tick; zfs snapshot "$POOL/thresh@t4"
tick

# A high threshold: elapsed time since the common base is nowhere near
# threshold * own-interval, so -T must stand down and every intermediate
# still rides along, same as the default. -e with no -m: t2/t3/t4 don't carry
# the "auto_" prefix the first snapshot did, so a -m filter here would hide
# them from -e entirely and make this a no-op "already exists" skip instead
# of a real send -- bare -e picks the true newest regardless of name.
run_send -e -T 1000 "$POOL/thresh" "$BK"
check "-T high threshold: stands down, exit 0" "0" "$RC"
check "-T high threshold: intermediates still ride along" "yes" \
      "$(zfs list -H -o name -t snapshot "$TT" | grep -q '@t2' && echo yes || echo no)"

# Reset the target back to just the base and try again with a threshold of 1:
# more than 1 of the dataset's own (few-second) intervals has clearly elapsed,
# so -T must trigger and behave exactly like an explicit -i would.
zfs destroy -R "$TT"
FIRST_TT="$(zfs list -H -o name -s creation -t snapshot "$POOL/thresh" | head -1 | sed 's/.*@//')"
zfs send "$POOL/thresh@$FIRST_TT" | zfs recv -o canmount=noauto "$TT"
run_send -e -T 1 "$POOL/thresh" "$BK"
check "-T low threshold: triggers catch-up, exit 0" "0" "$RC"
check "-T low threshold: intermediates do NOT ride along" "no" \
      "$(zfs list -H -o name -t snapshot "$TT" | grep -q '@t2' && echo yes || echo no)"
check "-T low threshold: the newest still lands" "yes" \
      "$(zfs list -H -o name -t snapshot "$TT" | grep -q '@t4' && echo yes || echo no)"

# An explicit -i always wins over -T's inference -- -T must not even attempt
# its measurement once -i is already given.
zfs create -p "$POOL/threshwin" || exit 1
run_send -m "auto_" "$POOL/threshwin" "$BK"
TTW="$(tgt_of threshwin)"
tick; zfs snapshot "$POOL/threshwin@mid"
tick; zfs snapshot "$POOL/threshwin@newest"
run_send -e -i -T 1000 "$POOL/threshwin" "$BK"
check "-i wins over -T: intermediates skipped despite a stand-down threshold" "no" \
      "$(zfs list -H -o name -t snapshot "$TTW" | grep -q '@mid' && echo yes || echo no)"

# --- -e : use an existing snapshot instead of creating one ------------------

zfs create -p "$POOL/ex" || exit 1
zfs snapshot "$POOL/ex@auto_first"
run_send -e -m "auto_" "$POOL/ex" "$BK"
check "-e: sends an existing snapshot without creating a new one" \
      "auto_first" "$(snaps_of "$POOL/ex")"
check "-e: that snapshot reached the target" "auto_first" "$(snaps_of "$(tgt_of ex)")"

# -m under -e is a FILTER over existing snapshots, not a name to create. The
# newest snapshot matching the prefix wins -- not the newest snapshot overall.
# This is how per-tier anchoring works in production, where an archive run is
# pinned to automated_hourly_ even though newer daily/weekly snapshots exist.
zfs create -p "$POOL/anchor" || exit 1
zfs snapshot "$POOL/anchor@automated_hourly_1"
tick; zfs snapshot "$POOL/anchor@automated_daily_1"
run_send -e -m "automated_hourly_" "$POOL/anchor" "$BK"
check "-e -m: anchors on the newest snapshot MATCHING the prefix, not the newest overall" \
      "automated_hourly_1" "$(snaps_of "$(tgt_of anchor)")"

zfs create -p "$POOL/nomatch" || exit 1
zfs snapshot "$POOL/nomatch@other_1"
run_send -e -m "automated_hourly_" "$POOL/nomatch" "$BK"
check "-e -m: no snapshot matching the prefix is an error, not a silent full send" \
      "1" "$RC"

# --- no -m: warned, not rejected ---------------------------------------------
# A missing prefix is legal -- the resulting snapshot just cannot be matched by
# any pattern-based delsnaps.sh retention job afterwards, so it accumulates
# forever unless something specifically targets it. Warned at verbosity 0 (a
# default cron run is the one place this mistake survives unnoticed), same
# reasoning as the container-parent warning.

zfs create -p "$POOL/nom1" || exit 1
run_send_out "$POOL/nom1" "$BK"
check "no -m: exit 0" "0" "$RC"
check "no -m: the warning fired" "1" "$(printf '%s' "$OUT" | grep -c 'no -m given')"
check "no -m: the new snapshot has a bare timestamp, no prefix" "1" \
      "$(zfs list -H -o name -t snapshot "$POOL/nom1" 2>/dev/null | grep -cE '@[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}$')"

# -e with no -m must NOT warn: nothing new is being created here at all -- the
# newest snapshot on the dataset is picked up as-is, even one this tool never
# made (a manual `zfs snapshot`, another tool entirely). That is deliberate
# flexibility, not an oversight, so it gets no warning.
zfs create -p "$POOL/nom2" || exit 1
zfs snapshot "$POOL/nom2@made_by_something_else"
tick
run_send_out -e "$POOL/nom2" "$BK"
check "-e with no -m: exit 0" "0" "$RC"
check "-e with no -m: does NOT warn (existing snapshot reused, nothing created)" "0" \
      "$(printf '%s' "$OUT" | grep -c 'no -m given')"
check "-e with no -m: the pre-existing snapshot was the one sent" \
      "made_by_something_else" "$(snaps_of "$(tgt_of nom2)")"

# Baseline: -m given at all suppresses the warning, obviously.
zfs create -p "$POOL/nom3" || exit 1
run_send_out -m "auto_" "$POOL/nom3" "$BK"
check "-m given: does not warn" "0" "$(printf '%s' "$OUT" | grep -c 'no -m given')"

# A run that cannot succeed must not touch the target at all. process_dataset
# resolves the source snapshot BEFORE creating (or, under -f, destroying) the
# target, so a wrong -m prefix leaves nothing behind.
check "-e -m: a doomed run does not even create the target dataset" "no" \
      "$(zfs list -H -o name "$(tgt_of nomatch)" >/dev/null 2>&1 && echo yes || echo no)"

# --- local snapshot-only mode (no target argument) --------------------------

# One-argument form: snapshot in place, no transfer. This is what the relay
# host's config generates.
zfs create -p "$POOL/localonly" || exit 1
run_send -m "auto_" "$POOL/localonly"
check "local-only: creates a snapshot with no target argument" "1" \
      "$(count_snaps "$POOL/localonly")"
check "local-only: exit 0" "0" "$RC"

# --- -r recursion -----------------------------------------------------------

# Regression guard for a real production bug: an annual job was missing -r, so
# it snapshotted only the (empty) parent and never the VM disks underneath.
# Without -r the child MUST stay untouched; with -r it MUST be included.
zfs create -p "$POOL/norec/child" || exit 1
run_send -m "auto_" "$POOL/norec"
check "no -r: parent is snapshotted" "1" "$(count_snaps "$POOL/norec")"
check "no -r: child is NOT snapshotted (the missing-flag bug)" "0" \
      "$(count_snaps "$POOL/norec/child")"

zfs create -p "$POOL/rec/child" || exit 1
run_send -r -m "auto_" "$POOL/rec"
check "-r: parent is snapshotted" "1" "$(count_snaps "$POOL/rec")"
check "-r: child is snapshotted too" "1" "$(count_snaps "$POOL/rec/child")"

# --- idempotency ------------------------------------------------------------

# Re-sending when the target already holds the newest snapshot must be a
# no-op success, not an error and not a redundant transfer.
zfs create -p "$POOL/idem" || exit 1
zfs snapshot "$POOL/idem@auto_1"
run_send -e -m "auto_" "$POOL/idem" "$BK"
run_send -e -m "auto_" "$POOL/idem" "$BK"
check "idempotent: re-sending the same snapshot exits 0" "0" "$RC"
check "idempotent: target still holds exactly one snapshot" "1" \
      "$(count_snaps "$(tgt_of idem)")"

# --- dry run ----------------------------------------------------------------

zfs create -p "$POOL/dry" || exit 1
zfs snapshot "$POOL/dry@auto_1"
run_send -n -m "auto_" "$POOL/dry" "$BK"
check "dry-run: creates no snapshot on the source" "1" "$(count_snaps "$POOL/dry")"
check "dry-run: creates no target dataset" "no" \
      "$(zfs list -H -o name "$(tgt_of dry)" >/dev/null 2>&1 && echo yes || echo no)"

# --- force full send guards -------------------------------------------------

# -f destroys the target before re-sending. If the target carries snapshots
# reserved by Proxmox VE, that destroy would break replication/migration in a
# way this tool cannot repair -- so it must refuse and leave everything intact.
zfs create -p "$POOL/prot" || exit 1
zfs snapshot "$POOL/prot@auto_1"
run_send -e -m "auto_" "$POOL/prot" "$BK"
TP="$(tgt_of prot)"
zfs snapshot "$TP@__replicate_101-0_1"
run_send -f -e -m "auto_" "$POOL/prot" "$BK"
check "-f: refuses when the target holds a Proxmox-reserved snapshot" "1" "$RC"
check "-f: the reserved snapshot is still there after the refusal" "yes" \
      "$(zfs list -H -o name -t snapshot "$TP" | grep -q '@__replicate_' && echo yes || echo no)"

# On a clean target -f must actually work: wipe and re-send.
zfs create -p "$POOL/forced" || exit 1
zfs snapshot "$POOL/forced@auto_1"
run_send -e -m "auto_" "$POOL/forced" "$BK"
tick; zfs snapshot "$POOL/forced@auto_2"
run_send -f -e -m "auto_" "$POOL/forced" "$BK"
check "-f: rebuilds a clean target from scratch" "0" "$RC"
check "-f: target holds only the freshly sent snapshot" "auto_2" \
      "$(snaps_of "$(tgt_of forced)")"

# Regression guard for a destructive ordering bug: -f destroys the target
# before re-sending, and the source snapshot used to be resolved only AFTER
# that. So `-f -e -m <prefix matching nothing>` wiped every snapshot and all
# data on the target and only then failed with "no source snapshots matching
# message" -- the backup was gone until the next successful full send.
# Verified destructive on a live pool before the fix.
zfs create -p "$POOL/fsafe" || exit 1
zfs snapshot "$POOL/fsafe@auto_1"
run_send -e -m "auto_" "$POOL/fsafe" "$BK"
TF="$(tgt_of fsafe)"
run_send -f -e -m "NO_SUCH_PREFIX_" "$POOL/fsafe" "$BK"
check "-f: a doomed run exits 1 without destroying the target" "1" "$RC"
check "-f: the existing backup survives a doomed forced run" "auto_1" "$(snaps_of "$TF")"

# --- missing source ---------------------------------------------------------

run_send -m "auto_" "$POOL/does-not-exist" "$BK"
check "missing source dataset exits 1" "1" "$RC"

# --- snapget.sh (pull direction, local mode) --------------------------------

# snapget.sh v2.61+ is symmetric with snapsend.sh, not opposite-assigned:
# whichever side is READ is given literally (arg1); whichever side is
# WRITTEN gets an optional base for relocation (arg2, never a host prefix).
#
#   snapsend.sh <source>          <target-base>  -> target = <target-base>/<source>
#   snapget.sh  <literal-source>  <local-base>    -> target = <local-base>/<literal-source>
#
# So arg1 is always the dataset that gets READ in both scripts; arg2 is
# always the dataset that gets WRITTEN, relocatable via base in both. Pinning
# it here because getting it backwards is an easy and expensive mistake, and
# the failure is silent-ish: it just reports a missing source.
SRCBASE="$POOL/origin"
# v2.61 flip: arg1 is the literal source (created below at $SRCBASE/$POOL/<leaf>,
# unchanged from before), arg2 is now a LOCAL_BASE for relocation, not a base
# used to locate the source. Every pulled target through this whole section
# therefore lands at $PULLED/$SRCBASE/$POOL/<leaf> instead of the old bare
# $POOL/<leaf> -- defined once here, used by every case below.
LOCALPULL="$POOL/lp"
PULLED="$LOCALPULL/$SRCBASE"
zfs create -p "$SRCBASE/$POOL/pull" || exit 1
zfs snapshot "$SRCBASE/$POOL/pull@auto_1"
run_get -e -m "auto_" "$SRCBASE/$POOL/pull" "$LOCALPULL"
check "snapget: local pull lands the snapshot on the local target" "auto_1" \
      "$(snaps_of "$PULLED/$POOL/pull")"
check "snapget: exit 0" "0" "$RC"
check "snapget: target is created with canmount=noauto" "noauto" \
      "$(zfs get -H -o value canmount "$PULLED/$POOL/pull")"

tick; zfs snapshot "$SRCBASE/$POOL/pull@auto_2"
run_get -e -m "auto_" "$SRCBASE/$POOL/pull" "$LOCALPULL"
check "snapget: incremental pull adds the new snapshot" "auto_1 auto_2" \
      "$(snaps_of "$PULLED/$POOL/pull")"

zfs create -p "$SRCBASE/$POOL/pullnomatch" || exit 1
zfs snapshot "$SRCBASE/$POOL/pullnomatch@other_1"
run_get -e -m "automated_hourly_" "$SRCBASE/$POOL/pullnomatch" "$LOCALPULL"
check "snapget: no snapshot matching the prefix is an error" "1" "$RC"

# --- snapget mirror of the no -m warning -------------------------------------
GNOM1="$SRCBASE/$POOL/gnom1"
zfs create -p "$GNOM1" || exit 1
run_get_out "$GNOM1" "$LOCALPULL"
check "snapget no -m: exit 0" "0" "$RC"
check "snapget no -m: the warning fired" "1" "$(printf '%s' "$OUT" | grep -c 'no -m given')"

GNOM2="$SRCBASE/$POOL/gnom2"
zfs create -p "$GNOM2" || exit 1
zfs snapshot "${GNOM2}@made_by_something_else"
tick
run_get_out -e "$GNOM2" "$LOCALPULL"
check "snapget -e with no -m: does NOT warn" "0" "$(printf '%s' "$OUT" | grep -c 'no -m given')"
check "snapget -e with no -m: the pre-existing snapshot was the one pulled" \
      "made_by_something_else" "$(snaps_of "$PULLED/$POOL/gnom2")"
# #D6c (2026-12-09): the completion line names the stream kind and its size -- a replica
# run's log said only "Transfer completed successfully" (field, a 3 h dataset unexplained).
# Before: the line ended at "successfully", so both greps below found 0. The line is log
# level 1, so this run is the same pull again with -v (a no-op transfer is not a line).
zfs destroy -r "$PULLED/$POOL/gnom2" 2>/dev/null
run_get_out -v 1 -e "$GNOM2" "$LOCALPULL"
check "snapget #D6c: a first copy says full and its size" "1" \
      "$(printf '%s' "$OUT" | grep -cE 'Transfer completed successfully \(full, ([0-9.]+ [KMGTP]?i?B|size not measured)\)')"
zfs snapshot "${GNOM2}@made_by_something_else_2"
tick
run_get_out -v 1 -e "$GNOM2" "$LOCALPULL"
check "snapget #D6c: the next copy says incremental from its base" "1" \
      "$(printf '%s' "$OUT" | grep -cF 'Transfer completed successfully (incremental from made_by_something_else,')"
check "snapget: a doomed run does not create the local target" "no" \
      "$(zfs list -H -o name "$PULLED/$POOL/pullnomatch" >/dev/null 2>&1 && echo yes || echo no)"

# snapget carries the same -f ordering fix as snapsend; keep both guarded.
run_get -f -e -m "NO_SUCH_PREFIX_" "$SRCBASE/$POOL/pull" "$LOCALPULL"
check "snapget -f: a doomed forced run leaves the local target intact" "auto_1 auto_2" \
      "$(snaps_of "$PULLED/$POOL/pull")"

# --- bookmark-backed incremental fallback ------------------------------------
# Bookmarks store only a snapshot's txg+GUID (no data blocks), so `zfs send -i`
# can still compute a diff against one after the snapshot itself is gone. This
# is what saves a run from falling back to FULL once the common-base snapshot
# has already been pruned off the source (e.g. pvesr's ~12h retention window).
#
# The key functional signal, used instead of grepping log text: `zfs recv`
# always runs with -F (forced rollback). If the bookmark match fails and the
# run falls through to a plain FULL send, -F rolls the target back to hold
# ONLY the incoming snapshot. If the bookmark match succeeds, the send is a
# real `-i` incremental, which does not roll back -- the target keeps its
# prior history AND gains the new snapshot. So "does the old snapshot survive
# alongside the new one" is a reliable proxy for "was the bookmark used."

zfs create -p "$POOL/bm1" || exit 1
zfs snapshot "$POOL/bm1@a"
run_send -e "$POOL/bm1" "$BK"
BM1T="$(tgt_of bm1)"
check "bookmark: first send lands @a on target" "a" "$(snaps_of "$BM1T")"

zfs destroy "$POOL/bm1@a"
tick
zfs snapshot "$POOL/bm1@c"
# U43: the push dry run plans the bookmark increment too (twin of the snapget check).
OUT="$("$SNAPSEND" -n -e "$POOL/bm1" "$BK" 2>&1)"
check "bookmark: push dry run (-n) plans INCREMENTAL from the bookmark, not FULL (U43)" "1" \
      "$(printf '%s\n' "$OUT" | grep -cE '^PLAN=INCREMENTAL base=[^ ]*#')"
run_send -e "$POOL/bm1" "$BK"
check "bookmark: exit 0 even though the common-base snapshot is gone from source" "0" "$RC"
check "bookmark: target keeps @a AND gains @c (incremental via bookmark, not a forced-rollback full)" "a c" \
      "$(snaps_of "$BM1T")"
check "bookmark: source bookmark GUID now matches the newly sent @c" \
      "$(zfs get -H -p -o value guid "$POOL/bm1@c")" \
      "$(zfs list -H -t bookmark -o guid "$POOL/bm1" 2>/dev/null | head -1)"

# A BOOKMARK NEWER THAN THE COMMON SNAPSHOT WINS (2026-11-11). The source's
# retention pruned the newest copied snapshot (@h1) during a collector outage,
# while an OLDER one (@d1) survives on both ends and the source made @d2 in the
# meantime. The engines used to take @d1 as the base and the backup landing
# discarded @h1 on the target with recv -F, although the bookmark still carried
# @h1's GUID. Now: -i from the bookmark to @d2 (the bridge: -I cannot start at a
# bookmark), then -I to @h2 -- the target keeps @h1 and gains both.
# Negative control, main before the fix: "d1 d2 h2".
zfs create -p "$POOL/bm3" || exit 1
zfs snapshot "$POOL/bm3@d1"; run_send -e "$POOL/bm3" "$BK"
tick; zfs snapshot "$POOL/bm3@h1"; run_send -e "$POOL/bm3" "$BK"
BM3T="$(tgt_of bm3)"
zfs destroy "$POOL/bm3@h1"
tick; zfs snapshot "$POOL/bm3@d2"
tick; zfs snapshot "$POOL/bm3@h2"
run_send -e "$POOL/bm3" "$BK"
check "bookmark newer than common (push): exit 0" "0" "$RC"
check "bookmark newer than common (push): target keeps @h1, gains @d2 (bridge) and @h2" "d1 h1 d2 h2" \
      "$(snaps_of "$BM3T")"

# The same on a pull (snapget.sh), the twin above with the sides swapped.
zfs create -p "$POOL/origin/$POOL/bm4" || exit 1
zfs snapshot "$POOL/origin/$POOL/bm4@d1"; run_get -e "$POOL/origin/$POOL/bm4" "$POOL/lp"
tick; zfs snapshot "$POOL/origin/$POOL/bm4@h1"; run_get -e "$POOL/origin/$POOL/bm4" "$POOL/lp"
zfs destroy "$POOL/origin/$POOL/bm4@h1"
tick; zfs snapshot "$POOL/origin/$POOL/bm4@d2"
tick; zfs snapshot "$POOL/origin/$POOL/bm4@h2"
run_get -e "$POOL/origin/$POOL/bm4" "$POOL/lp"
check "bookmark newer than common (pull): exit 0" "0" "$RC"
check "bookmark newer than common (pull): target keeps @h1, gains @d2 (bridge) and @h2" "d1 h1 d2 h2" \
      "$(snaps_of "$POOL/lp/$POOL/origin/$POOL/bm4")"

# The same situation seen by -n, and a pvesr snapshot right after the bookmark.
# The plan must name the bookmark as the base, as the run does (it used to
# plan the older common @d1). The bridge must skip __replicate_*: pvesr renames
# or destroys those on every sync, so the bridge is @d2 and the pvesr snapshot
# never reaches the target. Negative control without the fix: base=...@d1 and
# "d1 h1 __replicate_100-0_1 d2 h2".
zfs create -p "$POOL/bm5" || exit 1
zfs snapshot "$POOL/bm5@d1"; run_send -e "$POOL/bm5" "$BK"
tick; zfs snapshot "$POOL/bm5@h1"; run_send -e "$POOL/bm5" "$BK"
zfs destroy "$POOL/bm5@h1"
tick; zfs snapshot "$POOL/bm5@__replicate_100-0_1"
tick; zfs snapshot "$POOL/bm5@d2"
tick; zfs snapshot "$POOL/bm5@h2"
check "bookmark newer than common: -n plans from the bookmark, not @d1" "1" \
      "$("$SNAPSEND" -n -e "$POOL/bm5" "$BK" 2>/dev/null | grep -c "^PLAN=INCREMENTAL base=$POOL/bm5#")"
run_send -e "$POOL/bm5" "$BK"
check "bookmark newer than common: the bridge skips pvesr's __replicate_" "d1 h1 d2 h2" \
      "$(snaps_of "$(tgt_of bm5)")"

# A bookmark whose GUID does NOT match the target's current head (e.g. someone
# rebuilt the target independently) must never be trusted on a name-only
# guess -- it must be silently skipped, falling through to the normal
# no-common-base path exactly like having no bookmark at all.
#
# That fallback path is a PLAIN full send (no -f), which -- pre-existing
# behaviour, nothing to do with bookmarks -- cannot land in a target that
# already holds unrelated snapshots: `zfs receive -F` only rolls back
# uncommitted filesystem changes, it does not destroy foreign snapshots the
# way -f's explicit destroy+recreate does. So the correct, safe outcome here
# is a clean failure that leaves the target untouched -- proof that the
# mismatched bookmark was never used (if it had been, the send would have
# used the wrong base and either errored differently or corrupted the
# stream, not failed with ZFS's own "destination has snapshots" refusal).
zfs create -p "$POOL/bm2" || exit 1
zfs snapshot "$POOL/bm2@a"
run_send -e "$POOL/bm2" "$BK"
BM2T="$(tgt_of bm2)"
zfs destroy "$POOL/bm2@a"
tick
zfs snapshot "$POOL/bm2@c"
zfs destroy "${BM2T}@a"
zfs snapshot "${BM2T}@rogue"
run_send -e "$POOL/bm2" "$BK"
check "bookmark: GUID mismatch is not used -- fails safely (pre-existing ZFS limit, not a bookmark bug)" "1" "$RC"
check "bookmark: GUID mismatch never touches the target (no wrong-base send happened)" "rogue" \
      "$(snaps_of "$BM2T")"

# snapget.sh mirror -- same mechanism, source may be the remote side there.
GSRC="$SRCBASE/$POOL/pullbm"
zfs create -p "$GSRC" || exit 1
zfs snapshot "${GSRC}@a"
run_get -e "$GSRC" "$LOCALPULL"
check "snapget bookmark: first pull lands @a" "a" "$(snaps_of "$PULLED/$POOL/pullbm")"

zfs destroy "${GSRC}@a"
tick
zfs snapshot "${GSRC}@c"
# U43 (owner 2026-10-20): the DRY RUN plans what the run will do -- the bookmark rescues
# the increment, so the plan must say INCREMENTAL with the bookmark as base, not FULL.
run_get_out -n -e "$GSRC" "$LOCALPULL"
check "snapget bookmark: dry run (-n) plans INCREMENTAL from the bookmark, not FULL (U43)" "1" \
      "$(printf '%s\n' "$OUT" | grep -cE '^PLAN=INCREMENTAL base=[^ ]*#')"
run_get -e "$GSRC" "$LOCALPULL"
check "snapget bookmark: exit 0 even though the common-base snapshot is gone from source" "0" "$RC"
check "snapget bookmark: local target keeps @a AND gains @c" "a c" "$(snaps_of "$PULLED/$POOL/pullbm")"

# --- -w raw send -------------------------------------------------------------
# A raw stream carries the SOURCE dataset's own properties, encryption included,
# so `zfs recv` must create the leaf target itself. Every other mode pre-creates
# it (with canmount=noauto), and a raw stream cannot land on a pre-created plain
# dataset -- ZFS refuses with "zfs receive -F cannot be used to ... overwrite an
# unencrypted one with an encrypted one". So -w takes a different creation path,
# and these tests pin it.
#
# Behaviour verified directly against zfs-2.1.9 before implementing: for an
# UNENCRYPTED source -w is effectively a no-op (raw and non-raw streams
# interoperate freely both ways), and rawness only becomes load-bearing once the
# source is encrypted.

RAWKEY="$TMPD/rawkey.bin"
dd if=/dev/urandom of="$RAWKEY" bs=32 count=1 status=none
chmod 400 "$RAWKEY"
mkenc() { zfs create -o encryption=on -o keyformat=raw -o keylocation="file://$RAWKEY" "$1"; }

if mkenc "$POOL/enc" 2>/dev/null; then
    zfs snapshot "$POOL/enc@auto_1"
    run_send -w -e -m "auto_" "$POOL/enc" "$BK"
    TE="$(tgt_of enc)"
    check "-w: raw send of an encrypted dataset exits 0" "0" "$RC"
    check "-w: ciphertext landed -- the target is itself encrypted" "aes-256-gcm" \
          "$(zfs get -H -o value encryption "$TE" 2>/dev/null)"
    # The whole point: the receiving side holds data it cannot read.
    check "-w: the target's key is unavailable" "unavailable" \
          "$(zfs get -H -o value keystatus "$TE" 2>/dev/null)"
    check "-w: the target is unmounted, so -u is not needed" "no" \
          "$(zfs get -H -o value mounted "$TE" 2>/dev/null)"
    # recv created the leaf, so canmount=noauto is reapplied afterwards instead
    # of at create time -- the property that makes non-root receive work.
    check "-w: canmount=noauto is restored after a recv-created target" "noauto" \
          "$(zfs get -H -o value canmount "$TE" 2>/dev/null)"

    tick; zfs snapshot "$POOL/enc@auto_2"
    run_send -w -e -m "auto_" "$POOL/enc" "$BK"
    check "-w: raw incremental exits 0" "0" "$RC"
    check "-w: incremental appended without rolling back history" "auto_1 auto_2" \
          "$(snaps_of "$TE")"

    # A non-raw send of an encrypted dataset needs the key loaded; a raw one does
    # not. This is the case -w exists for, so pin both halves.
    mkenc "$POOL/nokey"
    zfs snapshot "$POOL/nokey@auto_1"
    zfs unmount "$POOL/nokey" 2>/dev/null
    zfs unload-key "$POOL/nokey" 2>/dev/null
    run_send -e -m "auto_" "$POOL/nokey" "$BK"
    check "no -w: encrypted source with the key unloaded fails" "1" "$RC"

    # Deliberately a fresh dataset: the failed run above already pre-created its
    # target as a plain dataset, which would make this test measure the raw/
    # non-raw mismatch instead of the key-less raw send.
    mkenc "$POOL/nokey2"
    zfs snapshot "$POOL/nokey2@auto_1"
    zfs unmount "$POOL/nokey2" 2>/dev/null
    zfs unload-key "$POOL/nokey2" 2>/dev/null
    run_send -w -e -m "auto_" "$POOL/nokey2" "$BK"
    check "-w: encrypted source with the key unloaded succeeds" "0" "$RC"

    # -w must stay harmless on the unencrypted datasets that make up all current
    # production use -- adding the flag to a running job must not change anything.
    zfs create -p "$POOL/rawplain" || exit 1
    zfs snapshot "$POOL/rawplain@auto_1"
    run_send -w -e -m "auto_" "$POOL/rawplain" "$BK"
    check "-w on an unencrypted dataset still succeeds" "0" "$RC"
    check "-w on an unencrypted dataset leaves the target unencrypted" "off" \
          "$(zfs get -H -o value encryption "$(tgt_of rawplain)" 2>/dev/null)"

    mkenc "$POOL/rawtree"
    zfs create "$POOL/rawtree/child"
    run_send -w -r -m "auto_" "$POOL/rawtree" "$BK"
    check "-w -r: the child dataset landed on the target" "yes" \
          "$(zfs list -H -o name "$(tgt_of rawtree)/child" >/dev/null 2>&1 && echo yes || echo no)"

    # Same bookmark fallback as above, but on the raw path -- the -i base must
    # still anchor a real incremental rather than collapsing to a full send.
    mkenc "$POOL/rawbm"
    zfs snapshot "$POOL/rawbm@a"
    run_send -w -e "$POOL/rawbm" "$BK"
    zfs destroy "$POOL/rawbm@a"
    tick; zfs snapshot "$POOL/rawbm@c"
    run_send -w -e "$POOL/rawbm" "$BK"
    check "-w: bookmark fallback exits 0 with the common base gone" "0" "$RC"
    check "-w: bookmark fallback stayed incremental (kept @a, gained @c)" "a c" \
          "$(snaps_of "$(tgt_of rawbm)")"

    # snapget mirror.
    zfs create -o encryption=on -o keyformat=raw -o keylocation="file://$RAWKEY" \
        "$SRCBASE/$POOL/rawpull"
    zfs snapshot "$SRCBASE/$POOL/rawpull@auto_1"
    run_get -w -e -m "auto_" "$SRCBASE/$POOL/rawpull" "$LOCALPULL"
    check "snapget -w: raw pull exits 0" "0" "$RC"
    check "snapget -w: the local target is encrypted" "aes-256-gcm" \
          "$(zfs get -H -o value encryption "$PULLED/$POOL/rawpull" 2>/dev/null)"

    # --- rawness-mismatch guardrail -----------------------------------------
    # ZFS rejects these itself, but deep inside the pipe and with messages that
    # do not say what to do. The guardrail refuses up front instead, BEFORE
    # anything is created or destroyed, so a doomed run leaves no side effects.

    # Adding -w to a job whose target was seeded non-raw.
    mkenc "$POOL/gmix1"
    zfs snapshot "$POOL/gmix1@auto_1"
    run_send -e -m "auto_" "$POOL/gmix1" "$BK"
    G1="$(tgt_of gmix1)"
    tick; zfs snapshot "$POOL/gmix1@auto_2"
    run_send -w -e -m "auto_" "$POOL/gmix1" "$BK"
    check "guardrail: -w onto a non-raw-seeded target is refused" "1" "$RC"
    check "guardrail: the refusal left the target untouched" "auto_1" "$(snaps_of "$G1")"

    # Dropping -w from a job whose target was seeded raw.
    mkenc "$POOL/gmix2"
    zfs snapshot "$POOL/gmix2@auto_1"
    run_send -w -e -m "auto_" "$POOL/gmix2" "$BK"
    G2="$(tgt_of gmix2)"
    tick; zfs snapshot "$POOL/gmix2@auto_2"
    run_send -e -m "auto_" "$POOL/gmix2" "$BK"
    check "guardrail: dropping -w on a raw-seeded target is refused" "1" "$RC"
    check "guardrail: that refusal also left the target untouched" "auto_1" "$(snaps_of "$G2")"

    # The stale-target case: a FAILED non-raw run still pre-creates an empty
    # plain target, which then blocks -w. The guardrail must name it rather
    # than letting ZFS emit "cannot perform raw receive on top of existing
    # unencrypted dataset" from inside the pipe.
    mkenc "$POOL/gstale"
    zfs snapshot "$POOL/gstale@auto_1"
    zfs unmount "$POOL/gstale" 2>/dev/null
    zfs unload-key "$POOL/gstale" 2>/dev/null
    run_send -e -m "auto_" "$POOL/gstale" "$BK"          # fails, leaves empty target
    run_send -w -e -m "auto_" "$POOL/gstale" "$BK"
    check "guardrail: an empty target left by a failed non-raw run is refused, not retried" \
          "1" "$RC"

    # -f destroys the target, so there is no seeding left to conflict with:
    # the guardrail must stand aside and let the run re-seed raw.
    run_send -f -w -e -m "auto_" "$POOL/gmix1" "$BK"
    check "guardrail: -f re-seeds raw over a non-raw target instead of refusing" "0" "$RC"
    check "-f -w: the rebuilt target is encrypted" "aes-256-gcm" \
          "$(zfs get -H -o value encryption "$G1" 2>/dev/null)"

    # An UNENCRYPTED source must never trip the guardrail -- verified on
    # zfs-2.1.9 that raw and non-raw interoperate freely there, and all current
    # production datasets are unencrypted.
    zfs create -p "$POOL/gplain" || exit 1
    zfs snapshot "$POOL/gplain@auto_1"
    run_send -e -m "auto_" "$POOL/gplain" "$BK"
    tick; zfs snapshot "$POOL/gplain@auto_2"
    run_send -w -e -m "auto_" "$POOL/gplain" "$BK"
    check "guardrail: adding -w to an unencrypted job is NOT refused" "0" "$RC"
    check "guardrail: that unencrypted job kept its history" "auto_1 auto_2" \
          "$(snaps_of "$(tgt_of gplain)")"
else
    echo "SKIP -w raw send tests: this ZFS build cannot create encrypted datasets"
fi

# --- W19: a plain stream into a target under an ENCRYPTED parent --------------
# Owner 2026-10-11 (encrypted replica medium), measured on pve9b: every mode
# failed, "zfs receive -F cannot be used to destroy an encrypted filesystem", because
# the engine pre-created the leaf, the leaf inherited the parent's encryption and
# the first FULL receive could not replace it. The receive now creates the leaf
# (it inherits the key), in both engines. Old code: rc 1 on the first send.
if mkenc "$POOL/encdst" 2>/dev/null; then
    zfs create "$POOL/w19src" && zfs snapshot "$POOL/w19src@auto_1"
    run_send -e -m "auto_" "$POOL/w19src" "$POOL/encdst"
    T19="$POOL/encdst/$POOL/w19src"
    check "W19: push, plain stream into an encrypted parent -- first send exits 0" "0" "$RC"
    check "W19: ...the target inherits the parent's encryption" "$POOL/encdst" \
          "$(zfs get -H -o value encryptionroot "$T19" 2>/dev/null)"
    check "W19: ...canmount=noauto restored on the recv-created leaf" "noauto" \
          "$(zfs get -H -o value canmount "$T19" 2>/dev/null)"
    tick; zfs snapshot "$POOL/w19src@auto_2"
    run_send -e -m "auto_" "$POOL/w19src" "$POOL/encdst"
    check "W19: push, incremental into the encrypted parent" "0:auto_1 auto_2" "$RC:$(snaps_of "$T19")"
    zfs create "$POOL/w19g" && zfs snapshot "$POOL/w19g@auto_1"
    run_get -e -m "auto_" "$POOL/w19g" "$POOL/encdst"
    check "W19: pull, plain stream into an encrypted parent -- first pull exits 0" "0:$POOL/encdst" \
          "$RC:$(zfs get -H -o value encryptionroot "$POOL/encdst/$POOL/w19g" 2>/dev/null)"
else
    echo "SKIP W19 encrypted-parent tests: this ZFS build cannot create encrypted datasets"
fi

# --- W14: a copy that discards only a replica's own snapshots ----------------
# only_replica_snaps decides whether "follows its source -- discarding" is said at
# level 2 (a replica's work) or level 0 (a real divergence).
w14() { ( . "$REPO/lib-zfs-snap.sh" >/dev/null 2>&1; only_replica_snaps "$@" ) && echo y || echo n; }
check "W14: only replica_ snapshots, nothing written -> quiet" "y" "$(w14 0 replica_2026-10-11_20-44-51 replica_2026-10-11_21-00-00)"
check "W14: a foreign snapshot among them -> loud" "n" "$(w14 0 replica_a manual_b)"
check "W14: bytes written on the copy -> loud" "n" "$(w14 4096 replica_a)"
check "W14: nothing to discard -> not the replica case" "n" "$(w14 0)"

# --- compression: -z (pigz) vs -Z (zstd) ------------------------------------
# Both compressors sit in the same pipeline slot: send | COMPRESS | mbuffer |
# DECOMPRESS | recv -- but ONLY for a remote target. Since v2.32 a local send
# drops compression entirely (compressing and decompressing on one host cannot
# pay for itself), so what these local cases pin is the FLAG PARSING: which
# compressor and level each flag selects, reported at selection time via the
# COMPRESSOR log line. The pipeline itself is exercised by the remote path,
# which this suite deliberately does not cover -- see the header note on local
# mode. zstd is the default; -g must stay an opt-in escape hatch.

# Writes real data so the compressor has something to chew on; an empty dataset
# would pass even if the pipeline were nonsense.
fill() { dd if=/dev/urandom of="$1" bs=1M count=8 status=none 2>/dev/null; }

comp_case() {  # comp_case <label> <dataset-suffix> <flag...>
    local label="$1" name="$2"; shift 2
    zfs create -p "$POOL/$name" || return 1
    local mp; mp="$(zfs get -H -o value mountpoint "$POOL/$name")"
    [ "$mp" != "none" ] && [ -d "$mp" ] && fill "$mp/blob"
    zfs snapshot "$POOL/$name@auto_1"
    run_send "$@" -e -m "auto_" "$POOL/$name" "$BK"
    check "$label: exits 0" "0" "$RC"
    check "$label: the snapshot reached the target" "auto_1" "$(snaps_of "$(tgt_of "$name")")"
}

comp_case "-z (default=zstd)"  czdef   -z
comp_case "-Z (zstd)"          czzstd  -Z
comp_case "-g (pigz)"          czpigz  -g
comp_case "-Z -l 9 (zstd lvl)" czzstd9 -Z -l 9
comp_case "-g -l 1 (pigz lvl)" czpigz1 -g -l 1

# An incremental has to survive the compressed path too -- that is the shape
# every production job actually runs in.
tick; zfs snapshot "$POOL/czzstd@auto_2"
run_send -Z -e -m "auto_" "$POOL/czzstd" "$BK"
check "-Z: compressed incremental exits 0" "0" "$RC"
check "-Z: compressed incremental appended" "auto_1 auto_2" "$(snaps_of "$(tgt_of czzstd)")"

# zstd is the DEFAULT compressor as of 2026-07-22: benchmarked on a real 1.5 GB
# zfs send stream it beat pigz -6 on both ratio (2.34x vs 2.19x) and throughput
# (454 vs 143 MB/s), so plain -z must select it. Pinned via the verbose
# COMPRESSOR log line -- if someone flips the default back, this fails loudly.
zfs create -p "$POOL/clvl" || exit 1
zfs snapshot "$POOL/clvl@auto_1"
check "-z alone selects zstd at its own default level 3" "zstd -T0 -3 -c" \
      "$("$SNAPSEND" -z -e -m "auto_" -v 3 "$POOL/clvl" "$BK" 2>&1 \
         | sed -n 's/.*COMPRESSOR: //p' | head -1)"

# The level default is per-tool and NOT shared: zstd 3, pigz 6. The scales are
# not comparable -- carrying pigz's 6 over to zstd would cost ~4x the CPU for ~4%
# more ratio.
zfs create -p "$POOL/clvl2" || exit 1
zfs snapshot "$POOL/clvl2@auto_1"
check "-g without -l keeps pigz's own default level 6" "pigz -6" \
      "$("$SNAPSEND" -g -e -m "auto_" -v 3 "$POOL/clvl2" "$BK" 2>&1 \
         | sed -n 's/.*COMPRESSOR: //p' | head -1)"

# Compressor flags are last-one-wins rather than an error, so a config that
# appends a flag cannot end up in an undefined state.
zfs create -p "$POOL/clast" || exit 1
zfs snapshot "$POOL/clast@auto_1"
check "-z -g: last flag wins (pigz)" "pigz -6" \
      "$("$SNAPSEND" -z -g -e -m "auto_" -v 3 "$POOL/clast" "$BK" 2>&1 \
         | sed -n 's/.*COMPRESSOR: //p' | head -1)"
zfs create -p "$POOL/clast2" || exit 1
zfs snapshot "$POOL/clast2@auto_1"
check "-g -z: last flag wins (back to the zstd default)" "zstd -T0 -3 -c" \
      "$("$SNAPSEND" -g -z -e -m "auto_" -v 3 "$POOL/clast2" "$BK" 2>&1 \
         | sed -n 's/.*COMPRESSOR: //p' | head -1)"

# A local target must NOT compress (v2.32). The pipeline would be
# send | zstd -c | mbuffer | zstd -d -c | recv on one machine: both halves paid
# for, nothing between them but a pipe. This is the one case where an explicit
# -z does not win, so it is pinned in both directions -- the flag is still
# parsed (COMPRESSOR line above), and the transfer still succeeds, but the
# stand-down is announced rather than silent.
zfs create -p "$POOL/cloc" || exit 1
zfs snapshot "$POOL/cloc@auto_1"
cloc_out="$("$SNAPSEND" -z -e -m "auto_" -v 3 "$POOL/cloc" "$BK" 2>&1)"
check "-z on a local target: says it is ignoring compression" "yes" \
      "$(printf '%s' "$cloc_out" | grep -qi 'Compression ignored' && echo yes || echo no)"
check "-z on a local target: still selected a compressor before standing down" \
      "zstd -T0 -3 -c" \
      "$(printf '%s' "$cloc_out" | sed -n 's/.*COMPRESSOR: //p' | head -1)"
check "-z on a local target: the snapshot still reached the target" "auto_1" \
      "$(snaps_of "$(tgt_of cloc)")"

# Without an explicit flag there is nothing to announce -- staying quiet matters
# because every local cron job would otherwise log a line about a flag it never
# passed.
zfs create -p "$POOL/cloc2" || exit 1
zfs snapshot "$POOL/cloc2@auto_1"
check "local target without -z: stays quiet about compression" "no" \
      "$("$SNAPSEND" -e -m "auto_" -v 3 "$POOL/cloc2" "$BK" 2>&1 \
         | grep -qi 'Compression ignored' && echo yes || echo no)"

# snapget mirror: there the compressor runs on the (possibly remote) source.
zfs create -p "$SRCBASE/$POOL/czpull" || exit 1
zfs snapshot "$SRCBASE/$POOL/czpull@auto_1"
run_get -Z -e -m "auto_" "$SRCBASE/$POOL/czpull" "$LOCALPULL"
check "snapget -Z: compressed pull exits 0" "0" "$RC"
check "snapget -Z: the snapshot landed locally" "auto_1" "$(snaps_of "$PULLED/$POOL/czpull")"

# --- compressed send (zfs send -c), automatic -----------------------------
# `-c` ships records as they already sit on disk. It has no flag: it is on
# whenever the target pool can take the stream. These tests pin BOTH halves of
# that -- that it is used, and that it stands down instead of failing when it
# cannot be.

zfs create -p "$POOL/csend" || exit 1
zfs snapshot "$POOL/csend@auto_1"
cs_out="$("$SNAPSEND" -e -m "auto_" -v 4 "$POOL/csend" "$BK" 2>&1)"
check "compressed send: used by default on a capable pool" "yes"       "$(printf '%s' "$cs_out" | grep -q 'Compressed send: using zfs send -c' && echo yes || echo no)"
check "compressed send: -c really reaches the zfs send command" "yes"       "$(printf '%s' "$cs_out" | grep 'RAW ZFS SEND COMMAND' | grep -q -- ' -c ' && echo yes || echo no)"
check "compressed send: the snapshot still arrived" "auto_1" "$(snaps_of "$(tgt_of csend)")"

zfs snapshot "$POOL/csend@auto_2"
cs_off="$(ZFS_SNAP_NO_COMPRESSED_SEND=1 "$SNAPSEND" -e -m "auto_" -v 4 "$POOL/csend" "$BK" 2>&1)"
check "compressed send: ZFS_SNAP_NO_COMPRESSED_SEND=1 forces plain" "no"       "$(printf '%s' "$cs_off" | grep 'RAW ZFS SEND COMMAND' | grep -q -- ' -c ' && echo yes || echo no)"
check "compressed send: forcing plain still transfers" "auto_1 auto_2" "$(snaps_of "$(tgt_of csend)")"

# A pool that cannot receive a compressed stream. Built feature-by-feature:
# `zpool create -d` disables everything, and extensible_dataset is then enabled
# because `zfs recv -s` (which this script always uses) needs it -- without that
# the receive fails for a reason unrelated to -c, which is exactly the confusion
# this construction avoids. lz4_compress stays off, and that is the one under test.
NOLZ4_IMG="$TMPD/nolz4.img"
if ! zpool list -H -o name 2>/dev/null | grep -qx "$NOLZ4"; then
    truncate -s 256M "$NOLZ4_IMG"
    if zpool create -f -d -m none "$NOLZ4" "$NOLZ4_IMG" 2>/dev/null        && zpool set feature@extensible_dataset=enabled "$NOLZ4" 2>/dev/null; then
        zfs snapshot "$POOL/csend@auto_3"
        nl_out="$("$SNAPSEND" -e -m "auto_" -v 3 "$POOL/csend" "$NOLZ4/store" 2>&1)"
        check "compressed send: stands down when the target pool lacks lz4_compress" "yes"               "$(printf '%s' "$nl_out" | grep -q 'lacks feature@lz4_compress' && echo yes || echo no)"
        check "compressed send: standing down still completes the transfer" "yes"               "$(printf '%s' "$nl_out" | grep -q 'Transfer completed successfully' && echo yes || echo no)"
        zpool destroy -f "$NOLZ4" 2>/dev/null
    else
        echo "SKIP compressed send: fallback cases (could not build a feature-poor pool)"
    fi
    rm -f "$NOLZ4_IMG"
fi

# --- hold-based protection for in-flight snapshots --------------------------
# snapsend.sh/snapget.sh place a `zfs hold zfssnapall_inflight` on the source
# snapshot for the duration of a transfer, so a delsnaps.sh run landing in the
# same window cannot prune out from under it (see lib-zfs-snap.sh). The hold
# must come OFF again once it is no longer needed, or every backup would
# leave behind a snapshot delsnaps.sh can never prune (not even with -F --
# holds block destroy regardless of -R).
#
# NOT covered here: a hold surviving because a genuine receive_resume_token
# was left behind (a truly interrupted mid-stream receive). That needs a
# deterministic way to kill `zfs receive` mid-transfer, which is inherently
# timing-sensitive -- left for manual verification rather than risking a
# flaky test. What IS covered: the hold comes off on a normal successful
# transfer, and it also comes off on a failure that leaves NO resume token
# (zfs receive refusing outright, before writing anything), which is exactly
# the scenario that would otherwise strand a snapshot forever.

held_by_us() {
    zfs holds -H "$1" 2>/dev/null | awk '{print $2}' | grep -qx "zfssnapall_inflight"
}

zfs create -p "$POOL/holdok" || exit 1
zfs snapshot "$POOL/holdok@auto_1"
run_send -e -m "auto_" "$POOL/holdok" "$BK"
check "hold: successful send releases the hold afterward" "no" \
      "$(held_by_us "$POOL/holdok@auto_1" && echo yes || echo no)"

# Same construction as the "bookmark: GUID mismatch" case above: a real `zfs
# receive` refusal ("destination has snapshots"), not an early guardrail
# return -- so the hold placed before the transfer attempt is genuinely
# exercised, and there is no resume token to keep it alive for.
zfs create -p "$POOL/holdfail" || exit 1
zfs snapshot "$POOL/holdfail@a"
run_send -e "$POOL/holdfail" "$BK"
HF="$(tgt_of holdfail)"
zfs destroy "$POOL/holdfail@a"
tick
zfs snapshot "$POOL/holdfail@c"
zfs destroy "${HF}@a"
zfs snapshot "${HF}@rogue"
run_send -e "$POOL/holdfail" "$BK"
check "hold: sanity -- the GUID-mismatch run really did fail" "1" "$RC"
check "hold: a non-resumable failure releases the hold (does not strand it)" "no" \
      "$(held_by_us "$POOL/holdfail@c" && echo yes || echo no)"

# snapget mirror.
GSRC2="$SRCBASE/$POOL/holdokpull"
zfs create -p "$GSRC2" || exit 1
zfs snapshot "${GSRC2}@auto_1"
run_get -e -m "auto_" "$GSRC2" "$LOCALPULL"
check "snapget hold: successful pull releases the hold on the source" "no" \
      "$(held_by_us "${GSRC2}@auto_1" && echo yes || echo no)"

GSRC3="$SRCBASE/$POOL/holdfailpull"
GTGT3="$PULLED/$POOL/holdfailpull"
zfs create -p "$GSRC3" || exit 1
zfs snapshot "${GSRC3}@a"
run_get -e "$GSRC3" "$LOCALPULL"
zfs destroy "${GSRC3}@a"
tick
zfs snapshot "${GSRC3}@c"
zfs destroy "${GTGT3}@a"
zfs snapshot "${GTGT3}@rogue"
run_get -e "$GSRC3" "$LOCALPULL"
check "snapget hold: sanity -- the GUID-mismatch pull really did fail" "1" "$RC"
check "snapget hold: a non-resumable failure releases the hold on the source" "no" \
      "$(held_by_us "${GSRC3}@c" && echo yes || echo no)"

# --- GUID-based common-snapshot matching (survives rename) ------------------
# find_common_snapshot's fast path matches by name. If the shared snapshot got
# renamed on either side since the last sync -- an admin tidy-up, or the
# dataset itself was `zfs rename`d -- the name lists no longer intersect, but
# the snapshot's GUID (its real ZFS identity) is unchanged by rename. The
# fallback scans GUIDs directly, so this still finds an incremental base
# instead of falling through to a full, rollback (-F) send.
#
# Same rollback-survival signal as the bookmark tests: a fallback FULL send
# uses -F, which would wipe the renamed snapshot off the target. If it
# survives alongside the newly-sent one, the GUID match -- not a full send --
# is what actually ran.

zfs create -p "$POOL/guidsend" || exit 1
zfs snapshot "$POOL/guidsend@a"
run_send -e "$POOL/guidsend" "$BK"
GST="$(tgt_of guidsend)"
check "guid-match: first send lands @a on target" "a" "$(snaps_of "$GST")"

zfs rename "${GST}@a" "${GST}@renamed"
tick
zfs snapshot "$POOL/guidsend@b"
run_send -e "$POOL/guidsend" "$BK"
check "guid-match: exit 0 even though the target's snapshot was renamed" "0" "$RC"
check "guid-match: target keeps the renamed snapshot AND gains the new one (incremental via GUID, not a rollback full)" \
      "renamed b" "$(snaps_of "$GST")"

# snapget mirror -- this time the rename happens on the LOCAL target.
GSRC4="$SRCBASE/$POOL/guidpull"
GTGT4="$PULLED/$POOL/guidpull"
zfs create -p "$GSRC4" || exit 1
zfs snapshot "${GSRC4}@a"
run_get -e "$GSRC4" "$LOCALPULL"
check "snapget guid-match: first pull lands @a" "a" "$(snaps_of "$GTGT4")"

zfs rename "${GTGT4}@a" "${GTGT4}@renamed"
tick
zfs snapshot "${GSRC4}@b"
run_get -e "$GSRC4" "$LOCALPULL"
check "snapget guid-match: exit 0 even though the local target's snapshot was renamed" "0" "$RC"
check "snapget guid-match: target keeps the renamed snapshot AND gains the new one" \
      "renamed b" "$(snaps_of "$GTGT4")"

# --- -j/--identifier: independent jobs to the same target get separate bookmarks
# record_send_bookmark folds -j into bookmark_target_tag, so two jobs that both
# send the SAME source to the SAME target under different identifiers must not
# clobber each other's incremental-base bookmark. Each send below advances the
# source with a fresh snapshot first, so every run is a real transfer (not the
# "already exists - skipping" early return, which never reaches
# record_send_bookmark at all). (Was -i; freed for skip-intermediates, see above.)

zfs create -p "$POOL/identsend" || exit 1
zfs snapshot "$POOL/identsend@a"
run_send -e -j jobA "$POOL/identsend" "$BK"
check "identifier: jobA initial send succeeds" "0" "$RC"

tick
zfs snapshot "$POOL/identsend@b"
run_send -e -j jobB "$POOL/identsend" "$BK"
check "identifier: jobB send (different identifier, same target) succeeds" "0" "$RC"
check "identifier: jobA and jobB now hold two DISTINCT bookmarks on the source" \
      "2" "$(zfs list -H -t bookmark -o name "$POOL/identsend" 2>/dev/null | wc -l)"

tick
zfs snapshot "$POOL/identsend@c"
run_send -e -j jobA "$POOL/identsend" "$BK"
check "identifier: jobA re-run succeeds" "0" "$RC"
check "identifier: jobA re-run refreshes its OWN bookmark, not a third" \
      "2" "$(zfs list -H -t bookmark -o name "$POOL/identsend" 2>/dev/null | wc -l)"

# snapget mirror -- record_send_bookmark still writes to the SOURCE dataset
# (here under $SRCBASE, standing in for the remote), tagged by the LOCAL pull
# target + identifier.
GSRC5="$SRCBASE/$POOL/identpull"
zfs create -p "$GSRC5" || exit 1
zfs snapshot "${GSRC5}@a"
run_get -e -j jobA "$GSRC5" "$LOCALPULL"
check "snapget identifier: jobA initial pull succeeds" "0" "$RC"

tick
zfs snapshot "${GSRC5}@b"
run_get -e -j jobB "$GSRC5" "$LOCALPULL"
check "snapget identifier: jobB pull (different identifier, same target) succeeds" "0" "$RC"
check "snapget identifier: jobA and jobB now hold two DISTINCT bookmarks on the source" \
      "2" "$(zfs list -H -t bookmark -o name "$GSRC5" 2>/dev/null | wc -l)"

tick
zfs snapshot "${GSRC5}@c"
run_get -e -j jobA "$GSRC5" "$LOCALPULL"
check "snapget identifier: jobA re-run succeeds" "0" "$RC"
check "snapget identifier: jobA re-run refreshes its OWN bookmark, not a third" \
      "2" "$(zfs list -H -t bookmark -o name "$GSRC5" 2>/dev/null | wc -l)"

# --- -X / -S: filtering the -R expansion -------------------------------------
# Both only make sense while -R is building the dataset list, so the first thing
# pinned is that they are REJECTED elsewhere rather than quietly ignored -- a
# filter that does nothing while looking like it worked is the worst outcome.

zfs create -p "$POOL/xtree" || exit 1
zfs create -p "$POOL/xtree/keep" || exit 1
zfs create -p "$POOL/xtree/swap" || exit 1
zfs create -p "$POOL/xtree/swap/inner" || exit 1

run_send -m "auto_" -X 'swap' "$POOL/xtree" "$BK"
check "-X without -R is rejected" "1" "$RC"
run_send -m "auto_" -S "$POOL/xtree" "$BK"
check "-S without -R is rejected" "1" "$RC"
run_send -m "auto_" -R -X '[' "$POOL/xtree" "$BK"
check "-X with a malformed regex is rejected before any work" "1" "$RC"
check "-X malformed: no snapshot was taken on the source" "0" \
      "$(count_snaps "$POOL/xtree")"

# Anchored on purpose: a bare 'swap' would also match "$POOL/xtree/swap/inner",
# because the pattern is unanchored and a descendant's name CONTAINS its
# parent's. That trap gets its own case below.
tick
run_send -m "auto_" -R -X 'swap$' "$POOL/xtree" "$BK"
check "-R -X: exit 0" "0" "$RC"
check "-R -X: the parent itself is still sent" "yes" \
      "$(zfs list -H -o name "$(tgt_of xtree)" >/dev/null 2>&1 && echo yes || echo no)"
check "-R -X: the non-matching child is sent" "yes" \
      "$(zfs list -H -o name "$(tgt_of xtree/keep)" >/dev/null 2>&1 && echo yes || echo no)"
# The excluded dataset must have no snapshot of its own on the SOURCE either --
# filtering happens before the snapshot is created, not just before the send.
check "-R -X: the matching child was never snapshotted" "0" \
      "$(count_snaps "$POOL/xtree/swap")"
# syncoid semantics: -X drops the matching dataset, NOT its descendants. The
# child still lands, and `zfs create -p` supplies the skipped level as an empty
# dataset so it has somewhere to go.
check "-R -X: a descendant of an excluded dataset is still sent" "yes" \
      "$(zfs list -H -o name "$(tgt_of xtree/swap/inner)" >/dev/null 2>&1 && echo yes || echo no)"
check "-R -X: the skipped level exists on the target but holds no snapshot" "0" \
      "$(count_snaps "$(tgt_of xtree/swap)")"

# The flip side, and the easiest -X mistake to make: UNANCHORED, the same
# pattern also matches every descendant, because a child's full name contains
# its parent's. Pinned as behaviour, not as an accident -- it is what syncoid's
# --exclude does too, and the fix is to anchor the pattern.
tick
zfs create -p "$POOL/utree/swap/inner" || exit 1
run_send -m "auto_" -R -X 'swap' "$POOL/utree" "$BK"
check "-R -X unanchored: exit 0" "0" "$RC"
check "-R -X unanchored: the matching dataset is excluded" "0" \
      "$(count_snaps "$POOL/utree/swap")"
check "-R -X unanchored: its descendant matches too and is ALSO excluded" "0" \
      "$(count_snaps "$POOL/utree/swap/inner")"

tick
zfs create -p "$POOL/stree" || exit 1
zfs create -p "$POOL/stree/a" || exit 1
zfs create -p "$POOL/stree/b" || exit 1
run_send -m "auto_" -R -S "$POOL/stree" "$BK"
check "-R -S: exit 0" "0" "$RC"
check "-R -S: the parent is NOT snapshotted" "0" "$(count_snaps "$POOL/stree")"
check "-R -S: child a is sent" "1" "$(count_snaps "$(tgt_of stree/a)")"
check "-R -S: child b is sent" "1" "$(count_snaps "$(tgt_of stree/b)")"

tick
run_send -m "auto_" -R -S -X 'stree/(a|b)' "$POOL/stree" "$BK"
check "-R -S -X: filtering everything out fails loudly instead of exiting 0" "1" "$RC"

tick
zfs create -p "$POOL/lonely" || exit 1
run_send -m "auto_" -R -S "$POOL/lonely" "$BK"
check "-R -S on a childless dataset is an error, not a silent no-op" "1" "$RC"
check "-R -S on a childless dataset takes no snapshot" "0" "$(count_snaps "$POOL/lonely")"

# Repeatability: two -X flags are OR-ed, a dataset goes if either matches.
tick
zfs create -p "$POOL/mtree" || exit 1
zfs create -p "$POOL/mtree/one" || exit 1
zfs create -p "$POOL/mtree/two" || exit 1
zfs create -p "$POOL/mtree/three" || exit 1
run_send -m "auto_" -R -X 'one$' -X 'two$' "$POOL/mtree" "$BK"
check "-X is repeatable: exit 0" "0" "$RC"
check "-X is repeatable: first pattern excluded" "0" "$(count_snaps "$POOL/mtree/one")"
check "-X is repeatable: second pattern excluded" "0" "$(count_snaps "$POOL/mtree/two")"
check "-X is repeatable: the unmatched child is still sent" "1" \
      "$(count_snaps "$(tgt_of mtree/three)")"

# snapget mirror. The name -X sees is the FULL source-side path exactly as
# given/discovered (v2.61+: arg1 IS that literal path now, nothing to strip)
# -- so a regex reads the same in both directions.
GX="$SRCBASE/$POOL/xpull"
zfs create -p "$GX" || exit 1
zfs create -p "$GX/keep" || exit 1
zfs create -p "$GX/swap" || exit 1

run_get -m "auto_" -X 'swap' "$GX" "$LOCALPULL"
check "snapget: -X without -R is rejected" "1" "$RC"

tick
run_get -m "auto_" -R -X 'swap' "$GX" "$LOCALPULL"
check "snapget -R -X: exit 0" "0" "$RC"
check "snapget -R -X: the non-matching child is pulled" "1" \
      "$(count_snaps "$PULLED/$POOL/xpull/keep")"
check "snapget -R -X: the matching child is not" "0" \
      "$(count_snaps "$PULLED/$POOL/xpull/swap")"
# Anchored against the full source path -- proves the match runs against $GX,
# not the local target name, where this pattern could never hit.
tick
run_get -m "auto_" -R -X "^$GX/keep$" "$GX" "$LOCALPULL"
check "snapget -R -X: regex is matched against the full source-side name" "0" "$RC"
check "snapget -R -X: full-path exclusion kept 'keep' at its previous snapshot" "1" \
      "$(count_snaps "$PULLED/$POOL/xpull/keep")"

tick
GS="$SRCBASE/$POOL/spull"
zfs create -p "$GS" || exit 1
zfs create -p "$GS/a" || exit 1
run_get -m "auto_" -R -S "$GS" "$LOCALPULL"
check "snapget -R -S: exit 0" "0" "$RC"
check "snapget -R -S: the parent is NOT snapshotted on the source" "0" "$(count_snaps "$GS")"
check "snapget -R -S: the child is pulled" "1" "$(count_snaps "$PULLED/$POOL/spull/a")"

# --- target ancestors are created canmount=noauto, not canmount=on -----------
# `zfs create -p` applies -o to the final dataset only, so every level it
# invents got canmount=on and ZFS tried to mount it. Root does not notice; a
# delegated non-root account cannot mount at all and the receive died with
# "Insufficient privileges". Root cannot reproduce the failure, so what is
# pinned here is the PROPERTY that makes it impossible.

zfs create -p "$POOL/anc" || exit 1
run_send -m "auto_" "$POOL/anc" "$BK/deep/deeper"
check "ancestors: send into a brand-new multi-level target path succeeds" "0" "$RC"
check "ancestors: an invented intermediate level is canmount=noauto" "noauto" \
      "$(zfs get -H -o value canmount "$BK/deep")"
check "ancestors: so is the level below it" "noauto" \
      "$(zfs get -H -o value canmount "$BK/deep/deeper")"
check "ancestors: the leaf still received its snapshot" "1" \
      "$(count_snaps "$BK/deep/deeper/$POOL/anc")"

# An ancestor that ALREADY exists must be left exactly as the operator set it --
# the helper creates missing levels, it does not normalise existing ones.
zfs create -o canmount=on "$BK/keepon" || exit 1
tick
zfs create -p "$POOL/anc2" || exit 1
run_send -m "auto_" "$POOL/anc2" "$BK/keepon/sub"
check "ancestors: send under a pre-existing ancestor succeeds" "0" "$RC"
check "ancestors: a pre-existing ancestor keeps its own canmount" "on" \
      "$(zfs get -H -o value canmount "$BK/keepon")"

# --- a failure BEFORE the transfer must not strand the hold ------------------
# The hold is taken right after the snapshot, i.e. before the target is created.
# Every early exit between those two points used to `return 1` without releasing
# it, so the source snapshot became un-prunable and `zfs destroy` reported the
# misleading "dataset is busy". Root rarely hits those paths; a delegated
# non-root account hit them on every run (it cannot mount an intermediate).
#
# Forced here by making target creation fail for a reason root also sees: a
# target path whose parent is a ZVOL, which cannot hold child datasets.

zfs create -V 16M -s "$POOL/blockparent" || exit 1
zfs create -p "$POOL/holdsrc" || exit 1
run_send -m "auto_" "$POOL/holdsrc" "$POOL/blockparent"
check "pre-transfer failure: the run reports failure" "1" "$RC"
SRCSNAP="$(zfs list -H -o name -t snapshot "$POOL/holdsrc" | tail -1)"
check "pre-transfer failure: a source snapshot was taken" "1" \
      "$(count_snaps "$POOL/holdsrc")"
check "pre-transfer failure: no hold is left on it" "" \
      "$(zfs holds -H "$SRCSNAP" | awk '{print $2}')"
check "pre-transfer failure: so the snapshot is destroyable" "0" \
      "$(zfs destroy "$SRCSNAP" >/dev/null 2>&1; echo $?)"

# --- ssh failure vs. missing dataset: two causes, two messages ---------------
# This suite is local-mode only (see the header) and stays that way. What is
# under test here is not ssh, it is OUR READING of ssh's exit status: 255 is
# ssh's own reserved code for a connection-level failure (auth, host key,
# unreachable, DNS) and `zfs list` never returns it, so the two cases are
# distinguishable -- and used not to be distinguished. Every remote probe in
# snapget.sh reported "Source dataset not found on remote host", which sends the
# reader to inspect a dataset that was there the whole time. That misdirection
# cost real debugging time twice on 2026-07-29 (once through a dropped -K, once
# reproduced deliberately with a wrong host key), and its lookalike in
# delsnaps.sh read an ssh failure as "nothing to prune".
#
# Forced with no peer, no network and no stub: -O ProxyCommand=/bin/false makes
# ssh fail at connect time with rc 255 in about 6ms, on any host, every time.
# The dataset named below is a REAL local one, so "not found" would be wrong
# twice over.
BADCONN=(-O "ProxyCommand=/bin/false")
PROBEDS="$SRCBASE/$POOL/pull"
said()   { printf '%s\n' "$OUT" | grep -q "$1" && echo yes || echo no; }

run_get_out "${BADCONN[@]}" -e -m "auto_" "root@127.0.0.1:$PROBEDS" "$LOCALPULL"
check "ssh 255, plain pull: exit 1" "1" "$RC"
check "ssh 255, plain pull: named as a connection failure" "yes" \
      "$(said 'CONNECTION-level failure')"
check "ssh 255, plain pull: does NOT blame the dataset" "no" \
      "$(said 'Source dataset not found')"
check "ssh 255, plain pull: ssh's own reason is quoted in the message" "yes" \
      "$(said 'ssh said:')"

run_get_out "${BADCONN[@]}" -R -m "auto_" "root@127.0.0.1:$PROBEDS" "$LOCALPULL"
check "ssh 255, -R expansion: exit 1" "1" "$RC"
check "ssh 255, -R expansion: named as a connection failure" "yes" \
      "$(said 'CONNECTION-level failure')"
check "ssh 255, -R expansion: does NOT blame the dataset" "no" \
      "$(said 'Source dataset not found')"

# The -R expansion makes TWO remote calls -- probe the named source, then list
# its descendants -- and a broken connection can only ever reach the first: if
# ssh is down, the probe fails and the listing never runs. So the listing half
# needs a connection that works for the probe and dies for the listing, which is
# the only thing this stub ssh exists for. It tests nothing about ssh; it puts
# the script in front of a 255 that is otherwise unreachable from one machine.
#
# On the reviewed base the listing's exit status was discarded outright, so a
# dead connection became an empty child list and the run blamed -X/-S ("filtered
# out every dataset") for a run that passed neither -- the same misdirection one
# layer down, and with more than one comma-separated source it silently narrows
# what gets pulled instead of failing.
mkdir -p "$TMPD/stubbin"
cat > "$TMPD/stubbin/ssh" <<'STUBEOF'
#!/bin/bash
# The remote command is always the last argument.
case "${!#}" in
    *"-t filesystem,volume -r "*) exit 255 ;;   # the -R descendant listing
    *)                            exit 0   ;;   # everything else: connected, fine
esac
STUBEOF
chmod +x "$TMPD/stubbin/ssh"
STUBPATH="$PATH"
PATH="$TMPD/stubbin:$PATH"
run_get_out -R -m "auto_" "root@127.0.0.1:$PROBEDS" "$LOCALPULL"
PATH="$STUBPATH"
check "ssh 255 on the -R listing: exit 1" "1" "$RC"
check "ssh 255 on the -R listing: named as a connection failure" "yes" \
      "$(said 'CONNECTION-level failure')"
check "ssh 255 on the -R listing: does NOT blame -X/-S" "no" \
      "$(said 'filtered out every dataset')"

# The other half of the contract: a probe that DID get an answer must still say
# "not found" and must not cry connection. Local mode is that answer -- ssh is
# not involved at all, so a missing dataset is unambiguous.
run_get_out -e -m "auto_" "$SRCBASE/$POOL/no-such-source" "$LOCALPULL"
check "answered probe, missing local source: exit 1" "1" "$RC"
check "answered probe, missing local source: says not found" "yes" \
      "$(said 'Source dataset not found')"
check "answered probe, missing local source: says nothing about ssh" "no" \
      "$(said 'CONNECTION-level failure')"

# --- P. PAIRED: in local mode the twins must be INDISTINGUISHABLE ------------
# Every case above pins ONE engine. This section runs the SAME argv through
# BOTH and asserts the same answer: exit code, what landed, what was refused.
# Local mode is the one mode in which push and pull do identical work -- no
# ssh on either side, the same `zfs send | zfs recv` -- so it is where a
# behavioural difference between them is a defect by construction, not a
# direction. Added 2026-09-07 (M-b of OWNER-ENGINE-MERGE-2026-09-07.md section
# 8), after push was found seventeen days behind pull on `-R -e` under a
# green drift alarm: 77 run_send and 28 run_get above, and not one assertion
# that compared the two.
#
# Both engines relocate under the base the same way: <base>/<full source name>.
PBK="$POOL/pbk"   # push writes here
PLP="$POOL/plp"   # pull writes here
pair_rc() {   # <label> <args...> -> RC_S / RC_G, OUT_S / OUT_G, and one check that they agree
    local label="$1"; shift
    run_send_out "$@" "$PBK"; RC_S=$RC; OUT_S="$OUT"
    run_get_out  "$@" "$PLP"; RC_G=$RC; OUT_G="$OUT"
    check "P $label: push and pull agree on the exit code" "$RC_G" "$RC_S"
}

# P1. -R -e over a subtree with scaffolding in it: the root and one path
# container carry no family, two leaves do. Pull skips the scaffolding and
# adopts the leaves (snapget v2.70, 2026-08-21); push did the same only from
# v2.73 -- before that it failed the whole run on the first family-less member.
zfs create -p "$POOL/pe/a" || exit 1
zfs create -p "$POOL/pe/mid/leaf" || exit 1
zfs snapshot "$POOL/pe/a@auto_1"
zfs snapshot "$POOL/pe/mid/leaf@auto_1"
pair_rc "-R -e over scaffolding" -R -e -m "auto_" "$POOL/pe"
check "P -R -e over scaffolding: the agreed answer is success (leaves adopted, scaffolding skipped)" "0" "$RC_S"
check "P -R -e over scaffolding: push adopted the deep leaf" "auto_1" "$(snaps_of "$PBK/$POOL/pe/mid/leaf")"
check "P -R -e over scaffolding: pull adopted the same" "$(snaps_of "$PBK/$POOL/pe/mid/leaf")" "$(snaps_of "$PLP/$POOL/pe/mid/leaf")"
check "P -R -e over scaffolding: push adopted the shallow leaf" "auto_1" "$(snaps_of "$PBK/$POOL/pe/a")"
check "P -R -e over scaffolding: the path container got no snapshot on either side" "0 0" \
      "$(count_snaps "$PBK/$POOL/pe/mid") $(count_snaps "$PLP/$POOL/pe/mid")"
check "P -R -e over scaffolding: the root got no snapshot on either side" "0 0" \
      "$(count_snaps "$PBK/$POOL/pe") $(count_snaps "$PLP/$POOL/pe")"

# P2. -R -e over NOTHING BUT scaffolding. Owner, 2026-11-07 (snapsend.sh/snapget.sh, the
# final verdict): snapshots that exist but none of them in the family is a refusal; a
# subtree with no snapshot at all has nothing to copy and is not a failure. Until
# 2026-11-13 this case still asserted the older contract on a snapshot-less subtree,
# and failed on every run.
zfs create -p "$POOL/pn/x" || exit 1
zfs snapshot "$POOL/pn@other_1"; zfs snapshot "$POOL/pn/x@other_1"
pair_rc "-R -e over scaffolding only" -R -e -m "auto_" "$POOL/pn"
check "P -R -e over scaffolding only: snapshots exist, none in the family -- failure, nothing was adopted" "1" "$RC_S"
check "P -R -e over scaffolding only: push says so in the same words as pull" "yes yes" \
      "$(printf '%s\n' "$OUT_S" | grep -q 'nothing was adopted' && echo yes || echo no) $(printf '%s\n' "$OUT_G" | grep -q 'nothing was adopted' && echo yes || echo no)"
zfs create -p "$POOL/pz/x" || exit 1
pair_rc "-R -e over a subtree with no snapshot at all" -R -e -m "auto_" "$POOL/pz"
check "P -R -e, no snapshot at all: not a failure -- nothing to copy, said by both" "0|yes yes" \
      "$RC_S|$(printf '%s\n' "$OUT_S" | grep -q 'nothing to copy' && echo yes || echo no) $(printf '%s\n' "$OUT_G" | grep -q 'nothing to copy' && echo yes || echo no)"

# P3. The dry-run verdict is the same line from both engines.
zfs create -p "$POOL/pp" || exit 1
zfs snapshot "$POOL/pp@auto_1"
pair_rc "dry run" -n -e -m "auto_" "$POOL/pp"
check "P dry run: push prints a PLAN= line" "1" "$(printf '%s\n' "$OUT_S" | grep -c '^PLAN=')"
check "P dry run: the same verdict from both engines (target absent -> not incremental)" \
      "$(printf '%s\n' "$OUT_G" | grep -m1 -o '^PLAN=[A-Z]* base=[^ ]*')" \
      "$(printf '%s\n' "$OUT_S" | grep -m1 -o '^PLAN=[A-Z]* base=[^ ]*')"
check "P dry run: nothing landed on either side" "no no" \
      "$(zfs list -H -o name "$PBK/$POOL/pp" >/dev/null 2>&1 && echo yes || echo no) $(zfs list -H -o name "$PLP/$POOL/pp" >/dev/null 2>&1 && echo yes || echo no)"

# P4. Full, then incremental, adopting the source's own family (-e): the two
# targets end up holding the same snapshots as the source and as each other.
zfs create -p "$POOL/pi" || exit 1
zfs snapshot "$POOL/pi@auto_1"
pair_rc "first transfer" -e -m "auto_" "$POOL/pi"
check "P first transfer: the agreed answer is success" "0" "$RC_S"
zfs snapshot "$POOL/pi@auto_2"
pair_rc "incremental" -e -m "auto_" "$POOL/pi"
check "P incremental: the agreed answer is success" "0" "$RC_S"
check "P incremental: push holds what the source holds" "$(snaps_of "$POOL/pi")" "$(snaps_of "$PBK/$POOL/pi")"
check "P incremental: pull holds the same" "$(snaps_of "$PBK/$POOL/pi")" "$(snaps_of "$PLP/$POOL/pi")"

# P5. A target with NO common snapshot (case E of P-0): it exists and holds a
# snapshot the source never had. Both refuse in the same words and leave the
# copy alone -- ZFS refuses a full stream there even with -F, and push now says
# so before sending (P-0, owner 2026-10-08, ENGINE-FREEZE.md).
zfs create -p "$POOL/pd" || exit 1
zfs snapshot "$POOL/pd@auto_1"
zfs create -p "$PBK/$POOL/pd" || exit 1
zfs snapshot "$PBK/$POOL/pd@other"
zfs create -p "$PLP/$POOL/pd" || exit 1
zfs snapshot "$PLP/$POOL/pd@other"
pair_rc "diverged target" -e -m "auto_" "$POOL/pd"
check "P diverged target: the agreed answer is refusal" "1" "$RC_S"
check "P diverged target: pull left the copy's own snapshot in place" "other" "$(snaps_of "$PLP/$POOL/pd")"
check "P diverged target: push left the copy's own snapshot in place" "other" "$(snaps_of "$PBK/$POOL/pd")"
check "P diverged target: pull says why" "yes" \
      "$(printf '%s\n' "$OUT_G" | grep -q 'shares no common snapshot' && echo yes || echo no)"
check "P diverged target: push says why, in the same words" "yes" \
      "$(printf '%s\n' "$OUT_S" | grep -q 'shares no common snapshot' && echo yes || echo no)"

# P-0 (owner, 2026-10-08, "odmrazam, wariant D3"): A BACKUP COPY FOLLOWS ITS
# SOURCE. What sits on the copy after the common snapshot is surplus; both
# engines discard it with -F and say what, at level 0. Before: push did it
# silently, pull refused with a full resend (-f) as the only way out.
said_s() { printf '%s\n' "$OUT_S" | grep -q -- "$1" && echo yes || echo no; }
# The suite's pool is created with -m none: give the copy a mountpoint of its
# own, write, unmount, and push the txg out so written@ sees it.
write_into_copy() {
    local mp; mp="$TMPD/mnt.$(printf '%s' "$1" | tr '/' '_')"
    zfs set mountpoint="$mp" "$1" && zfs mount "$1" 2>/dev/null
    dd if=/dev/urandom of="$mp/stray" bs=64k count=4 2>/dev/null
    zfs umount "$1"; zpool sync "$POOL"
}
said_g() { printf '%s\n' "$OUT_G" | grep -q -- "$1" && echo yes || echo no; }

# P6. Case B: a snapshot taken by hand on the copy, after the common one.
zfs create -p "$POOL/pb" || exit 1
zfs snapshot "$POOL/pb@auto_1"
pair_rc "B first" -e -m "auto_" "$POOL/pb"
zfs snapshot "$PBK/$POOL/pb@manual"
zfs snapshot "$PLP/$POOL/pb@manual"
zfs snapshot "$POOL/pb@auto_2"
pair_rc "B manual snapshot on the copy" -e -m "auto_" "$POOL/pb"
check "P B: the agreed answer is success" "0" "$RC_S"
check "P B: push followed the source (manual gone)" "auto_1 auto_2" "$(snaps_of "$PBK/$POOL/pb")"
check "P B: pull the same" "auto_1 auto_2" "$(snaps_of "$PLP/$POOL/pb")"
check "P B: push names what it discarded" "yes" "$(said_s 'discarding 1 snapshot(s) after @auto_1 that the source no longer has: manual')"
check "P B: pull names it in the same words" "yes" "$(said_g 'discarding 1 snapshot(s) after @auto_1 that the source no longer has: manual')"

# P7. Case C: a write to the copy after the common snapshot.
zfs create -p "$POOL/pw" || exit 1
zfs snapshot "$POOL/pw@auto_1"
pair_rc "C first" -e -m "auto_" "$POOL/pw"
for _c in "$PBK/$POOL/pw" "$PLP/$POOL/pw"; do write_into_copy "$_c"; done
zfs snapshot "$POOL/pw@auto_2"
pair_rc "C write on the copy" -e -m "auto_" "$POOL/pw"
check "P C: the agreed answer is success" "0" "$RC_S"
check "P C: push followed the source" "auto_1 auto_2" "$(snaps_of "$PBK/$POOL/pw")"
check "P C: pull the same" "auto_1 auto_2" "$(snaps_of "$PLP/$POOL/pw")"
check "P C: push says it rolled back bytes" "yes" "$(said_s 'byte(s) written after @auto_1')"
check "P C: pull says the same" "yes" "$(said_g 'byte(s) written after @auto_1')"

# P8. Case D: the SOURCE was rolled back past a snapshot the copy holds.
zfs create -p "$POOL/pr" || exit 1
zfs snapshot "$POOL/pr@auto_1"
pair_rc "D first" -e -m "auto_" "$POOL/pr"
zfs snapshot "$POOL/pr@auto_2"
pair_rc "D second" -e -m "auto_" "$POOL/pr"
zfs rollback -r "$POOL/pr@auto_1"
zfs snapshot "$POOL/pr@auto_3"
pair_rc "D source rolled back" -e -m "auto_" "$POOL/pr"
check "P D: the agreed answer is success" "0" "$RC_S"
check "P D: push followed the source (auto_2 gone)" "auto_1 auto_3" "$(snaps_of "$PBK/$POOL/pr")"
check "P D: pull the same" "auto_1 auto_3" "$(snaps_of "$PLP/$POOL/pr")"
check "P D: push names the rolled-away snapshot" "yes" "$(said_s 'after @auto_1 that the source no longer has: auto_2')"
check "P D: pull names it" "yes" "$(said_g 'after @auto_1 that the source no longer has: auto_2')"

# P9-P10. Not a backup landing (-t, an exact path -- the restore direction): the
# same surplus is refused by both, and the copy is left as it was.
zfs create -p "$POOL/px" || exit 1
zfs snapshot "$POOL/px@auto_1"
run_send_out -t -e -m "auto_" "$POOL/px" "$PBK/xs"; RC_S=$RC
run_get_out  -t -e -m "auto_" "$POOL/px" "$PLP/xg"; RC_G=$RC
check "P -t first: both landed" "0 0" "$RC_S $RC_G"
# P10: an EMPTY snapshot on the exact path adds no bytes. Both receive
# without -F and keep it (snapget always did; push now matches).
zfs snapshot "$PBK/xs@manual"
zfs snapshot "$PLP/xg@manual"
zfs snapshot "$POOL/px@auto_2"
run_send_out -t -e -m "auto_" "$POOL/px" "$PBK/xs"; RC_S=$RC
run_get_out  -t -e -m "auto_" "$POOL/px" "$PLP/xg"; RC_G=$RC
check "P -t empty snapshot: both receive" "0 0" "$RC_S $RC_G"
check "P -t empty snapshot: push kept it" "auto_1 manual auto_2" "$(snaps_of "$PBK/xs")"
check "P -t empty snapshot: pull kept it" "auto_1 manual auto_2" "$(snaps_of "$PLP/xg")"
# P9: a WRITE on the exact path -- refused by both, the copy left as it was.
for _c in "$PBK/xs" "$PLP/xg"; do write_into_copy "$_c"; done
zfs snapshot "$POOL/px@auto_3"
run_send_out -t -e -m "auto_" "$POOL/px" "$PBK/xs"; RC_S=$RC; OUT_S="$OUT"
run_get_out  -t -e -m "auto_" "$POOL/px" "$PLP/xg"; RC_G=$RC; OUT_G="$OUT"
check "P -t write: both refuse" "1 1" "$RC_S $RC_G"
check "P -t write: push left the copy alone" "auto_1 manual auto_2" "$(snaps_of "$PBK/xs")"
check "P -t write: pull left the copy alone" "auto_1 manual auto_2" "$(snaps_of "$PLP/xg")"
check "P -t write: push says it is not a backup landing" "yes" "$(said_s 'is not a backup landing')"

# --- REV-20261112-195 ----------------------------------------------------------
# Both engines, exact paths (-t: not a backup landing). The bookmark carries the
# target head's GUID after the source pruned that head (@auto_2).
r195_pair() {   # <src> <push target> <pull target> <args...> -> RC_S RC_G OUT_S OUT_G
    local s="$1" ts="$2" tg="$3"; shift 3
    run_send_out -t "$@" "$s" "$ts"; RC_S=$RC; OUT_S="$OUT"
    run_get_out  -t "$@" "$s" "$tg"; RC_G=$RC; OUT_G="$OUT"
}
# F1: a write after the bookmarked head. The push used to skip its divergence
# check on the bookmark path and roll the write back with recv -F (old code:
# "0 1"); now both refuse and leave the copy as it was. Then the same with no
# common snapshot at all (bookmark only), and the positive case with no write.
zfs create -p "$POOL/rf1" || exit 1
zfs snapshot "$POOL/rf1@auto_1"; r195_pair "$POOL/rf1" "$PBK/f1s" "$PLP/f1g" -e
tick; zfs snapshot "$POOL/rf1@auto_2"; r195_pair "$POOL/rf1" "$PBK/f1s" "$PLP/f1g" -e
zfs destroy "$POOL/rf1@auto_2"
for _c in "$PBK/f1s" "$PLP/f1g"; do write_into_copy "$_c"; done
tick; zfs snapshot "$POOL/rf1@auto_3"
r195_pair "$POOL/rf1" "$PBK/f1s" "$PLP/f1g" -e
check "R195 F1: write after the bookmarked head, -t: both refuse" "1 1" "$RC_S $RC_G"
check "R195 F1: push left the copy alone" "auto_1 auto_2" "$(snaps_of "$PBK/f1s")"
check "R195 F1: push says it is not a backup landing" "yes" "$(said_s 'is not a backup landing')"
zfs destroy "$POOL/rf1@auto_1"
r195_pair "$POOL/rf1" "$PBK/f1s" "$PLP/f1g" -e
check "R195 F1: bookmark only (no common snapshot), -t write: both refuse" "1 1" "$RC_S $RC_G"
check "R195 F1: bookmark only: push left the copy alone" "auto_1 auto_2" "$(snaps_of "$PBK/f1s")"
zfs create -p "$POOL/rf1p" || exit 1
zfs snapshot "$POOL/rf1p@auto_1"; r195_pair "$POOL/rf1p" "$PBK/f1ps" "$PLP/f1pg" -e
tick; zfs snapshot "$POOL/rf1p@auto_2"; r195_pair "$POOL/rf1p" "$PBK/f1ps" "$PLP/f1pg" -e
zfs destroy "$POOL/rf1p@auto_2"
tick; zfs snapshot "$POOL/rf1p@auto_3"
r195_pair "$POOL/rf1p" "$PBK/f1ps" "$PLP/f1pg" -e
check "R195 F1: no write after the bookmarked head, -t: both continue" "0 0" "$RC_S $RC_G"
check "R195 F1: no write: push" "auto_1 auto_2 auto_3" "$(snaps_of "$PBK/f1ps")"
check "R195 F1: no write: pull" "auto_1 auto_2 auto_3" "$(snaps_of "$PLP/f1pg")"

# F2: the list that names the bridge fails, or lacks the newest snapshot. Unknown
# is not "none in between": both refuse (old code: a single diff, rc 0, and the
# bookmark moved past @d2 for good). The next healthy run still carries @d2.
R195D="$(mktemp -d)"; mkdir -p "$R195D/bin"
export R195_REAL="$(command -v zfs)"
cat > "$R195D/bin/zfs" <<'SHIM'
#!/bin/bash
if [ -n "${R195_DS:-}" ] && [ "$*" = "list -H -p -o name,createtxg -t snapshot,bookmark -d 1 $R195_DS" ]; then
    case "${R195_MODE:-}" in
        fail) echo "cannot open '$R195_DS': simulated I/O error" >&2; exit 1 ;;
        nolatest) "$R195_REAL" "$@" | grep -v "@${R195_LATEST}	"; exit 0 ;;
    esac
fi
exec "$R195_REAL" "$@"
SHIM
chmod +x "$R195D/bin/zfs"
zfs create -p "$POOL/rf2" || exit 1
zfs snapshot "$POOL/rf2@d1"; r195_pair "$POOL/rf2" "$PBK/f2s" "$PLP/f2g" -e
tick; zfs snapshot "$POOL/rf2@h1"; r195_pair "$POOL/rf2" "$PBK/f2s" "$PLP/f2g" -e
zfs destroy "$POOL/rf2@h1"
tick; zfs snapshot "$POOL/rf2@d2"
tick; zfs snapshot "$POOL/rf2@h2"
export R195_DS="$POOL/rf2" R195_LATEST="h2"
for R195_MODE in fail nolatest; do
    export R195_MODE
    PATH="$R195D/bin:$PATH" r195_pair "$POOL/rf2" "$PBK/f2s" "$PLP/f2g" -e
    check "R195 F2: bridge list $R195_MODE: both refuse" "1 1" "$RC_S $RC_G"
    check "R195 F2: bridge list $R195_MODE: push sent nothing" "d1 h1" "$(snaps_of "$PBK/f2s")"
    check "R195 F2: bridge list $R195_MODE: pull sent nothing" "d1 h1" "$(snaps_of "$PLP/f2g")"
done
unset R195_DS R195_MODE R195_LATEST
r195_pair "$POOL/rf2" "$PBK/f2s" "$PLP/f2g" -e
check "R195 F2: the next healthy run carries @d2 too" "0 0 d1 h1 d2 h2 d1 h1 d2 h2" \
      "$RC_S $RC_G $(snaps_of "$PBK/f2s") $(snaps_of "$PLP/f2g")"

# F3: -T measures a bookmark-backed interval from the bookmark's creation. Over
# the threshold: the single diff (old code: every snapshot, -T ignored).
for _t in 1 1000; do
    zfs create -p "$POOL/rf3t$_t" || exit 1
    zfs snapshot "$POOL/rf3t$_t@d1"; r195_pair "$POOL/rf3t$_t" "$PBK/f3s$_t" "$PLP/f3g$_t" -e
    tick; zfs snapshot "$POOL/rf3t$_t@h1"; r195_pair "$POOL/rf3t$_t" "$PBK/f3s$_t" "$PLP/f3g$_t" -e
    zfs destroy "$POOL/rf3t$_t@h1"
    tick; zfs snapshot "$POOL/rf3t$_t@m1"
    tick; zfs snapshot "$POOL/rf3t$_t@m2"
    tick; zfs snapshot "$POOL/rf3t$_t@m3"
    tick
    r195_pair "$POOL/rf3t$_t" "$PBK/f3s$_t" "$PLP/f3g$_t" -e -T "$_t"
    _want="d1 h1 m1 m2 m3"; [ "$_t" = 1 ] && _want="d1 h1 m3"
    check "R195 F3: -T $_t from a bookmark: exit 0" "0 0" "$RC_S $RC_G"
    check "R195 F3: -T $_t from a bookmark: push" "$_want" "$(snaps_of "$PBK/f3s$_t")"
    check "R195 F3: -T $_t from a bookmark: pull" "$_want" "$(snaps_of "$PLP/f3g$_t")"
done

# --- REV-20261104-186 F1/F4/F5/F6 ---------------------------------------------
# F1: the protected-snapshot listing before a force-full destroy is fail-closed.
# F4: the -F collision scan maps a nested target child by its FULL relative path.
# F5: a failed remote `zfs list` is not an empty list. F6: -m is a literal prefix.
# The shim style is test/delsnaps/run.sh's: a fake zfs first on PATH breaks ONE call,
# records every destroy, and execs the real zfs for the rest.
R186D="$(mktemp -d)"; mkdir -p "$R186D/bin" "$R186D/f5bin"
export R186_LOG="$R186D/destroys" R186_REAL="$(command -v zfs)"
cat > "$R186D/bin/zfs" <<'SHIM'
#!/bin/bash
if [ "$1" = destroy ]; then echo "destroy $*" >> "$R186_LOG"; fi
if [ -n "${F1_TGT:-}" ] && [ "$1 $2 $3 $4 $5 $6 $7" = "list -t snapshot -H -o name -r" ] \
   && [ "${!#}" = "$F1_TGT" ]; then
    echo "cannot iterate '$F1_TGT': simulated I/O error" >&2; exit 1
fi
# F1P_TGT: the EXISTENCE check of the target says "permission denied" (not "does not
# exist"), and the protected listing fails too (main masked that one with `|| true`).
if [ -n "${F1P_TGT:-}" ]; then
    if [ "$*" = "list -H -o name -- $F1P_TGT" ]; then
        echo "cannot open '$F1P_TGT': permission denied" >&2; exit 1
    fi
    if [ "$1 $2 $3 $4 $5 $6 $7" = "list -t snapshot -H -o name -r" ] && [ "${!#}" = "$F1P_TGT" ]; then
        echo "cannot open '$F1P_TGT': permission denied" >&2; exit 1
    fi
fi
# F1M_TGT: the protected listing succeeds but carries a line that is not a snapshot.
if [ -n "${F1M_TGT:-}" ] && [ "$1 $2 $3 $4 $5 $6 $7" = "list -t snapshot -H -o name -r" ] \
   && [ "${!#}" = "$F1M_TGT" ]; then
    "$R186_REAL" list -t snapshot -H -o name -d 1 -- "$F1M_TGT" | head -n 1
    echo "garbage-without-at"; exit 0
fi
# F4P_SRC: the existence check of ONE source child says "permission denied".
if [ -n "${F4P_SRC:-}" ] && [ "$*" = "list -H -o name -- $F4P_SRC" ]; then
    echo "cannot open '$F4P_SRC': permission denied" >&2; exit 1
fi
exec "$R186_REAL" "$@"
SHIM
chmod +x "$R186D/bin/zfs"

# The same argv through either engine; local mode, so both do identical work.
r186_run() {   # <send|get> <name> <engine args...> -> RC, OUT
    local eng="$1" name="$2"; shift 2
    if [ "$eng" = send ]; then run_send_out "$@" "$POOL/$name" "$BK"
    else run_get_out "$@" "$SRCBASE/$POOL/$name" "$LOCALPULL"; fi
}
r186_src() { if [ "$1" = send ]; then echo "$POOL/$2"; else echo "$SRCBASE/$POOL/$2"; fi; }
r186_tgt() { if [ "$1" = send ]; then echo "$BK/$POOL/$2"; else echo "$PULLED/$POOL/$2"; fi; }
r186_shim() {  # r186_run through the shim; F1_TGT (exported by the caller) names the call to break
    local p0="$PATH"; PATH="$R186D/bin:$PATH"; r186_run "$@"; PATH="$p0"
}
r186_said() { printf '%s\n' "$OUT" | grep -c -- "$1"; }

for eng in send get; do
    # F1a: the listing of the target's snapshots fails -> refuse BEFORE any destroy.
    # Old engines read the failure as "nothing reserved" and destroyed the target.
    zfs create -p "$(r186_src $eng f1a$eng)" || exit 1
    zfs snapshot "$(r186_src $eng f1a$eng)@auto_1"
    r186_run $eng f1a$eng -e -m "auto_"
    F1T="$(r186_tgt $eng f1a$eng)"
    tick; zfs snapshot "$(r186_src $eng f1a$eng)@auto_2"
    : > "$R186_LOG"; export F1_TGT="$F1T"
    r186_shim $eng f1a$eng -f -e -m "auto_"
    unset F1_TGT
    check "F1 $eng: listing fails -> rc != 0" "yes" "$([ "$RC" -ne 0 ] && echo yes || echo no)"
    check "F1 $eng: listing fails -> no destroy was issued" "0" "$(grep -c . "$R186_LOG")"
    check "F1 $eng: listing fails -> the target's snapshots are unchanged" "auto_1" "$(snaps_of "$F1T")"
    check "F1 $eng: listing fails -> the refusal is named" "yes" \
          "$([ "$(r186_said 'Refusing the destructive full transfer')" -ge 1 ] && echo yes || echo no)"

    # F1b: positive control through the SAME shim, nothing broken -> -f proceeds.
    zfs create -p "$(r186_src $eng f1b$eng)" || exit 1
    zfs snapshot "$(r186_src $eng f1b$eng)@auto_1"
    r186_run $eng f1b$eng -e -m "auto_"
    tick; zfs snapshot "$(r186_src $eng f1b$eng)@auto_2"
    : > "$R186_LOG"
    r186_shim $eng f1b$eng -f -e -m "auto_"
    check "F1 $eng control: shim, nothing broken -> -f rc 0, target rebuilt" "0|auto_2" \
          "$RC|$(snaps_of "$(r186_tgt $eng f1b$eng)")"
    check "F1 $eng control: the shim does see the destroy" "yes" \
          "$([ "$(grep -c . "$R186_LOG")" -ge 1 ] && echo yes || echo no)"

    # F1c: the existence check of the target is "permission denied" -> UNKNOWN, refuse.
    # The protected listing is failed too, so main (which masked it with `|| true`) destroys.
    zfs create -p "$(r186_src $eng f1c$eng)" || exit 1
    zfs snapshot "$(r186_src $eng f1c$eng)@auto_1"
    r186_run $eng f1c$eng -e -m "auto_"
    F1T="$(r186_tgt $eng f1c$eng)"
    tick; zfs snapshot "$(r186_src $eng f1c$eng)@auto_2"
    : > "$R186_LOG"; export F1P_TGT="$F1T"
    r186_shim $eng f1c$eng -f -e -m "auto_"
    unset F1P_TGT
    check "F1 $eng probe: existence check denied -> rc != 0" "yes" "$([ "$RC" -ne 0 ] && echo yes || echo no)"
    check "F1 $eng probe: existence check denied -> no destroy was issued" "0" "$(grep -c . "$R186_LOG")"
    check "F1 $eng probe: existence check denied -> the target's snapshots are unchanged" "auto_1" "$(snaps_of "$F1T")"
    check "F1 $eng probe: existence check denied -> the refusal is named" "yes" \
          "$([ "$(r186_said 'Refusing the destructive full transfer')" -ge 1 ] && echo yes || echo no)"
done

# F1d (send only): the protected listing is rc 0 but holds a line that is not a snapshot
# of the target -> the answer cannot be trusted, refuse. Main grepped it and destroyed.
zfs create -p "$POOL/f1dsend" || exit 1
zfs snapshot "$POOL/f1dsend@auto_1"
r186_run send f1dsend -e -m "auto_"
F1T="$(r186_tgt send f1dsend)"
tick; zfs snapshot "$POOL/f1dsend@auto_2"
: > "$R186_LOG"; export F1M_TGT="$F1T"
r186_shim send f1dsend -f -e -m "auto_"
unset F1M_TGT
check "F1 send malformed: rc != 0" "yes" "$([ "$RC" -ne 0 ] && echo yes || echo no)"
check "F1 send malformed: no destroy was issued" "0" "$(grep -c . "$R186_LOG")"
check "F1 send malformed: the target's snapshots are unchanged" "auto_1" "$(snaps_of "$F1T")"
check "F1 send malformed: the refusal is named" "yes" \
      "$([ "$(r186_said 'Refusing the destructive full transfer')" -ge 1 ] && echo yes || echo no)"

# F4: nested root/a/b with a common snapshot. -F only acts together with -r (atomic
# recursion), so -r -F is used here. The old scan compared tgt/a/b with src/b (the
# basename hung under the root), saw "no such snapshot" and upgraded to a full resend.
for eng in send get; do
    S="$(r186_src $eng f4$eng)"; zfs create -p "$S/a/b" || exit 1
    zfs snapshot -r "$S@base"
    r186_run $eng f4$eng -r -e -m "base"
    T4="$(r186_tgt $eng f4$eng)"
    check "F4 $eng setup: initial -r transfer replicated the depth-2 child" "base" "$(snaps_of "$T4/a/b")"
    tick; zfs snapshot -r "$S@auto_2"
    r186_run $eng f4$eng -r -F -v 3 -e -m "auto_"
    check "F4 $eng: equal GUIDs at depth 2 -> rc 0" "0" "$RC"
    check "F4 $eng: equal GUIDs at depth 2 -> NOT upgraded to a full" "0" "$(r186_said 'Upgrading this run to a full')"
    check "F4 $eng: the incremental reached the depth-2 child" "base auto_2" "$(snaps_of "$T4/a/b")"

    # F4b control: a different @base on the target child -> a genuine mismatch is still found.
    S="$(r186_src $eng f4x$eng)"; zfs create -p "$S/a/b" || exit 1
    zfs snapshot -r "$S@base"
    r186_run $eng f4x$eng -r -e -m "base"
    T4="$(r186_tgt $eng f4x$eng)"
    zfs destroy "$T4/a/b@base" && zfs snapshot "$T4/a/b@base"
    tick; zfs snapshot -r "$S@auto_2"
    r186_run $eng f4x$eng -r -F -v 3 -e -m "auto_"
    check "F4 $eng control: a different @base on the target child -> upgraded to a full" "1" \
          "$(r186_said 'Upgrading this run to a full')"

    # F4c: two different parents, the same leaf name (root/a/x, root/b/x). The old basename
    # mapping compared both target leaves with root/x, so equal GUIDs looked like a collision.
    S="$(r186_src $eng f4d$eng)"; zfs create -p "$S/a/x" || exit 1; zfs create -p "$S/b/x" || exit 1
    zfs snapshot -r "$S@base"
    r186_run $eng f4d$eng -r -e -m "base"
    T4="$(r186_tgt $eng f4d$eng)"
    tick; zfs snapshot -r "$S@auto_2"
    r186_run $eng f4d$eng -r -F -v 3 -e -m "auto_"
    check "F4 $eng dup leaf: root/a/x + root/b/x with equal GUIDs -> rc 0" "0" "$RC"
    check "F4 $eng dup leaf: NOT upgraded to a full" "0" "$(r186_said 'Upgrading this run to a full')"
    check "F4 $eng dup leaf: the incremental reached both leaves" "base auto_2|base auto_2" \
          "$(snaps_of "$T4/a/x")|$(snaps_of "$T4/b/x")"
done

# F4d (send only): the existence check of a SOURCE child is "permission denied" -> the scan
# cannot complete, so it must NOT upgrade to a destroying full (main: basename bug upgraded).
S="$(r186_src send f4psend)"; zfs create -p "$S/a/b" || exit 1
zfs snapshot -r "$S@base"
r186_run send f4psend -r -e -m "base"
tick; zfs snapshot -r "$S@auto_2"
export F4P_SRC="$S/a/b"
r186_shim send f4psend -r -F -v 3 -e -m "auto_"
unset F4P_SRC
check "F4 send probe unknown: NOT upgraded to a full" "0" "$(r186_said 'Upgrading this run to a full')"
check "F4 send probe unknown: the scan says it could not complete" "yes" \
      "$([ "$(r186_said 'could not complete -- NOT upgrading')" -ge 1 ] && echo yes || echo no)"

# F5: get_sorted_snapshots lifted from each engine (+ probe_dataset and dataset_presence from the lib) and
# run with a fake ssh that executes its command locally, so the "remote" is this pool.
# The fake zfs fails `list -t snapshot` for ONE named dataset (F5_BAD).
cat > "$R186D/f5bin/ssh" <<'SHIM'
#!/bin/bash
# F5_SSH255: a dead transport -- exit 255 without running anything.
if [ -n "${F5_SSH255:-}" ]; then echo "ssh: connect to host somehost port 22: Connection refused" >&2; exit 255; fi
exec bash -c "${!#}"
SHIM
cat > "$R186D/f5bin/zfs" <<'SHIM'
#!/bin/bash
if [ "$1" = list ] && [ -n "${F5_BAD:-}" ] && [ "${!#}" = "$F5_BAD" ] \
   && printf '%s ' "$@" | grep -q -- ' -t snapshot '; then
    echo "cannot open '$F5_BAD': simulated failure" >&2; exit "${F5_RC:-1}"
fi
exec "$R186_REAL" "$@"
SHIM
chmod +x "$R186D/f5bin/ssh" "$R186D/f5bin/zfs"
r186_fn() { sed -n "/^$2() {/,/^}/p" "$1"; }   # the suite-local twin of harness product_fn
zfs create -p "$POOL/f5ok" || exit 1
zfs create -p "$POOL/f5bad" || exit 1
zfs snapshot "$POOL/f5ok@auto_1"; zfs snapshot "$POOL/f5bad@auto_1"
tick; zfs snapshot "$POOL/f5ok@auto_2"
# M5 (audit 2026-12-04; owner 2026-12-05 "A"): a hand-made name with a space.
zfs create -p "$POOL/f5sp" || exit 1
zfs snapshot "$POOL/f5sp@auto_1"; tick; zfs snapshot "$POOL/f5sp@przed aktualizacja"; tick; zfs snapshot "$POOL/f5sp@auto_2"
for engfile in "$SNAPSEND" "$SNAPGET"; do
    en="$(basename "$engfile" .sh)"
    { r186_fn "$engfile" get_sorted_snapshots; r186_fn "$REPO/lib-zfs-snap.sh" probe_dataset; r186_fn "$REPO/lib-zfs-snap.sh" dataset_presence; } > "$R186D/fn-$en.sh"
    [ -s "$R186D/fn-$en.sh" ] || { echo "cannot lift get_sorted_snapshots/probe_dataset for $en" >&2; exit 1; }
    f5() {   # <dataset> <bad-dataset-or-empty> -> "rc|names"
        local o r
        o=$( . "$R186D/fn-$en.sh"
             log() { echo "LOG $*" >&2; }
             remote_refused_by_gate() { return 1; }
             SSH_OPTS=(); RECURSIVE=0
             export F5_BAD="$2" PATH="$R186D/f5bin:$PATH"
             get_sorted_snapshots "$1" someuser somehost 2>/dev/null )
        r=$?
        printf '%s|%s' "$r" "$(printf '%s' "$o" | tr '\n' ' ' | sed 's/ $//')"
    }
    check "F5 $en: remote zfs list fails on an EXISTING dataset -> rc 1, no list" "1|" "$(f5 "$POOL/f5bad" "$POOL/f5bad")"
    # Exit 77 (neither "absent" nor transport) on an existing dataset, and a dead ssh (255).
    check "F5 $en: remote zfs list exits 77 on an EXISTING dataset -> rc 1, no list" "1|" \
          "$(F5_RC=77 f5 "$POOL/f5bad" "$POOL/f5bad")"
    check "F5 $en: ssh transport failure (255) -> rc 1, no list" "1|" \
          "$(F5_SSH255=1 f5 "$POOL/f5ok" "")"
    check "F5 $en: dataset that does not exist -> rc 0, empty list" "0|" "$(f5 "$POOL/f5nope" "")"
    check "F5 $en: two snapshots -> rc 0, oldest first" "0|auto_1 auto_2" "$(f5 "$POOL/f5ok" "")"
    # A21 (field 2026-11-06): the LOCAL side. A dataset that does not exist yet (the first copy onto
    # a replica medium) is an empty list, not "Could not list ... failure"; a real failure still is.
    f5l() {   # <dataset> <bad-dataset-or-empty> -> "rc|names|failure-lines"
        local o r
        o=$( . "$R186D/fn-$en.sh"
             log() { echo "LOG $*"; }
             SSH_OPTS=(); RECURSIVE=0
             export F5_BAD="$2" PATH="$R186D/f5bin:$PATH"
             get_sorted_snapshots "$1" 2>/dev/null )
        r=$?
        printf '%s|%s|%s' "$r" "$(printf '%s
' "$o" | grep -v '^LOG' | tr '
' ' ' | sed 's/ *$//')"             "$(printf '%s
' "$o" | grep -c 'Could not list the snapshots')"
    }
    check "A21 $en: local dataset that does not exist -> rc 0, empty list, no failure line" "0||0" "$(f5l "$POOL/f5nope" "")"
    check "A21 $en: local zfs list fails on an EXISTING dataset -> rc 1, failure said" "1||1" "$(f5l "$POOL/f5bad" "$POOL/f5bad")"
    # M5: the space-named snapshot is not in the list (the callers word-split it: measured on
    # pve10, -e sent '@aktualizacja' and failed), and it is said once per dataset per run --
    # a second read in the same run is silent. The run's own file M5_WARNED (B76: made by
    # mktemp at the start of the run); the old predictable name in TMPDIR is planted as a
    # symlink to a file of "another account", which must stay untouched.
    m5d=$(mktemp -d)
    : > "$m5d/victim"
    m5o=$( . "$R186D/fn-$en.sh"; log() { echo "LOG $*"; }; SSH_OPTS=(); RECURSIVE=0
           export TMPDIR="$m5d"; ln -s "$m5d/victim" "$m5d/zfs-snapshot-all-m5.$$"
           M5_WARNED=$(mktemp "$m5d/zfs-snapshot-all-m5.XXXXXXXX")
           get_sorted_snapshots "$POOL/f5sp"; get_sorted_snapshots "$POOL/f5sp" )
    check "M5 $en: a name with a space is not in the list" "auto_1 auto_2 auto_1 auto_2" \
          "$(printf '%s\n' "$m5o" | grep -v '^LOG' | tr '\n' ' ' | sed 's/ *$//')"
    check "M5 $en: ...and it is warned about once in the run" "1" \
          "$(printf '%s\n' "$m5o" | grep -c "WARNING: skipped snapshot(s) of '$POOL/f5sp' with a space in the name: 'przed aktualizacja'")"
    check "B76 $en: a planted file at the old predictable name is not written" "0" "$(wc -c < "$m5d/victim" | tr -d ' ')"
    # No run file (mktemp failed): the warning is repeated, nothing is written in TMPDIR.
    m5o=$( . "$R186D/fn-$en.sh"; log() { echo "LOG $*"; }; SSH_OPTS=(); RECURSIVE=0
           export TMPDIR="$m5d"; M5_WARNED=""
           get_sorted_snapshots "$POOL/f5sp"; get_sorted_snapshots "$POOL/f5sp" )
    check "B76 $en: no run file -> warned on every read, victim still untouched" "2|0" \
          "$(printf '%s\n' "$m5o" | grep -c "WARNING: skipped snapshot(s) of '$POOL/f5sp'")|$(wc -c < "$m5d/victim" | tr -d ' ')"
    rm -rf "$m5d"
done

# A20 (field 2026-11-06): a pvesr source is never held, and Proxmox VE rotates its __replicate_
# snapshot every few hours; a 2.7 h send onto a USB medium found the snapshot it sent gone at the
# proof and called a landed copy VERIFY FAILED. validate_snapshot lifted from each engine, with
# get_snapshot_guid answering from a table: the GUID recorded at the send proves it; a wrong
# target GUID, or nothing recorded, still fails.
for engfile in "$SNAPSEND" "$SNAPGET"; do
    en="$(basename "$engfile" .sh)"
    r186_fn "$engfile" validate_snapshot > "$R186D/vs-$en.sh"
    [ -s "$R186D/vs-$en.sh" ] || { echo "cannot lift validate_snapshot from $en" >&2; exit 1; }
    a20() {   # <src-guid-or-empty> <tgt-guid> <recorded-or-empty> -> rc
        ( . "$R186D/vs-$en.sh"
          log() { :; }
          get_snapshot_guid() { case "$1" in src/*) [ -n "$A20_S" ] && echo "$A20_S" ;; *) echo "$A20_T" ;; esac; }
          A20_S="$1" A20_T="$2"
          validate_snapshot src/ds tgt/ds snap u h "$3" )
        echo $?
    }
    check "A20 $en: source snapshot gone, target carries the GUID recorded at the send -> proven" "0" "$(a20 "" 111 111)"
    check "A20 $en: source snapshot gone, target GUID differs from the recorded one -> FAILED" "1" "$(a20 "" 222 111)"
    check "A20 $en: source snapshot gone, nothing recorded -> FAILED" "1" "$(a20 "" 111 "")"
    check "A20 $en: live source GUID still wins over the recorded one" "1" "$(a20 333 111 111)"
done

# F6: -m is a literal prefix. `.` used to match any character, so the newer
# dailyX2026_b was picked over daily.2026_a (it is also the newest regex match).
for eng in send get; do
    S="$(r186_src $eng f6$eng)"; zfs create -p "$S" || exit 1
    zfs snapshot "$S@daily.2026_a"
    tick; zfs snapshot "$S@dailyX2026_b"
    r186_run $eng f6$eng -e -m "daily.2026"
    check "F6 $eng: -m daily.2026 takes daily.2026_a, never the newer dailyX2026_b" "0|daily.2026_a" \
          "$RC|$(snaps_of "$(r186_tgt $eng f6$eng)")"

    # ZFS snapshot names allow only alphanumerics and -_.: (and a space), so a
    # bracket name is normally refused at creation; try it, and skip if it is.
    S="$(r186_src $eng f6m$eng)"; zfs create -p "$S" || exit 1
    if zfs snapshot "$S@d[a]ily_1" 2>/dev/null; then
        tick; zfs snapshot "$S@daily_2"
        r186_run $eng f6m$eng -e -m "d[a]ily"
        check "F6 $eng: -m 'd[a]ily' selects the literal d[a]ily_1, not daily_2" "0|d[a]ily_1" \
              "$RC|$(snaps_of "$(r186_tgt $eng f6m$eng)")"
    else
        echo "SKIP F6 $eng bracket case: this ZFS refuses [ ] in snapshot names"
    fi

    # F6 measurement: which of these characters does ZFS accept in a snapshot name? For each
    # accepted regex metachar a newer decoy the char-as-regex would match sits beside it
    # (X for '.', plain dx_2 for the rest); only the literal d<ch>x_1 may reach the target.
    f6i=0
    for ch in '.' '+' '*' '?' '^' '$' '\' '[' ']' '(' ')' '|' '{' '}' ':' '%' '-'; do
        f6i=$((f6i + 1)); S="$(r186_src $eng f6c$f6i$eng)"; zfs create -p "$S" || exit 1
        if ! zfs snapshot "$S@d${ch}x_1" 2>/dev/null; then
            echo "SKIP F6 '$ch': zfs rejects it in snapshot names"
            continue
        fi
        case "$ch" in
            '.') decoy="dXx_2" ;;
            ':'|'%'|'-') decoy="" ;;
            *) decoy="dx_2" ;;
        esac
        if [ -n "$decoy" ]; then tick; zfs snapshot "$S@$decoy"; fi
        r186_run $eng f6c$f6i$eng -e -m "d${ch}x"
        check "F6 $eng: -m 'd${ch}x' sends only the literal d${ch}x_1" "0|d${ch}x_1" \
              "$RC|$(snaps_of "$(r186_tgt $eng f6c$f6i$eng)")"
    done
done

# F5, round 3 (REV-186 verification of 92c81fcf): the -n CALLER, through the real engine.
# A pair with a common snapshot; one discovery step is broken at a time: the local filter
# (an awk that fails only on get_sorted_snapshots' program), the target listing in
# find_common_snapshot (1st call) or in the conflict scan (2nd call), the source listing in
# the conflict scan, the target's existence check ("permission denied" is not "absent").
# Each must end rc 2 with INCOMPLETE on stderr, the diagnostic, no PLAN= line, no conflict
# list, no destroy, the target untouched. Old engines answered rc 0/1 with
# an empty or partial picture. Controls: the healthy pair (rc 0, PLAN=INCREMENTAL) and a
# real conflict (rc 1, the extra snapshot listed).
mkdir -p "$R186D/f5cbin"
export R186D_C="$R186D/f5c.count" R186_AWK="$(command -v awk)"
cat > "$R186D/f5cbin/zfs" <<'SHIM'
#!/bin/bash
if [ -n "${F5C_DS:-}" ] && [ "$1" = list ] && [ "${!#}" = "$F5C_DS" ] \
   && [[ " $* " == *" -t snapshot "* ]] && [[ " $* " == *" -s creation "* ]]; then
    n=$(( $(cat "$R186D_C" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$R186D_C"
    if [ "$n" -gt "${F5C_SKIP:-0}" ]; then echo "cannot iterate '$F5C_DS': simulated I/O error" >&2; exit 1; fi
fi
# F5C_EX: the existence check of one dataset says "permission denied", not "does not exist".
if [ -n "${F5C_EX:-}" ] && { [ "$*" = "list -H -o name -- $F5C_EX" ] || [ "$*" = "list -H $F5C_EX" ]; }; then
    echo "cannot open '$F5C_EX': permission denied" >&2; exit 1
fi
if [ "$1" = destroy ]; then echo "destroy $*" >> "$R186_LOG"; fi
if [ "$1" = send ] && [ -n "${F5C_SENDLOG:-}" ]; then echo "send $*" >> "$F5C_SENDLOG"; fi
exec "$R186_REAL" "$@"
SHIM
cat > "$R186D/f5cbin/awk" <<'SHIM'
#!/bin/bash
if [ -n "${F5C_AWK:-}" ] && [ "$1" = -F ] && [ "$2" = @ ] && [ "$3" = 'NF > 1 && $2 !~ /[ \t]/ {print $2}' ]; then
    exit 2
fi
exec "$R186_AWK" "$@"
SHIM
chmod +x "$R186D/f5cbin/zfs" "$R186D/f5cbin/awk"
f5c_run() {   # <send|get> <name> [engine args] -> RC, OUT of `-n -m auto_` through the f5c shims
    local p0="$PATH"; PATH="$R186D/f5cbin:$PATH"; rm -f "$R186D_C"
    r186_run "$1" "$2" "${@:3}" -n -m "auto_"; PATH="$p0"
}
f5c_plans() { printf '%s\n' "$OUT" | grep -c '^PLAN='; }
for eng in send get; do
    S="$(r186_src $eng f5c$eng)"; T="$(r186_tgt $eng f5c$eng)"
    zfs create -p "$S" || exit 1; zfs snapshot "$S@auto_1"
    r186_run $eng f5c$eng -e -m "auto_"
    check "F5c $eng: setup -- the pair has its common snapshot" "0|auto_1" "$RC|$(snaps_of "$T")"

    f5c_run $eng f5c$eng
    check "F5c $eng: control -- a healthy pair, -n rc 0 and one PLAN=INCREMENTAL" "0|1" \
          "$RC|$(printf '%s\n' "$OUT" | grep -c '^PLAN=INCREMENTAL base=auto_1 ')"
    zfs snapshot "$T@extra_1"
    f5c_run $eng f5c$eng
    check "F5c $eng: control -- a real conflict, -n rc 1 and the extra snapshot listed" "1|1" \
          "$RC|$(printf '%s\n' "$OUT" | grep -c "^$T@extra_1\$")"
    zfs destroy "$T@extra_1"

    for f5c in "filter|F5C_AWK=1|Could not filter the snapshot list" \
               "target listing in find_common_snapshot|F5C_DS=$T F5C_SKIP=0|Could not list the snapshots of '$T'" \
               "target listing in the conflict scan|F5C_DS=$T F5C_SKIP=1|Could not list the snapshots of '$T'" \
               "source listing in the conflict scan|F5C_DS=$S F5C_SKIP=1|Could not list the snapshots of '$S'" \
               "target existence check (permission denied)|F5C_EX=$T|Could not establish whether '$T'"; do
        what="${f5c%%|*}"; rest="${f5c#*|}"; envs="${rest%%|*}"; diag="${rest#*|}"
        d0=$(cat "$R186_LOG" 2>/dev/null | wc -l)
        # shellcheck disable=SC2086
        eval "export $envs"; f5c_run $eng f5c$eng; unset F5C_AWK F5C_DS F5C_SKIP F5C_EX
        d1=$(cat "$R186_LOG" 2>/dev/null | wc -l)
        calls=$(cat "$R186D_C" 2>/dev/null || echo 0)
        want_calls=0; case "$envs" in *SKIP=0*) want_calls=1 ;; *SKIP=1*) want_calls=2 ;; esac
        check "F5c $eng: $what fails -> rc 2, INCOMPLETE, the diagnostic, no PLAN=, no conflict list, no destroy, target as before" \
              "2|1|1|0|0|$want_calls|0|auto_1" \
              "$RC|$(printf '%s\n' "$OUT" | grep -c "^INCOMPLETE: ")|$([ "$(r186_said "$diag")" -gt 0 ] && echo 1 || echo 0)|$(f5c_plans)|$(printf '%s\n' "$OUT" | grep -c "^$T@")|$calls|$((d1 - d0))|$(snaps_of "$T")"
    done

    # The REAL run, the same unanswerable target: no base and no first copy -- no zfs send at
    # all, the diagnostic, rc != 0 (round 3 before this fix sent `-I <src>@` with an empty base).
    zfs snapshot "$S@auto_2"; : > "$R186D/f5c.sends"
    export F5C_EX="$T" F5C_SENDLOG="$R186D/f5c.sends"; p0="$PATH"; PATH="$R186D/f5cbin:$PATH"
    r186_run $eng f5c$eng -e -m "auto_"; PATH="$p0"; unset F5C_EX F5C_SENDLOG
    check "F5c $eng: real run, target existence check (permission denied) -> rc != 0, the diagnostic, no zfs send, target as before" \
          "1|1|0|auto_1" \
          "$([ "$RC" -ne 0 ] && echo 1 || echo 0)|$([ "$(r186_said "could not be compared")" -gt 0 ] && echo 1 || echo 0)|$(wc -l < "$R186D/f5c.sends")|$(snaps_of "$T")"
    zfs destroy "$S@auto_2"

    # -r: the parent's real conflict is found, then the child's listing fails. The failed
    # dataset prints NO conflict line (round 3 printed the parent's half of the list).
    S="$(r186_src $eng f5r$eng)"; T="$(r186_tgt $eng f5r$eng)"
    zfs create -p "$S/c" || exit 1; zfs snapshot -r "$S@auto_1"
    r186_run $eng f5r$eng -r -e -m "auto_"
    zfs snapshot "$T@extra_1"
    f5c_run $eng f5r$eng -r
    check "F5c $eng: control -r -- the parent's conflict is listed, rc 1" "1|1" \
          "$RC|$(printf '%s\n' "$OUT" | grep -c "^$T@extra_1\$")"
    export F5C_DS="$S/c" F5C_SKIP=0; f5c_run $eng f5r$eng -r; unset F5C_DS F5C_SKIP
    check "F5c $eng: -r, the child's listing fails after the parent's conflict -> rc 2, INCOMPLETE, no conflict line" \
          "2|1|0|auto_1 extra_1" \
          "$RC|$(printf '%s\n' "$OUT" | grep -c "^INCOMPLETE: ")|$(printf '%s\n' "$OUT" | grep -c "^$T")|$(snaps_of "$T")"
done

# F5, round 4 (REV-186 verification of a3cb5309): the GUID fallback of find_common_snapshot.
# get_snapshot_guids used to pipe `zfs list -o name,guid` (local or over ssh) into awk and
# return awk's status, so a failed listing was an EMPTY list and the fallback answered
# "null" (no common base). (1) The helper lifted from the lib, remote through the fake ssh of
# F5 above: a failed remote listing (rc 1 and 77), a dead transport (255) and a failed
# filter are rc 1 with no rows; a dataset with no snapshots and a healthy one are rc 0.
# (2) Through the real engines: the target's copy of the common snapshot is RENAMED, so the
# name scan finds nothing and only the GUID fallback finds the base. The GUID listing of the
# target, then of the source, then the GUID filter fails: -n ends rc 2, INCOMPLETE, the
# diagnostic, no PLAN=, no destroy; the real run sends nothing. Controls: the healthy -n
# plans INCREMENTAL from the GUID-found base, and the healthy real run sends it.
mkdir -p "$R186D/f5gbin"
cat > "$R186D/f5gbin/zfs" <<'SHIM'
#!/bin/bash
if [ -n "${F5G_DS:-}" ] && [ "$1" = list ] && [ "${!#}" = "$F5G_DS" ] && [[ " $* " == *" -o name,guid "* ]]; then
    echo "cannot iterate '$F5G_DS': simulated I/O error" >&2; exit "${F5G_RC:-1}"
fi
if [ "$1" = destroy ]; then echo "destroy $*" >> "$R186_LOG"; fi
if [ "$1" = send ] && [ -n "${F5G_SENDLOG:-}" ]; then echo "send $*" >> "$F5G_SENDLOG"; fi
exec "$R186_REAL" "$@"
SHIM
cat > "$R186D/f5gbin/awk" <<'SHIM'
#!/bin/bash
# The helper calls `awk -F'\t' '<program>'`: -F and its value are ONE word, the program the second.
if [ -n "${F5G_AWK:-}" ] && [ "$2" = '{split($1,a,"@"); print a[2]"\t"$2}' ]; then exit 2; fi
exec "$R186_AWK" "$@"
SHIM
chmod +x "$R186D/f5gbin/zfs" "$R186D/f5gbin/awk"
cp "$R186D/f5gbin/awk" "$R186D/f5bin/awk"
r186_fn "$REPO/lib-zfs-snap.sh" get_snapshot_guids > "$R186D/fn-guids.sh"
[ -s "$R186D/fn-guids.sh" ] || { echo "cannot lift get_snapshot_guids" >&2; exit 1; }
zfs create -p "$POOL/f5gempty" || exit 1
f5g() {   # <dataset> <bad-dataset-or-empty> -> "rc|rows" (remote, through the fake ssh)
    local o r
    o=$( . "$R186D/fn-guids.sh"
         log() { echo "LOG $*" >&2; }
         SSH_OPTS=(); RECURSIVE=0
         export F5_BAD="$2" PATH="$R186D/f5bin:$PATH"
         get_snapshot_guids "$1" someuser somehost 2>/dev/null )
    r=$?
    printf '%s|%s' "$r" "$(printf '%s' "$o" | cut -f1 | tr '\n' ' ' | sed 's/ $//')"
}
check "F5g lib: remote GUID listing fails on an EXISTING dataset -> rc 1, no rows" "1|" "$(f5g "$POOL/f5bad" "$POOL/f5bad")"
check "F5g lib: remote GUID listing exits 77 -> rc 1, no rows" "1|" "$(F5_RC=77 f5g "$POOL/f5bad" "$POOL/f5bad")"
check "F5g lib: ssh transport failure (255) -> rc 1, no rows" "1|" "$(F5_SSH255=1 f5g "$POOL/f5ok" "")"
check "F5g lib: the GUID filter fails -> rc 1, no rows" "1|" "$(F5G_AWK=1 f5g "$POOL/f5ok" "")"
check "F5g lib: control -- a dataset with no snapshots -> rc 0, no rows" "0|" "$(f5g "$POOL/f5gempty" "")"
check "F5g lib: control -- two snapshots -> rc 0, oldest first" "0|auto_1 auto_2" "$(f5g "$POOL/f5ok" "")"
f5g_run() {   # <send|get> <name> [engine args] -> RC, OUT through the f5g shims
    local p0="$PATH"; PATH="$R186D/f5gbin:$PATH"; r186_run "$@"; PATH="$p0"
}
for eng in send get; do
    S="$(r186_src $eng f5g$eng)"; T="$(r186_tgt $eng f5g$eng)"
    zfs create -p "$S" || exit 1; zfs snapshot "$S@auto_1"
    r186_run $eng f5g$eng -e -m "auto_"
    zfs rename "$T@auto_1" "$T@moved_1"
    tick; zfs snapshot "$S@auto_2"
    check "F5g $eng: setup -- the target's copy of the base is renamed" "0|moved_1" "$RC|$(snaps_of "$T")"
    f5g_run $eng f5g$eng -n -m "auto_"
    # Measured: the name-based conflict scan lists the renamed moved_1 (rc 1) -- unchanged
    # behaviour; the base itself comes from the GUID fallback.
    check "F5g $eng: control -- -n finds the base by GUID: PLAN=INCREMENTAL base=auto_1, rc 1 with moved_1 listed" "1|1|1" \
          "$RC|$(printf '%s\n' "$OUT" | grep -c '^PLAN=INCREMENTAL base=auto_1 ')|$(printf '%s\n' "$OUT" | grep -c "^$T@moved_1\$")"
    for f5g in "target GUID listing|F5G_DS=$T|Could not list the snapshot GUIDs of '$T'" \
               "source GUID listing|F5G_DS=$S|Could not list the snapshot GUIDs of '$S'" \
               "GUID filter|F5G_AWK=1|Could not filter the snapshot GUID list"; do
        what="${f5g%%|*}"; rest="${f5g#*|}"; envs="${rest%%|*}"; diag="${rest#*|}"
        d0=$(cat "$R186_LOG" 2>/dev/null | wc -l)
        # shellcheck disable=SC2086
        eval "export $envs"; f5g_run $eng f5g$eng -n -m "auto_"; unset F5G_DS F5G_AWK
        d1=$(cat "$R186_LOG" 2>/dev/null | wc -l)
        check "F5g $eng -n: $what fails -> rc 2, INCOMPLETE, the diagnostic, no PLAN=, no destroy, target as before" \
              "2|1|1|0|0|moved_1" \
              "$RC|$(printf '%s\n' "$OUT" | grep -c "^INCOMPLETE: ")|$([ "$(r186_said "$diag")" -gt 0 ] && echo 1 || echo 0)|$(printf '%s\n' "$OUT" | grep -c '^PLAN=')|$((d1 - d0))|$(snaps_of "$T")"
        : > "$R186D/f5g.sends"
        eval "export $envs"; export F5G_SENDLOG="$R186D/f5g.sends"
        f5g_run $eng f5g$eng -e -m "auto_"; unset F5G_DS F5G_AWK F5G_SENDLOG
        check "F5g $eng real run: $what fails -> rc != 0, the diagnostic, no zfs send, target as before" \
              "1|1|0|moved_1" \
              "$([ "$RC" -ne 0 ] && echo 1 || echo 0)|$([ "$(r186_said "$diag")" -gt 0 ] && echo 1 || echo 0)|$(wc -l < "$R186D/f5g.sends")|$(snaps_of "$T")"
    done
    # The reconcile path (-r -F), the target's GUID listing broken: the collision scan is
    # incomplete (never an upgrade to a full resend), the dataset is refused, no destroy, no send.
    # On main the failure was "null", a non-empty base for the collision scan.
    : > "$R186D/f5g.sends"; d0=$(cat "$R186_LOG" 2>/dev/null | wc -l)
    export F5G_DS="$T" F5G_SENDLOG="$R186D/f5g.sends"
    f5g_run $eng f5g$eng -r -F -v 3 -e -m "auto_"; unset F5G_DS F5G_SENDLOG
    d1=$(cat "$R186_LOG" 2>/dev/null | wc -l)
    check "F5g $eng -r -F: target GUID listing fails -> rc != 0, NOT upgrading, no full resend, no destroy, no zfs send, target as before" \
          "1|1|0|0|0|moved_1" \
          "$([ "$RC" -ne 0 ] && echo 1 || echo 0)|$([ "$(r186_said 'could not complete -- NOT upgrading')" -gt 0 ] && echo 1 || echo 0)|$(r186_said 'Upgrading this run to a full')|$((d1 - d0))|$(wc -l < "$R186D/f5g.sends")|$(snaps_of "$T")"
    f5g_run $eng f5g$eng -e -m "auto_"
    check "F5g $eng: control -- the healthy real run sends auto_2 on the GUID-found base" "0|moved_1 auto_2" "$RC|$(snaps_of "$T")"
done

# F5, round 5 (REV-186 verification of a1c6339a): the REAL engines with the GUID list's
# producer on the REMOTE side -- the push engine's target, the pull engine's source -- through
# a fake ssh that runs every command on this host. It answers the identity probe of
# validate_remote_host (machine-id, hostname -f) as another host, so the engines accept the
# "remote"; with F5H_GUIDRC set it fails only the remote `zfs list -o name,guid` with that
# status (1, 77, or 255 = ssh's own connection failure). The common base is renamed on the
# target, so only the GUID fallback can find it. Each failure: -n rc 2, INCOMPLETE, the
# diagnostic, no PLAN=, no destroy, the target as before; the real run rc != 0, the
# diagnostic, no zfs send, the target as before; -r -F rc != 0, NOT upgrading, no full resend.
# Controls through the same fake ssh: the healthy -n plans INCREMENTAL from the GUID-found
# base (rc 1, the renamed moved_1 listed, as in F5g), the healthy real run sends auto_2.
mkdir -p "$R186D/f5hbin"
cp "$R186D/f5gbin/zfs" "$R186D/f5gbin/awk" "$R186D/f5hbin/"
cat > "$R186D/f5hbin/ssh" <<'SHIM'
#!/bin/bash
c="${!#}"
case "$c" in
    *machine-id*) echo 00000000000000000000000000f5h001; exit 0 ;;
    *"hostname -f"*) echo f5h-remote.example; exit 0 ;;
esac
if [ -n "${F5H_GUIDRC:-}" ] && [[ "$c" == *"-o name,guid"* ]]; then
    if [ "$F5H_GUIDRC" = 255 ]; then echo "ssh: connect to host f5hhost port 22: Connection refused" >&2
    else echo "cannot iterate: simulated I/O error" >&2; fi
    exit "$F5H_GUIDRC"
fi
exec bash -c "$c"
SHIM
chmod +x "$R186D/f5hbin/ssh"
f5h_run() {   # <send|get> <name> [engine args] -> RC, OUT: the remote form of r186_run, through f5hbin
    local eng="$1" name="$2" p0="$PATH"; shift 2; PATH="$R186D/f5hbin:$PATH"
    if [ "$eng" = send ]; then run_send_out "$@" "$POOL/$name" "root@f5hhost:$BK"
    else run_get_out "$@" "root@f5hhost:$SRCBASE/$POOL/$name" "$LOCALPULL"; fi
    PATH="$p0"
}
for eng in send get; do
    S="$(r186_src $eng f5h$eng)"; T="$(r186_tgt $eng f5h$eng)"
    if [ "$eng" = send ]; then RDS="$T"; else RDS="$S"; fi   # the dataset whose GUID list comes over ssh
    zfs create -p "$S" || exit 1; zfs snapshot "$S@auto_1"
    r186_run $eng f5h$eng -e -m "auto_"
    zfs rename "$T@auto_1" "$T@moved_1"
    tick; zfs snapshot "$S@auto_2"
    check "F5h $eng: setup -- the target's copy of the base is renamed" "0|moved_1" "$RC|$(snaps_of "$T")"
    f5h_run $eng f5h$eng -n -m "auto_"
    check "F5h $eng remote: control -- -n finds the base by GUID over ssh: PLAN=INCREMENTAL base=auto_1, rc 1 with moved_1 listed" "1|1|1" \
          "$RC|$(printf '%s\n' "$OUT" | grep -c '^PLAN=INCREMENTAL base=auto_1 ')|$(printf '%s\n' "$OUT" | grep -c "^$T@moved_1\$")"
    for f5hrc in 1 77 255; do
        d0=$(cat "$R186_LOG" 2>/dev/null | wc -l)
        export F5H_GUIDRC=$f5hrc; f5h_run $eng f5h$eng -n -m "auto_"; unset F5H_GUIDRC
        d1=$(cat "$R186_LOG" 2>/dev/null | wc -l)
        check "F5h $eng remote -n: the GUID listing of $RDS over ssh exits $f5hrc -> rc 2, INCOMPLETE, the diagnostic, no PLAN=, no destroy, target as before" \
              "2|1|1|0|0|moved_1" \
              "$RC|$(printf '%s\n' "$OUT" | grep -c "^INCOMPLETE: ")|$([ "$(r186_said "snapshot GUIDs of '$RDS'")" -gt 0 ] && echo 1 || echo 0)|$(printf '%s\n' "$OUT" | grep -c '^PLAN=')|$((d1 - d0))|$(snaps_of "$T")"
        : > "$R186D/f5h.sends"; d0=$(cat "$R186_LOG" 2>/dev/null | wc -l)
        export F5H_GUIDRC=$f5hrc F5G_SENDLOG="$R186D/f5h.sends"; f5h_run $eng f5h$eng -e -m "auto_"; unset F5H_GUIDRC F5G_SENDLOG
        d1=$(cat "$R186_LOG" 2>/dev/null | wc -l)
        check "F5h $eng remote real run: the GUID listing of $RDS over ssh exits $f5hrc -> rc != 0, the diagnostic, no zfs send, no destroy, target as before" \
              "1|1|0|0|moved_1" \
              "$([ "$RC" -ne 0 ] && echo 1 || echo 0)|$([ "$(r186_said "snapshot GUIDs of '$RDS'")" -gt 0 ] && echo 1 || echo 0)|$(wc -l < "$R186D/f5h.sends")|$((d1 - d0))|$(snaps_of "$T")"
    done
    : > "$R186D/f5h.sends"; d0=$(cat "$R186_LOG" 2>/dev/null | wc -l)
    export F5H_GUIDRC=1 F5G_SENDLOG="$R186D/f5h.sends"; f5h_run $eng f5h$eng -r -F -v 3 -e -m "auto_"; unset F5H_GUIDRC F5G_SENDLOG
    d1=$(cat "$R186_LOG" 2>/dev/null | wc -l)
    check "F5h $eng remote -r -F: the GUID listing of $RDS over ssh fails -> rc != 0, NOT upgrading, no full resend, no destroy, no zfs send, target as before" \
          "1|1|0|0|0|moved_1" \
          "$([ "$RC" -ne 0 ] && echo 1 || echo 0)|$([ "$(r186_said 'could not complete -- NOT upgrading')" -gt 0 ] && echo 1 || echo 0)|$(r186_said 'Upgrading this run to a full')|$((d1 - d0))|$(wc -l < "$R186D/f5h.sends")|$(snaps_of "$T")"
    f5h_run $eng f5h$eng -e -m "auto_"
    check "F5h $eng remote: control -- the healthy real run over ssh sends auto_2 on the GUID-found base" "0|moved_1 auto_2" "$RC|$(snaps_of "$T")"
done
rm -rf "$R186D"
unset R186_LOG R186_REAL

# --- REV-20261111-B01 F1: a run killed as a group closes its own progress record ---
# A rate-capped real local send (-b 10M, ~120 MiB) runs in its own process group. TERM goes to
# the whole group mid-transfer. Before the fix the engine died without progress_done and its
# record stayed "running" (check-pool-capacity then raised an orphan alarm 30 minutes later).
# Now the engine's trap marks it "interrupted". Control: another run's running record
# (pid 1) in the same directory stays running. Measured on pve9 2026-11-11: origin/main leaves
# "running" and the fix gives "interrupted" within 4 s.
if command -v setsid >/dev/null; then
    TD="$TMPD/b01f1"; mkdir -p "$TD/prog"
    zfs create -o mountpoint="$TD/mnt" "$POOL/b01f1" && zfs create "$POOL/b01f1dst"
    head -c 120M /dev/urandom > "$TD/mnt/blob"
    printf '{"dataset":"x/y@s","target":"x/z","label":"other","pid":1,"state":"running"}\n' > "$TD/prog/other.json"
    ZFS_PROGRESS_DIR="$TD/prog" setsid "$SNAPSEND" -b 10M -m "b01_" "$POOL/b01f1" "$POOL/b01f1dst" >"$TD/out" 2>&1 &
    b01pid=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do
        ls "$TD/prog" | grep -qv '^other.json$' && break; sleep 1
    done
    sleep 2
    b01pg=$(ps -o pgid= -p "$b01pid" | tr -d ' ')
    b01before=$(grep -l '"state":"running"' "$TD"/prog/*.json 2>/dev/null | grep -vc '/other.json$')
    [ -n "$b01pg" ] && kill -TERM -- -"$b01pg"
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        [ -d "/proc/$b01pid" ] || break; sleep 1
    done
    own=$(ls "$TD"/prog/*.json | grep -v '/other.json$' | head -1)
    check "B01 F1: group TERM mid-transfer -> the run's record goes from running to interrupted; another run's running record is untouched" \
          "1|interrupted|running" \
          "$b01before|$(sed -n 's/.*"state":"\([a-z]*\)".*/\1/p' "$own" 2>/dev/null)|$(sed -n 's/.*"state":"\([a-z]*\)".*/\1/p' "$TD/prog/other.json")"
    zfs destroy -r "$POOL/b01f1" 2>/dev/null; zfs destroy -r "$POOL/b01f1dst" 2>/dev/null
else
    echo "SKIP B01 F1: no setsid here"
fi

# --- W5 (2026-11-12): --source-keep and the reserved families under -e -------------
# W5-1: an active replica made a snapshot on the source every run and nothing removed
# it there (measured on CT 990: replica_ on both pvesr nodes). W5-2: a declared -e took
# pvesr's __replicate_ as "the newest" and -M never removes a reserved family.
W5S="$POOL/w5s"; W5D="$POOL/w5d"
zfs create -p "$W5S" && zfs create -p "$W5D" || exit 1
zfs snapshot "$W5S@other_1"
zfs snapshot "$W5S@rep_usb2_2026-01-01_00-00-00"     # another job's family, same prefix start
for _i in 1 2 3; do tick; run_get -i -m "rep_" --source-keep=1 "$W5S" "$W5D"; w5rc[$_i]=$RC; done
w5own=$(zfs list -H -o name -t snapshot -d 1 "$W5S" | sed 's/.*@//' | grep -c '^rep_[0-9]')
w5tgt=$(zfs list -H -o name -t snapshot -d 1 "$W5D/$W5S" 2>/dev/null | sed 's/.*@//' | grep -c '^rep_[0-9]')
check "W5-1 --source-keep=1: three runs rc 0, the source keeps 1 own snapshot, the medium all 3 (increments)" "0 0 0|1|3" \
      "${w5rc[1]} ${w5rc[2]} ${w5rc[3]}|$w5own|$w5tgt"
check "W5-1 --source-keep: another job's 'rep_usb2_<ts>' and a foreign 'other_1' are untouched" "2" \
      "$(zfs list -H -o name -t snapshot -d 1 "$W5S" | grep -c -e '@rep_usb2_2026-01-01_00-00-00$' -e '@other_1$')"
check "W5-1 --source-keep: the kept snapshot is the one just sent (the medium's head)" \
      "$(zfs list -H -o name -t snapshot -d 1 -s createtxg "$W5D/$W5S" | tail -1 | sed 's/.*@//')" \
      "$(zfs list -H -o name -t snapshot -d 1 -s createtxg "$W5S" | sed 's/.*@//' | grep '^rep_[0-9]' | tail -1)"
# keep 2, and a held older one: warned, left, the run still rc 0
tick; run_get -i -m "rep_" --source-keep=2 "$W5S" "$W5D"
tick; run_get -i -m "rep_" --source-keep=2 "$W5S" "$W5D"
check "W5-1 --source-keep=2: two own snapshots stay" "0|2" \
      "$RC|$(zfs list -H -o name -t snapshot -d 1 "$W5S" | sed 's/.*@//' | grep -c '^rep_[0-9]')"
w5old=$(zfs list -H -o name -t snapshot -d 1 -s createtxg "$W5S" | grep '@rep_[0-9]' | head -1)
zfs hold w5test "$w5old"
tick; run_get_out -v 1 -i -m "rep_" --source-keep=1 "$W5S" "$W5D"
check "W5-1 --source-keep: a held older snapshot stays with a warning; rc 0; the held one and the newest remain" "0|1|2" \
      "$RC|$(printf '%s\n' "$OUT" | grep -c 'stay on')|$(zfs list -H -o name -t snapshot -d 1 "$W5S" | sed 's/.*@//' | grep -c '^rep_[0-9]')"
zfs release w5test "$w5old"
# dry run destroys nothing
w5before=$(zfs list -H -o name -t snapshot -d 1 "$W5S" | sort)
tick; zfs snapshot "$W5S@rep_$(date '+%Y-%m-%d_%H-%M-%S')"
w5before=$(zfs list -H -o name -t snapshot -d 1 "$W5S" | sort)
tick; run_get -n -i -m "rep_" --source-keep=1 "$W5S" "$W5D"
check "W5-1 --source-keep under -n: nothing destroyed on the source" "$w5before" \
      "$(zfs list -H -o name -t snapshot -d 1 "$W5S" | sort)"
# refusals: with -e, without -m, bad N
run_get_out -e --source-keep=1 "$W5S" "$W5D";            w5e=$RC; w5eo=$(printf '%s' "$OUT" | grep -c 'needs -m and no -e')
run_get_out -i -m "rep_" --source-keep=0 "$W5S" "$W5D";     w5z=$RC
run_get_out -i -m "rep_" --source-keep=x1 "$W5S" "$W5D";    w5x=$RC
check "W5-1 --source-keep refuses with -e, and N=0 / N=x1 refuse" "1|1|1|1" \
      "$([ $w5e -ne 0 ] && echo 1)|$w5eo|$([ $w5z -ne 0 ] && echo 1)|$([ $w5x -ne 0 ] && echo 1)"
# under -r nothing is pruned, and it says so
W5R="$POOL/w5r"; zfs create -p "$W5R/c" || exit 1
for _i in 1 2; do tick; run_get_out -v 1 -r -i -m "rep_" --source-keep=1 "$W5R" "$W5D"; done
check "W5-1 --source-keep under -r: rc 0, both own snapshots stay, the run says nothing was pruned" "0|2|1" \
      "$RC|$(zfs list -H -o name -t snapshot -d 1 "$W5R" | grep -c '@rep_[0-9]')|$(printf '%s\n' "$OUT" | grep -c 'nothing pruned .* under -r')"
# W5-2: -e without -E never adopts a reserved family
W5P="$POOL/w5p"; zfs create -p "$W5P" || exit 1
zfs snapshot "$W5P@auto_1"; tick; zfs snapshot "$W5P@__replicate_100-0_1700000000__"
run_get -e "$W5P" "$W5D"
check "W5-2 -e without -E: the newest NON-reserved snapshot is adopted, __replicate_ never reaches the medium" "0|auto_1|0" \
      "$RC|$(zfs list -H -o name -t snapshot -d 1 "$W5D/$W5P" 2>/dev/null | sed 's/.*@//' | tail -1)|$(zfs list -H -o name -t snapshot -d 1 "$W5D/$W5P" 2>/dev/null | grep -c '__replicate_')"
tick; zfs snapshot "$W5P@vzdump"; tick; run_get -e -E other_ "$W5P" "$W5D"
check "W5-2 -e with an unrelated -E: the reserved families are still excluded (union)" "0|0" \
      "$RC|$(zfs list -H -o name -t snapshot -d 1 "$W5D/$W5P" 2>/dev/null | grep -c -e '__replicate_' -e '@vzdump')"
W5Q="$POOL/w5q"; zfs create -p "$W5Q" || exit 1
zfs snapshot "$W5Q@__replicate_101-0_1700000000__"
run_get_out -e "$W5Q" "$W5D"
check "W5-2 -e on a dataset with only reserved snapshots: refused, said, nothing received" "1|1|0" \
      "$([ $RC -ne 0 ] && echo 1)|$(printf '%s\n' "$OUT" | grep -c 'matches an -E exclusion')|$(zfs list -H -o name -t snapshot -r "$W5D/$W5Q" 2>/dev/null | grep -c .)"
# review 2026-11-12: an -m naming a reserved family is the explicit opt-out
run_get -e -m __replicate_ "$W5Q" "$W5D"
check "W5-2 -e -m __replicate_: the named reserved family is adopted (explicit opt-out)" "0|1" \
      "$RC|$(zfs list -H -o name -t snapshot -d 1 "$W5D/$W5Q" 2>/dev/null | grep -c '@__replicate_101-0_1700000000__$')"
# review 2026-11-12: -s sends nothing, so the prune would never run -- refused, not ignored
w5sbefore=$(zfs list -H -o name -t snapshot -d 1 "$W5S" | sort)
run_get_out -s -i -m "rep_" --source-keep=1 "$W5S" "$W5D"
check "W5-1 --source-keep with -s: refused, said, no snapshot made" "1|1|same" \
      "$([ $RC -ne 0 ] && echo 1)|$(printf '%s\n' "$OUT" | grep -c 'no -e and no -s')|$([ "$(zfs list -H -o name -t snapshot -d 1 "$W5S" | sort)" = "$w5sbefore" ] && echo same)"
# REV-20261112-197: --source-keep without -i would carry another medium's snapshots here
run_get_out -m "rep_" --source-keep=1 "$W5S" "$W5D"
check "REV-197 --source-keep without -i: refused, said" "1|1" \
      "$([ $RC -ne 0 ] && echo 1)|$(printf '%s\n' "$OUT" | grep -c 'needs -i')"

# REV-20261112-197: two media of ONE replica share the family (same -m). B's run must never
# prune A's base, whatever happened to A's bookmark. A shim fails `zfs bookmark` (or the
# removal of the old bookmark) for A's run only; "race" runs B's whole job INSIDE A's
# bookmark call -- after A's hold is released, before A's bookmark exists. (It waits one
# second first: two runs of one family in the same second would name the same snapshot,
# and B would fail on that instead -- measured on pve9, 2026-11-13.)
R197D="$(mktemp -d)"; mkdir -p "$R197D/bin"
export R197_REAL="$(command -v zfs)" R197_SNAPGET="$SNAPGET"
cat > "$R197D/bin/zfs" <<'SHIM'
#!/bin/bash
case "${R197_FAIL:-}:$1" in
    bookmark:bookmark) echo "simulated: permission denied (bookmark)" >&2; exit 1 ;;
    bmdestroy:destroy) case "$*" in *'#'*) echo "simulated: permission denied (destroy bookmark)" >&2; exit 1 ;; esac ;;
    noset:set) echo "simulated: permission denied (set)" >&2; exit 1 ;;
    tlist:list) case "$*" in *'-o guid -t snapshot'*) echo "simulated: cannot list target" >&2; exit 1 ;; esac ;;
    slist:list) case "$*" in *'-o name,guid,zfsbackup:srckeep-owner -s createtxg'*) echo "simulated: cannot list source" >&2; exit 1 ;; esac ;;
    race:bookmark) sleep 1; R197_FAIL= timeout 120 "$R197_SNAPGET" -i -m rep_ --source-keep=1 "$R197_SRC" "$R197_B" >"$R197_RACELOG" 2>&1; echo "B rc=$?" >> "$R197_RACELOG" ;;
esac
exec "$R197_REAL" "$@"
SHIM
cat > "$R197D/bin/ssh" <<'SHIM'
#!/bin/bash
c="${!#}"
case "$c" in
    *machine-id*) echo 00000000000000000000000000r197001; exit 0 ;;
    *"hostname -f"*) echo r197-remote.example; exit 0 ;;
esac
exec bash -c "$c"
SHIM
chmod +x "$R197D/bin/zfs" "$R197D/bin/ssh"
export R197_RACELOG="$R197D/race.log"
S7="$POOL/s197"; A7="$POOL/m197a"; B7="$POOL/m197b"; C7="$POOL/m197c"
zfs create -p "$S7" && zfs create -p "$A7" && zfs create -p "$B7" && zfs create -p "$C7" || exit 1
export R197_SRC="$S7" R197_B="$B7"
k197() { run_get_out -v 2 -i -m "rep_" --source-keep=1 "$S7" "$1"; }
k197f() { local m="$1"; shift; R197_FAIL="$m" PATH="$R197D/bin:$PATH" run_get_out -v 2 -i -m "rep_" --source-keep=1 "$S7" "$1"; }
head197() { zfs list -H -o name -t snapshot -s createtxg -d 1 "$1/$S7" 2>/dev/null | tail -1 | sed 's/.*@//'; }
onsrc197() { zfs list -H -o name "$S7@$1" >/dev/null 2>&1 && echo yes || echo no; }
incr197() { printf '%s\n' "$OUT" | grep -q 'full pull' && echo full || echo incr; }
own197() { zfs list -H -o name -t snapshot -d 1 "$S7" | grep -c '@rep_[0-9]'; }
# healthy control: A, B, A, B -- every run after the first per medium is incremental, and the
# source keeps exactly each medium's head
tick; k197 "$A7"; r1=$RC; tick; k197 "$B7"; r2=$RC
tick; k197 "$A7"; r3=$RC; i3=$(incr197); tick; k197 "$B7"; r4=$RC; i4=$(incr197)
check "REV-197 control: two media of one family, A B A B -- rc 0, incrementals, the source keeps both heads" "0 0 0 0|incr incr|2|yes yes" \
      "$r1 $r2 $r3 $r4|$i3 $i4|$(own197)|$(onsrc197 "$(head197 "$A7")") $(onsrc197 "$(head197 "$B7")")"
# A's bookmark refresh FAILS (old one removed, new one refused), then B's healthy run prunes
tick; k197f bookmark "$A7"; ra=$RC; ah=$(head197 "$A7"); wa=$(printf '%s\n' "$OUT" | grep -c 'failed to refresh bookmark')
tick; k197 "$B7"; ahs=$(onsrc197 "$ah")
tick; k197 "$A7"; rn=$RC; inn=$(incr197)
# REV-20261128-B01 round 3 (accepted W6 design 9): a held point that is not anchored keeps its
# hold and the run reports FAILED (rc 1) -- it used to be a non-fatal warning (rc 0).
check "REV-197 F1: A's bookmark refresh fails, B's later prune leaves A's head; A's next run is incremental" "1|1|yes|0|incr" \
      "$ra|$wa|$ahs|$rn|$inn"
# the OLD bookmark cannot be removed (so the new one cannot be made), then B prunes
tick; k197f bmdestroy "$A7"; ra=$RC; ah=$(head197 "$A7")
tick; k197 "$B7"
check "REV-197 F1: A's old bookmark cannot be removed; after B's prune A's head is still on the source" "1|yes" "$ra|$(onsrc197 "$ah")"
tick; k197 "$A7"
check "REV-197 F1: ... and A's next run is incremental" "0|incr" "$RC|$(incr197)"
# a NEW medium C whose very first bookmark fails: B's prune leaves C's only base
tick; k197f bookmark "$C7"; rc0=$RC; ch=$(head197 "$C7")
tick; k197 "$B7"
tick; k197 "$C7"
check "REV-197 F1: a new medium's first bookmark fails; B's prune leaves its base; its next run is incremental" "1|0|incr" "$rc0|$RC|$(incr197)"
# the window: B's whole job runs INSIDE A's bookmark call (A's hold released, no bookmark yet)
tick; k197f race "$A7"; ra=$RC; ah=$(head197 "$A7")
check "REV-197 F1: B runs inside A's hold-to-bookmark window -- B rc 0, A's head stays, A rc 0" "0|yes|0" \
      "$(sed -n 's/^B rc=//p' "$R197_RACELOG")|$(onsrc197 "$ah")|$ra"
tick; k197 "$A7"
check "REV-197 F1: ... and A's next run is incremental" "0|incr" "$RC|$(incr197)"
# a failed listing of the target's or the source's snapshots prunes nothing (the copy itself stands)
n0=$(own197); tick; k197f tlist "$B7"; rt=$RC; wt=$(printf '%s\n' "$OUT" | grep -c 'cannot list the snapshots of the target'); n1=$(own197)
tick; k197f slist "$B7"; rs=$RC; ws=$(printf '%s\n' "$OUT" | grep -c 'cannot list the snapshots of'); n2=$(own197)
check "REV-197 failed target / source listing: rc 0, said, nothing pruned (one more own snapshot each)" "0 0|1 1|1 1" \
      "$rt $rs|$wt $ws|$((n1-n0)) $((n2-n1))"
# own pruning still works: each medium's older own snapshots go; bounded at one head per medium
tick; k197 "$B7"; tick; k197 "$C7"
check "REV-197 retention: after every medium ran healthy, the source holds exactly one own snapshot per medium" "3" "$(own197)"
# the remote source path lists name,guid over ssh: same answer
tick; PATH="$R197D/bin:$PATH" run_get_out -v 2 -i -m "rep_" --source-keep=1 "root@r197host:$S7" "$A7"
check "REV-197 remote source: rc 0, still one own snapshot per medium" "0|3" "$RC|$(own197)"
# flat -R reaches the pruner once per dataset: each dataset keeps one own snapshot per medium
S8="$POOL/s197r"; A8="$POOL/m197ra"; B8="$POOL/m197rb"
zfs create -p "$S8/c"; zfs create -p "$A8"; zfs create -p "$B8"
k197r() { run_get_out -v 2 -R -i -m "rep_" --source-keep=1 "$S8" "$1"; }
tick; k197r "$A8"; r1=$RC; tick; k197r "$B8"; r2=$RC; tick; k197r "$A8"; r3=$RC; f3=$(printf '%s\n' "$OUT" | grep -c 'full pull')
tick; k197r "$B8"; r4=$RC; f4=$(printf '%s\n' "$OUT" | grep -c 'full pull')
check "REV-197 flat -R: two media A B A B -- rc 0, incrementals, parent and child each keep one own snapshot per medium" "0 0 0 0|0 0|2 2" \
      "$r1 $r2 $r3 $r4|$f3 $f4|$(zfs list -H -o name -t snapshot -d 1 "$S8" | grep -c '@rep_') $(zfs list -H -o name -t snapshot -d 1 "$S8/c" | grep -c '@rep_')"
zfs destroy -r "$S8" 2>/dev/null; zfs destroy -r "$A8" 2>/dev/null; zfs destroy -r "$B8" 2>/dev/null
# Round 2 (re-review): a GUID on the target is not ownership. Older shared history
# (F1a) or an -H seed (F1b) can put A's head on B or C. Only snapshots a run of
# THIS target stamped (zfsbackup:srckeep-owner) are prunable; A has no bookmark in
# both cases, so its head on the source is its only base.
S9="$POOL/s197o"; A9="$POOL/m197oa"; B9="$POOL/m197ob"; C9="$POOL/m197oc"
zfs create -p "$S9"; zfs create -p "$A9"; zfs create -p "$B9"; zfs create -p "$C9"
h9() { zfs list -H -o name -t snapshot -s createtxg -d 1 "$1/$S9" 2>/dev/null | tail -1 | sed 's/.*@//'; }
on9() { zfs list -H -o name "$S9@$1" >/dev/null 2>&1 && echo yes || echo no; }
nobm9() { local b; zfs list -H -o name -t bookmark "$S9" 2>/dev/null | while read -r b; do zfs destroy "$b"; done; }
k9() { run_get_out -v 2 -i -m "rep_" --source-keep=1 "$S9" "$1"; }
tick; run_get_out -m "rep_" "$S9" "$A9"; r0=$RC; tick; run_get_out -H -m "rep_" "$S9" "$B9"; r1=$RC; ah=$(h9 "$A9")
onb=$(zfs list -H -o name "$B9/$S9@$ah" >/dev/null 2>&1 && echo yes || echo no)
nobm9; tick; k9 "$B9"; rb=$RC; ahs=$(on9 "$ah"); tick; k9 "$A9"; ra=$RC
check "REV-197 r2 F1a: B holds A's head from earlier history, A has no bookmark; B runs -i --source-keep -- A's head stays, A's next run rc 0" \
      "0 0|yes|0|yes|0" "$r0 $r1|$onb|$rb|$ahs|$ra"
tick; ah=$(h9 "$A9"); nobm9
tick; run_get_out -v 2 -H -i -m "rep_" --source-keep=1 "$S9" "$C9"; rc9=$RC
onc=$(zfs list -H -o name "$C9/$S9@$ah" >/dev/null 2>&1 && echo yes || echo no); ahs=$(on9 "$ah")
tick; k9 "$A9"; ra=$RC
check "REV-197 r2 F1b: C's first run -H -i --source-keep holds A's head, A has no bookmark -- A's head stays, A's next run rc 0" \
      "0|yes|yes|0" "$rc9|$onc|$ahs|$ra"
tick; k9 "$B9"; tick; k9 "$C9"; tick; k9 "$A9"
st9=$(zfs list -H -o name,zfsbackup:srckeep-owner -t snapshot -d 1 "$S9" | grep '@rep_')
check "REV-197 r2 retention: the unstamped earlier history stays (2), one stamped own snapshot per medium (3)" "2|3" \
      "$(printf '%s\n' "$st9" | awk -F'\t' '$2=="-"' | grep -c .)|$(printf '%s\n' "$st9" | awk -F'\t' '$2!="-"' | grep -c .)"
# the stamp cannot be set (no 'userprop' delegation): the copy stands, nothing is pruned
tick; R197_FAIL=noset PATH="$R197D/bin:$PATH" run_get_out -v 2 -i -m "rep_" --source-keep=1 "$S9" "$A9"; rn=$RC
wn=$(printf '%s\n' "$OUT" | grep -c 'cannot mark'); st9=$(zfs list -H -o name,zfsbackup:srckeep-owner -t snapshot -d 1 "$S9" | grep '@rep_')
check "REV-197 r2: the stamp cannot be set -- rc 0, said, nothing pruned (3 unstamped, still 3 stamped)" "0|1|3|3" \
      "$rn|$wn|$(printf '%s\n' "$st9" | awk -F'\t' '$2=="-"' | grep -c .)|$(printf '%s\n' "$st9" | awk -F'\t' '$2!="-"' | grep -c .)"
zfs destroy -r "$S9" 2>/dev/null; zfs destroy -r "$A9" 2>/dev/null; zfs destroy -r "$B9" 2>/dev/null; zfs destroy -r "$C9" 2>/dev/null
# Round 3 (F1c): two rotating disks -- same pool name and base, different pool GUIDs.
# A runs, is exported; B (the other disk, same path) is seeded -H -i and runs healthy;
# A comes back. The owner stamp names the pool GUID, so B never prunes A's head.
RD="$(mktemp -d)"; RP="r197rot$$"; SA="$POOL/s197rot"; zfs create -p "$SA"
truncate -s 128M "$RD/a.img" "$RD/b.img"
zpool create -O mountpoint=none "$RP" "$RD/a.img" && zfs create "$RP/rep"
kr() { run_get_out -v 2 -i -m "rep_" --source-keep=1 "$SA" "$RP/rep"; }
tick; kr; r1=$RC; tick; kr; r2=$RC
ah=$(zfs list -H -o name -t snapshot -s createtxg -d 1 "$RP/rep/$SA" | tail -1 | sed 's/.*@//'); ga=$(zpool get -H -o value guid "$RP")
zpool export "$RP"
zpool create -O mountpoint=none "$RP" "$RD/b.img" && zfs create "$RP/rep"
tick; run_get_out -v 2 -H -i -m "rep_" --source-keep=1 "$SA" "$RP/rep"; r3=$RC
onb=$(zfs list -H -o name "$RP/rep/$SA@$ah" >/dev/null 2>&1 && echo yes || echo no)
tick; kr; r4=$RC; ahs=$(zfs list -H -o name "$SA@$ah" >/dev/null 2>&1 && echo yes || echo no)
zpool export "$RP"; zpool import -d "$RD" "$ga" >/dev/null 2>&1
tick; kr; r5=$RC; i5=$(printf '%s\n' "$OUT" | grep -c 'full pull')
check "REV-197 r3 F1c: rotating disks of one pool name -- B holds A's head and runs healthy, A's head stays, A's next run is incremental" \
      "0 0 0 0|yes|yes|0 0" "$r1 $r2 $r3 $r4|$onb|$ahs|$r5 $i5"
zpool destroy "$RP" 2>/dev/null; zpool import -d "$RD" "$RP" >/dev/null 2>&1 && zpool destroy "$RP" 2>/dev/null
rm -rf "$RD"; zfs destroy -r "$SA" 2>/dev/null
# #Z20261222-1 (owner 2026-12-22): the owner's case. A new deployment, a first copy and at once
# the first replica onto disk A; A goes to the safe. Disk B (same pool name, other pool GUID)
# carries the replica; the source's retention removes every snapshot A holds; the age-based
# bookmark prune runs ("tgt-", as gen-cron's default); A comes back. Each disk has its own
# anchor, med-<pool GUID>-<tag> -- a medium is a pool with the gate's <label>.disk.<guid>
# record -- so A gets an increment. Before: one #tgt- anchor, moved to B, and A was refused.
ZD="$(mktemp -d)"; ZP="z1rot$$"; ZS="$POOL/sz1rot"; zfs create -p "$ZS"; mkdir -p "$ZD/media"
truncate -s 128M "$ZD/a.img" "$ZD/b.img"
zr() { MEDIA_STATE_DIR="$ZD/media" run_get_out -v 2 -m "rep_" "$ZS" "$1"; }
zseen() { : > "$ZD/media/z1.disk.$(zpool get -H -o value guid "$ZP")"; }   # what attach writes
zmk() { zfs list -H -o name -t bookmark "$ZS" 2>/dev/null | sed 's/.*#//' | grep -c "^$1"; }
zpool create -O mountpoint=none "$ZP" "$ZD/a.img" && zfs create "$ZP/rep"; zseen; ga=$(zpool get -H -o value guid "$ZP")
tick; zr "$ZP/rep"; z1=$RC
zpool export "$ZP"
zpool create -O mountpoint=none "$ZP" "$ZD/b.img" && zfs create "$ZP/rep"; zseen; gb=$(zpool get -H -o value guid "$ZP")
tick; zr "$ZP/rep"; z2=$RC; tick; zr "$ZP/rep"; z3=$RC
zfs list -H -o name -t snapshot -s createtxg -d 1 "$ZS" | grep '@rep_' | head -n -1 | while read -r s; do zfs destroy "$s"; done
zm="$(zmk med-) $(zmk "med-$ga-") $(zmk "med-$gb-") $(zmk tgt-)"
"$REPO/delsnaps.sh" -B "$ZS" "tgt-" -h0 >/dev/null 2>&1; zp=$(zmk med-)
zpool export "$ZP"; zpool import -d "$ZD" "$ga" >/dev/null 2>&1
tick; zr "$ZP/rep"; z4=$RC; zf=$(printf '%s\n' "$OUT" | grep -c 'full pull')
# Control: a target that is not a medium (no record for its pool) keeps the #tgt- name.
zfs create -p "$POOL/z1fix"; tick; zr "$POOL/z1fix"; z5=$RC
check "#Z20261222-1: two disks of one pool name -- one med- anchor each, kept by the tgt- age prune; A back after retention is incremental; a fixed target keeps tgt-" \
      "0 0 0|2 1 1 0|2|0 0|0 1" "$z1 $z2 $z3|$zm|$zp|$z4 $zf|$z5 $(zmk tgt-)"
zpool destroy "$ZP" 2>/dev/null; zpool import -d "$ZD" "$ZP" >/dev/null 2>&1 && zpool destroy "$ZP" 2>/dev/null
rm -rf "$ZD"; zfs destroy -r "$ZS" 2>/dev/null; zfs destroy -r "$POOL/z1fix" 2>/dev/null
# Round 3 (F2): a successful local quiesce window makes the snapshot before the loop;
# it is stamped too, so retention holds (fake /etc/pve with container 901, pct stub).
QD="$(mktemp -d)"; mkdir -p "$QD/bin" "$QD/pve/lxc" "$QD/pve/qemu-server"
SQ="$POOL/subvol-901-disk-0"; TQ="$POOL/m197q"; zfs create -p "$SQ"; zfs create -p "$TQ"
echo "rootfs: x:subvol-901-disk-0,size=1G" > "$QD/pve/lxc/901.conf"
printf '#!/bin/sh\ncase "$1" in status) echo "status: running";; exec) exit 0;; esac\n' > "$QD/bin/pct"; chmod +x "$QD/bin/pct"
qrc=""; qcr=0
for _ in 1 2 3; do
    tick; QUIESCE_PVE_DIR="$QD/pve" PATH="$QD/bin:$PATH" run_get_out -v 2 -q sync -i -m "rep_" --source-keep=1 "$SQ" "$TQ"
    qrc="$qrc$RC"; qcr=$((qcr + $(printf '%s\n' "$OUT" | grep -c '_crash_')))
done
check "REV-197 r3 F2: three successful quiesced runs -- rc 0, no crash form, one stamped own snapshot left" "000|0|1|1" \
      "$qrc|$qcr|$(zfs list -H -o name -t snapshot -d 1 "$SQ" | grep -c '@rep_')|$(zfs list -H -o zfsbackup:srckeep-owner -t snapshot -d 1 "$SQ" | grep -vc '^-$')"
rm -rf "$QD"; zfs destroy -r "$SQ" 2>/dev/null; zfs destroy -r "$TQ" 2>/dev/null
# Round 4 (F1d): after a successful quiesce window the run copies ITS OWN snapshot,
# never a newer one of the family. A zfs wrapper on PATH acts right after A's window
# snapshot: "foreign" runs job B (another target, same source) which creates and
# stamps a newer rep_ point; "gone" destroys A's own snapshot. Then A's bookmark is
# removed (a failed refresh), B runs again and prunes; A's next run must still work.
QD="$(mktemp -d)"; mkdir -p "$QD/bin" "$QD/pve/lxc" "$QD/pve/qemu-server"
SQ="$POOL/subvol-901-disk-0"; TA="$POOL/m197a"; TB="$POOL/m197b"
zfs create -p "$SQ"; zfs create -p "$TA"; zfs create -p "$TB"
echo "rootfs: x:subvol-901-disk-0,size=1G" > "$QD/pve/lxc/901.conf"
printf '#!/bin/sh\ncase "$1" in status) echo "status: running";; exec) exit 0;; esac\n' > "$QD/bin/pct"; chmod +x "$QD/bin/pct"
cat > "$QD/bin/zfs" <<'ZEOF'
#!/bin/bash
"$F1D_REALZFS" "$@"; rc=$?
if [ "$1" = snapshot ] && [ -n "${F1D_MODE:-}" ] && [ ! -e "$F1D_DONE" ]; then
    case "$*" in *"$F1D_SRC@rep_"*)
        touch "$F1D_DONE"
        case "$F1D_MODE" in
            foreign) sleep 1; F1D_MODE= "$F1D_ENGINE" -v 2 -i -m rep_ --source-keep=1 "$F1D_SRC" "$F1D_TB" >>"$F1D_LOG" 2>&1
                     echo "B rc=$?" >>"$F1D_LOG" ;;
            gone)    for a in "${@:2}"; do case "$a" in *@*) "$F1D_REALZFS" destroy "$a" ;; esac; done ;;
        esac ;;
    esac
fi
exit $rc
ZEOF
chmod +x "$QD/bin/zfs"
export F1D_REALZFS="$(command -v zfs)" F1D_SRC="$SQ" F1D_TB="$TB" F1D_ENGINE="$SNAPGET" F1D_LOG="$QD/b.log" F1D_DONE="$QD/done"
qa() { QUIESCE_PVE_DIR="$QD/pve" PATH="$QD/bin:$PATH" run_get_out -v 2 -q sync -i -m "rep_" --source-keep=1 "$SQ" "$TA"; }
hd() { zfs list -H -o name -t snapshot -s createtxg -d 1 "$1/$SQ" 2>/dev/null | tail -1 | sed 's/.*@//'; }
tick; F1D_MODE=foreign qa; ra=$RC; oa=$(printf '%s\n' "$OUT" | grep -c "copying this run's")
brc=$(sed -n 's/^B rc=//p' "$QD/b.log"); ha=$(hd "$TA"); hb=$(hd "$TB")
for b in $(zfs list -H -o name -t bookmark "$SQ" 2>/dev/null); do zfs destroy "$b"; done
tick; run_get_out -v 2 -i -m "rep_" --source-keep=1 "$SQ" "$TB"; rb2=$RC
hbgone=$(zfs list -H -o name "$SQ@$hb" >/dev/null 2>&1 && echo kept || echo pruned)
tick; qa; ra2=$RC; fa2=$(printf '%s\n' "$OUT" | grep -c 'full pull')
check "REV-197 r4 F1d: B snapshots between A's quiesce and selection -- A copies its own point, B prunes its own, A's next run is incremental" \
      "0|1|0|differ|0|pruned|0 0" "$ra|$oa|$brc|$([ -n "$ha" ] && [ "$ha" != "$hb" ] && echo differ || echo same:$ha)|$rb2|$hbgone|$ra2 $fa2"
# Own-window control: no foreign point -- A copies its own snapshot, nothing logged.
tick; qa; check "REV-197 r4 F1d: own-window control -- rc 0, no substitution message" "0|0" \
      "$RC|$(printf '%s\n' "$OUT" | grep -c "copying this run's")"
# Exact name missing: A's window snapshot is gone before selection -- refuse, copy nothing.
rm -f "$F1D_DONE"; before=$(hd "$TA")
tick; F1D_MODE=gone qa
check "REV-197 r4 F1d: this run's quiesced snapshot missing -- refused, nothing copied in its place" "1|1|same" \
      "$RC|$(printf '%s\n' "$OUT" | grep -c 'this member fails')|$([ "$(hd "$TA")" = "$before" ] && echo same || echo moved)"
# Push twin (snapsend.sh): the same rule, without --source-keep.
rm -f "$F1D_DONE"; PB="$POOL/m197p"; zfs create -p "$PB"
export F1D_ENGINE="$SNAPGET" F1D_TB="$TB"
tick; F1D_MODE=foreign QUIESCE_PVE_DIR="$QD/pve" PATH="$QD/bin:$PATH" run_send_out -v 2 -q sync -i -m "rep_" "$SQ" "$PB"
check "REV-197 r4 F1d: push twin -- a newer foreign point appears, snapsend copies its own window snapshot" "0|1" \
      "$RC|$(printf '%s\n' "$OUT" | grep -c "copying this run's")"
unset F1D_REALZFS F1D_SRC F1D_TB F1D_ENGINE F1D_LOG F1D_DONE
rm -rf "$QD"; zfs destroy -r "$SQ" 2>/dev/null; zfs destroy -r "$TA" 2>/dev/null; zfs destroy -r "$TB" 2>/dev/null; zfs destroy -r "$PB" 2>/dev/null
# Round 5 (F1e): flat -R with a quiesce window. Parent qr (not a guest disk) and the
# guest disk below it are both members; the window snapshots both. A zfs wrapper
# removes the guest disk's own point: "gone" right after the window, "vanish" at the
# GUID read after its selection. The member must fail, and with it the run; the
# parent still transfers. A passive -R -e over the same shapes keeps 2026-11-07.
QD="$(mktemp -d)"; mkdir -p "$QD/bin" "$QD/pve/lxc" "$QD/pve/qemu-server"
echo "rootfs: x:subvol-901-disk-0,size=1G" > "$QD/pve/lxc/901.conf"
printf '#!/bin/sh\ncase "$1" in status) echo "status: running";; exec) exit 0;; esac\n' > "$QD/bin/pct"; chmod +x "$QD/bin/pct"
cat > "$QD/bin/zfs" <<'ZEOF'
#!/bin/bash
if [ "${F1E_MODE:-}" = vanish ] && [ ! -e "$F1E_DONE" ] && [ "$1" = get ]; then
    for a in "$@"; do case "$a" in "$F1E_MEMBER@rep_"*) touch "$F1E_DONE"; "$F1E_REALZFS" destroy "$a" ;; esac; done
fi
"$F1E_REALZFS" "$@"; rc=$?
if [ "${F1E_MODE:-}" = gone ] && [ ! -e "$F1E_DONE" ] && [ "$1" = snapshot ]; then
    for a in "${@:2}"; do case "$a" in "$F1E_MEMBER@"*) touch "$F1E_DONE"; "$F1E_REALZFS" destroy "$a" ;; esac; done
fi
exit $rc
ZEOF
chmod +x "$QD/bin/zfs"
QR="$POOL/qr"; QM="$QR/subvol-901-disk-0"
export F1E_REALZFS="$(command -v zfs)" F1E_MEMBER="$QM" F1E_DONE="$QD/done"
qr_case() {   # <label> <mode> <engine: get|send> <extra member snapshot or -> -> RC, OUT, parent copied?
    local label="$1" mode="$2" eng="$3" extra="$4" t="$POOL/m197e$RANDOM"
    zfs destroy -r "$QR" 2>/dev/null; zfs create -p "$QM"; zfs create -p "$t"
    [ "$extra" != - ] && zfs snapshot "$QM@$extra"
    rm -f "$F1E_DONE"; tick
    if [ "$eng" = get ]; then F1E_MODE=$mode QUIESCE_PVE_DIR="$QD/pve" PATH="$QD/bin:$PATH" run_get_out -v 2 -R -q sync -m "rep_" "$QR" "$t"
    else F1E_MODE=$mode QUIESCE_PVE_DIR="$QD/pve" PATH="$QD/bin:$PATH" run_send_out -v 2 -R -q sync -m "rep_" "$QR" "$t"; fi
    local par; par=$(zfs list -H -o name -t snapshot -d 1 "$t/$QR" 2>/dev/null | grep -c '@rep_')
    check "REV-197 r5 F1e: $label -- the member fails, the run is not a success, the parent still transfers" \
          "fail|1|1" "$([ "$RC" -ne 0 ] && echo fail || echo success)|$(printf '%s\n' "$OUT" | grep -c 'this member fails')|$par"
    zfs destroy -r "$t" 2>/dev/null
}
qr_case "pull, flat -R, member's own point gone, member otherwise empty" gone get -
qr_case "pull, flat -R, member's own point gone, member has another family" gone get other_1
qr_case "push, flat -R, member's own point gone, member otherwise empty" gone send -
qr_case "pull, own point vanishes after its selection (GUID read)" vanish get -
check "REV-197 r5 F1e: the vanish case is caught at the boundary after selection, not earlier" "1" \
      "$(printf '%s\n' "$OUT" | grep -c 'after selection')"
# Adversarial pass: the member's target holds a resume token from an older run's
# interrupted stream. The resume must not stand in for this window's point: after
# it lands, the member still copies its own snapshot.
zfs destroy -r "$QR" 2>/dev/null; zfs create -p "$QM"
zfs set mountpoint="$QD/mnt" "$QM" && zfs mount "$QM" 2>/dev/null   # pool is -m none
dd if=/dev/urandom of="$QD/mnt/f" bs=1M count=4 2>/dev/null
zfs umount "$QM"; zfs inherit mountpoint "$QM"; zpool sync "$POOL"
zfs snapshot -r "$QR@rep_old"; t="$POOL/m197eres"; zfs create -p "$t/$POOL"
zfs send "$QR@rep_old" | zfs recv -u "$t/$QR"
zfs send "$QM@rep_old" | head -c 1000000 | zfs recv -s -u "$t/$QM" 2>/dev/null
tok=$(zfs get -H -o value receive_resume_token "$t/$QM" 2>/dev/null)
rm -f "$F1E_DONE"; tick
QUIESCE_PVE_DIR="$QD/pve" PATH="$QD/bin:$PATH" run_get_out -v 2 -R -q sync -m "rep_" "$QR" "$t"
own=$(zfs list -H -o name -t snapshot -s createtxg -d 1 "$QM" | tail -1); own=${own#*@}
last=$(zfs list -H -o name -t snapshot -s createtxg -d 1 "$t/$QM" 2>/dev/null | tail -1); last=${last#*@}
check "REV-197 r5: a resumed older stream does not stand in for the window's own point" \
      "token|0|1|own" "$([ -n "$tok" ] && [ "$tok" != - ] && echo token || echo none)|$RC|$(printf '%s\n' "$OUT" | grep -c 'Resumed transfer completed')|$([ "$last" = "$own" ] && [ "$own" != rep_old ] && echo own || echo "$last")"
zfs destroy -r "$t" 2>/dev/null
# Passive control: no window, -R -e over a member with no family -- still scaffolding (2026-11-07).
zfs destroy -r "$QR" 2>/dev/null; zfs create -p "$QM"; zfs snapshot "$QR@rep_1"; t="$POOL/m197epass"; zfs create -p "$t"
tick; run_get_out -v 2 -R -e -m "rep_" "$QR" "$t"
check "REV-197 r5 F1e: passive -R -e control -- the family-less member is scaffolding, the run succeeds" "0" "$RC"
unset F1E_REALZFS F1E_MEMBER F1E_DONE
rm -rf "$QD"; zfs destroy -r "$QR" 2>/dev/null; zfs destroy -r "$t" 2>/dev/null
zfs destroy -r "$S7" 2>/dev/null; zfs destroy -r "$A7" 2>/dev/null; zfs destroy -r "$B7" 2>/dev/null; zfs destroy -r "$C7" 2>/dev/null
rm -rf "$R197D"
zfs destroy -r "$W5S" 2>/dev/null; zfs destroy -r "$W5R" 2>/dev/null; zfs destroy -r "$W5P" 2>/dev/null
zfs destroy -r "$W5Q" 2>/dev/null; zfs destroy -r "$W5D" 2>/dev/null

# --- B42 (REV-20261222-B42): the capacity guard and a disk's withdrawal, on real ZFS ---
# Two rotating disks of one pool name carry a passive replica: disk B's last copy is snapshot 2,
# disk A's is 4, the source has 1..6. Real: pools, snapshots, bookmarks, copies, gen-cron.sh,
# the guard, the media gate, add-replica. Replaced: the crontab install (config swap only), mail,
# and the guard's list of pools (this pool only -- it must not weigh the host's own).
BD="$TMPD/b42"; BP="b42src$$"; BM="b42med$$"; BS="$BP/src"; BC="$BD/conf/jobs.h.conf"
mkdir -p "$BD/media" "$BD/conf" "$BD/bin" "$BD/peers" "$BD/a" "$BD/b" "$BD/mnt"
# Sizes: ZFS keeps 128 MB of slop (half the pool, when smaller), so 384 MB hold ~224 of data.
truncate -s 384M "$BD/src.img"; truncate -s 256M "$BD/a/a.img" "$BD/b/b.img"; : > "$BD/settings.ini"
printf '#!/bin/bash\n[ "$*" = "list -H -o name" ] && { echo "%s"; exit 0; }\nexec "%s" "$@"\n' "$BP" "$(command -v zpool)" > "$BD/bin/zpool"
printf '#!/bin/bash\nprintf "%%s\\n%%s\\n" "$1" "$2" >> "%s/mail"\n' "$BD" > "$BD/bin/notify"; chmod 755 "$BD/bin/zpool" "$BD/bin/notify"
b42snap() { local n; for n in "$@"; do dd if=/dev/urandom of="$BD/mnt/f" bs=1M count=6 2>/dev/null; sync -f "$BD/mnt"; zfs snapshot "$BS@automated_hourly_$n"; tick; done; }
b42have() { zfs list -H -o name -t snapshot -s createtxg -d 1 "$BS" | sed 's/.*_//' | tr -d '\n'; }
b42marks() { zfs list -H -o name -t bookmark -d 1 "$BS" | sed -n "s/.*#med-\([0-9]*\)-.*/\1/p" | sed "s/^$ga\$/A/; s/^$gb\$/B/" | sort | tr -d '\n'; }
b42copy() { MEDIA_STATE_DIR="$BD/media" run_get_out -v 2 -e -M "$BS" "$BM/rep"; }
b42new() { zpool create -O mountpoint=none "$BM" "$1" && zfs create "$BM/rep"; : > "$BD/media/r1.disk.$(zpool get -H -o value guid "$BM")"; }
b42guard() {   # -> G: "rc snapshots-left"; the alert in $BD/mail
    : > "$BD/mail"
    PATH="$BD/bin:$PATH" SETTINGS_FILE="$BD/settings.ini" ZFS_ALERT_CONF=/dev/null ZFS_NOTIFY_SCRIPT="$BD/bin/notify" \
        ZFS_GUARD=on ZFS_GUARD_AT=50 ZFS_GUARD_TARGET=40 ZFS_GUARD_MIN_KEEP=1 ZFS_GUARD_CONFDIR="$BD/conf" ZFS_GUARD_CONFHOST=h \
        ZFS_GUARD_GENCRON="$REPO/gen-cron.sh" ZFS_GUARD_PEERS="$BD/peers" ZFS_GUARD_LOCK="$BD/lock" \
        bash "$REPO/hostscripts/capacity-guard.sh" > "$BD/guard.out" 2>&1
    G="$? $(b42have)"
}
b42gate() { MEDIA_STATE_DIR="$BD/media" bash "$REPO/zfs-media-gate.sh" "$@" 2>&1; }
b42withdrawA() {   # -> OUT, RC: disk A leaves the replica, B stays
    OUT="$( ( source "$REPO/zfs-backup.sh"
        show_activation_proposal() { :; }
        atomic_replace_and_install() { cp "$2" "$1"; }
        export MEDIA_STATE_DIR="$BD/media"
        cmd_add_replica r1 --source="$BS" --dst="$BM/rep" --config="$BC" --media-guid="$gb" --install --yes ) 2>&1 )"; RC=$?
}
b42show() { [ "$1" = "$2" ] || { echo "     --- output:"; printf '%s\n' "$3" | tail -25; }; }
zpool create -O mountpoint=none "$BP" "$BD/src.img" && zfs create -o mountpoint="$BD/mnt" "$BS" && zfs create -o mountpoint="$BD/ballast" "$BP/ballast"
dd if=/dev/urandom of="$BD/ballast/f" bs=1M count=160 2>/dev/null
b42snap 1 2; b42new "$BD/b/b.img"; gb=$(zpool get -H -o value guid "$BM"); b42copy; b1=$RC; b42show 0 "$b1" "$OUT"; zpool export "$BM"
b42snap 3 4; b42new "$BD/a/a.img"; ga=$(zpool get -H -o value guid "$BM"); b42copy; b2=$RC; b42show 0 "$b2" "$OUT"; zpool export "$BM"
b42snap 5 6; zpool sync "$BP"; bcap=$(zpool list -H -o capacity "$BP" | tr -d '%')
cat > "$BC" <<CONFEOF
[defaults]
	host_label = h

[template:hourly]
	prune_schedule = 35 * * * *
	pattern = automated_hourly
	keep = 24

[prune:$BS]
	use_template = hourly

[replica:r1]
	source = $BS
	dst = $BM/rep
	schedule = 0 3 * * *
	media = removable
	media_guids = $ga,$gb
	passive = yes
CONFEOF
chmod 644 "$BC"
check "B42 premise: both disks copied, an anchor each, the pool over the guard's 50%" "0 0|AB|123456|1" \
      "$b1 $b2|$(b42marks)|$(b42have)|$([ "${bcap:-0}" -ge 50 ] && echo 1)"
# 1. Disk B has no anchor (a copy from before 1.0.76): its base is unknown, so nothing goes.
#    Old code: A's anchor stood for both, and 1..3 went -- with B's base, 2.
bb=$(zfs list -H -o name -t bookmark -d 1 "$BS" | grep "#med-$gb-"); zfs destroy "$bb"
b42guard; bw="1 123456"; check "B42 guard, a listed disk without its anchor: nothing destroyed" "$bw" "$G"; b42show "$bw" "$G" "$(cat "$BD/guard.out")"
check "B42 ...and the alert names that disk" "1" "$(grep -c "dysk $gb repliki" "$BD/mail")"
# 2. Both anchored: what is below the older anchor goes, the base of B (2) and all above stay.
zfs bookmark "$BS@automated_hourly_2" "$bb"
b42guard; bw="1 23456"; check "B42 guard, both anchored: only the snapshot below the oldest base is destroyed" "$bw" "$G"; b42show "$bw" "$G" "$(cat "$BD/guard.out")"
zpool import -d "$BD/b" "$BM"; b42copy
check "B42 ...and disk B comes back incrementally" "0 0" "$RC $(printf '%s\n' "$OUT" | grep -c 'full pull')"; b42show 0 "$RC" "$OUT"; zpool export "$BM"
# 3. A run imported disk A and has ended; its detach has not started (the gate's own attach).
bash -c 'MEDIA_STATE_DIR="$1" bash "$2" attach "$3" r1 --dataset "$3/rep" --dir "$4" --guids "$5"; exit $?' _ \
    "$BD/media" "$REPO/zfs-media-gate.sh" "$BM" "$BD/a" "$ga,$gb" > "$BD/attach.out" 2>&1; b3=$?; b42show 0 "$b3" "$(cat "$BD/attach.out")"
b42withdrawA
bw="0 x AB 23456 $ga,$gb"; bg="$b3 $([ "$RC" -eq 0 ] || echo x) $(b42marks) $(b42have) $(sed -n 's/^[[:space:]]*media_guids = //p' "$BC")"
check "B42 withdrawal between a run's end and its detach: refused, anchors and config as before" "$bw" "$bg"; b42show "$bw" "$bg" "$OUT"
bo=$(b42gate detach "$BM" r1); b4=$?
check "B42 ...and that detach exports the disk" "0 out" "$b4 $(zpool list -H -o name "$BM" >/dev/null 2>&1 && echo in || echo out)"
# 4. Now it goes: A's anchor only. No snapshot, and not B's anchor.
b42withdrawA
bw="0 B 23456 $gb"; bg="$RC $(b42marks) $(b42have) $(sed -n 's/^[[:space:]]*media_guids = //p' "$BC")"
check "B42 withdrawal: the disk's anchor is destroyed; the other disk's anchor and every snapshot stay" "$bw" "$bg"; b42show "$bw" "$bg" "$OUT"
check "B42 ...its record is gone, the mark says finished, no hold is left" "0 1 0" \
      "$(ls "$BD/media" | grep -c "^r1.disk.$ga\$") $(grep -cxE '[0-9]+' "$BD/media/r1.withdrawn.$ga" 2>/dev/null) $(ls "$BD/media" | grep -c held-by-operator)"
# 5. The guard no longer waits for A: everything below B's base (6) goes, B stays incremental.
b42guard; bw="1 6"; check "B42 guard after the withdrawal: destroys up to the remaining disk's base" "$bw" "$G"; b42show "$bw" "$G" "$(cat "$BD/guard.out")"
b42snap 7; zpool import -d "$BD/b" "$BM"; b42copy
check "B42 ...and disk B is still incremental" "0 0" "$RC $(printf '%s\n' "$OUT" | grep -c 'full pull')"; b42show 0 "$RC" "$OUT"
zpool destroy -f "$BM" 2>/dev/null; zpool destroy -f "$BP" 2>/dev/null; rm -rf "$BD"

# --- PVESR target: a planned snapshot destroyed before its step (pve1 2026-11-14) ---
# pvesr receives with `zfs recv -F` from a -R -I stream and destroys the snapshots its
# source pruned; this tool holds none on a pvesr target (a hold wedges pvesr). A
# snapshot the run planned is destroyed right before its step (a `zfs` shim, once):
# the dataset is planned again once and the copy completes. Negative control (main
# before the fix): rc 1, "Transfer failed (step -i @h3 -> @h4)", target ends at @h3.
# Both directions: snapget (the replica's engine) and snapsend.
pv_shim() {   # <dir> <snapshot to destroy before the first send naming it>
    mkdir -p "$1"; rm -f "$1/fired"
    local real; real=$(command -v zfs)
    cat > "$1/zfs" <<SH
#!/bin/bash
if [ "\$1" = send ] && [[ " \$* " == *" $2 "* ]] && [ ! -e "$1/fired" ]; then
    touch "$1/fired"; "$real" destroy "$2"
fi
exec "$real" "\$@"
SH
    chmod +x "$1/zfs"
}
zfs create -p "$POOL/pvo/vm-102-disk-0" || exit 1
for _s in h1 __replicate_102-0_1 h2; do zfs snapshot "$POOL/pvo/vm-102-disk-0@$_s"; tick; done
run_get -e -M -R -E __replicate_ "$POOL/pvo" "$POOL/pvr"
check "pvesr target (pull): first copy" "0" "$RC"
for _s in h3 __replicate_102-0_2 h4 h5; do zfs snapshot "$POOL/pvo/vm-102-disk-0@$_s"; tick; done
pv_shim "$TMPD/pvshim" "$POOL/pvo/vm-102-disk-0@h4"
_pvout=$(PATH="$TMPD/pvshim:$PATH" PVESR_WAIT_STEP=1 "$SNAPGET" -e -M -R -E __replicate_ "$POOL/pvo" "$POOL/pvr" 2>&1); RC=$?
check "pvesr target (pull): the shim destroyed @h4 before its step" "yes" "$([ -e "$TMPD/pvshim/fired" ] && echo yes)"
check "pvesr target (pull): planned again once, the run succeeds" "0" "$RC"
check "pvesr target (pull): the retry is named in the log" "1" "$(printf '%s\n' "$_pvout" | grep -c 'Planning it again once')"
# h1 is not there: a mirror's first copy is the newest eligible snapshot (h2), #46/#47.
check "pvesr target (pull): the copy reaches @h5, __replicate_ excluded" "h2 h3 h5" \
      "$(snaps_of "$POOL/pvr/$POOL/pvo/vm-102-disk-0")"
# snapsend: the same, the pvesr target as the SOURCE of a push
zfs create -p "$POOL/pvs" || exit 1
for _s in h1 __replicate_105-0_1 h2; do zfs snapshot "$POOL/pvs@$_s"; tick; done
run_send -e -E __replicate_ "$POOL/pvs" "$BK"
check "pvesr target (push): first copy" "0" "$RC"
for _s in h3 __replicate_105-0_2 h4 h5; do zfs snapshot "$POOL/pvs@$_s"; tick; done
pv_shim "$TMPD/pvshim2" "$POOL/pvs@h4"
PATH="$TMPD/pvshim2:$PATH" PVESR_WAIT_STEP=1 run_send -e -E __replicate_ "$POOL/pvs" "$BK"
check "pvesr target (push): planned again once, the run succeeds" "0" "$RC"
# (a first push without -M carries the newest snapshot only, so h1 is not there)
check "pvesr target (push): the copy reaches @h5" "h2 h3 h5" "$(snaps_of "$(tgt_of pvs)")"
# Control: a dataset that is NOT a pvesr target is not retried -- the failure stands.
zfs create -p "$POOL/pvn" || exit 1
zfs snapshot "$POOL/pvn@h1"; tick; run_send -e "$POOL/pvn" "$BK"
for _s in h2 h3; do zfs snapshot "$POOL/pvn@$_s"; tick; done
zfs snapshot "$POOL/pvn@vzdump"; tick; zfs snapshot "$POOL/pvn@h4"; tick
pv_shim "$TMPD/pvshim3" "$POOL/pvn@h3"
_pvout=$(PATH="$TMPD/pvshim3:$PATH" "$SNAPSEND" -e -E vzdump "$POOL/pvn" "$BK" 2>&1); RC=$?
check "not a pvesr target: a vanished planned snapshot still fails the run" "1" "$RC"
check "not a pvesr target: no retry" "0" "$(printf '%s\n' "$_pvout" | grep -c 'Planning it again once')"
# Code review 2026-11-15: a pvesr target whose step fails while every planned snapshot
# is still there (ENOSPC, the network) is NOT planned again -- that would only repeat
# the failure. The shim fails the first `zfs send` naming @h7 and destroys nothing.
# Negative control (bc7f518a): the retry runs and the run succeeds (rc 0).
for _s in h6 __replicate_105-0_3 h7; do zfs snapshot "$POOL/pvs@$_s"; tick; done
mkdir -p "$TMPD/pvshim4"; rm -f "$TMPD/pvshim4/fired"
cat > "$TMPD/pvshim4/zfs" <<SH
#!/bin/bash
if [ "\$1" = send ] && [[ " \$* " == *" $POOL/pvs@h7 "* ]] && [ ! -e "$TMPD/pvshim4/fired" ]; then
    touch "$TMPD/pvshim4/fired"; echo "cannot write: No space left on device" >&2; exit 1
fi
exec "$(command -v zfs)" "\$@"
SH
chmod +x "$TMPD/pvshim4/zfs"
_pvout=$(PATH="$TMPD/pvshim4:$PATH" PVESR_WAIT_STEP=1 "$SNAPSEND" -e -E __replicate_ "$POOL/pvs" "$BK" 2>&1); RC=$?
check "pvesr target, a failure with every snapshot still there: the shim fired" "yes" "$([ -e "$TMPD/pvshim4/fired" ] && echo yes)"
check "pvesr target, a failure with every snapshot still there: the run fails" "1" "$RC"
check "pvesr target, a failure with every snapshot still there: no retry" "0" "$(printf '%s\n' "$_pvout" | grep -c 'Planning it again once')"

# --- A-S4/A-W2 (audit 2026-12-04): a resume is received without -F ----------------
# Measured on pve10 (zfs-2.2.10): `zfs send -t <token> | zfs recv -F -s` onto a
# target snapshotted (or written) after the interruption rolls it back at rc=0
# -- the snapshot taken there is destroyed. Without -F ZFS refuses. Here: an
# interrupted increment, then a snapshot on the target; the run must fail and
# the snapshot must survive. Control: the same, target untouched, resumes.
: "${SRCBASE:=$POOL/origin}" "${LOCALPULL:=$POOL/lp}" "${PULLED:=$LOCALPULL/$SRCBASE}"
AS4M="$TMPD/as4mnt"
as4_fill() {   # <dataset> <MiB>: write data into an unmounted dataset
    zfs set mountpoint="$AS4M" "$1" && zfs mount "$1" 2>/dev/null
    dd if=/dev/urandom of="$AS4M/f$2" bs=1M count="$2" 2>/dev/null
    zfs umount "$1"; zfs inherit mountpoint "$1"
}
as4_case() {   # <label> <send|get> <touch|keep>
    local src tgt
    if [ "$2" = send ]; then src="$POOL/as4$2$3"; tgt="$(tgt_of "as4$2$3")"
    else src="$SRCBASE/$POOL/as4$2$3"; tgt="$PULLED/$POOL/as4$2$3"; fi
    zfs create -p "$src" || exit 1
    as4_fill "$src" 2; zfs snapshot "$src@s1"
    if [ "$2" = send ]; then run_send -e "$src" "$BK"; else run_get -e "$src" "$LOCALPULL"; fi
    as4_fill "$src" 40; tick; zfs snapshot "$src@s2"
    zfs send -i @s1 "$src@s2" | head -c 4000000 | zfs recv -s -u "$tgt" 2>/dev/null
    local tok; tok=$(zfs get -H -o value receive_resume_token "$tgt" 2>/dev/null)
    [ "$3" = touch ] && zfs snapshot "$tgt@extra"
    if [ "$2" = send ]; then run_send_out -v 2 -e "$src" "$BK"; else run_get_out -v 2 -e "$src" "$LOCALPULL"; fi
    local extra; extra=$(zfs list -H -o name -t snapshot "$tgt@extra" >/dev/null 2>&1 && echo kept || echo gone)
    if [ "$3" = touch ]; then
        check "$1: target snapshotted after the interruption -- token|rc|@extra" \
              "token|1|kept" "$([ -n "$tok" ] && [ "$tok" != - ] && echo token || echo none)|$RC|$extra"
    else
        check "$1: untouched target resumes -- token|rc|resumed|s2" \
              "token|0|1|s2" "$([ -n "$tok" ] && [ "$tok" != - ] && echo token || echo none)|$RC|$(printf '%s\n' "$OUT" | grep -c 'Resumed transfer completed')|$(zfs list -H -o name -t snapshot "$tgt@s2" >/dev/null 2>&1 && echo s2)"
    fi
    # #221 (lab .97, 2026-12-09): each case writes 42 MiB of random data on both sides; four
    # of them filled the 512M pool ("out of space" in the A-S4 pull). Nothing later uses them.
    zfs destroy -r "$tgt" 2>/dev/null; zfs destroy -r "$src" 2>/dev/null
}
as4_case "A-W2 push" send touch
as4_case "A-W2 push" send keep
as4_case "A-S4 pull" get touch
as4_case "A-S4 pull" get keep
# --- A-S2/A-W2 (audit 2026-12-04): "already there" under -r proves the tree -------
# A child that did not land made the run fail at validate_subtree; the next run
# found the ROOT up to date and skipped with rc=0, so the alarm went out with
# the child still missing. Simulated by destroying the child's newest snapshot
# on the target. Before the fix both engines answer rc=0 "skipping".
zfs create -p "$POOL/as2/child" || exit 1
zfs snapshot -r "$POOL/as2@s1"; tick; zfs snapshot -r "$POOL/as2@s2"
run_send -r -e "$POOL/as2" "$BK"
TAS2="$(tgt_of as2)"
check "A-W2 push: the tree lands" "s1 s2" "$(snaps_of "$TAS2/child")"
run_send_out -r -e "$POOL/as2" "$BK"
check "A-W2 push, complete tree: still a skip" "0" "$RC"
zfs destroy "$TAS2/child@s2"
run_send_out -r -e "$POOL/as2" "$BK"
check "A-W2 push, child behind: the run fails" "1" "$RC"
check "A-W2 push, child behind: says why" "1" "$(printf '%s\n' "$OUT" | grep -c 'Not skipping')"
check "A-W2 push, child behind: names the child" "yes" "$(printf '%s\n' "$OUT" | grep -qF "$TAS2/child" && echo yes)"

# SUITE_ONLY=A-S2 runs this section without the pull section that names these.
: "${SRCBASE:=$POOL/origin}" "${LOCALPULL:=$POOL/lp}" "${PULLED:=$LOCALPULL/$SRCBASE}"
zfs create -p "$SRCBASE/$POOL/as2g/child" || exit 1
zfs snapshot -r "$SRCBASE/$POOL/as2g@s1"; tick; zfs snapshot -r "$SRCBASE/$POOL/as2g@s2"
run_get -r -e "$SRCBASE/$POOL/as2g" "$LOCALPULL"
TAS2G="$PULLED/$POOL/as2g"
check "A-S2 pull: the tree lands" "s1 s2" "$(snaps_of "$TAS2G/child")"
run_get_out -r -e "$SRCBASE/$POOL/as2g" "$LOCALPULL"
check "A-S2 pull, complete tree: still a skip" "0" "$RC"
zfs destroy "$TAS2G/child@s2"
run_get_out -r -e "$SRCBASE/$POOL/as2g" "$LOCALPULL"
check "A-S2 pull, child behind: the run fails" "1" "$RC"
check "A-S2 pull, child behind: says why" "1" "$(printf '%s\n' "$OUT" | grep -c 'Not skipping')"

# A-W4 (audit 2026-12-04): the local base given with a leading and a trailing slash
# ("/pool/lp/") is the same dataset path. In basic sed '+' is a literal, so the old
# `sed 's:^/+::; s:/+$::'` left both slashes. Measured 2026-12-05 against the old snapget: a
# landing under a base still worked, because the per-dataset path is cleaned later (leading
# and doubled slashes, not the trailing one). The exact target (-t) is the case that broke:
# "/pool/x/" became "pool/x/", an invalid name. The base case stays as the control.
# A RUN of the pull engine; the push engine's remote "host:/base/" form needs a second host.
zfs create -p "$SRCBASE/$POOL/aw4" || exit 1
zfs snapshot "$SRCBASE/$POOL/aw4@s1"
run_get_out -e "$SRCBASE/$POOL/aw4" "/$LOCALPULL/"
check "A-W4 pull: local base '/$LOCALPULL/' -- rc 0" "0" "$RC"
check "A-W4 pull: local base '/$LOCALPULL/' -- the copy lands under $LOCALPULL" "s1" "$(snaps_of "$PULLED/$POOL/aw4")"
run_get_out -t -e "$SRCBASE/$POOL/aw4" "/$POOL/aw4t/"
check "A-W4 pull -t: exact target '/$POOL/aw4t/' -- rc 0" "0" "$RC"
check "A-W4 pull -t: exact target '/$POOL/aw4t/' -- the copy is $POOL/aw4t" "s1" "$(snaps_of "$POOL/aw4t")"

# --- A7 part 1 (#D14): the growth guard's list of changed files, on real ZFS -----------------
# The whole guard on a mounted file dataset: three quiet pairs, then 8 MiB of random data with
# files made, changed, removed and renamed; names with a space, a Polish letter and a newline, a
# mountpoint with a space. The config and gen-cron.sh are real; only mail is replaced.
A7D="$TMPD/a7"; A7M="$A7D/m p"; A7S="$POOL/a7"; mkdir -p "$A7D/bin" "$A7D/conf"; : > "$A7D/conf/jobs.h.conf"; : > "$A7D/bin/lib-cron.sh"
zfs create -o compression=lz4 -o mountpoint="$A7M" "$A7S" || exit 1
# A8: a VM disk in the same run; test/ntfs-fixture.py writes its NTFS records before the last snapshot.
A8S="$POOL/a8/vm-7-disk-0"; zfs create "$POOL/a8" && zfs create -s -o compression=lz4 -V 64M "$A8S" || exit 1
for a7n in $(seq 50); do [ -b "/dev/zvol/$A8S" ] && break; sleep 0.1; done
printf '#!/bin/bash\nexec bash "%s/gen-cron.sh" "$@"\n' "$REPO" > "$A7D/bin/gencron"; cp "$REPO/lib-joblist.sh" "$A7D/bin/"; chmod 644 "$A7D/bin/lib-joblist.sh"
printf '[defaults]\nhost_label = h\n[template:t]\nprune_schedule = 1 * * * *\npattern = s\nretain = -H24\n[prune:%s]\nuse_template = t\n' "$A7S,$A8S" > "$A7D/conf/jobs.h.conf"
printf '#!/bin/bash\nprintf "%%s\\n%%s\\n" "$1" "$2" >> "%s/mail"\n' "$A7D" > "$A7D/bin/notify"
chmod 755 "$A7D/bin/gencron" "$A7D/bin/notify"; printf '[growth]\nalert = on\n' > "$A7D/settings.ini"
mkdir -p "$A7M/Dział/sub dir" "$A7M/x"
echo a > "$A7M/x/old.doc"; echo b > "$A7M/x/gone.doc"; echo c > "$A7M/x/same.doc"
for a7n in 1 2 3 4; do echo "$a7n" > "$A7M/x/tick"; zfs snapshot "$A7S@s$a7n"; zfs snapshot "$A8S@s$a7n"; tick; done
dd if=/dev/urandom of="$A7M/Dział/sub dir/enc.LOCKED" bs=1M count=8 2>/dev/null
echo z > "$A7M/Dział/sub dir/$(printf 'a\nb').locked"; echo changed > "$A7M/x/same.doc"
rm "$A7M/x/gone.doc"; mv "$A7M/x/old.doc" "$A7M/x/old.doc.locked"
{ python3 "$REPO/test/ntfs-fixture.py" image "$(date +%s)"; head -c 8M /dev/urandom; } | dd of="/dev/zvol/$A8S" bs=1M iflag=fullblock conv=fsync 2>/dev/null
sync -f "$A7M"; zfs snapshot "$A7S@s5"; zfs snapshot "$A8S@s5"
a7before="$(zfs list -H -o name -t snapshot -d 1 "$A7S")"
( unset ZFS_GROWTH_ALERT ZFS_GROWTH_FACTOR ZFS_GROWTH_MAX_RATIO_PCT ZFS_GROWTH_DAYS
  SETTINGS_FILE="$A7D/settings.ini" ZFS_ALERT_CONF=/dev/null ZFS_GROWTH_MIN_MIB=1 ZFS_GUARD_CONFDIR="$A7D/conf" ZFS_GUARD_CONFHOST=h \
  ZFS_GUARD_GENCRON="$A7D/bin/gencron" ZFS_GROWTH_STATE="$A7D/state" ZFS_NOTIFY_SCRIPT="$A7D/bin/notify" ZFS_GROWTH_LOCK="$A7D/lock" \
  ZFS_GROWTH_VERDICTS="$A7D/v/verdicts.tsv" ZFS_GROWTH_KNOWN="$REPO/hostscripts/growth-known.tsv" ZFS_GROWTH_NTFS="$REPO/hostscripts/growth-ntfs.py" \
  bash "$REPO/hostscripts/growth-guard.sh" ) > "$A7D/out" 2>&1; a7rc=$?
a7l="$(grep -F "$A7S@s5: " "$A7D/mail" 2>/dev/null | grep -F 'pliki nowe')"
check "A7: the pair alarms" "1 1" "$a7rc $(grep -c "^  $A7S: przyrost" "$A7D/mail" 2>/dev/null)"
check "A7: the real zfs diff -- 2 new, 1 changed, 1 removed, 1 renamed; names decoded, under the mountpoint" \
      "  $A7S@s5: pliki nowe 2, zmienione 1, usunięte 1, przemianowane 1; inne (katalogi, dowiązania) 2; najwięcej w: x (3), Dział/sub dir (2); rozszerzenia nowych i przemianowanych: .locked (3)" "$a7l"
[ -n "$a7l" ] || { echo "     --- mail and log:"; head -c 2000 "$A7D/mail" "$A7D/out" 2>/dev/null; }
check "A7: no snapshot made, none mounted" "$a7before|0" "$(zfs list -H -o name -t snapshot -d 1 "$A7S")|$(grep -c "^$A7S@" /proc/mounts)"
a8l="$(grep -F "$A8S@s5: " "$A7D/mail" 2>/dev/null)"
check "A8: a real zfs send of a VM disk, read as nobody -- the changed Windows files" \
      "  $A8S@s5: w Windows szacunkowo, według zapisów NTFS z datą z tego czasu: nowe ok. 1, zmienione lub przemianowane ok. 5 (przybliżenie: zapisy, foldery i rozszerzenia mogą się powtarzać albo brakować; treści i usuniętych nie sprawdzono); najwięcej w: /dane/kat (3), / (1), /dane (1); rozszerzenia: .locked (2), .bak (1), .docx (1); największe: baza.bak (61440 MiB), q?ALARM?.x (2 MiB)" "$a8l"
check "A8: the disk snapshots were not made visible, nothing new on the disk" "hidden 5" "$(zfs get -H -o value snapdev "$A8S") $(zfs list -H -o name -t snapshot -d 1 "$A8S" | grep -c .)"
zfs destroy -r "$A7S" 2>/dev/null; zfs destroy -r "$POOL/a8" 2>/dev/null

# --- summary ----------------------------------------------------------------

echo "--------------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
