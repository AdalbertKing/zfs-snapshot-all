#!/bin/bash
# Operational scenario tests -- whole workflows, not mechanisms.
#
# Every other suite in this repo tests a COMPONENT in isolation: does gen-cron
# emit the right string, does delsnaps keep the right count, does snapsend pick
# the right incremental base. All of them can pass while the actual operational
# chain is broken, because nothing exercises the HANDOFFS between them:
#
#     INI config -> gen-cron.sh -> a crontab line -> that line actually running
#                -> a snapshot -> a transfer -> retention pruning it later
#                -> a monitor noticing -> an alert carrying the reason
#
# These scenarios run that chain end to end on real ZFS, executing the
# generated cron lines VERBATIM rather than re-typing equivalent commands by
# hand -- which is the whole point: a hand-typed equivalent is a different
# thing from what cron will actually run, and the difference is where the bugs
# have historically been.
#
# Scenarios are derived from test/deps.conf's contracts and manual obligations,
# not invented: each one states which contract it exercises.
#
# Usage:  ./test/scenarios/run.sh [--parent <scratch-parent-dataset>]
#
# SAFETY: everything lives under <parent>/scen<PID>, refuses to start if that
# exists, and an EXIT trap destroys it even if a scenario fails partway. Needs
# root + zfs + mbuffer. Local-mode only -- the ssh path is test/remote/run.sh.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
SNAPSEND="${SNAPSEND:-$REPO/snapsend.sh}"
SNAPGET="${SNAPGET:-$REPO/snapget.sh}"
DELSNAPS="${DELSNAPS:-$REPO/delsnaps.sh}"
GENCRON="${GENCRON:-$REPO/gen-cron.sh}"
CHECKAGE="${CHECKAGE:-$REPO/check-snap-age.sh}"

PARENT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --parent) shift; PARENT="${1:-}" ;;
        -h|--help) sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 1 ;;
    esac
    shift
done

[ "$(id -u)" -eq 0 ] || { echo "must run as root (creates datasets)" >&2; exit 1; }
command -v zfs     >/dev/null || { echo "zfs not found" >&2; exit 1; }
command -v mbuffer >/dev/null || { echo "mbuffer not found" >&2; exit 1; }
for f in "$SNAPSEND" "$DELSNAPS" "$GENCRON" "$CHECKAGE"; do
    [ -x "$f" ] || { echo "not executable: $f" >&2; exit 1; }
done

# Pick a scratch parent automatically if not told: prefer an existing dedicated
# test dataset, else the first pool. Never guesses a production path.
if [ -z "$PARENT" ]; then
    for cand in hdd/backuptest rpool hdd; do
        zfs list -H "$cand" >/dev/null 2>&1 && { PARENT="$cand"; break; }
    done
fi
[ -n "$PARENT" ] || { echo "no scratch parent found -- pass --parent" >&2; exit 1; }
zfs list -H "$PARENT" >/dev/null 2>&1 || { echo "no such dataset: $PARENT" >&2; exit 1; }

ROOT="$PARENT/scen$$"
zfs list -H "$ROOT" >/dev/null 2>&1 && { echo "refusing: $ROOT exists" >&2; exit 1; }

TMPD="$(mktemp -d)"
export STATS_LOG="$TMPD/stats.log"
export LOCKDIR="$TMPD"
# Alerts must land somewhere this test owns, never the host's real queue.
export ZFS_ALERT_QUEUE="$TMPD/alert-queue.log"
export ZFS_ALERT_CONF="$TMPD/zfs-alert.conf"
cat > "$ZFS_ALERT_CONF" <<EOF
ZFS_ALERT_MODE=daily
ZFS_WARN_MODE=daily
ZFS_ALERT_QUEUE=$TMPD/alert-queue.log
EOF

cleanup() {
    local s
    for s in $(zfs list -H -o name -t snapshot -r "$ROOT" 2>/dev/null); do
        zfs release zfssnapall_inflight "$s" 2>/dev/null
    done
    zfs destroy -R "$ROOT" 2>/dev/null
    rm -rf "$TMPD"
}
trap cleanup EXIT

PASS=0
FAIL=0
CURRENT_SCENARIO=""
scenario() { CURRENT_SCENARIO="$1"; echo; echo "=== SCENARIO: $1"; echo "    ($2)"; }
check() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "  PASS $label"; PASS=$((PASS + 1))
    else
        echo "  FAIL [$CURRENT_SCENARIO] $label"
        echo "       expected: [$expected]"
        echo "       actual:   [$actual]"
        FAIL=$((FAIL + 1))
    fi
}

# Count matching lines, robustly. `grep -c` prints "0" and exits 1 when a file
# exists with no match, but prints NOTHING and exits 2 when the file is absent
# -- so the obvious `$(grep -c ... || echo 0)` emits TWO values in the first
# case (a "0" from grep AND a "0" from the fallback), which silently breaks
# every assertion built on it.
countmatch() {
    local n
    n=$(grep -c "$1" "$2" 2>/dev/null) || n=0
    printf '%s' "${n:-0}"
}

# Total lines in a file that may not exist yet.
countlines() {
    [ -s "$1" ] || { printf '0'; return; }
    wc -l < "$1" | tr -d ' '
}

mk() { zfs create -o canmount=noauto "$1" 2>/dev/null; }
snaps_of()  { zfs list -H -o name -t snapshot -d1 "$1" 2>/dev/null | sed 's/.*@//' | sort | tr '\n' ' ' | sed 's/ $//'; }
count_of()  { zfs list -H -o name -t snapshot -d1 "$1" 2>/dev/null | wc -l; }
exists()    { zfs list -H "$1" >/dev/null 2>&1 && echo yes || echo no; }
guid_of()   { zfs get -H -o value guid "$1" 2>/dev/null; }

# Extract just the command part of a generated cron line (drop the 5 schedule
# fields), so the test can execute EXACTLY what cron would, wrapper and all.
cron_cmd() { sed -E 's/^([^ ]+ ){5}//'; }

mk "$ROOT" || { echo "cannot create $ROOT" >&2; exit 1; }
echo "=== operational scenarios (scratch: $ROOT)"

# An "aged" snapshot, taken FIRST so the rest of the run ages it for free.
# S2 needs one older than a warn threshold, and check-snap-age.sh's smallest
# unit is a minute (m/h/d -- seconds are deliberately not a valid unit), so
# something in this file has to be at least ~1 minute old. Taking it up front
# means S1's real work absorbs most of that wait instead of an idle sleep.
mk "$ROOT/aged"
zfs snapshot "$ROOT/aged@automated_hourly_1"
AGED_AT="$(date +%s)"

# ============================================================================
# S1. The full config -> crontab -> execution -> retention -> monitor chain.
#     Contracts: gen-cron-flags, monitor-exit-codes.
#     Never covered before: every suite stops at "the right string was emitted".
# ============================================================================
scenario "S1 config-to-cron-to-execution" \
         "contracts: gen-cron-flags, monitor-exit-codes"

SRC="$ROOT/s1src"
mk "$SRC"
mk "$SRC/child"

cat > "$TMPD/s1.conf" <<EOF
[defaults]
	host_label = scen
[template:hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	prune_schedule = 51 * * * *
	pattern        = automated_hourly_
	keep           = 3
	monitor_warn   = 90m
	monitor_crit   = 3h
[dataset:$SRC]
	use_template = hourly
	dst          = $ROOT/s1bk
EOF

REPO_DIR="$REPO" NOTIFY_SCRIPT="$TMPD/notify-fail.sh" WARN_SCRIPT="$TMPD/notify-warn.sh" \
DIGEST_SCRIPT="$TMPD/alert-digest.sh" CRON_LOG="$TMPD/cron.log" \
    "$GENCRON" -c "$TMPD/s1.conf" > "$TMPD/s1.cron" 2>"$TMPD/s1.err"
check "gen-cron produced a block" "0" "$?"

# Stand-in notify scripts: record what they were handed, including the detail
# argument, so the alert chain can be asserted without touching the host's own.
for n in notify-fail notify-warn; do
    cat > "$TMPD/$n.sh" <<EOF
#!/bin/bash
printf '%s\t%s\t%s\n' "$n" "\$1" "\$2" >> "$TMPD/alerts.log"
EOF
    chmod +x "$TMPD/$n.sh"
done

SEND_LINE="$(grep -E 'snap(send|get)[.]sh' "$TMPD/s1.cron" | head -1 | cron_cmd)"
check "a send line was generated" "1" "$([ -n "$SEND_LINE" ] && echo 1 || echo 0)"

# Run the emitted line VERBATIM -- mktemp wrapper, redirections, notify call.
eval "$SEND_LINE"
check "the generated send line runs clean" "1" "$(count_of "$SRC")"
check "the target received it" "1" "$(count_of "$ROOT/s1bk/$SRC")"
check "no alert was raised on success" "0" "$(countlines "$TMPD/alerts.log")"

# Four more sends so retention has something to cut (keep=3).
for i in 2 3 4 5; do sleep 1; eval "$SEND_LINE"; done
check "five snapshots exist before pruning" "5" "$(count_of "$SRC")"

PRUNE_LINE="$(grep 'delsnaps.sh' "$TMPD/s1.cron" | head -1 | cron_cmd)"
eval "$PRUNE_LINE"
check "the generated prune line keeps exactly 'keep = 3'" "3" "$(count_of "$SRC")"
check "pruning raised no alert" "0" "$(countlines "$TMPD/alerts.log")"

# The monitor line, verbatim: a fresh snapshot must be OK (rc=0, no alert).
MON_LINE="$(grep 'check-snap-age.sh' "$TMPD/s1.cron" | head -1 | cron_cmd)"
eval "$MON_LINE"
check "monitor on a fresh snapshot raises nothing" "0" \
      "$(countlines "$TMPD/alerts.log")"

# ============================================================================
# S2. A monitor that FIRES, end to end, with the reason in the alert.
#     Contract: monitor-exit-codes. The rc=1/2/>=3 arms are a string emitted by
#     one file and interpreted by another; this runs all three for real.
# ============================================================================
scenario "S2 monitor fires and the alert carries the reason" \
         "contract: monitor-exit-codes"

: > "$TMPD/alerts.log"

# WARNING needs a snapshot genuinely older than the warn threshold, and the
# smallest valid unit is 1m -- so wait out whatever of that minute S1 did not
# already consume. Deterministic rather than timing-dependent: the assertion
# below is only reached once the snapshot really is old enough.
AGE_NEEDED=65
ELAPSED=$(( $(date +%s) - AGED_AT ))
if [ "$ELAPSED" -lt "$AGE_NEEDED" ]; then
    echo "    (waiting $(( AGE_NEEDED - ELAPSED ))s for the aged snapshot to cross 1m)"
    sleep $(( AGE_NEEDED - ELAPSED ))
fi
MON_WARN="$("$CHECKAGE" "$ROOT/aged" automated_hourly_ 1m 999h 2>&1; echo "rc=$?")"
check "check-snap-age exits 1 (WARNING) past warn threshold" "1" \
      "$(printf '%s' "$MON_WARN" | sed -n 's/^rc=//p')"

# A dataset that exists but has NO snapshot matching the pattern -- the
# operationally interesting case, a backup job that silently stopped running.
#
# This used to assert CRITICAL against thresholds of 90m/3h on a dataset
# created seconds earlier, and passed only because "nothing matches" was an
# unconditional CRITICAL. Since REV-20260807-056 the age of such a dataset
# comes from the DATASET, so the verdict depends on how old it is -- which is
# the entire point of that change: a guest created minutes ago is not a stale
# backup. The scenario now pins BOTH halves, which is what makes it a
# regression test for the new contract rather than a survivor of the old one.
#
# $ROOT is >65s old by now (S2 waited for it above), so a 1m crit is genuinely
# crossed rather than assumed.
MON_CRIT="$("$CHECKAGE" "$ROOT" automated_hourly_ 1m 1m 2>&1; echo "rc=$?")"
check "check-snap-age exits 2 (CRITICAL): nothing matches and the dataset is older than crit" "2" \
      "$(printf '%s' "$MON_CRIT" | sed -n 's/^rc=//p')"
case "$MON_CRIT" in
    *"age measured from dataset creation"*)
        check "the CRITICAL says the age came from dataset creation" "0" "0" ;;
    *)  check "the CRITICAL says the age came from dataset creation" "provenance" "$MON_CRIT" ;;
esac

# The other half: a dataset too new to be late. Created here so its age is
# unambiguously seconds, against the same thresholds a real hourly job uses.
zfs create "$ROOT/justborn"
MON_NEW="$("$CHECKAGE" "$ROOT/justborn" automated_hourly_ 90m 3h 2>&1; echo "rc=$?")"
check "check-snap-age exits 0 (OK): nothing matches but the dataset is younger than warn" "0" \
      "$(printf '%s' "$MON_NEW" | sed -n 's/^rc=//p')"

MON_UNK="$("$CHECKAGE" "$ROOT/does-not-exist" automated_hourly_ 90m 3h 2>&1; echo "rc=$?")"
check "check-snap-age exits 3 (UNKNOWN) on a missing dataset" "3" \
      "$(printf '%s' "$MON_UNK" | sed -n 's/^rc=//p')"

# Now the emitted cron idiom itself, with a threshold that forces WARNING:
# proves the rc arms in the generated string route to the right script AND
# that the verdict text travels as the second argument.
cat > "$TMPD/s2.conf" <<EOF
[defaults]
	host_label = scen
[template:hourly]
	prune_schedule = 51 * * * *
	pattern        = automated_hourly_
	keep           = 3
	monitor_warn   = 1m
	monitor_crit   = 999h
[prune:$ROOT/aged]
	use_template = hourly
	prune        = no
	notify       = s2
EOF
REPO_DIR="$REPO" NOTIFY_SCRIPT="$TMPD/notify-fail.sh" WARN_SCRIPT="$TMPD/notify-warn.sh" \
DIGEST_SCRIPT="$TMPD/alert-digest.sh" CRON_LOG="$TMPD/cron.log" \
    "$GENCRON" -c "$TMPD/s2.conf" > "$TMPD/s2.cron" 2>/dev/null
MON2="$(grep 'check-snap-age.sh' "$TMPD/s2.cron" | head -1 | cron_cmd)"
: > "$TMPD/alerts.log"
eval "$MON2"
check "the WARN arm fired exactly once" "1" \
      "$(countmatch '^notify-warn' "$TMPD/alerts.log")"
check "the ALERT arm did NOT fire" "0" \
      "$(countmatch '^notify-fail' "$TMPD/alerts.log")"
check "the alert carried the verdict text, not just a label" "1" \
      "$([ "$(countmatch 'dataset=' "$TMPD/alerts.log")" -gt 0 ] && echo 1 || echo 0)"

# ============================================================================
# S3. A failing job reports the REASON, not just its config label.
#     Contract: notify-markers (the detail-carrying chain).
# ============================================================================
scenario "S3 a failing job's own output reaches the alert" \
         "contract: notify-markers"

cat > "$TMPD/s3.conf" <<EOF
[defaults]
	host_label = scen
[template:hourly]
	send_schedule = 1 * * * *
	prefix        = automated_hourly_
[dataset:$ROOT/does-not-exist]
	use_template = hourly
	dst          = $ROOT/s3bk
EOF
REPO_DIR="$REPO" NOTIFY_SCRIPT="$TMPD/notify-fail.sh" WARN_SCRIPT="$TMPD/notify-warn.sh" \
DIGEST_SCRIPT="$TMPD/alert-digest.sh" CRON_LOG="$TMPD/cron.log" \
    "$GENCRON" -c "$TMPD/s3.conf" > "$TMPD/s3.cron" 2>/dev/null
FAIL_LINE="$(grep -E 'snap(send|get)[.]sh' "$TMPD/s3.cron" | head -1 | cron_cmd)"
: > "$TMPD/alerts.log"
eval "$FAIL_LINE"
check "the failing job raised exactly one alert" "1" \
      "$(countmatch '^notify-fail' "$TMPD/alerts.log")"
check "the alert's detail field is non-empty" "1" \
      "$(awk -F'\t' 'NF>=3 && $3!=""' "$TMPD/alerts.log" 2>/dev/null | wc -l)"
# Presence, not a line count: the detail is deliberately multi-line (a failing
# job's last 8 stderr lines), so `grep -c` counts every matching line and
# asserting "exactly 1" fails for the wrong reason.
check "the detail names the actual dataset that failed" "yes" \
      "$(grep -q 'does-not-exist' "$TMPD/alerts.log" 2>/dev/null && echo yes || echo no)"

# ============================================================================
# S4. Multi-tier retention must not leak across tiers.
#     Contract: gen-cron-flags (same-scope pattern overlap) -- but the real
#     question is behavioural: does an hourly prune ever eat a daily snapshot?
# ============================================================================
scenario "S4 tiers prune independently, no cross-tier damage" \
         "contract: gen-cron-flags (pattern isolation)"

T4="$ROOT/s4"
mk "$T4"
for i in 1 2 3 4 5; do zfs snapshot "$T4@automated_hourly_$i"; done
for i in 1 2 3;       do zfs snapshot "$T4@automated_daily_$i";  done
for i in 1 2;         do zfs snapshot "$T4@automated_weekly_$i"; done
check "10 snapshots seeded across three tiers" "10" "$(count_of "$T4")"

"$DELSNAPS" "$T4" automated_hourly_ -H2 >/dev/null 2>&1
check "hourly prune kept exactly 2 hourly" "2" \
      "$(zfs list -H -o name -t snapshot -d1 "$T4" | grep -c 'automated_hourly_')"
check "hourly prune did not touch daily" "3" \
      "$(zfs list -H -o name -t snapshot -d1 "$T4" | grep -c 'automated_daily_')"
check "hourly prune did not touch weekly" "2" \
      "$(zfs list -H -o name -t snapshot -d1 "$T4" | grep -c 'automated_weekly_')"

# The trap this guards: "automated_" is a PREFIX of all three tier patterns.
"$DELSNAPS" -n "$T4" automated_ -H1 > "$TMPD/s4dry.log" 2>&1
check "a too-broad pattern would hit ALL tiers (dry-run proves the hazard)" "6" \
      "$(grep -c 'Would delete' "$TMPD/s4dry.log")"

# ============================================================================
# S5. Disaster recovery: can a backup actually be restored?
#     No contract -- but this is the only question that ultimately matters, and
#     nothing in this repo has ever asserted it end to end.
# ============================================================================
scenario "S5 restore a destroyed source from its backup" \
         "the question the whole toolkit exists to answer"

S5="$ROOT/s5src"
mk "$S5"
zfs snapshot "$S5@automated_hourly_1"
ORIG_GUID="$(guid_of "$S5@automated_hourly_1")"
"$SNAPSEND" -m automated_hourly_ -e "$S5" "$ROOT/s5bk" >/dev/null 2>&1
check "backup taken" "yes" "$(exists "$ROOT/s5bk/$S5")"

BK_SNAP="$(zfs list -H -o name -t snapshot -d1 "$ROOT/s5bk/$S5" | head -1)"
zfs destroy -R "$S5"
check "source destroyed (simulated disaster)" "no" "$(exists "$S5")"

# Restore: send the backup back to where the source used to be.
zfs send "$BK_SNAP" 2>/dev/null | zfs recv -o canmount=noauto "$S5" 2>/dev/null
check "restore completed" "yes" "$(exists "$S5")"
check "restored snapshot has the ORIGINAL guid (bit-identical stream)" \
      "$ORIG_GUID" "$(guid_of "$S5@automated_hourly_1")"

# ============================================================================
# S6. Bookmark fallback: the source snapshot is pruned before the target
#     catches up. Without a bookmark this is a full resend; with one it stays
#     incremental. Exercised here as a real sequence, not a unit assertion.
# ============================================================================
scenario "S6 incremental survives the common snapshot being pruned" \
         "bookmark-backed fallback, end to end"

S6="$ROOT/s6src"
mk "$S6"
"$SNAPSEND" -m auto_ "$S6" "$ROOT/s6bk" >/dev/null 2>&1
check "first send landed" "1" "$(count_of "$ROOT/s6bk/$S6")"
check "a bookmark was recorded on the source" "1" \
      "$(zfs list -H -t bookmark -o name -d1 "$S6" 2>/dev/null | wc -l)"

FIRST_SNAP="$(zfs list -H -o name -t snapshot -d1 "$S6" | head -1)"
sleep 1
"$SNAPSEND" -m auto_ "$S6" "$ROOT/s6bk" >/dev/null 2>&1
# Destroy the common base on the SOURCE only -- the bookmark must carry it.
zfs destroy "$FIRST_SNAP" 2>/dev/null
check "common base pruned from the source" "1" "$(count_of "$S6")"

sleep 1
"$SNAPSEND" -m auto_ "$S6" "$ROOT/s6bk" >/dev/null 2>&1
check "the next send still succeeds" "0" "$?"
check "the target holds all three snapshots (incremental, not reseeded)" "3" \
      "$(count_of "$ROOT/s6bk/$S6")"

# ============================================================================
# S8. The first copy of a MIRROR starts at the newest eligible snapshot
#     (#46/#47, 2026-11-27). From 2026-11-07 it sent the OLDEST in full -- the
#     snapshot retention destroys next; a days-long full send of it on pve0
#     wedged the source's pvesr and failed our own prune ("dataset is busy").
#     The history on the medium starts at the first copy and grows forward.
# ============================================================================
scenario "S8 the first copy of a mirror starts at the newest eligible snapshot"          "passive pickup -e -M -E: newest eligible in full, then -I forward"

S8="$ROOT/s8src"
mk "$S8"
# in creation order, every snapshot the target holds -- nothing filtered out
s8_list() { zfs list -H -o name -t snapshot -s createtxg -d1 "$ROOT/s8rep/$S8" 2>/dev/null | sed 's/.*@//' | xargs; }
for _s in automated_daily_1 automated_daily_2 __replicate_100-0_1__ manual_x automated_daily_3 __replicate_100-0_2__; do
    zfs snapshot "$S8@$_s"
done
"$SNAPGET" -v 1 -e -M -E __replicate_ -E vzdump "$S8" "$ROOT/s8rep" >"$TMPD/s8.log" 2>&1
check "the first mirror copy succeeds" "0" "$?"
# REV-20261107-191: the WHOLE target inventory, unfiltered. The earlier check removed
# __replicate_ from the target before comparing, so it passed while -I carried the
# excluded snapshot inside the interval. manual_x is a family NOT excluded: -I carried
# it, and the stepwise send must too.
check "...and holds only the newest eligible snapshot, not the older history (whole target list)" \
      "automated_daily_3" \
      "$(s8_list)"
_g8=0
for _s in automated_daily_3; do
    [ "$(guid_of "$S8@$_s")" = "$(guid_of "$ROOT/s8rep/$S8@$_s")" ] || _g8=$((_g8 + 1))
done
check "...each with the source's GUID" "0" "$_g8"
for _s in __replicate_100-0_3__ vzdump-x automated_daily_4 __replicate_100-0_4__ automated_daily_5; do
    zfs snapshot "$S8@$_s"
done
"$SNAPGET" -v 1 -e -M -E __replicate_ -E vzdump "$S8" "$ROOT/s8rep" >>"$TMPD/s8.log" 2>&1
check "the next run succeeds" "0" "$?"
check "...continues incrementally, again without the excluded families inside the interval (whole target list)" \
      "automated_daily_3 automated_daily_4 automated_daily_5" \
      "$(s8_list)"
# Control: no excluded snapshot inside the interval -> the single -I stream stays.
zfs snapshot "$S8@automated_daily_6"; zfs snapshot "$S8@automated_daily_7"
"$SNAPGET" -v 1 -e -M -E __replicate_ "$S8" "$ROOT/s8rep" >>"$TMPD/s8.log" 2>&1
check "with nothing excluded inside the interval the run succeeds and carries both" "0:automated_daily_6 automated_daily_7" \
      "$?:$(s8_list | xargs -n1 | tail -2 | xargs)"
check "...and it took the ordinary -I path (one step message per run that needed steps: 1, the second)" "1" \
      "$(grep -c 'excluded snapshot(s) lie between' "$TMPD/s8.log")"

# ============================================================================
# S9. The push engine, same contract (REV-20261107-191): snapsend -e -E sends no
#     excluded snapshot that lies between the common one and the newest.
# ============================================================================
scenario "S9 snapsend -e -E carries no excluded snapshot inside the interval" "push: stepwise -i past -E, -I otherwise"
S9="$ROOT/s9src"
mk "$S9"
s9_list() { zfs list -H -o name -t snapshot -s createtxg -d1 "$ROOT/s9bk/$S9" 2>/dev/null | sed 's/.*@//' | xargs; }
zfs snapshot "$S9@auto_1"
"$SNAPSEND" -e -E __replicate_ "$S9" "$ROOT/s9bk" >"$TMPD/s9.log" 2>&1
check "the first push succeeds" "0" "$?"
for _s in __replicate_1 auto_2 __replicate_2 auto_3; do zfs snapshot "$S9@$_s"; done
"$SNAPSEND" -e -E __replicate_ "$S9" "$ROOT/s9bk" >>"$TMPD/s9.log" 2>&1
check "the incremental push succeeds and the target holds no excluded snapshot (whole list)" "0:auto_1 auto_2 auto_3" "$?:$(s9_list)"

# ============================================================================
# S10. -E under recursion (REV-20261107-191, round 3). -r is ONE -R stream from
#      the root: every step endpoint must be a ROOT snapshot, and an excluded
#      snapshot that only a CHILD has (pvesr's __replicate_ lives on the zvols)
#      must not ride a -I. -R (flat) is one job per dataset, each with its own
#      endpoints. The whole target list of root AND child is checked.
# ============================================================================
scenario "S10 -E under -r and -R: root endpoints only, child exclusions count" "snapget -e -r / -e -R -E, layout from the round-3 verdict"
S10="$ROOT/s10src"
mk "$S10"; mk "$S10/ch"
tl() { zfs list -H -o name -t snapshot -s createtxg -d1 "$1" 2>/dev/null | sed 's/.*@//' | xargs; }
zfs snapshot -r "$S10@a"
"$SNAPGET" -v 1 -e -r -E skip "$S10" "$ROOT/s10r" >"$TMPD/s10.log" 2>&1
_r1=$?
"$SNAPGET" -v 1 -e -R -E skip "$S10" "$ROOT/s10f" >>"$TMPD/s10.log" 2>&1
check "the first copies (-r and -R) succeed" "0:0" "$_r1:$?"
# the verdict's layout (child-only @b, @skip on both) plus a clean step (child-only
# @d between @c and @e) and a CHILD-ONLY excluded snapshot (@skip_ch)
zfs snapshot "$S10/ch@b"; zfs snapshot -r "$S10@skip"; zfs snapshot -r "$S10@c"
zfs snapshot "$S10/ch@d"; zfs snapshot -r "$S10@e"
zfs snapshot "$S10/ch@skip_ch"; zfs snapshot -r "$S10@f"
"$SNAPGET" -v 1 -e -r -E skip "$S10" "$ROOT/s10r" >>"$TMPD/s10.log" 2>&1
check "-r: the run succeeds (no endpoint taken from a child-only name)" "0" "$?"
check "-r: root target holds the root's eligible snapshots, nothing excluded" "a c e f" "$(tl "$ROOT/s10r/$S10")"
check "-r: child target -- @d rides the clean -I step, no @skip/@skip_ch; @b sits in a step over @skip, so -i cannot carry it" \
      "a c d e f" "$(tl "$ROOT/s10r/$S10/ch")"
# only a child has an excluded snapshot inside the interval: the root's own list
# shows nothing excluded, and a single -I -R would carry it
zfs snapshot "$S10/ch@skip_only_child"; zfs snapshot -r "$S10@g"
"$SNAPGET" -v 1 -e -r -E skip "$S10" "$ROOT/s10r" >>"$TMPD/s10.log" 2>&1
check "-r: a child-only excluded snapshot does not reach the target" "0:a c d e f g" "$?:$(tl "$ROOT/s10r/$S10/ch")"
"$SNAPGET" -v 1 -e -R -E skip "$S10" "$ROOT/s10f" >>"$TMPD/s10.log" 2>&1
check "-R: the run succeeds" "0" "$?"
check "-R: each dataset steps through its OWN snapshots (root)" "a c e f g" "$(tl "$ROOT/s10f/$S10")"
check "-R: each dataset steps through its OWN snapshots (child keeps @b)" "a b c d e f g" "$(tl "$ROOT/s10f/$S10/ch")"

# ============================================================================
# S11. The push engine under -r, same contract.
# ============================================================================
scenario "S11 snapsend -e -r -E: a child-only excluded snapshot stays off the target" "push -r: root endpoints, child exclusions count"
S11="$ROOT/s11src"
mk "$S11"; mk "$S11/ch"
zfs snapshot -r "$S11@a"
"$SNAPSEND" -e -r -E skip "$S11" "$ROOT/s11bk" >"$TMPD/s11.log" 2>&1
check "the first push succeeds" "0" "$?"
zfs snapshot "$S11/ch@skip_x"; zfs snapshot "$S11/ch@m"; zfs snapshot -r "$S11@b"
"$SNAPSEND" -e -r -E skip "$S11" "$ROOT/s11bk" >>"$TMPD/s11.log" 2>&1
check "the incremental push succeeds; root a b, child a b (no @skip_x)" "0:a b:a b" \
      "$?:$(tl "$ROOT/s11bk/$S11"):$(tl "$ROOT/s11bk/$S11/ch")"

# ============================================================================
# S12. -E on the FIRST copy when it is one -R stream (REV-20261107-191, round 4):
#      atomic -r and -H. `zfs send -R root@x` carries every snapshot before @x,
#      descendants included; the first stream must start below the oldest
#      excluded snapshot, or the run refuses before any transfer.
# ============================================================================
scenario "S12 -E on a first -R stream (-r, -H): no excluded snapshot, or no send" "first copy: snapget/snapsend -e -r -E, snapget -e -H -E, refusal"
S12="$ROOT/s12src"
mk "$S12"; mk "$S12/ch"
zfs snapshot -r "$S12@a"; zfs snapshot "$S12/ch@skip_x"; zfs snapshot -r "$S12@b"
"$SNAPGET" -v 1 -e -r -E skip "$S12" "$ROOT/s12r" >"$TMPD/s12.log" 2>&1
check "pull -r: the first copy succeeds; root a b, child a b (no @skip_x) -- whole lists" "0:a b:a b" \
      "$?:$(tl "$ROOT/s12r/$S12"):$(tl "$ROOT/s12r/$S12/ch")"
"$SNAPSEND" -e -r -E skip "$S12" "$ROOT/s12p" >>"$TMPD/s12.log" 2>&1
check "push -r: the first copy succeeds; root a b, child a b (no @skip_x) -- whole lists" "0:a b:a b" \
      "$?:$(tl "$ROOT/s12p/$S12"):$(tl "$ROOT/s12p/$S12/ch")"
# -H on a single dataset: its -R stream carries the root's own excluded history
S12H="$ROOT/s12h"
mk "$S12H"
zfs snapshot "$S12H@a"; zfs snapshot "$S12H@skip_h"; zfs snapshot "$S12H@b"
"$SNAPGET" -v 1 -e -H -E skip "$S12H" "$ROOT/s12hr" >>"$TMPD/s12.log" 2>&1
check "pull -H: the first copy succeeds and holds a b, no @skip_h (whole list)" "0:a b" \
      "$?:$(tl "$ROOT/s12hr/$S12H")"
# -H on a root WITH a child (round 5): the first stream is -R, so the steps after
# the safe base must be -R too -- the child has to reach @b, same GUID as its source
S12C="$ROOT/s12c"
mk "$S12C"; mk "$S12C/ch"
zfs snapshot -r "$S12C@a"; zfs snapshot "$S12C@skip_root"; zfs snapshot -r "$S12C@b"
"$SNAPGET" -v 1 -e -H -E skip "$S12C" "$ROOT/s12cg" >>"$TMPD/s12.log" 2>&1
check "pull -H, root with a child: root a b, child a b, no @skip_root -- whole lists" "0:a b:a b" \
      "$?:$(tl "$ROOT/s12cg/$S12C"):$(tl "$ROOT/s12cg/$S12C/ch")"
check "...the child's @b is the source's (GUID)" "$(guid_of "$S12C/ch@b")" "$(guid_of "$ROOT/s12cg/$S12C/ch@b")"
"$SNAPSEND" -e -H -E skip "$S12C" "$ROOT/s12cs" >>"$TMPD/s12.log" 2>&1
check "push -H, root with a child: root a b, child a b, no @skip_root -- whole lists" "0:a b:a b" \
      "$?:$(tl "$ROOT/s12cs/$S12C"):$(tl "$ROOT/s12cs/$S12C/ch")"
check "...the child's @b is the source's (GUID)" "$(guid_of "$S12C/ch@b")" "$(guid_of "$ROOT/s12cs/$S12C/ch@b")"
# an excluded snapshot older than every eligible root snapshot: no safe stream
S12X="$ROOT/s12x"
mk "$S12X"; mk "$S12X/ch"
zfs snapshot "$S12X/ch@skip_0"; zfs snapshot -r "$S12X@a"
"$SNAPGET" -v 1 -e -r -E skip "$S12X" "$ROOT/s12xr" >>"$TMPD/s12.log" 2>&1
_r12=$?
check "pull -r, no safe base: the run fails, and no @skip_0 reached any target" "1:0" \
      "$([ $_r12 -ne 0 ] && echo 1 || echo 0):$(zfs list -H -o name -t snapshot -r "$ROOT/s12xr" 2>/dev/null | grep -c '@skip_0')"
check "...and says why (the -R stream line in the log)" "1" \
      "$([ "$(grep -c 'the first copy is one -R stream' "$TMPD/s12.log")" -ge 1 ] && echo 1 || echo 0)"

# ============================================================================
# S13. An ACTIVE replica continues from its BOOKMARK when its own snapshot is
#      gone from the source (owner 2026-11-07). On a pvesr TARGET, pvesr's
#      `zfs recv -F` of its -R stream destroys every snapshot the guest's node
#      does not have -- the replica's own one included -- and leaves bookmarks
#      alone (measured that day on SITE-C with real pvesr, PVE 7.4). The
#      replica line is `snapget.sh -m <prefix>` (gen-cron, keep set: no -M).
# ============================================================================
scenario "S13 active replica: next copy from the bookmark when its snapshot was destroyed on the source" "snapget -m: find_bookmark_base, -i #bookmark"
S13="$ROOT/s13src"
mk "$S13"
"$SNAPGET" -v 1 -m rep_ "$S13" "$ROOT/s13med" >"$TMPD/s13.log" 2>&1
check "month 1: the first copy succeeds and a bookmark is left on the source" "0:1" \
      "$?:$(zfs list -H -t bookmark -o name -d1 "$S13" 2>/dev/null | grep -c '#tgt-')"
# what pvesr's receive does to the replica's snapshot: gone; a newer foreign one appears
for _s in $(zfs list -H -t snapshot -o name -d1 "$S13" | grep '@rep_'); do zfs destroy "$_s"; done
zfs snapshot "$S13@__replicate_100-0_1__"
sleep 1
"$SNAPGET" -v 1 -m rep_ "$S13" "$ROOT/s13med" >>"$TMPD/s13.log" 2>&1
_r13=$?
_new13="$(zfs list -H -t snapshot -o name -s createtxg -d1 "$S13" | grep '@rep_' | tail -1)"
check "month 2: with no common snapshot the copy succeeds from the bookmark; the medium holds 2 of its own" "0:2" \
      "$_r13:$(zfs list -H -t snapshot -o name -d1 "$ROOT/s13med/$S13" | grep -c '@rep_')"
check "...its newest is the source's (GUID)" "$(guid_of "$_new13")" "$(guid_of "$ROOT/s13med/$S13@${_new13#*@}")"
check "...it took the bookmark path (log line)" "1" \
      "$([ "$(grep -c 'a bookmark still anchors an incremental' "$TMPD/s13.log")" -ge 1 ] && echo 1 || echo 0)"
# control: the bookmark is what carries it -- without it, the run refuses
for _s in $(zfs list -H -t snapshot -o name -d1 "$S13" | grep '@rep_'); do zfs destroy "$_s"; done
for _b in $(zfs list -H -t bookmark -o name -d1 "$S13"); do zfs destroy "$_b"; done
sleep 1
"$SNAPGET" -v 1 -m rep_ "$S13" "$ROOT/s13med" >>"$TMPD/s13.log" 2>&1
check "control: without the bookmark the same run fails and the medium keeps its 2" "1:2" \
      "$([ $? -ne 0 ] && echo 1 || echo 0):$(zfs list -H -t snapshot -o name -d1 "$ROOT/s13med/$S13" | grep -c '@rep_')"

# ============================================================================
# S14. -e -R over a subtree with NO snapshot at all (owner 2026-11-07, SITE-C
#      usb1: rpool/data held one container without snapshots and the whole
#      replica ended rc=1). Nothing to copy is not a failure; snapshots that
#      exist but none of them adoptable (all excluded) still were.
#      #179 (owner 2026-12-07, REV-20261207-B05): only -E families on the source is
#      "nothing to copy YET" for the pull too (a vacuum replica before the first
#      daily) -- rc 0, one line. A snapshot that is neither the -m family nor
#      excluded (a wrong prefix) still refuses. B07 (owner "Objąć", same day): the
#      push (snapsend) follows the same rule.
# ============================================================================
scenario "S14 -e -R: an empty subtree or only excluded families is nothing to copy (rc 0); a wrong prefix still refuses" "pull and push: ADOPT_EMPTY vs the all-scaffolding guard"
S14="$ROOT/s14src"
mk "$S14"; mk "$S14/ch"
"$SNAPGET" -e -M -R -E __replicate_ "$S14" "$ROOT/s14med" >"$TMPD/s14.log" 2>&1
check "pull: root and child without snapshots -> rc 0, says nothing to copy" "0:1" \
      "$?:$(grep -c 'nothing to copy (-e -R); not a failure' "$TMPD/s14.log")"
"$SNAPSEND" -e -R -E __replicate_ "$S14" "$ROOT/s14bk" >>"$TMPD/s14.log" 2>&1
check "push: the same subtree -> rc 0" "0" "$?"
zfs snapshot "$S14/ch@__replicate_100-0_1__"
"$SNAPGET" -e -M -R -E __replicate_ "$S14" "$ROOT/s14med" >>"$TMPD/s14.log" 2>&1
check "pull: only an excluded snapshot in the subtree -> rc 0, says nothing to copy yet, no NOT COPIED (#179)" "0:1:0" \
      "$?:$(grep -c 'Nothing to copy yet under the requested root(s) -- only snapshots of skipped families (-E) there; not a failure' "$TMPD/s14.log"):$(grep -c 'NOT COPIED' "$TMPD/s14.log")"
"$SNAPSEND" -e -R -E __replicate_ "$S14" "$ROOT/s14bk" >"$TMPD/s14p.log" 2>&1
check "push: the same -> rc 0, says nothing to copy yet, no NOT COPIED (#179, B07)" "0:1:0" \
      "$?:$(grep -c 'Nothing to copy yet under the requested root(s) -- only snapshots of skipped families (-E) there; not a failure' "$TMPD/s14p.log"):$(grep -c 'NOT COPIED' "$TMPD/s14p.log")"
# A wrong prefix next to the excluded-only child: the root holds a snapshot that is
# neither the -m family nor -E. The run must still refuse (the sum of empty and
# excluded-only members is below the skipped ones).
zfs snapshot "$S14@other_1"
"$SNAPGET" -e -m keep_ -R -E __replicate_ "$S14" "$ROOT/s14med" >>"$TMPD/s14.log" 2>&1
check "pull -m: a wrong-prefix snapshot beside an excluded-only child -> still refused" "1" "$([ $? -ne 0 ] && echo 1 || echo 0)"
"$SNAPSEND" -e -m keep_ -R -E __replicate_ "$S14" "$ROOT/s14bk" >>"$TMPD/s14p.log" 2>&1
check "push -m: the same wrong prefix -> still refused" "1" "$([ $? -ne 0 ] && echo 1 || echo 0)"
check "nothing reached either target" "0" \
      "$(zfs list -H -t snapshot -o name -r "$ROOT/s14med" "$ROOT/s14bk" 2>/dev/null | grep -c .)"

# ============================================================================
# S15. A mirror replica from a pvesr TARGET (#61, lab pve9b 2026-11-27): pvesr
#      renames the snapshot it is receiving to @recv-<pid>-N while the replica
#      sends it, and its next forced receive destroys @recv-... . The first copy
#      used to end rc 1 (mirror: base "not on the target under that name") with
#      no bookmark (bookmark by the old name), and every run after that refused
#      ("shares no common snapshot ... full resend needs '-f'"). The copy is slowed
#      with -b so the rename lands DURING the send, as on the lab.
# ============================================================================
scenario "S15 -e -M: the source snapshot renamed during the first copy, then destroyed" "snapget mirror_target + record_send_bookmark + release_held by GUID via release_inflight"
S15="$ROOT/s15src"
zfs create -o mountpoint="$TMPD/s15m" "$S15" 2>/dev/null
dd if=/dev/urandom of="$TMPD/s15m/f" bs=1M count=16 status=none; sync
zfs snapshot "$S15@A"; zfs snapshot "$S15@B"
_g15="$(guid_of "$S15@B")"
"$SNAPGET" -v 1 -e -M -b 1M "$S15" "$ROOT/s15med" >"$TMPD/s15.log" 2>&1 &
_p15=$!
# The rename must land DURING the send, not before it: a fixed sleep raced the
# engine's own setup on a loaded host (pve9b, 2026-11-28: run 1 rc 1 twice, the
# same tree 82/0 on pve9).
# "Starting transfer" plus a second was still before `zfs send` had opened @B on a slow
# host (pve9, 2026-12-01: 4 runs of 5; measured: 2.4 s). The target has a resume token
# once the stream's first record has arrived, so the send holds @B open by then (the
# target dataset itself is made by the engine, seconds earlier).
for _i in $(seq 1 300); do
    case "$(zfs get -H -o value receive_resume_token "$ROOT/s15med/$S15" 2>/dev/null)" in ''|-) ;; *) break ;; esac
    sleep 0.1
done
zfs rename "$S15@B" "$S15@recv-4242-1"
wait "$_p15"; _r15=$?
check "run 1: the copy succeeds though @B became @recv-4242-1 during it" "0" "$_r15"
check "...a bookmark on the source carries the sent GUID" "1" \
      "$(zfs list -H -t bookmark -o guid -d1 "$S15" 2>/dev/null | grep -cxF "$_g15")"
check "...no in-flight hold is left on the renamed snapshot" "0" \
      "$(zfs holds -H "$S15@recv-4242-1" 2>/dev/null | grep -c zfssnapall)"
zfs destroy "$S15@recv-4242-1"          # pvesr's forced receive
dd if=/dev/urandom of="$TMPD/s15m/g" bs=1M count=1 status=none; sync
zfs snapshot "$S15@C"
"$SNAPGET" -v 1 -e -M "$S15" "$ROOT/s15med" >>"$TMPD/s15.log" 2>&1
check "run 2: with no common snapshot the copy goes on from the bookmark; the medium mirrors @C only" "0:C" \
      "$?:$(snaps_of "$ROOT/s15med/$S15")"

# ============================================================================
# S16. An interrupted copy whose held snapshot is renamed (REV-20261128-B01 F2):
#      the run dies mid-send (SIGKILL: no trap runs), its hold and in-flight
#      record stay, pvesr renames the held @B to @recv-..., and the resume
#      state is then dropped (`zfs receive -A`). Before: the next run released
#      by the old name, read "@B does not exist" as "hold gone", dropped the
#      record -- and the renamed snapshot stayed held for good (pvesr: "dataset
#      is busy"). Now the record carries the GUID and the hold is found by it.
# ============================================================================
scenario "S16 interrupted copy, held snapshot renamed, resume state dropped" "release_stale_inflight + release_inflight by the recorded GUID"
S16="$ROOT/s16src"
zfs create -o mountpoint="$TMPD/s16m" "$S16" 2>/dev/null
dd if=/dev/urandom of="$TMPD/s16m/f" bs=1M count=24 status=none; sync
zfs snapshot "$S16@B"
setsid "$SNAPGET" -v 1 -e -b 1M "$S16" "$ROOT/s16dst" >"$TMPD/s16.log" 2>&1 &
_p16=$!
sleep 5
kill -KILL -- "-$_p16" 2>/dev/null; wait "$_p16" 2>/dev/null
# The group's children (zfs send/recv) can outlive the kill for a moment on a loaded host and
# still hold the engine's flock: run 2 then exits 75 ("already running"), as measured on pve9
# 2026-11-28 with test/remote on the same host. Wait until the group is gone (30 s at most).
for _i in $(seq 1 60); do kill -0 -- "-$_p16" 2>/dev/null || break; sleep 0.5; done
check "precondition: the killed run left its hold on @B" "1" \
      "$(zfs holds -H "$S16@B" 2>/dev/null | grep -c zfssnapall)"
zfs rename "$S16@B" "$S16@recv-5252-1"
zfs receive -A "$ROOT/s16dst/$S16" 2>/dev/null || zfs receive -A "$ROOT/s16dst" 2>/dev/null
zfs snapshot "$S16@C"
"$SNAPGET" -v 1 -e "$S16" "$ROOT/s16dst" >>"$TMPD/s16.log" 2>&1
_r16=$?
check "run 2: the copy goes through" "0" "$_r16"
# B38 F5: 4 failures in 30 runs on 192.168.28.92 since 2026-12-08 (rc 1, hold kept) left no
# trace: the engine's log is in $TMPD, which goes. On a failure the evidence is printed here.
if [ "$_r16" -ne 0 ]; then
    echo "       S16 evidence: run-2 rc $_r16; engine log (last 25 lines):"
    tail -25 "$TMPD/s16.log" 2>&1 | sed 's/^/         | /'
    echo "       resume tokens: $(zfs get -H -r -o name,value receive_resume_token "$ROOT/s16dst" 2>&1 | grep -v '	-$' | tr '\n' ';')"
    echo "       holds: $(zfs holds -H -r "$S16" 2>&1 | tr '\t\n' ' ;')"
    echo "       left processes: $(pgrep -af 'zfs (send|recv|receive)' 2>/dev/null | tr '\n' ';')"
fi
check "...the hold left on the renamed snapshot is released (found by its GUID)" "0" \
      "$(zfs holds -H "$S16@recv-5252-1" 2>/dev/null | grep -c zfssnapall)"
zfs destroy "$S16@recv-5252-1" 2>/dev/null
check "...and pvesr can destroy it now" "0" \
      "$(zfs list -H -o name -t snapshot "$S16@recv-5252-1" >/dev/null 2>&1 && echo 1 || echo 0)"

# ============================================================================
# S17. A member left with snapshots of skipped families only (#50, 2026-11-30):
#      the run copied the rest and ended rc 0 without a word. Both engines name
#      it at the end (zfs-job.sh makes that a WARNING); rc stays 0.
# ============================================================================
scenario "S17 -e -R -E: a member holding only skipped families is named, rc 0" "pull and push: NOT COPIED"
S17="$ROOT/s17src"
mk "$S17"; for c in a b pve empty out; do mk "$S17/$c"; done
zfs snapshot "$S17/a@daily_1"; zfs snapshot "$S17/a@hourly_1"
zfs snapshot "$S17/b@daily_1"; zfs snapshot "$S17/b@hourly_1"
zfs snapshot "$S17/pve@__replicate_100-0_1__"; zfs snapshot "$S17/pve@vzdump"
zfs snapshot "$S17/out@hourly_1"
s17() {   # -> "pull rc|datasets named|push rc|datasets named"
    local r o=""
    "$SNAPGET" -e -R -E hourly_ -X '/out$' "$S17" "$ROOT/s17get" >"$TMPD/s17.g" 2>&1; r=$?
    o="$r|$(sed -n "s#^NOT COPIED: $S17/\([a-z]*\) -- .*#\1#p" "$TMPD/s17.g" | paste -sd' ' -)"
    "$SNAPSEND" -e -R -E hourly_ -X '/out$' "$S17" "$ROOT/s17put" >"$TMPD/s17.p" 2>&1; r=$?
    echo "$o|$r|$(sed -n "s#^NOT COPIED: $S17/\([a-z]*\) -- .*#\1#p" "$TMPD/s17.p" | paste -sd' ' -)"
}
check "every member has a kept snapshot, or none, or only Proxmox's own, or is excluded: nothing named" "0||0|" "$(s17)"
zfs destroy "$S17/b@daily_1"; zfs snapshot "$S17/b@hourly_2"; zfs snapshot "$S17/a@daily_2"
check "b is left with hourly_ only: named once by pull and push, rc 0" "0|b|0|b" "$(s17)"
check "...and a went on" "daily_1 daily_2|daily_1 daily_2" "$(snaps_of "$ROOT/s17get/$S17/a" | paste -sd' ' -)|$(snaps_of "$ROOT/s17put/$S17/a" | paste -sd' ' -)"
zfs create -o canmount=noauto "$ROOT/s17get/$S17/z" 2>/dev/null; zfs snapshot "$ROOT/s17get/$S17/z@foreign"
mk "$S17/z"; zfs snapshot "$S17/z@daily_1"
"$SNAPGET" -e -R -E hourly_ -X '/out$' "$S17" "$ROOT/s17get" >"$TMPD/s17.f" 2>&1; _r17=$?
check "another member fails: rc 1, and the alert's lines are the failure's, not this" "1|0" "$_r17|$(grep -c '^NOT COPIED' "$TMPD/s17.f")"
zfs destroy -r "$S17/z"; zfs destroy -r "$ROOT/s17get/$S17/z"
zfs snapshot "$S17/b@daily_3"
check "b has a kept snapshot again: silent" "0||0|" "$(s17)"
# -m (owner 2026-12-01): the same silence, for a member with none of the tier's family.
s17m() {   # <family> -> "pull rc|dataset:reason|push rc|dataset:reason"
    local r o=""
    "$SNAPGET" -e -R -m "$1" -X '/out$' "$S17" "$ROOT/s17mget" >"$TMPD/s17.g" 2>&1; r=$?
    o="$r|$(sed -n "s#^NOT COPIED: $S17/\([a-z]*\) -- it holds #\1:#p" "$TMPD/s17.g" | paste -sd' ' -)"
    "$SNAPSEND" -e -R -m "$1" -X '/out$' "$S17" "$ROOT/s17mput" >"$TMPD/s17.p" 2>&1; r=$?
    echo "$o|$r|$(sed -n "s#^NOT COPIED: $S17/\([a-z]*\) -- it holds #\1:#p" "$TMPD/s17.p" | paste -sd' ' -)"
}
check "-m: every member has the family, or none at all, or only Proxmox's own, or is excluded: nothing named" "0||0|" "$(s17m daily_)"
zfs snapshot "$S17/a@weekly_1"
check "-m: b has none of the family: named once by pull and push with the family, rc 0" \
      "0|b:no snapshot of the family 'weekly_'|0|b:no snapshot of the family 'weekly_'" "$(s17m weekly_)"
check "...and a was copied" "1|1" \
      "$(snaps_of "$ROOT/s17mget/$S17/a" | grep -c weekly_1)|$(snaps_of "$ROOT/s17mput/$S17/a" | grep -c weekly_1)"
check "-m: nobody has the family: refused as before, nothing named" "1|0" \
      "$("$SNAPGET" -e -R -m yearly_ "$S17" "$ROOT/s17mget" >"$TMPD/s17.f" 2>&1; echo $?)|$(grep -c '^NOT COPIED' "$TMPD/s17.f")"
# The children note: a WARNING by hand, a note under zfs-job.sh (which exports its label).
check "parent without -r/-R: by hand a WARNING, in a job a note" "1 0|0 1" \
      "$(s17w() { grep -c "WARNING: $S17 has .*neither -r nor -R" "$1"; }; s17n() { grep -c "Note: $S17 has .*neither -r nor -R" "$1"; }
         "$SNAPSEND" -n -m x_ "$S17" "$ROOT/s17w" >"$TMPD/s17.f" 2>&1; ZFS_JOB_LABEL=lbl "$SNAPSEND" -n -m x_ "$S17" "$ROOT/s17w" >"$TMPD/s17.p" 2>&1
         echo "$(s17w "$TMPD/s17.f") $(s17n "$TMPD/s17.f")|$(s17w "$TMPD/s17.p") $(s17n "$TMPD/s17.p")")"

# ============================================================================
# S7. Hygiene after everything: no held snapshots, no leftover state.
#     Contract: hold-tag.
# ============================================================================
# B17 (#204, owner 2026-12-08): --first-copy=second-oldest -- the first copy starts
# at the second-oldest snapshot when it is a weekly/monthly/yearly one; a second pass
# of the SAME run carries the rest with -I (#D11, owner 2026-12-12: "dwa przebiegi jeden
# po drugim" -- before, the medium held only the second-oldest until the next run while
# the replica's status said OK); the oldest never reaches the target. A daily
# second-oldest keeps the newest-first rule (S8).
# ============================================================================
scenario "S8b a replica with full history starts at the second-oldest snapshot" "passive pickup -e -M --first-copy=second-oldest"

S8B="$ROOT/s8bsrc"
mk "$S8B"
s8b_list() { zfs list -H -o name -t snapshot -s createtxg -d1 "$ROOT/s8brep/$1" 2>/dev/null | sed 's/.*@//' | xargs; }
for _s in automated_monthly_1 automated_weekly_1 automated_daily_1 automated_daily_2; do zfs snapshot "$S8B@$_s"; done
"$SNAPGET" -v 1 -e -M --first-copy=second-oldest -E __replicate_ "$S8B" "$ROOT/s8brep" >"$TMPD/s8b.log" 2>&1
check "#D11 one run: the first copy starts at the second-oldest (a weekly) and its second pass carries the rest; the oldest never arrives" \
      "0:automated_weekly_1 automated_daily_1 automated_daily_2:1" \
      "$?:$(s8b_list "$S8B"):$(grep -c 'second pass: the rest with -I up to the newest' "$TMPD/s8b.log")"
"$SNAPGET" -v 1 -e -M --first-copy=second-oldest -E __replicate_ "$S8B" "$ROOT/s8brep" >>"$TMPD/s8b.log" 2>&1
check "...the next run has nothing left to carry and makes no second pass" "0:automated_weekly_1 automated_daily_1 automated_daily_2:1" \
      "$?:$(s8b_list "$S8B"):$(grep -c 'second pass: the rest with -I up to the newest' "$TMPD/s8b.log")"
# #D11 round 2: -i (newest only) or -f (full resend) with --first-copy=second-oldest would end
# rc 0 without the history it promises -- refused before anything is sent.
"$SNAPGET" -v 1 -e -M -i --first-copy=second-oldest -E __replicate_ "$S8B" "$ROOT/s8bi" >"$TMPD/s8bi.log" 2>&1; _ri=$?
"$SNAPGET" -v 1 -e -M -f --first-copy=second-oldest -E __replicate_ "$S8B" "$ROOT/s8bi" >>"$TMPD/s8bi.log" 2>&1; _rf=$?
check "#D11 r2: -i or -f with --first-copy=second-oldest is refused, nothing received" "1:1:2:0" \
      "$_ri:$_rf:$(grep -c 'it takes neither -i (newest only) nor -f (full resend)' "$TMPD/s8bi.log"):$(zfs list -H -o name -r "$ROOT/s8bi" 2>/dev/null | wc -l)"
# #D11 as on site-B: -R over a parent whose child carries the history (the replica line
# is "-e -M -R --first-copy=second-oldest"). The child ends the run at its newest too.
S8R="$ROOT/s8rsrc"
mk "$S8R"; mk "$S8R/vm"
for _s in automated_monthly_1 automated_weekly_1 automated_daily_1 automated_daily_2; do zfs snapshot "$S8R/vm@$_s"; done
"$SNAPGET" -v 1 -e -M -R --first-copy=second-oldest -E __replicate_ "$S8R" "$ROOT/s8rrep" >"$TMPD/s8r.log" 2>&1
check "#D11 -R: the child's one run ends at its newest; the oldest never arrives" \
      "0:automated_weekly_1 automated_daily_1 automated_daily_2" \
      "$?:$(zfs list -H -o name -t snapshot -s createtxg -d1 "$ROOT/s8rrep/$S8R/vm" 2>/dev/null | sed 's/.*@//' | xargs)"
S8C="$ROOT/s8csrc"
mk "$S8C"
for _s in automated_daily_1 automated_daily_2 automated_daily_3; do zfs snapshot "$S8C@$_s"; done
"$SNAPGET" -v 1 -e -M --first-copy=second-oldest -E __replicate_ "$S8C" "$ROOT/s8brep" >"$TMPD/s8c.log" 2>&1
check "a daily second-oldest keeps the newest-first rule" "0:automated_daily_3:1" \
      "$?:$(s8b_list "$S8C"):$(grep -c 'is not a weekly, monthly or yearly one' "$TMPD/s8c.log")"

# ============================================================================
# B17 (#S1, filed as #191; owner 2026-12-08): a passive pickup without -M (vacuum) whose
# source reuses a snapshot NAME under a new GUID (Proxmox's own weekday rotation). Round 3
# (design e84c70ba, Owner "A: zmiana nazwy"): the old target snapshot is RENAMED to
# prev_<name>_<its own GUID>, never destroyed, and the new one is received. Before, every
# run failed "destination already exists".
# ============================================================================
scenario "S8d a reused snapshot name does not stop a passive pickup" "passive pickup -e (vacuum, no -M)"

S8D="$ROOT/s8dsrc"
mk "$S8D"
zfs snapshot "$S8D@we"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8D" "$ROOT/s8drep" >"$TMPD/s8d.log" 2>&1
zfs snapshot "$S8D@th"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8D" "$ROOT/s8drep" >>"$TMPD/s8d.log" 2>&1
_old8d="$(guid_of "$ROOT/s8drep/$S8D@we")"
zfs destroy "$S8D@we"; zfs snapshot "$S8D@we"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8D" "$ROOT/s8drep" >"$TMPD/s8d3.log" 2>&1
check "the run after the name came back succeeds" "0" "$?"
check "...the target's @we is the source's new one" "1" \
      "$([ "$(guid_of "$ROOT/s8drep/$S8D@we")" = "$(guid_of "$S8D@we")" ] && echo 1 || echo 0)"
check "r3: ...the old one is kept, renamed prev_we_<its GUID>, the GUID intact" "1" \
      "$([ -n "$_old8d" ] && [ "$(guid_of "$ROOT/s8drep/$S8D@prev_we_$_old8d")" = "$_old8d" ] && echo 1 || echo 0)"
check "...and it says why it renamed the old one" "1" "$(grep -c '#S1: renamed' "$TMPD/s8d3.log")"
check "r3: ...the renamed copy carries a LOCAL zfsbackup:s1-prev=we (the vacuum's proof)" "we:local"       "$(zfs get -H -o value,source zfsbackup:s1-prev "$ROOT/s8drep/$S8D@prev_we_$_old8d" 2>/dev/null | tr '	' ':')"
check "...@th, still on the source, is kept" "1" "$(zfs list -H -o name -t snapshot "$ROOT/s8drep/$S8D@th" 2>/dev/null | grep -c .)"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8D" "$ROOT/s8drep" >"$TMPD/s8d4.log" 2>&1
check "r3: a rerun succeeds and renames nothing more" "0:0" "$?:$(grep -c '#S1' "$TMPD/s8d4.log")"

# Controls (rounds 2 and 3) -- in each, #S1 renames nothing:
# (1) no shared GUID: the target is another dataset's, with its own @we;
S8E="$ROOT/s8esrc"
mk "$S8E"; zfs snapshot "$S8E@we"
zfs create -p -o canmount=noauto "$ROOT/s8erep/$S8E"; zfs snapshot "$ROOT/s8erep/$S8E@we"
_own8e="$(guid_of "$ROOT/s8erep/$S8E@we")"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8E" "$ROOT/s8erep" >"$TMPD/s8e.log" 2>&1
check "r2: no shared GUID -- the target's own @we stays, #S1 says nothing" "1:0" \
      "$([ "$(guid_of "$ROOT/s8erep/$S8E@we")" = "$_own8e" ] && echo 1 || echo 0):$(grep -c '#S1' "$TMPD/s8e.log")"
# (2) -i: a reused name between the shared snapshot and the newest is not in the stream;
S8F="$ROOT/s8fsrc"
mk "$S8F"; zfs snapshot "$S8F@a"; zfs snapshot "$S8F@we"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8F" "$ROOT/s8frep" >/dev/null 2>&1
zfs destroy "$S8F@we"; zfs snapshot "$S8F@we"; zfs snapshot "$S8F@b"
"$SNAPGET" -v 1 -e -i -E __replicate_ "$S8F" "$ROOT/s8frep" >"$TMPD/s8f.log" 2>&1
check "r2: -i, an intermediate reused name is not in the stream -- #S1 renames nothing" "0" "$(grep -c '#S1: renamed' "$TMPD/s8f.log")"
# (3) a Proxmox-reserved name newer than the base: a divergent target, nothing renamed.
S8G="$ROOT/s8gsrc"
mk "$S8G"; zfs snapshot "$S8G@a"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8G" "$ROOT/s8grep" >/dev/null 2>&1
zfs snapshot "$ROOT/s8grep/$S8G@__replicate_100-0_1"
_own8g="$(guid_of "$ROOT/s8grep/$S8G@__replicate_100-0_1")"
zfs snapshot "$S8G@__replicate_100-0_1"; zfs snapshot "$S8G@b"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8G" "$ROOT/s8grep" >"$TMPD/s8g.log" 2>&1
# (The backup landing's zfs recv -F then discards the target's own newer one -- D3, its own
# policy, not #S1; .97, 2026-12-08: it did not keep its GUID, so that is not asserted here.)
check "r2: a reserved name -- #S1 renames nothing" "0" "$(grep -c '#S1: renamed' "$TMPD/s8g.log")"

# Round 3 (the Reviewer's ruling on design e84c70ba): the real-ZFS cases.
# (4) -T auto history: the catch-up picks the single diff, so a reused name between the base
#     and the newest is NOT in the stream -- not renamed, the old copy keeps its name.
S8H="$ROOT/s8hsrc"
mk "$S8H"; zfs snapshot "$S8H@we"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8H" "$ROOT/s8hrep" >/dev/null 2>&1
zfs snapshot "$S8H@th"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8H" "$ROOT/s8hrep" >/dev/null 2>&1
_old8h="$(guid_of "$ROOT/s8hrep/$S8H@we")"
sleep 3; zfs destroy "$S8H@we"; zfs snapshot "$S8H@we"; sleep 1; zfs snapshot "$S8H@fr"
"$SNAPGET" -v 1 -e -T 1 -E __replicate_ "$S8H" "$ROOT/s8hrep" >"$TMPD/s8h.log" 2>&1
check "r3: -T auto chose the single diff (rc 0, catch-up said), nothing renamed, old @we unchanged, @fr received" "0:1:0:1:1" \
      "$?:$(grep -c 'Catch-up (-T' "$TMPD/s8h.log"):$(grep -c '#S1: renamed' "$TMPD/s8h.log"):$([ -n "$_old8h" ] && [ "$(guid_of "$ROOT/s8hrep/$S8H@we")" = "$_old8h" ] && echo 1 || echo 0):$(zfs list -H -o name -t snapshot "$ROOT/s8hrep/$S8H@fr" 2>/dev/null | grep -c .)"
# (5) a LOCAL-only collision: the target's @we was never on the source (the source was built
#     from the target without it). It is renamed like an old copy, and its GUID is intact
#     after the receive.
S8I="$ROOT/s8isrc"; T8I="$ROOT/s8irep/$S8I"
zfs create -p -o canmount=noauto "$T8I"
zfs snapshot "$T8I@a"; zfs snapshot "$T8I@we"; zfs snapshot "$T8I@th"
zfs send "$T8I@a" | zfs recv -u -o canmount=noauto "$S8I"
zfs send -i "$T8I@a" "$T8I@th" | zfs recv -u "$S8I"
_loc8i="$(guid_of "$T8I@we")"
zfs snapshot "$S8I@we"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8I" "$ROOT/s8irep" >"$TMPD/s8i.log" 2>&1
check "r3: a local-only @we older than the base is renamed (rc 0), its GUID intact after the receive, the new @we received" "0:1:1" \
      "$?:$([ -n "$_loc8i" ] && [ "$(guid_of "$T8I@prev_we_$_loc8i")" = "$_loc8i" ] && echo 1 || echo 0):$([ "$(guid_of "$T8I@we")" = "$(guid_of "$S8I@we")" ] && echo 1 || echo 0)"
# (6) the new name is taken: refused, nothing changes (both snapshots keep name and GUID).
S8J="$ROOT/s8jsrc"
mk "$S8J"; zfs snapshot "$S8J@we"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8J" "$ROOT/s8jrep" >/dev/null 2>&1
zfs snapshot "$S8J@th"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8J" "$ROOT/s8jrep" >/dev/null 2>&1
_old8j="$(guid_of "$ROOT/s8jrep/$S8J@we")"
zfs snapshot "$ROOT/s8jrep/$S8J@prev_we_$_old8j"
_blk8j="$(guid_of "$ROOT/s8jrep/$S8J@prev_we_$_old8j")"
zfs destroy "$S8J@we"; zfs snapshot "$S8J@we"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8J" "$ROOT/s8jrep" >"$TMPD/s8j.log" 2>&1
_rc8j=$?
check "r3: the new name is taken -- refused (rc!=0, said), @we and the blocker keep name and GUID" "1:1:1:1" \
      "$([ "$_rc8j" -ne 0 ] && echo 1 || echo 0):$(grep -c '#S1: .*already exists' "$TMPD/s8j.log"):$([ -n "$_old8j" ] && [ "$(guid_of "$ROOT/s8jrep/$S8J@we")" = "$_old8j" ] && echo 1 || echo 0):$([ "$(guid_of "$ROOT/s8jrep/$S8J@prev_we_$_old8j")" = "$_blk8j" ] && echo 1 || echo 0)"
# (7) failure and retry: the receive fails right after the rename (a zfs wrapper refuses one
#     recv). The renamed copy survives the failed transfer; the retry receives the new @we
#     and renames nothing more.
S8K="$ROOT/s8ksrc"
mk "$S8K"; zfs snapshot "$S8K@we"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8K" "$ROOT/s8krep" >/dev/null 2>&1
zfs snapshot "$S8K@th"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8K" "$ROOT/s8krep" >/dev/null 2>&1
_old8k="$(guid_of "$ROOT/s8krep/$S8K@we")"
zfs destroy "$S8K@we"; zfs snapshot "$S8K@we"
_zreal="$(command -v zfs)"
mkdir -p "$TMPD/s8kbin"
printf '#!/bin/bash\nif [ "$1" = recv ] && [ -e "%s" ]; then rm -f "%s"; cat >/dev/null; echo "injected recv failure" >&2; exit 1; fi\nexec "%s" "$@"\n' \
       "$TMPD/s8k.fail" "$TMPD/s8k.fail" "$_zreal" > "$TMPD/s8kbin/zfs"
chmod +x "$TMPD/s8kbin/zfs"; touch "$TMPD/s8k.fail"
PATH="$TMPD/s8kbin:$PATH" "$SNAPGET" -v 1 -e -E __replicate_ "$S8K" "$ROOT/s8krep" >"$TMPD/s8k.log" 2>&1
_rc8k=$?
check "r3: the receive after the rename fails (rc!=0, injected) -- the renamed copy survives, GUID intact" "1:1:1:1" \
      "$([ "$_rc8k" -ne 0 ] && echo 1 || echo 0):$([ -e "$TMPD/s8k.fail" ] && echo 0 || echo 1):$(grep -c '#S1: renamed' "$TMPD/s8k.log"):$([ -n "$_old8k" ] && [ "$(guid_of "$ROOT/s8krep/$S8K@prev_we_$_old8k")" = "$_old8k" ] && echo 1 || echo 0)"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8K" "$ROOT/s8krep" >"$TMPD/s8k2.log" 2>&1
check "r3: ...the retry succeeds, receives the new @we, renames nothing, the renamed copy still there" "0:1:0:1" \
      "$?:$([ "$(guid_of "$ROOT/s8krep/$S8K@we")" = "$(guid_of "$S8K@we")" ] && echo 1 || echo 0):$(grep -c '#S1: renamed' "$TMPD/s8k2.log"):$([ "$(guid_of "$ROOT/s8krep/$S8K@prev_we_$_old8k")" = "$_old8k" ] && echo 1 || echo 0)"
# (8) a reserved name OLDER than the base on the target, which the source then makes under a
#     new GUID: never renamed. In the first run on .97 (2026-12-08) the pickups did not put
#     one on the target, so the target is built by hand, as in (5): the source is made from it
#     without its @__replicate_100-0_1.
S8L="$ROOT/s8lsrc"; T8L="$ROOT/s8lrep/$S8L"
zfs create -p -o canmount=noauto "$T8L"
zfs snapshot "$T8L@a"; zfs snapshot "$T8L@__replicate_100-0_1"; zfs snapshot "$T8L@b"
zfs send "$T8L@a" | zfs recv -u -o canmount=noauto "$S8L"
zfs send -i "$T8L@a" "$T8L@b" | zfs recv -u "$S8L"
_old8l="$(guid_of "$T8L@__replicate_100-0_1")"
zfs snapshot "$S8L@__replicate_100-0_1"; zfs snapshot "$S8L@c"
"$SNAPGET" -v 1 -e "$S8L" "$ROOT/s8lrep" >"$TMPD/s8l.log" 2>&1
# What the landing's receive then does with that name is its own policy, not asserted here.
check "r3: a reserved name older than the base (it was there) -- never renamed, no prev_ copy of it" "1:0:0" \
      "$([ -n "$_old8l" ] && echo 1 || echo 0):$(grep -c '#S1: renamed' "$TMPD/s8l.log"):$(zfs list -H -o name -t snapshot -d 1 "$T8L" 2>/dev/null | grep -c '@prev___replicate_')"
# (10) the same failure and retry on a landing that receives with zfs recv -F: the target
#      also holds a replica's own snapshot newer than the base, which -F discards. The
#      renamed copy is older than the base and outside the stream, so it survives the failed
#      receive and the -F one.
S8N="$ROOT/s8nsrc"
mk "$S8N"; zfs snapshot "$S8N@we"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8N" "$ROOT/s8nrep" >/dev/null 2>&1
zfs snapshot "$S8N@th"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8N" "$ROOT/s8nrep" >/dev/null 2>&1
_old8n="$(guid_of "$ROOT/s8nrep/$S8N@we")"
zfs snapshot "$ROOT/s8nrep/$S8N@replica_x"
zfs destroy "$S8N@we"; zfs snapshot "$S8N@we"
touch "$TMPD/s8k.fail"
PATH="$TMPD/s8kbin:$PATH" "$SNAPGET" -v 1 -e -E __replicate_ "$S8N" "$ROOT/s8nrep" >"$TMPD/s8n.log" 2>&1
_rc8n=$?
"$SNAPGET" -v 2 -e -E __replicate_ "$S8N" "$ROOT/s8nrep" >"$TMPD/s8n2.log" 2>&1
_rc8n2=$?
check "r3: -F landing -- failed receive rc!=0, retry rc 0 and it said -F, the new @we received, the renamed copy intact" "1:0:1:1:1" \
      "$([ "$_rc8n" -ne 0 ] && echo 1 || echo 0):$_rc8n2:$([ "$(grep -c 'zfs recv -F' "$TMPD/s8n2.log")" -gt 0 ] && echo 1 || echo 0):$([ "$(guid_of "$ROOT/s8nrep/$S8N@we")" = "$(guid_of "$S8N@we")" ] && echo 1 || echo 0):$([ -n "$_old8n" ] && [ "$(guid_of "$ROOT/s8nrep/$S8N@prev_we_$_old8n")" = "$_old8n" ] && echo 1 || echo 0)"
# (11) two reused names in one stream, the second one's new name taken: refused before ANY
#      rename -- the first, renamable on its own, keeps its name and GUID too.
S8O="$ROOT/s8osrc"
mk "$S8O"
for _s in mo tu we; do zfs snapshot "$S8O@$_s"; "$SNAPGET" -v 1 -e -E __replicate_ "$S8O" "$ROOT/s8orep" >/dev/null 2>&1; done
_mo8o="$(guid_of "$ROOT/s8orep/$S8O@mo")"; _tu8o="$(guid_of "$ROOT/s8orep/$S8O@tu")"
zfs snapshot "$ROOT/s8orep/$S8O@prev_tu_$_tu8o"
zfs destroy "$S8O@mo"; zfs destroy "$S8O@tu"; zfs snapshot "$S8O@mo"; zfs snapshot "$S8O@tu"
"$SNAPGET" -v 1 -e -E __replicate_ "$S8O" "$ROOT/s8orep" >"$TMPD/s8o.log" 2>&1
_rc8o=$?
check "r3: two collisions, the second refused -- rc!=0, no rename at all, @mo keeps its GUID" "1:0:1:0" \
      "$([ "$_rc8o" -ne 0 ] && echo 1 || echo 0):$(grep -c '#S1: renamed' "$TMPD/s8o.log"):$([ -n "$_mo8o" ] && [ "$(guid_of "$ROOT/s8orep/$S8O@mo")" = "$_mo8o" ] && echo 1 || echo 0):$(zfs list -H -o name -t snapshot "$ROOT/s8orep/$S8O@prev_mo_$_mo8o" 2>/dev/null | grep -c .)"
# (9) the vacuum's prev_ family (delsnaps -S): only a snapshot snapget renamed is counted and
#     pruned -- a LOCAL zfsbackup:s1-prev=<name> and the name prev_<name>_<its own GUID>.
#     Kept: an administrator's prev_ (no mark), a manual prev_<x>_<own GUID> (no mark), a
#     mark naming another name, and (9b) copies that arrived with the mark ("received").
s8m_mk() {   # <dataset> <short name> [mark value]: snapshot, optional local mark, rename to prev_
    zfs snapshot "$1@$2"
    [ -n "${3:-}" ] && zfs set "zfsbackup:s1-prev=$3" "$1@$2"
    zfs rename "$1@$2" "$1@prev_${2}_$(guid_of "$1@$2")"
}
S8M="$ROOT/s8m"
mk "$S8M"
for _s in t1 t2 t3; do s8m_mk "$S8M" "$_s" "$_s"; done
s8m_mk "$S8M" man; s8m_mk "$S8M" wro other
zfs snapshot "$S8M@prev_admin"; zfs snapshot "$S8M@prev_x_123"
"$DELSNAPS" -S "$S8M" "prev_" -M1 >"$TMPD/s8m.log" 2>&1
_rc8m=$?
_l8m=$(zfs list -H -o name -t snapshot -d 1 "$S8M")
check "r3: delsnaps -S prev_ -M1 -- rc 0; of the marked copies only the newest (t3) left; unmarked, wrong mark, admin, x_123 kept" "0:1:1:1:1:1:1" \
      "$_rc8m:$(printf '%s\n' "$_l8m" | grep -c '@prev_t[0-9]_'):$(printf '%s\n' "$_l8m" | grep -c '@prev_t3_'):$(printf '%s\n' "$_l8m" | grep -c '@prev_man_'):$(printf '%s\n' "$_l8m" | grep -c '@prev_wro_'):$(printf '%s\n' "$_l8m" | grep -c '@prev_admin$'):$(printf '%s\n' "$_l8m" | grep -c '@prev_x_123$')"
"$DELSNAPS" -n "$S8M" "prev_" -M1 >"$TMPD/s8m2.log" 2>&1
check "r3: control -- without -S the same prune would count the foreign prev_ too (dry run names prev_admin)" "1" \
      "$([ "$(grep -c 'prev_admin\|prev_x_123' "$TMPD/s8m2.log")" -gt 0 ] && echo 1 || echo 0)"
# (9b) copies: a dataset whose marked prev_ snapshots arrived by zfs send -R carries the mark
#      as "received" -- never disposable there; the same prune on the original removes one.
S8R="$ROOT/s8r"; T8R="$ROOT/s8rcopy"
mk "$S8R"
s8m_mk "$S8R" r1 r1; s8m_mk "$S8R" r2 r2
zfs send -R "$(zfs list -H -o name -t snapshot -d 1 "$S8R" | tail -1)" | zfs recv -u "$T8R"
_src8r=$(zfs get -H -o source zfsbackup:s1-prev "$(zfs list -H -o name -t snapshot -d 1 "$T8R" | head -1)" 2>/dev/null)
"$DELSNAPS" -S "$T8R" "prev_" -M1 >"$TMPD/s8r.log" 2>&1
_rc8r=$?
"$DELSNAPS" -S "$S8R" "prev_" -M1 >"$TMPD/s8r2.log" 2>&1
check "r3: received marks -- the copy's mark is 'received', -S -M1 there keeps both; on the original it keeps one" "received:0:2:1" \
      "$_src8r:$_rc8r:$(zfs list -H -o name -t snapshot -d 1 "$T8R" | grep -c '@prev_r'):$(zfs list -H -o name -t snapshot -d 1 "$S8R" | grep -c '@prev_r')"

# ============================================================================
scenario "S7 nothing left holding anything" "contract: hold-tag"

HELD=0
for s in $(zfs list -H -o name -t snapshot -r "$ROOT" 2>/dev/null); do
    zfs holds -H "$s" 2>/dev/null | grep -q zfssnapall && HELD=$((HELD + 1))
done
check "no in-flight hold survived any scenario" "0" "$HELD"
check "the stats log recorded the runs as JSON lines" "1" \
      "$([ -s "$STATS_LOG" ] && echo 1 || echo 0)"

echo
echo "--------------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
