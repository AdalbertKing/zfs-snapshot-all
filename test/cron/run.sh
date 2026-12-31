#!/bin/bash
# Unit tests for lib-cron.sh -- the single crontab writer.
#
# NEVER touches a real crontab. `crontab` is a stub on PATH backed by a file per
# user, so the suite can simulate an unreadable crontab, a refusing crontab(1),
# and a crontab(1) that accepts a write and stores something else -- the three
# failure shapes the library exists to survive.
#
# Runs anywhere: no root, no ZFS, no cron daemon.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
# Overridable so section W can be run against an older gen-cron.sh as a
# negative control. Without this the control silently exercises the CURRENT
# file and passes for the wrong reason -- which is exactly what it did the
# first time it was written.
GEN="${GEN:-$REPO/gen-cron.sh}"
export QUIESCE_PVE_DIR=/nonexistent-pve   # #R3: the agent check reads no real guest config (R3a sets its own)
LIB="${LIB:-$REPO/lib-cron.sh}"
[ -r "$LIB" ] || { echo "cannot read lib-cron.sh at $LIB" >&2; exit 1; }

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
mkdir -p "$TMPD/bin" "$TMPD/tabs"

PASS=0; FAIL=0
check() {   # <desc> <want> <got>
    local d="$1" w="$2" g="$3"
    if [ "$g" = "$w" ]; then echo "PASS $d"; PASS=$((PASS+1))
    else echo "FAIL $d"; echo "     want: [$w]"; echo "     got:  [$g]"; FAIL=$((FAIL+1)); fi
}
ok()  { echo "PASS $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; echo "     $2"; FAIL=$((FAIL+1)); }

# ---- the crontab stub -------------------------------------------------------
#
# CRONTAB_MODE steers it:
#   ok         normal
#   unreadable `-l` fails with something that is NOT "no crontab"
#   refuse     writes fail
#   debian     a command over 998 bytes fails, as in Debian's cron
#   liar       writes succeed but store something else (the case that makes a
#              read-back the only honest confirmation)
cat > "$TMPD/bin/crontab" <<'EOF'
#!/bin/bash
d="${CRONTAB_DIR:?}"; mode="${CRONTAB_MODE:-ok}"
u="$(id -un)"
if [ "${1:-}" = "-u" ]; then u="$2"; shift 2; fi
f="$d/$u"
if [ "${1:-}" = "-l" ]; then
    [ "$mode" = unreadable ] && { echo "crontab: cannot read from database" >&2; exit 1; }
    [ -f "$f" ] || { echo "no crontab for $u" >&2; exit 1; }
    cat "$f"; exit 0
fi
echo "$u" >> "$d/.writes"   # every write attempt, for the fail-closed checks (B02 F2)
[ "$mode" = refuse ] && { echo "crontab: errors in crontab file" >&2; exit 1; }
# Debian: entry.c refuses a command that fills its 1000-byte buffer, 999 bytes and more
if [ "$mode" = debian ] && ! grep -v "^#" "${1:?}" | sed -E "s/^([^ ]+ +){5}//" | LC_ALL=C awk "length(\$0) > 998 { exit 1 }"; then
    echo "\"$1\":2: command too long" >&2; echo "errors in crontab file, can't install." >&2; exit 1
fi
if [ "$mode" = liar ]; then cat "${1:?}" > "$f"; echo "# something else" >> "$f"; exit 0; fi
cat "${1:?}" > "$f"; exit 0
EOF
chmod +x "$TMPD/bin/crontab"

# ---- a flock(1) shim, for THIS DEV MACHINE only -----------------------------
#
# Production hosts have real flock -- deploy.sh already refuses to run without
# it (Phase 1) -- so lib-cron.sh's locking is exercised for real on every host
# it ships to. This machine's git-bash does not carry the binary, and the
# suite still has to run here.
#
# lib-cron.sh only ever calls two shapes: `flock -w SEC fd` (acquire within a
# bound) and `flock -u fd` (release). Real flock(1) locks by fd via flock(2);
# this shim resolves the fd's target path through /proc/self/fd (present here)
# and mutexes on that path with `mkdir`, which is atomic on every filesystem
# this suite runs on. Good enough to prove lib-cron.sh's acquire/release/
# timeout contract -- it is not a reimplementation of flock(2) and must never
# be mistaken for one.
if ! command -v flock >/dev/null 2>&1; then
cat > "$TMPD/bin/flock" <<'EOF'
#!/bin/bash
mode="" timeout="" fd=""
while [ $# -gt 0 ]; do
    case "$1" in
        -w) timeout="$2"; shift 2 ;;
        -u) mode="unlock"; shift ;;
        -n) mode="${mode:-nonblock}"; shift ;;
        -x|-s) shift ;;
        *) fd="$1"; shift ;;
    esac
done
path=$(readlink /proc/self/fd/"$fd" 2>/dev/null) || exit 1
lockdir="${path}.lockdir"
if [ "$mode" = unlock ]; then rmdir "$lockdir" 2>/dev/null; exit 0; fi
if [ -z "$timeout" ]; then
    mkdir "$lockdir" 2>/dev/null && exit 0
    exit 1
fi
deadline=$(( $(date +%s%N) + timeout * 1000000000 ))
while :; do
    mkdir "$lockdir" 2>/dev/null && exit 0
    [ "$(date +%s%N)" -ge "$deadline" ] && exit 1
    sleep 0.05
done
EOF
chmod +x "$TMPD/bin/flock"
fi

# Lock files live inside $TMPD, not the library's real default (/run,
# falling back to /tmp): those are SHARED, system-wide paths, and a run that
# crashed without releasing (or, on this dev machine, the mkdir-based flock
# shim above, which -- unlike real flock(2) -- does not auto-release when a
# process dies) would poison every run after it. $TMPD is fresh every time and
# is removed on exit regardless of how the run ends.
mkdir -p "$TMPD/locks"; chmod +t "$TMPD/locks"  # sticky, as deploy.sh makes it (B02 F2)
inv_fixture() {   # <lock dir> -- root's lock, root's (empty) list and the index of accounts, as deploy.sh leaves them (B02 F2 round 3)
    chmod +t "$1"; : > "$1/cron-inventory.lock"; [ -e "$1/jobs.root.names" ] || : > "$1/jobs.root.names"
    printf 'root\n' > "$1/inventory.accounts"; chmod 0644 "$1/cron-inventory.lock" "$1/jobs.root.names" "$1/inventory.accounts"
}
inv_fixture "$TMPD/locks"
export PATH="$TMPD/bin:$PATH" CRONTAB_DIR="$TMPD/tabs" CRONTAB_MODE=ok CRON_LOCK_DIR="$TMPD/locks" CRON_INVENTORY_DIR="$TMPD/locks"
# The host's own cron spool is never read: as root (pve9) the cross-account check (B02 F2) would
# otherwise meet the host's real accounts. A directory that does not exist = no other account.
export ZFS_CRON_SPOOL_DIRS="$TMPD/no-spool"
# Root's published job list is made by this suite, not by root (B02 F2 round 2: a list counts
# only when its owner is the account it names). CB1-CB4 run without this, with real accounts.
export ZFS_CRON_INVENTORY_ROOT_UID="$(id -u)"

# shellcheck disable=SC1090
source "$LIB"

ME="$(id -un)"
tab() { printf '%s' "$TMPD/tabs/$ME"; }
seed() { printf '%s\n' "$@" > "$(tab)"; }
body() { printf '%s\n' "$@" > "$TMPD/body"; printf '%s' "$TMPD/body"; }
none() { rm -f "$(tab)"; }

# ---- A. the block is created, replaced and removed in place -----------------
none
cron_block_install "$ME" zfs-backup-host "$(body '0 8 * * * capacity')" "(host-level jobs)"
check "A1 install into an empty crontab: rc" "0" "$?"
check "A1 ...creates the block" \
      "# BEGIN zfs-backup-host (host-level jobs)|0 8 * * * capacity|# END zfs-backup-host" \
      "$(tr '\n' '|' < "$(tab)" | sed 's/|$//')"

cron_block_install "$ME" zfs-backup-host "$(body '0 9 * * * capacity')"
check "A2 replacing the body keeps the block in place" \
      "# BEGIN zfs-backup-host (host-level jobs)|0 9 * * * capacity|# END zfs-backup-host" \
      "$(tr '\n' '|' < "$(tab)" | sed 's/|$//')"
check "A2 ...and the original BEGIN tail is preserved, not rewritten" "1" \
      "$(grep -c 'BEGIN zfs-backup-host (host-level jobs)' "$(tab)")"

cron_block_install "$ME" zfs-backup-host "$(body '0 9 * * * capacity')"
check "A3 an identical install is a no-op" "0" "${CRON_CHANGED}"

cron_block_remove "$ME" zfs-backup-host
check "A4 remove takes the whole block" "0" "$(grep -c 'zfs-backup-host' "$(tab)")"
cron_block_remove "$ME" zfs-backup-host
check "A5 removing an absent block is success, no change" "0" "${CRON_CHANGED}"

# ---- B. everything outside the block is preserved byte for byte -------------
#
# This is the property the whole file exists for. A human's line, another
# requester's block, and a comment must all survive a write they had nothing to
# do with.
seed \
  '# a human wrote this' \
  '30 3 * * * /usr/local/bin/whatever' \
  '# BEGIN zfs-backup-managed (generated by gen-cron.sh)' \
  '1 * * * * snapsend' \
  '# END zfs-backup-managed' \
  'MAILTO=""' \
  '0 8 * * * capacity-loose'
before=$(cat "$(tab)")
cron_block_install "$ME" zfs-backup-host "$(body '0 7 * * * digest')"
check "B1 the foreign managed block is untouched" "1" \
      "$(grep -c '^1 \* \* \* \* snapsend$' "$(tab)")"
check "B2 the human's line survives" "1" "$(grep -c 'whatever' "$(tab)")"
check "B3 the loose line survives" "1" "$(grep -c 'capacity-loose' "$(tab)")"
check "B4 MAILTO survives" "1" "$(grep -c '^MAILTO' "$(tab)")"
check "B5 nothing but the new block was added" "1" \
      "$(( $(wc -l < "$(tab)") - $(printf '%s\n' "$before" | wc -l) - 2 ))"

# ...and writing the OTHER block does not disturb this one either.
cron_block_install "$ME" zfs-backup-managed "$(body '2 * * * * snapget')"
check "B6 replacing the managed block leaves the host block alone" "1" \
      "$(grep -c '0 7 \* \* \* digest' "$(tab)")"
check "B7 ...and actually replaced the managed body" "1" \
      "$(grep -c '2 \* \* \* \* snapget' "$(tab)")"
check "B8 ...without duplicating its markers" "1" \
      "$(grep -c '^# BEGIN zfs-backup-managed' "$(tab)")"

# ---- C. malformed markers are refused, never repaired -----------------------
#
# Guessing which of two BEGIN lines is "the" block silently orphans the other;
# an unpaired marker means the block's extent is unknown, so every following
# write would be a guess about where somebody else's lines start.
seed '# BEGIN zfs-backup-host' 'a' '# END zfs-backup-host' '# BEGIN zfs-backup-host' 'b' '# END zfs-backup-host'
cron_block_install "$ME" zfs-backup-host "$(body 'x')"
check "C1 two blocks of the same name: refused" "1" "$?"
case "$CRON_ERR" in *"appears exactly once"*) ok "C1 ...with a reason that names the rule" ;;
  *) bad "C1 ...with a reason that names the rule" "$CRON_ERR" ;; esac
check "C2 ...and nothing was written" "2" "$(grep -c '^# BEGIN' "$(tab)")"

seed '# BEGIN zfs-backup-host' 'a'
cron_block_install "$ME" zfs-backup-host "$(body 'x')"
check "C3 BEGIN without END: refused" "1" "$?"
case "$CRON_ERR" in *"never closed"*) ok "C3 ...named as never closed" ;;
  *) bad "C3 ...named as never closed" "$CRON_ERR" ;; esac

seed '# END zfs-backup-host' 'a' '# BEGIN zfs-backup-host'
cron_block_install "$ME" zfs-backup-host "$(body 'x')"
check "C4 END before BEGIN: refused" "1" "$?"

# A body carrying its own markers would make the NEXT locate ambiguous -- i.e.
# this write would break the guard protecting the following one.
seed 'x'
cron_block_install "$ME" zfs-backup-host "$(body '# BEGIN something' '1 * * * * job')"
check "C5 a body with marker lines is refused" "1" "$?"
case "$CRON_ERR" in *ambiguous*) ok "C5 ...because the extent would become ambiguous" ;;
  *) bad "C5 ...because the extent would become ambiguous" "$CRON_ERR" ;; esac

check "C6 an invalid block name is refused" "1" \
      "$(cron_block_install "$ME" 'bad name;rm -rf' "$(body 'x')" >/dev/null 2>&1; echo $?)"

# ---- D. an unreadable crontab is not an empty one ---------------------------
#
# The distinction the whole project keeps re-learning: "there is nothing to
# preserve" and "I cannot see what I would destroy" are different answers.
seed '0 1 * * * important'
CRONTAB_MODE=unreadable
cron_block_install "$ME" zfs-backup-host "$(body 'x')"
check "D1 unreadable crontab: refused" "1" "$?"
case "$CRON_ERR" in *"not an empty one"*) ok "D1 ...and says why" ;;
  *) bad "D1 ...and says why" "$CRON_ERR" ;; esac
CRONTAB_MODE=ok
check "D2 ...and the crontab was left alone" "1" "$(grep -c important "$(tab)")"

# An ABSENT crontab, though, is genuinely empty and must work.
none
CRONTAB_MODE=ok
cron_block_install "$ME" zfs-backup-host "$(body '1 * * * * first')"
check "D3 absent crontab is treated as empty, not unreadable" "0" "$?"
check "D3 ...and the block lands" "1" "$(grep -c 'first' "$(tab)")"

# ---- E. a failed write restores the prior state -----------------------------
seed '0 1 * * * important' '# BEGIN zfs-backup-host' 'old' '# END zfs-backup-host'
CRONTAB_MODE=refuse
cron_block_install "$ME" zfs-backup-host "$(body 'new')"
rc=$?
CRONTAB_MODE=ok
check "E1 a refusing crontab(1) is a failure, not a silent skip" "1" "$rc"
# ...and it is NOT the loud one. A refused write leaves the crontab untouched,
# so there is nothing to restore; announcing a failed restore for a crontab that
# was never modified is a false emergency, and the next real one gets ignored.
check "E2 ...the prior content is intact" "1" "$(grep -c '^old$' "$(tab)")"
check "E3 ...including the unrelated line" "1" "$(grep -c important "$(tab)")"
case "$CRON_ERR" in *"was not modified"*) ok "E4 ...and says the crontab was not modified" ;;
  *) bad "E4 ...and says the crontab was not modified" "$CRON_ERR" ;; esac

# ---- F. a crontab(1) that lies is caught by reading back --------------------
#
# rc=0 is not evidence that what you asked for is what is installed. Every
# incident in this project's history that mattered was found by looking at the
# result rather than at the exit code.
seed '0 1 * * * important'
CRONTAB_MODE=liar
cron_block_install "$ME" zfs-backup-host "$(body 'new')"
rc=$?
CRONTAB_MODE=ok
# Here the crontab DID change, and the restore cannot be verified either --
# which is the one case that deserves the loud exit code and leaving the prior
# content on disk for a human.
check "F1 a write that stores something else is the LOUD failure" "2" "$rc"
case "$CRON_ERR" in *"reading it back gave something else"*) ok "F2 ...named exactly" ;;
  *) bad "F2 ...named exactly" "$CRON_ERR" ;; esac

# ---- H. the shape the existing hosts already have ---------------------------
#
# Adoption must work on the crontabs that exist TODAY, markers and all:
# site-a pve1's root crontab is two loose lines followed by a
# zfs-backup-host block whose BEGIN carries a descriptive tail.
seed \
  '0 8 * * * /root/scripts/check-pool-capacity.sh 2>>/root/scripts/cron.log' \
  '15 * * * * /root/.zfs-snapshot-all-update-state/update-control.sh --self-update' \
  '# BEGIN zfs-backup-host (host-level jobs kept by zfs-backup.sh -- do not hand-edit)' \
  '0 7 * * * /root/scripts/alert-digest.sh 2>>/root/scripts/cron.log' \
  '# END zfs-backup-host'
cron_block_install "$ME" zfs-backup-host "$(body '0 7 * * * /root/scripts/alert-digest.sh 2>>/root/scripts/cron.log')"
check "H1 a real-world block is matched despite its descriptive BEGIN tail" "0" "$?"
check "H2 ...the tail is kept" "1" \
      "$(grep -c 'kept by zfs-backup.sh -- do not hand-edit' "$(tab)")"
check "H3 ...the loose lines are still there (adoption is a separate decision)" "2" \
      "$(grep -cE '^(0 8|15) ' "$(tab)")"

# ---- I. how a user is addressed --------------------------------------------
#
# Load-bearing, and I nearly changed it silently while unifying the writers: the
# refactor's first version addressed root with `crontab -u root`, which is more
# literal and made twelve zfsbackup assertions pass for the wrong reason -- the
# suites emulate root as an ordinary user through a stub that only knows `-l`,
# so the strict form read an empty crontab and every diff said "no change".
#
# Pinned here so the next person to find `cron_is_self` odd reads why before
#changing it.
check "I1 my own name is self" "0" "$(cron_is_self "$ME"; echo $?)"
check "I2 root counts as self (see the comment on cron_is_self)" "0"       "$(cron_is_self root; echo $?)"
check "I3 anyone else does not" "1" "$(cron_is_self somebodyelse; echo $?)"
# ...and the addressing actually reaches the stub in that form.
none
cron_block_install "$ME" zfs-backup-host "$(body '1 * * * * self')" >/dev/null
check "I4 a self write lands in this user's crontab" "1"       "$(grep -c 'self' "$TMPD/tabs/$ME")"
cron_block_install someotheruser zfs-backup-host "$(body '1 * * * * other')" >/dev/null
check "I5 another user's write goes to THEIR crontab, not mine" "1"       "$(grep -c 'other' "$TMPD/tabs/someotheruser" 2>/dev/null || echo 0)"
check "I6 ...and did not touch mine" "0"       "$(grep -c 'other' "$TMPD/tabs/$ME")"

# ---- J. ensure_line: the shape deploy.sh's four sites had ------------------
#
# "If the crontab already mentions this script leave it alone, else append" --
# but into a managed block, and moving any loose copy in instead of letting two
# schedules run side by side.
none
cron_block_ensure_line "$ME" zfs-backup-host '/root/scripts/check-pool-capacity.sh'     '0 8 * * * /root/scripts/check-pool-capacity.sh 2>>/root/scripts/cron.log' '(host)'
check "J1 into an empty crontab: rc" "0" "$?"
check "J1 ...the line is inside the block" "1"       "$(sed -n '/^# BEGIN zfs-backup-host/,/^# END zfs-backup-host/p' "$(tab)" | grep -c 'check-pool-capacity')"

# Idempotent: running deploy.sh twice must not double anything.
cron_block_ensure_line "$ME" zfs-backup-host '/root/scripts/check-pool-capacity.sh'     '0 8 * * * /root/scripts/check-pool-capacity.sh 2>>/root/scripts/cron.log'
check "J2 a second identical run changes nothing" "0" "$CRON_CHANGED"
check "J2 ...and there is still exactly one copy" "1" "$(grep -c 'check-pool-capacity' "$(tab)")"

# A second, different line joins the same block instead of replacing it.
cron_block_ensure_line "$ME" zfs-backup-host 'update-control.sh --self-update'     '15 * * * * /root/.zfs-snapshot-all-update-state/update-control.sh --self-update'
check "J3 a second line joins the block" "2"       "$(sed -n '/^# BEGIN zfs-backup-host/,/^# END zfs-backup-host/p' "$(tab)" | grep -cE '^[0-9*]')"

# Changing the line's content replaces it rather than adding a variant.
cron_block_ensure_line "$ME" zfs-backup-host '/root/scripts/check-pool-capacity.sh'     '0 9 * * * /root/scripts/check-pool-capacity.sh 2>>/root/scripts/cron.log'
check "J4 a changed schedule replaces, not duplicates" "1" "$(grep -c 'check-pool-capacity' "$(tab)")"
check "J4 ...with the new schedule" "1" "$(grep -c '^0 9 .*check-pool-capacity' "$(tab)")"

# ---- K. adoption: the loose line is MOVED, not left to run twice ------------
#
# This is the only part of the whole unification that touches something already
# running on a live host, so it is pinned from both directions: the loose copy
# goes, an identical managed copy exists, and nothing else moves.
seed   '# a human wrote this'   '0 8 * * * /root/scripts/check-pool-capacity.sh 2>>/root/scripts/cron.log'   '15 * * * * /root/.zfs-snapshot-all-update-state/update-control.sh --self-update'   '30 3 * * * /usr/local/bin/something-else'   '# BEGIN zfs-backup-managed (generated by gen-cron.sh)'   '1 * * * * snapsend'   '# END zfs-backup-managed'
cron_block_ensure_line "$ME" zfs-backup-host '/root/scripts/check-pool-capacity.sh'     '0 8 * * * /root/scripts/check-pool-capacity.sh 2>>/root/scripts/cron.log' '(host)'
check "K1 the loose copy is reported as adopted" "1" "$CRON_ADOPTED"
check "K2 ...and there is exactly one copy left" "1" "$(grep -c 'check-pool-capacity' "$(tab)")"
check "K3 ...inside the block" "1"       "$(sed -n '/^# BEGIN zfs-backup-host/,/^# END zfs-backup-host/p' "$(tab)" | grep -c 'check-pool-capacity')"
check "K4 the OTHER loose line is untouched" "1"       "$(grep -c 'update-control.sh --self-update' "$(tab)")"
check "K5 ...still outside any block" "0"       "$(sed -n '/^# BEGIN zfs-backup-host/,/^# END zfs-backup-host/p' "$(tab)" | grep -c 'update-control')"
check "K6 the human's line survives" "1" "$(grep -c 'something-else' "$(tab)")"
check "K7 the managed block survives" "1" "$(grep -c '^1 \* \* \* \* snapsend$' "$(tab)")"

# S9 (audit 2026-12-04): the loose-copy match is a substring, so a COMMENT outside the
# block that names the script (an owner's note) was dropped as if it were a copy.
seed   '# do not touch: /root/scripts/check-pool-capacity.sh is ours'   '0 8 * * * /root/scripts/check-pool-capacity.sh 2>>/root/scripts/cron.log'
cron_block_ensure_line "$ME" zfs-backup-host '/root/scripts/check-pool-capacity.sh'     '0 8 * * * /root/scripts/check-pool-capacity.sh 2>>/root/scripts/cron.log' '(host)'
check "S9 a comment naming the script survives" "1" "$(grep -c '^# do not touch: /root/scripts/check-pool-capacity.sh is ours$' "$(tab)")"
check "S9 ...the loose copy still goes (one live line, in the block)" "1" "$(grep -v '^#' "$(tab)" | grep -c 'check-pool-capacity')"

# A line that merely LOOKS similar is not adopted: the match is the caller's own
# identifying substring, so adoption can never reach further than the detection
# deploy.sh already did before appending.
seed '0 8 * * * /usr/local/bin/my-own-capacity-check.sh'
cron_block_ensure_line "$ME" zfs-backup-host '/root/scripts/check-pool-capacity.sh'     '0 8 * * * /root/scripts/check-pool-capacity.sh'
check "K8 an unrelated line matching neither path stays put" "1"       "$(grep -c 'my-own-capacity-check' "$(tab)")"
check "K9 ...and is not inside the block" "0"       "$(sed -n '/^# BEGIN zfs-backup-host/,/^# END zfs-backup-host/p' "$(tab)" | grep -c 'my-own')"

# ---- L. older spellings of the same job are normalised, not stacked --------
#
# deploy.sh's updater line has had three shapes. Leaving an obsolete one next to
# the current one would run the update twice an hour, and the previous code did
# exactly that whenever a current-shaped line already existed alongside an old
# one (its own comment records the defect).
seed   '# a human wrote this'   '15 * * * * /root/scripts/zfs-snapshot-all/deploy.sh --self-update'   '15 * * * * cd /root/scripts/zfs-snapshot-all && git pull --ff-only origin main'   '30 3 * * * /usr/local/bin/keepme'
ALSO='/root/scripts/zfs-snapshot-all/deploy.sh --self-update
cd /root/scripts/zfs-snapshot-all && git pull --ff-only origin main'
cron_block_ensure_line "$ME" zfs-backup-host 'update-control.sh --self-update'     '15 * * * * /root/.zfs-snapshot-all-update-state/update-control.sh --self-update' '(host)' "$ALSO"
check "L1 both obsolete shapes are adopted away" "2" "$CRON_ADOPTED"
check "L2 ...leaving exactly one updater line" "1"       "$(grep -cE 'self-update|git pull --ff-only' "$(tab)")"
check "L3 ...the current one" "1" "$(grep -c 'update-control.sh --self-update' "$(tab)")"
check "L4 ...inside the block" "1"       "$(sed -n '/^# BEGIN zfs-backup-host/,/^# END zfs-backup-host/p' "$(tab)" | grep -c 'update-control')"
check "L5 the human's line is untouched" "1" "$(grep -c keepme "$(tab)")"

# ---- M. adopt keeps a hand-tuned line's text --------------------------------
#
# "already present, leaving it alone" is a promise deploy.sh makes today, and
# moving a line into the block must not quietly break it. An operator who
# changed 08:00 to 06:00 keeps 06:00; only the line's LOCATION changes.
seed '0 6 * * * /root/scripts/check-pool-capacity.sh 2>>/root/scripts/cron.log'
cron_block_adopt_line "$ME" zfs-backup-host '/root/scripts/check-pool-capacity.sh'     '0 8 * * * /root/scripts/check-pool-capacity.sh 2>>/root/scripts/cron.log' '(host)'
check "M1 the hand-tuned schedule survives adoption" "1" "$(grep -c '^0 6 ' "$(tab)")"
check "M2 ...and the default did NOT overwrite it" "0" "$(grep -c '^0 8 ' "$(tab)")"
check "M3 ...but it now lives in the block" "1"       "$(sed -n '/^# BEGIN zfs-backup-host/,/^# END zfs-backup-host/p' "$(tab)" | grep -c 'check-pool-capacity')"
check "M4 ...and only once" "1" "$(grep -c 'check-pool-capacity' "$(tab)")"

# With nothing to adopt, the default is what gets installed.
none
cron_block_adopt_line "$ME" zfs-backup-host '/root/scripts/check-pool-capacity.sh'     '0 8 * * * /root/scripts/check-pool-capacity.sh 2>>/root/scripts/cron.log' '(host)'
check "M5 with nothing present, the default is used" "1" "$(grep -c '^0 8 ' "$(tab)")"

# ---- M6. deploy.sh: the capacity check moves from the old default 08:00 to 06:30 ---
#
# At 08:00 a warning missed the 07:00 digest and waited a day. Only the old default's exact
# line moves, and only when the settings file names no time. The functions are deploy.sh's own.
sed -n '/^_sched_cap=/,/^}/p; /^grep_q() {/p' "$REPO/deploy.sh" > "$TMPD/capline.fn"
capline() (   # <settings file text> <crontab lines...> -> "moved|the capacity lines"
    printf '%b' "$1" > "$TMPD/capline.ini"; shift
    if [ "$#" -gt 0 ]; then seed "$@"; else none; fi
    SETTINGS_FILE="$TMPD/capline.ini"; CRON_HOST_BLOCK=zfs-backup-host; CRON_HOST_TAIL='(host)'
    CAPACITY_SCRIPT=/root/scripts/check-pool-capacity.sh
    . "$TMPD/capline.fn"
    capacity_line_install || echo "rc=$? $CRON_ERR"
    printf '%s|%s' "$CAPACITY_MOVED" "$(grep check-pool-capacity "$(tab)" | sed 's/ \/root.*//' | tr '\n' ';')"
)
CL8='0 8 * * * /root/scripts/check-pool-capacity.sh 2>>/root/scripts/cron.log'
check "M6a a fresh host gets 06:30" "0|30 6 * * *;" "$(capline '')"
check "M6b the old default's line in the block moves to 06:30" "1|30 6 * * *;" \
      "$(capline '' '# BEGIN zfs-backup-host (host)' "$CL8" '# END zfs-backup-host')"
check "M6c ...a loose one too, once" "1|30 6 * * *;" "$(capline '' "$CL8")"
check "M6d 08:00 named in the settings file stays" "0|0 8 * * *;" "$(capline '[capacity]\ncheck_time = 08:00\n' "$CL8")"
check "M6e another hour stays" "0|0 9 * * *;" "$(capline '' "0 9 ${CL8#0 8 }")"
check "M6f the operator's own spelling of 08:00 stays" "0|00 08 * * *;" "$(capline '' "00 08 ${CL8#0 8 }")"
check "M6g the operator's line before the old default's: the operator's stays, as before" "0|0 14 * * *;" \
      "$(capline '' "0 14 ${CL8#0 8 }" "$CL8")"

# ---- M2. a line already in the block keeps its place (#43) ------------------
#
# Lab pve9b 2026-11-26: every `deploy.sh --pair` printed "added digest /
# capacity-check / capacity-guard / growth-guard cron line" for lines that were
# there. Each call dropped its line and appended it at the end of the block, so
# four lines in one block were reordered by every call (CRON_CHANGED=1) and back
# in the original order after the fourth. A second pass now changes nothing.
none
for s in digest capacity guard growth; do
    cron_block_adopt_line "$ME" zfs-backup-host "/root/scripts/$s.sh" "0 1 * * * /root/scripts/$s.sh" '(host)'
done
M2B="$(cat "$(tab)")"
M2C=""
for s in digest capacity guard growth; do
    cron_block_adopt_line "$ME" zfs-backup-host "/root/scripts/$s.sh" "0 1 * * * /root/scripts/$s.sh" '(host)'
    M2C="$M2C$CRON_CHANGED"
done
check "M2a second pass over four lines of one block: nothing changed" "0000" "$M2C"
check "M2b ...the crontab is byte-identical" "same" "$([ "$M2B" = "$(cat "$(tab)")" ] && echo same || echo differs)"
check "M2c ...order is the install order" "digest capacity guard growth" \
    "$(sed -n 's|.*/root/scripts/\([a-z]*\)\.sh.*|\1|p' "$(tab)" | tr '\n' ' ' | sed 's/ $//')"
# A backslash in the line survives (the line goes through ENVIRON, not awk -v).
cron_block_ensure_line "$ME" zfs-backup-host '/root/scripts/guard.sh' '0 2 * * * /root/scripts/guard.sh a\b' '(host)'
check "M2d a backslash in the line is kept, in the old line's place" "guard.sh a\\b@3" \
    "$(awk '/guard\.sh/ { sub(/.*guard\.sh/, "guard.sh"); print $0 "@" (NR-1) }' "$(tab)" | head -1)"

# ---- M3. a failing staging step writes nothing (REV-20261127-B02 F2) --------
#
# The Reviewer: the staging sed|awk and the final awk were not checked, so a killed
# or failing step could install an empty or partial block, or an empty crontab, with
# rc 0. Each step is made to fail -- with no output (truncated) and after partial
# output -- and the crontab must be byte-identical, with no write attempt, rc 1 and
# CRON_ERR set. awk/sed are shell functions here, so only THIS process sees them.
m3_seed() { seed '# a human wrote this' '# BEGIN zfs-backup-host (host)' '0 1 * * * /root/scripts/digest.sh' \
                 '0 1 * * * /root/scripts/capacity.sh' '0 1 * * * /root/scripts/guard.sh' '# END zfs-backup-host' \
                 '30 3 * * * /usr/local/bin/keepme'; }
m3_try() {   # <label> <fail-at> <how: empty|partial>
    M3_AT="$2" M3_HOW="$3"
    m3_seed; local before; before="$(cat "$(tab)")"; : > "$CRONTAB_DIR/.writes"
    CRON_ERR=""
    cron_block_ensure_line "$ME" zfs-backup-host '/root/scripts/capacity.sh' '0 2 * * * /root/scripts/capacity.sh' '(host)'
    local rc=$?
    local w; w=$(grep -c . "$CRONTAB_DIR/.writes" 2>/dev/null || true)
    local same=differs; [ "$before" = "$(cat "$(tab)")" ] && same=same
    check "M3 $1: rc 1, no write, crontab byte-identical, CRON_ERR set" "1|0|same|set" "$rc|${w:-0}|$same|$([ -n "$CRON_ERR" ] && echo set || echo empty)"
    unset M3_AT M3_HOW
}
awk() {
    local real; real=$(type -P awk)
    case "${M3_AT:-}:$*" in
        body:*CRON_ENSURE_LINE*|final:*"NR>=b && NR<=e"*)
            [ "$M3_HOW" = partial ] && "$real" "$@" | head -1
            return 1 ;;
    esac
    "$real" "$@"
}
sed() {
    local real; real=$(type -P sed)
    case "${M3_AT:-}:$*" in
        sed:"-n ${M3_SEDP:-3,5p} "*) [ "$M3_HOW" = partial ] && "$real" "$@" | head -1; return 1 ;;
    esac
    "$real" "$@"
}
m3_try "staging awk fails, nothing printed"   body  empty
m3_try "staging awk fails after one line"     body  partial
m3_try "final awk fails, nothing printed"     final empty
m3_try "final awk fails after one line"       final partial
m3_try "block sed fails"                      sed   empty
m3_try "block sed fails after one line"       sed   partial
# The render step (cron_block_render): the lines before the block, the BEGIN line,
# the lines after it. Seed: line 1 human, BEGIN at 2, END at 6, line 7 keepme.
M3_SEDP='1,1p'; m3_try "render: the lines before the block fail"  sed empty
M3_SEDP='2p';   m3_try "render: the BEGIN line fails"             sed empty
M3_SEDP='7,$p'; m3_try "render: the lines after the block fail"   sed empty
M3_SEDP='7,$p'; m3_try "render: the lines after it, cut"          sed partial
unset M3_SEDP
# The other two render callers, install and remove: same failure, nothing written, and
# CRON_ERR says why (it was empty -- deploy printed an empty reason).
for m3v in install remove; do
    m3_seed; before="$(cat "$(tab)")"; : > "$CRONTAB_DIR/.writes"; CRON_ERR=""
    M3_AT=sed M3_HOW=empty M3_SEDP='7,$p'
    if [ "$m3v" = install ]; then cron_block_install "$ME" zfs-backup-host "$(body '0 3 * * * /root/scripts/digest.sh')" '(host)'
    else cron_block_remove "$ME" zfs-backup-host; fi
    m3rc=$?; unset M3_AT M3_HOW M3_SEDP
    m3same=differs; [ "$before" = "$(cat "$(tab)")" ] && m3same=same
    check "M3 $m3v: the render fails -- rc 1, no write, crontab byte-identical, CRON_ERR names the render" "1|0|same|yes" \
        "$m3rc|$(grep -c . "$CRONTAB_DIR/.writes")|$m3same|$(case "$CRON_ERR" in *"could not render"*) echo yes ;; *) echo "no:$CRON_ERR" ;; esac)"
done
unset -f awk sed
# REV-20261127-B02 round 2, residual: the counts feeding the line-count checks have their own
# status. grep -c failing (rc 2, no number) used to turn into a wrong count; now it stops.
grep() { case "$*" in "-cFf "*) return 2 ;; esac; command grep "$@"; }
m3_seed; before="$(cat "$(tab)")"; : > "$CRONTAB_DIR/.writes"; CRON_ERR=""
cron_block_ensure_line "$ME" zfs-backup-host '/root/scripts/capacity.sh' '0 2 * * * /root/scripts/capacity.sh' '(host)'
m3rc=$?; unset -f grep
m3same=differs; [ "$before" = "$(cat "$(tab)")" ] && m3same=same
check "M3 a failing count (grep -c rc 2): rc 1, no write, crontab byte-identical, CRON_ERR names the count" "1|0|same|yes" \
    "$m3rc|$(grep -c . "$CRONTAB_DIR/.writes")|$m3same|$(case "$CRON_ERR" in *"could not count"*) echo yes ;; *) echo "no:$CRON_ERR" ;; esac)"
# Control: the same call with nothing failing does write (the checks above are not
# passing because nothing ever writes).
m3_seed; : > "$CRONTAB_DIR/.writes"
cron_block_ensure_line "$ME" zfs-backup-host '/root/scripts/capacity.sh' '0 2 * * * /root/scripts/capacity.sh' '(host)'
check "M3 control: with nothing failing the changed line is written once, in its place" "0|1|0 2 * * * /root/scripts/capacity.sh@3" \
    "$?|$(grep -c . "$CRONTAB_DIR/.writes")|$(awk '/capacity\.sh/ { print $0 "@" (NR-1) }' "$(tab)")"

# ---- O. foreign and malformed markers stop the write ------------------------
#
# REV-20260802-034 F4. Counting only the requested name accepts a foreign block
# nested inside the target's extent, and replacing the target then deletes it
# whole -- with the write reporting success, because the result is internally
# consistent for the target name alone.
seed   '# BEGIN zfs-backup-host'   '0 8 * * * capacity'   '# BEGIN zfs-backup-managed'   '1 * * * * snapsend'   '# END zfs-backup-managed'   '# END zfs-backup-host'
cron_block_install "$ME" zfs-backup-host "$(body 'x')"
check "O1 a foreign block nested in the target: refused" "1" "$?"
case "$CRON_ERR" in *"may not nest or overlap"*) ok "O2 ...named as nesting" ;;
  *) bad "O2 ...named as nesting" "$CRON_ERR" ;; esac
check "O3 ...and the nested block is still there" "1" "$(grep -c 'snapsend' "$(tab)")"

seed   '# BEGIN zfs-backup-host'   '# BEGIN zfs-backup-managed'   '# END zfs-backup-host'   '# END zfs-backup-managed'
cron_block_install "$ME" zfs-backup-host "$(body 'x')"
check "O4 interleaved markers: refused" "1" "$?"
# Caught by the nesting rule, because the second BEGIN opens while the first is
# still open -- interleaving IS an overlap. The dedicated mismatch message is
# reachable by the other shape, below.
case "$CRON_ERR" in *"nest or overlap"*) ok "O5 ...named as an overlap" ;;
  *) bad "O5 ...named as an overlap" "$CRON_ERR" ;; esac
seed '# BEGIN zfs-backup-host' 'a' '# END zfs-backup-managed'
cron_block_install "$ME" zfs-backup-host "$(body 'x')"
check "O5b closing the wrong block: refused" "1" "$?"
case "$CRON_ERR" in *"closes while"*) ok "O5c ...named as a mismatch" ;;
  *) bad "O5c ...named as a mismatch" "$CRON_ERR" ;; esac

# An orphan belonging to somebody ELSE must stop this block's write too: the
# extent of every later write is a guess once a marker is unpaired.
seed '# END zfs-backup-managed' '# BEGIN zfs-backup-host' 'a' '# END zfs-backup-host'
cron_block_install "$ME" zfs-backup-host "$(body 'x')"
check "O6 a foreign orphan END: refused" "1" "$?"
seed '# BEGIN zfs-backup-managed' '# BEGIN zfs-backup-host' 'a' '# END zfs-backup-host'
cron_block_install "$ME" zfs-backup-host "$(body 'x')"
check "O7 a foreign block left open: refused" "1" "$?"

# Two blocks of the same FOREIGN name are equally fatal -- the guarantee is
# about the layout, not about whose block is being written.
seed   '# BEGIN zfs-backup-managed' 'a' '# END zfs-backup-managed'   '# BEGIN zfs-backup-managed' 'b' '# END zfs-backup-managed'   '# BEGIN zfs-backup-host' 'c' '# END zfs-backup-host'
cron_block_install "$ME" zfs-backup-host "$(body 'x')"
check "O8 a duplicated foreign block: refused" "1" "$?"

# ...and the ordinary shape -- several adjacent named blocks -- still works.
seed   '0 1 * * * loose-but-human'   '# BEGIN zfs-backup-host' '0 8 * * * capacity' '# END zfs-backup-host'   '# BEGIN zfs-backup-managed' '1 * * * * snapsend' '# END zfs-backup-managed'
cron_block_install "$ME" zfs-backup-host "$(body '0 8 * * * capacity' '0 7 * * * digest')"
check "O9 adjacent blocks are normal and still accepted" "0" "$?"
check "O10 ...the other block survives" "1" "$(grep -c 'snapsend' "$(tab)")"
check "O11 ...and the human's line" "1" "$(grep -c 'loose-but-human' "$(tab)")"

# ---- P. serialization: concurrent writers to the SAME crontab -----------------
#
# REV-20260802-034 F2. Read-back proves THIS write landed; it cannot prove
# nothing was lost between the read and the write. Without a shared lock, two
# processes can each read the same starting crontab and each write back a
# result that is individually correct and read-back-verified, and the SECOND
# write still erases the first's change. This is the exact race the
# single-writer refactor exists to remove, and giving it a second writer
# without a shared lock just gave the race a narrower door.
#
# The interleaving is FORCED with a barrier (mkdir/files, atomic everywhere
# this suite runs), not raced by timing: process A acquires the lock, signals
# it is INSIDE the critical section, waits for a go-ahead, then writes;
# process B is started only once A has confirmed it holds the lock, so B's
# acquire is a real, provable contention rather than a hopeful race.
seed '# untouched' '1 * * * * preexisting'
BARRIER_HELD="$TMPD/barrier-held"; BARRIER_GO="$TMPD/barrier-go"
rm -f "$BARRIER_HELD" "$BARRIER_GO"

cat > "$TMPD/writer_a.sh" <<WRITERA
#!/bin/bash
PATH="$TMPD/bin:\$PATH"
CRONTAB_DIR="$TMPD/tabs" CRON_LOCK_DIR="$TMPD/locks" CRON_INVENTORY_DIR="$TMPD/locks"
export PATH CRONTAB_DIR CRON_LOCK_DIR
source "$REPO/lib-cron.sh"
cron_lock_acquire "$ME" || { echo "A-ACQUIRE-FAILED" > "$TMPD/a-result"; exit 1; }
: > "$BARRIER_HELD"
while [ ! -e "$BARRIER_GO" ]; do sleep 0.05; done
# Do the write WHILE still holding the lock -- if B's acquire below is not
# really blocked, this sleep is where its write would land in between.
sleep 0.3
tmp=\$(mktemp)
printf '%s\n' '# untouched' '1 * * * * preexisting' '2 * * * * from-A' > "\$tmp"
cron_write "$ME" "\$tmp"
rm -f "\$tmp"
cron_lock_release "$ME"
echo "A-DONE" > "$TMPD/a-result"
WRITERA
chmod +x "$TMPD/writer_a.sh"

cat > "$TMPD/writer_b.sh" <<WRITERB
#!/bin/bash
PATH="$TMPD/bin:\$PATH"
CRONTAB_DIR="$TMPD/tabs" CRON_LOCK_DIR="$TMPD/locks" CRON_INVENTORY_DIR="$TMPD/locks"
export PATH CRONTAB_DIR CRON_LOCK_DIR
source "$REPO/lib-cron.sh"
start=\$(date +%s)
cron_block_install "$ME" zfs-backup-managed "$TMPD/b-body" >/dev/null 2>&1
end=\$(date +%s)
echo "\$((end-start))" > "$TMPD/b-wait-seconds"
echo "B-DONE" > "$TMPD/b-result"
WRITERB
chmod +x "$TMPD/writer_b.sh"
printf '3 * * * * from-B\n' > "$TMPD/b-body"

bash "$TMPD/writer_a.sh" &
apid=$!
while [ ! -e "$BARRIER_HELD" ]; do sleep 0.05; done
# A provably holds the lock now. Start B, THEN release A -- so B's
# cron_block_install has to sit through A's write, not merely start near it.
bash "$TMPD/writer_b.sh" &
bpid=$!
sleep 0.2
: > "$BARRIER_GO"
wait "$apid" "$bpid" 2>/dev/null

check "P1 writer A completed" "A-DONE" "$(cat "$TMPD/a-result" 2>/dev/null)"
check "P2 writer B completed" "B-DONE" "$(cat "$TMPD/b-result" 2>/dev/null)"
# The property the review asked for: BOTH survive. A's line into the host
# block and B's own managed block must both be present -- neither writer's
# read-modify-write window overlapped the other's.
check "P3 A's line survived" "1" "$(grep -c 'from-A' "$(tab)")"
check "P4 B's block survived" "1" "$(grep -c 'from-B' "$(tab)")"
check "P5 the line that predates both writers survived" "1" "$(grep -c 'preexisting' "$(tab)")"

# ---- Q. lock contention: a clear diagnostic, no write, no hang -------------
#
# Non-blocking with a bounded wait, then a clear diagnostic and NO write --
# never a silent, unbounded hang, and never a write that skipped the queue.
rm -f "$BARRIER_HELD" "$BARRIER_GO"
cat > "$TMPD/holder.sh" <<HOLDER
#!/bin/bash
PATH="$TMPD/bin:\$PATH"
CRON_LOCK_DIR="$TMPD/locks" CRON_INVENTORY_DIR="$TMPD/locks"
export PATH CRON_LOCK_DIR
source "$REPO/lib-cron.sh"
cron_lock_acquire heldsvc || exit 1
: > "$BARRIER_HELD"
while [ ! -e "$BARRIER_GO" ]; do sleep 0.05; done
cron_lock_release heldsvc
HOLDER
chmod +x "$TMPD/holder.sh"
bash "$TMPD/holder.sh" &
hpid=$!
while [ ! -e "$BARRIER_HELD" ]; do sleep 0.05; done
CRON_LOCK_TIMEOUT=1 cron_lock_acquire heldsvc
rc=$?
err="$CRON_ERR"
: > "$BARRIER_GO"
wait "$hpid" 2>/dev/null
check "Q1 a held lock refuses within its bounded timeout" "1" "$rc"
case "$err" in *"another writer is holding it"*) ok "Q2 ...with a diagnostic naming contention, not a generic failure" ;;
  *) bad "Q2 ...with a diagnostic naming contention, not a generic failure" "$err" ;; esac
cron_lock_release heldsvc 2>/dev/null

# ---- R. two DIFFERENT users proceed independently ---------------------------
#
# The lock is keyed by target user, so writes to unrelated crontabs never wait
# on each other -- serializing everyone against everyone would just trade one
# race for a different bottleneck.
rm -f "$BARRIER_HELD" "$BARRIER_GO"
bash "$TMPD/holder.sh" &
hpid=$!
while [ ! -e "$BARRIER_HELD" ]; do sleep 0.05; done
t0=$(date +%s%N)
cron_lock_acquire otheruser
rc=$?
t1=$(date +%s%N)
: > "$BARRIER_GO"
wait "$hpid" 2>/dev/null
cron_lock_release otheruser 2>/dev/null
check "R1 a different user's lock is unaffected: acquired" "0" "$rc"
ms=$(( (t1 - t0) / 1000000 ))
if [ "$ms" -lt 2000 ]; then ok "R2 ...and immediately, not after waiting for the other user's lock"
else bad "R2 ...and immediately, not after waiting for the other user's lock" "${ms}ms"; fi

# ---- S. the lock descriptor is closed without composing a command -----------
#
# Both closes were `eval "exec $fd>&-"` until 2026-09-03: a command assembled
# from text and handed to eval, for a descriptor bash closes directly with
# `exec {fd}>&-` -- the same form that opened it. S1 is the discriminator (red
# on the eval form: 2). S2-S4 pin what the form change must keep: the
# descriptor is open while the lock is held, gone after release, and so is the
# bookkeeping entry. S5 covers the other close, on the refused acquire: a
# writer that lost the contention must not keep a descriptor on the lock file.
n_eval=$(grep -c '^[[:space:]]*eval[[:space:]]' "$LIB")
check "S1 lib-cron.sh composes no command from text (eval sites)" "0" "$n_eval"
# The probe is a CHILD process writing to the inherited descriptor. Not
# `{ : >&"$fd"; } 2>/dev/null` in this shell: bash parks the group's saved
# stderr on the lowest free descriptor >= 10 for the duration of the group,
# which is exactly the number the lock just gave back -- the first version of
# this probe reported "still open" against a descriptor /proc showed closed.
fd_open() { bash -c ': >&"$1"' _ "$1" 2>/dev/null; }
cron_lock_acquire closeuser || bad "S2 acquire for the close probe" "$CRON_ERR"
s_fd="${CRON_LOCK_FD[closeuser]:-}"
if [ -n "$s_fd" ] && fd_open "$s_fd"; then ok "S2 the lock descriptor is open while the lock is held"
else bad "S2 the lock descriptor is open while the lock is held" "fd=[$s_fd]"; fi
cron_lock_release closeuser
if [ -n "$s_fd" ] && fd_open "$s_fd"; then bad "S3 release closes the descriptor" "fd $s_fd is still open"
else ok "S3 release closes the descriptor"; fi
check "S4 ...and drops the bookkeeping entry" "" "${CRON_LOCK_FD[closeuser]:-}"
if [ -d /proc/$$/fd ]; then
    rm -f "$BARRIER_HELD" "$BARRIER_GO"
    bash "$TMPD/holder.sh" &
    hpid=$!
    while [ ! -e "$BARRIER_HELD" ]; do sleep 0.05; done
    s_before=$(ls /proc/$$/fd | wc -l)
    CRON_LOCK_TIMEOUT=1 cron_lock_acquire heldsvc
    rc=$?
    s_after=$(ls /proc/$$/fd | wc -l)
    : > "$BARRIER_GO"
    wait "$hpid" 2>/dev/null
    check "S5 a refused acquire leaves no descriptor behind (refused)" "1" "$rc"
    check "S5 ...open descriptors before and after" "$s_before" "$s_after"
else
    echo "SKIP S5 no /proc/\$\$/fd on this machine"
fi

# ---- T. cron_replace_all_impl: the whole-crontab primitive ------------------
#
# Some intermediate states are not one named block -- e.g. "a whole crontab
# minus one collector block" -- so the tool needs a primitive that replaces
# everything, through the shared read-back (the caller holds the lock; the lock
# path itself is section U), and still refusing a target whose markers are
# malformed (F4): installing an already-broken layout would make the FIRST
# ordinary block write after it guess where somebody else's lines start.
seed '# old content' '1 * * * * old-job'
printf '%s\n' '# new content' '2 * * * * new-job' > "$TMPD/replace-in"
cron_replace_all_impl "$ME" "$TMPD/replace-in"
check "T1 rc" "0" "$?"
check "T2 the crontab is exactly the given file" "0" \
      "$(diff -q "$TMPD/replace-in" "$(tab)" >/dev/null; echo $?)"

# Read-back still catches a lying crontab(1) -- this primitive is not a
# shortcut around the write/read-back path, it is the same path.
CRONTAB_MODE=liar
printf '%s\n' '3 * * * * liar-job' > "$TMPD/replace-in2"
cron_replace_all_impl "$ME" "$TMPD/replace-in2"
rc=$?
CRONTAB_MODE=ok
check "T3 a write that stores something else is a failure" "1" "$rc"
case "$CRON_ERR" in *"reading it back gave something else"*) ok "T4 ...named exactly" ;;
  *) bad "T4 ...named exactly" "$CRON_ERR" ;; esac

# F4's guarantee extends here: a target crontab with malformed markers is
# refused rather than installed, because the NEXT ordinary block write would
# inherit a layout it cannot safely reason about.
printf '%s\n' '# BEGIN zfs-backup-host' 'a' '# BEGIN zfs-backup-managed' 'b' '# END zfs-backup-managed' > "$TMPD/replace-bad"
before=$(cat "$(tab)")
cron_replace_all_impl "$ME" "$TMPD/replace-bad"
check "T5 a target with malformed markers is refused" "1" "$?"
case "$CRON_ERR" in *"nest or overlap"*) ok "T6 ...named as a marker problem" ;;
  *) bad "T6 ...named as a marker problem" "$CRON_ERR" ;; esac
check "T7 ...and nothing was written" "0" \
      "$(diff -q <(printf '%s\n' "$before") "$(tab)" >/dev/null; echo $?)"

# An unreadable source file is refused before anything is touched.
before=$(cat "$(tab)")
cron_replace_all_impl "$ME" "$TMPD/does-not-exist"
check "T8 an unreadable source file is refused" "1" "$?"
check "T9 ...and the crontab is untouched" "0" \
      "$(diff -q <(printf '%s\n' "$before") "$(tab)" >/dev/null; echo $?)"

# ---- U. the lock path is a pure function of the target user, never of the
# caller's identity or environment (REV-20260803-035) --------------------------
#
# F2's own contention tests above (P/Q/R/S) all pass CRON_LOCK_DIR identically
# to both sides of the test, so none of them could have caught this: the OLD
# default was `${CRON_LOCK_DIR:-/run}`, falling back to $TMPDIR/tmp if /run
# was not WRITABLE. Root can create files under /run; a delegated account
# normally cannot -- so in production root locked
# /run/lib-cron.<user>.lock while the account's own gen-cron.sh, writing the
# SAME user's crontab, locked /tmp/lib-cron.<user>.lock. Two different lock
# objects guarding one crontab is not a lock; it silently reopened the exact
# F2 race this file exists to close.
#
# The fix removes the fallback entirely: one fixed, deploy-managed directory
# (2775 root:zfsalert, same treatment as ALERT_SHARED_DIR), and a caller that
# cannot use it refuses rather than choosing a different namespace nobody
# else would share.

# U1: the old writability-based auto-switch is gone from the source, not just
# bypassed by whatever CRON_LOCK_DIR a test happens to export.
if grep -qE '\[ -d "\$CRON_LOCK_DIR" \] && \[ -w "\$CRON_LOCK_DIR" \] \|\|' "$REPO/lib-cron.sh"; then
    bad "U1 no caller-local writability fallback left in the lock directory" "the old auto-switch pattern is still present in lib-cron.sh"
else
    ok "U1 no caller-local writability fallback left in the lock directory"
fi

# U2: with CRON_LOCK_DIR left unset (the real default, a fixed absolute path),
# two callers that differ in every other way a real root-vs-account split
# would differ -- TMPDIR, HOME -- resolve the IDENTICAL lock path for the
# same target user. This is what the old code got wrong: the path depended on
# who was asking. cron_lock_path is a pure string function, so this is safe
# to check without touching the real filesystem.
out1=$(env -u CRON_LOCK_DIR TMPDIR="$TMPD/caller-one-tmp" HOME="$TMPD/caller-one-home" \
    bash -c "source '$REPO/lib-cron.sh'; cron_lock_path zfsbackup")
out2=$(env -u CRON_LOCK_DIR TMPDIR="$TMPD/caller-two-tmp" HOME="$TMPD/caller-two-home" \
    bash -c "source '$REPO/lib-cron.sh'; cron_lock_path zfsbackup")
check "U2 two callers with different TMPDIR/HOME resolve the SAME lock path" "$out1" "$out2"
case "$out1" in
    /var/lib/zfs-snapshot-all/locks/*) ok "U2b ...and it is the fixed, deploy-managed path, not a per-caller guess" ;;
    *) bad "U2b ...and it is the fixed, deploy-managed path, not a per-caller guess" "$out1" ;;
esac

# U3: a canonical directory that exists but is not writable refuses --
# fails closed -- rather than silently falling back to $TMPDIR or /tmp. If
# the fallback ever came back, this is the assertion that would catch it: a
# lock acquired here would land in $TMPDIR instead of failing.
UNWRITABLE_LOCKS="$TMPD/unwritable-locks"
mkdir -p "$UNWRITABLE_LOCKS"
chmod 555 "$UNWRITABLE_LOCKS" 2>/dev/null || true
if [ -w "$UNWRITABLE_LOCKS" ]; then
    echo "SKIP U3 this filesystem ignores 0555 for the owner -- verify on Linux"
else
    fallback_tmpdir="$TMPD/would-be-fallback"; mkdir -p "$fallback_tmpdir"
    out=$(CRON_LOCK_DIR="$UNWRITABLE_LOCKS" CRON_INVENTORY_DIR="$UNWRITABLE_LOCKS" TMPDIR="$fallback_tmpdir" bash -c "
        source '$REPO/lib-cron.sh'
        cron_lock_acquire someuser
        echo \"rc=\$? err=\$CRON_ERR\"
    ")
    case "$out" in rc=1*) ok "U3 an unwritable canonical directory refuses (fails closed)" ;;
      *) bad "U3 an unwritable canonical directory refuses (fails closed)" "$out" ;; esac
    case "$out" in *"missing or not writable"*) ok "U3b ...with a diagnostic naming the real problem" ;;
      *) bad "U3b ...with a diagnostic naming the real problem" "$out" ;; esac
    if [ -z "$(find "$fallback_tmpdir" -type f 2>/dev/null)" ]; then
        ok "U3c ...and nothing was created in \$TMPDIR as a silent fallback"
    else
        bad "U3c ...and nothing was created in \$TMPDIR as a silent fallback" "$(find "$fallback_tmpdir" -type f)"
    fi
fi
chmod 755 "$UNWRITABLE_LOCKS" 2>/dev/null || true

# U4: a symlink pre-planted at the exact, predictable lock path is refused,
# not followed -- the directory is shared by more than one identity, so an
# unlocked target here is the classic /tmp-style attack surface.
SYMLINK_LOCKS="$TMPD/symlink-locks"; mkdir -p "$SYMLINK_LOCKS"
SYMLINK_TARGET="$TMPD/should-not-be-touched"
: > "$SYMLINK_TARGET"
ln -sf "$SYMLINK_TARGET" "$SYMLINK_LOCKS/lib-cron.symuser.lock" 2>/dev/null
if [ ! -L "$SYMLINK_LOCKS/lib-cron.symuser.lock" ]; then
    echo "SKIP U5 this environment cannot create a real symlink without elevation (Windows/MSYS without Developer Mode) -- verify on Linux"
    echo "SKIP U5b (same reason)"
    echo "SKIP U5c (same reason)"
else
    out=$(CRON_LOCK_DIR="$SYMLINK_LOCKS" CRON_INVENTORY_DIR="$SYMLINK_LOCKS" bash -c "
        source '$REPO/lib-cron.sh'
        cron_lock_acquire symuser
        echo \"rc=\$? err=\$CRON_ERR\"
    ")
    case "$out" in rc=1*) ok "U5 a symlink at the lock path is refused" ;;
      *) bad "U5 a symlink at the lock path is refused" "$out" ;; esac
    case "$out" in *"symlink"*) ok "U5b ...named as a symlink, not a generic failure" ;;
      *) bad "U5b ...named as a symlink, not a generic failure" "$out" ;; esac
    check "U5c ...and the symlink's target is untouched" "" "$(cat "$SYMLINK_TARGET")"
fi

# ---- V. the lock FILE is shareable across the identities that share the ----
# lock DIRECTORY (found live, site-a pve1 2026-08-06) ----------------------
#
# U fixed the lock PATH; this is the same failure one level down. The file is
# created with the CALLER's umask, and root gets there first on a fresh host
# (deploy/activate-client take the ACCOUNT's lock as root) -- a 0644
# root-owned lock file then permanently refuses the account's OWN crontab
# writes. Two identities sharing one lock object need the object itself
# group-writable; the setgid 2775 zfsalert directory already decides WHO.

# V1: acquisition leaves the lock file group-writable even under a 022 umask.
V_LOCKS="$TMPD/v-locks"; mkdir -p "$V_LOCKS"
: > "$V_LOCKS/.probe"; chmod 664 "$V_LOCKS/.probe" 2>/dev/null
probe_perms=$(stat -c '%a' "$V_LOCKS/.probe" 2>/dev/null || stat -f '%Lp' "$V_LOCKS/.probe" 2>/dev/null)
if [ "$probe_perms" != "664" ]; then
    echo "SKIP V1 this filesystem cannot represent 664 (probe shows $probe_perms) -- verify on Linux"
else
( umask 022
  CRON_LOCK_DIR="$V_LOCKS" CRON_INVENTORY_DIR="$V_LOCKS" bash -c "
    source '$REPO/lib-cron.sh'
    CRON_LOCK_DIR='$V_LOCKS' CRON_INVENTORY_DIR='$V_LOCKS'
    cron_lock_acquire vuser && cron_lock_release vuser" )
perms=$(stat -c '%a' "$V_LOCKS/lib-cron.vuser.lock" 2>/dev/null || stat -f '%Lp' "$V_LOCKS/lib-cron.vuser.lock" 2>/dev/null)
check "V1 the lock file ends group-writable under a 022 umask" "664" "$perms"
fi

# V2: a pre-fix foreign 0644-style file (simulated: unwritable) refuses with
# the one-line fix in the message, instead of a bare "could not open".
V2F="$V_LOCKS/lib-cron.v2user.lock"
: > "$V2F"; chmod 444 "$V2F" 2>/dev/null || true
if [ -w "$V2F" ]; then
    echo "SKIP V2 this filesystem ignores 0444 for the owner -- verify on Linux"
else
    out=$(CRON_LOCK_DIR="$V_LOCKS" CRON_INVENTORY_DIR="$V_LOCKS" bash -c "
        source '$REPO/lib-cron.sh'
        CRON_LOCK_DIR='$V_LOCKS' CRON_INVENTORY_DIR='$V_LOCKS'
        if cron_lock_acquire v2user; then echo ACQUIRED; else printf '%s' \"\$CRON_ERR\"; fi")
    case "$out" in
        ACQUIRED) bad "V2 an unwritable existing lock file refuses" "acquired through a file this identity cannot write" ;;
        *"chmod 664"*) ok "V2 an unwritable existing lock file refuses and names the chmod 664 fix" ;;
        *) bad "V2 an unwritable existing lock file refuses and names the chmod 664 fix" "$out" ;;
    esac
fi

echo "--------------------------------------------"
# ---- W. gen-cron.sh's OWN install lock lives where the account can reach it --
#
# Found live on pve0 2026-08-07 while bringing its uncovered guests under
# backup: `gen-cron.sh --install` defaulted its lock to /var/run, which is
# root-only -- and the managed block belongs to the DELEGATED ACCOUNT. So the
# one identity that owns what --install installs could not run it, and a single
# earlier root-side run left a 0644 root-owned file there that locked the
# account out permanently.
#
# Section V fixed the same shape for lib-cron's per-user lock. This is
# gen-cron's own, which V does not touch.
W_LOCKS="$TMPD/w-locks"; mkdir -p "$W_LOCKS" "$TMPD/w-tabs"; chmod +t "$W_LOCKS"  # sticky, as deploy.sh makes it (B02 F2)
# Root's published job list (B02 F2), empty: a non-root runner (CI) may install here.
: > "$W_LOCKS/jobs.root.names"; inv_fixture "$W_LOCKS"
cat > "$TMPD/w.conf" <<'EOF'
[defaults]
	host_label = w
[template:hourly]
	send_schedule = 7 * * * *
	prefix        = automated_
[dataset:tank/w]
	use_template = hourly
EOF

# W1: with no override, the lock is created in the SHARED directory -- not in
# /var/run, and not in some per-caller path another writer would never look at.
out=$(CRONTAB_DIR="$TMPD/w-tabs" CRON_LOCK_DIR="$W_LOCKS" CRON_INVENTORY_DIR="$W_LOCKS"       REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L       "$GEN" -c "$TMPD/w.conf" --install 2>&1)
if [ -e "$W_LOCKS/gen-cron.install.lock" ]; then
    ok "W1 the install lock is created in the shared lock directory"
else
    bad "W1 the install lock is created in the shared lock directory" "$out"
fi

# W2: an existing lock this identity cannot write must say so, and must NOT
# claim another --install is running. That message sent me looking for a
# process that did not exist.
W2F="$W_LOCKS/gen-cron.install.lock"
: > "$W2F"; chmod 444 "$W2F" 2>/dev/null || true
if [ -w "$W2F" ]; then
    echo "SKIP W2 this filesystem ignores 0444 for the owner -- verify on Linux"
else
    out=$(CRONTAB_DIR="$TMPD/w-tabs" CRON_LOCK_DIR="$W_LOCKS" CRON_INVENTORY_DIR="$W_LOCKS"           REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L           "$GEN" -c "$TMPD/w.conf" --install 2>&1)
    case "$out" in
        *"already running"*) bad "W2 an unwritable lock does not claim a run is in progress" "$out" ;;
        *"chmod 664"*)       ok  "W2 an unwritable lock refuses and names the chmod 664 fix" ;;
        *)                   bad "W2 an unwritable lock refuses and names the chmod 664 fix" "$out" ;;
    esac
    chmod 664 "$W2F" 2>/dev/null || true
fi

# W4: real contention must still be refused -- the point of relaxing WHERE the
# lock lives is not to relax WHETHER it locks. A second run while the first
# holds it has to fail closed, and this time "already running" IS the truth.
W4H="$TMPD/w4.holder"
( exec 9>"$W_LOCKS/gen-cron.install.lock"; flock -n 9 && sleep 6 ) & W4PID=$!
sleep 1
out=$(CRONTAB_DIR="$TMPD/w-tabs" CRON_LOCK_DIR="$W_LOCKS" CRON_INVENTORY_DIR="$W_LOCKS"       REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L       "$GEN" -c "$TMPD/w.conf" --install 2>&1); rc=$?
wait $W4PID 2>/dev/null
if [ "$rc" -eq 0 ]; then
    bad "W4 a genuinely held lock refuses" "the second --install succeeded while the lock was held"
else
    case "$out" in
        *"already running"*) ok "W4 a genuinely held lock refuses, and here 'already running' is true" ;;
        *) bad "W4 a genuinely held lock refuses, and here 'already running' is true" "$out" ;;
    esac
fi

# W5: the override still works. It is a test/operator escape hatch, not the
# thing normal delegated operation depends on -- W1 already proved the default
# is usable, so this only pins that the hatch did not rot shut.
W5F="$TMPD/w5-elsewhere.lock"
out=$(CRONTAB_DIR="$TMPD/w-tabs" CRON_LOCK_DIR="$W_LOCKS" CRON_INVENTORY_DIR="$W_LOCKS" GEN_CRON_LOCKFILE="$W5F"       REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L       "$GEN" -c "$TMPD/w.conf" --install 2>&1)
if [ -e "$W5F" ]; then ok "W5 GEN_CRON_LOCKFILE still overrides the default"
else bad "W5 GEN_CRON_LOCKFILE still overrides the default" "$out"; fi

# W3: a missing shared directory refuses and points at deploy.sh, rather than
# silently locking somewhere else.
out=$(CRONTAB_DIR="$TMPD/w-tabs" CRON_LOCK_DIR="$TMPD/w-absent" CRON_INVENTORY_DIR="$TMPD/w-absent"       REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L       "$GEN" -c "$TMPD/w.conf" --install 2>&1)
case "$out" in
    *"missing or not writable"*) ok "W3 a missing lock directory refuses and names deploy.sh" ;;
    *) bad "W3 a missing lock directory refuses and names deploy.sh" "$out" ;;
esac

# L1 (A5, SITE-C 2026-11-05): two datasets of one relation with the same basename
# (tank/data, pool2/data) both carry notify = r-data. The label spells out the path
# for those two only; a unique label and a hand-written one stay as they were.
cat > "$TMPD/l1.conf" <<'EOF'
[defaults]
	host_label = w
[template:hourly]
	send_schedule = 7 * * * *
	prefix        = automated_
[dataset:tank/data]
	use_template = hourly
	notify       = r-data
[dataset:pool2/data]
	use_template = hourly
	notify       = r-data
[dataset:tank/vm]
	use_template = hourly
	notify       = r-vm
[dataset:tank/x/vm2]
	use_template = hourly
	notify       = custom-label
EOF
out=$(REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$TMPD/l1.conf" 2>&1)
case "$out" in
    *'"w hourly backup (r-tank-data+r-pool2-data+r-vm+custom-label)"'*) ok "L1 a basename two datasets share is spelled out as the path; other labels unchanged" ;;
    *) bad "L1 a basename two datasets share is spelled out as the path" "$out" ;;
esac

# W6 (A6, SITE-C 2026-11-05): the guard against a hand-built schedule counts only
# lines that RUN. A crontab with no managed block whose snapsend lines are all
# commented out installs; one live line still refuses (the control).
W6T="$TMPD/w6-tabs"; mkdir -p "$W6T"; me6=$(id -un)
printf '%s\n' '# old schedule, retired' '#0 * * * * /root/scripts/snapsend.sh -i tank/a x' '  # 5 0 * * * /root/scripts/delsnaps.sh tank/a automated_ -M3' > "$W6T/$me6"
out=$(CRONTAB_DIR="$W6T" CRON_LOCK_DIR="$W_LOCKS" CRON_INVENTORY_DIR="$W_LOCKS" REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$TMPD/w.conf" --install 2>&1); rc6=$?
if [ "$rc6" -eq 0 ] && grep -q '^# BEGIN zfs-backup-managed' "$W6T/$me6" && grep -q '^#0 \* \* \* \* /root/scripts/snapsend.sh' "$W6T/$me6"; then
    ok "W6 commented-out snapsend/delsnaps lines do not block the install, and stay as they were"
else
    bad "W6 commented-out snapsend/delsnaps lines do not block the install" "rc=$rc6 $out"
fi
printf '%s\n' '#0 * * * * /root/scripts/snapsend.sh -i tank/a x' '0 * * * * /root/scripts/snapsend.sh -i tank/b x' > "$W6T/$me6"
out=$(CRONTAB_DIR="$W6T" CRON_LOCK_DIR="$W_LOCKS" CRON_INVENTORY_DIR="$W_LOCKS" REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$TMPD/w.conf" --install 2>&1); rc6=$?
if [ "$rc6" -ne 0 ] && printf '%s' "$out" | grep -q 'tank/b' && ! printf '%s' "$out" | grep -q 'tank/a'; then
    ok "W6 a live snapsend line still refuses, and only it is named"
else
    bad "W6 a live snapsend line still refuses" "rc=$rc6 $out"
fi
# S7 (audit 2026-12-04): copies have run on snapget.sh since 2026-10-20; a hand-built
# crontab whose only job is a live snapget line installed next to it, so both ran.
printf '%s\n' '0 * * * * /root/scripts/snapget.sh -m auto_ root@h:tank/c tank/backup' > "$W6T/$me6"
out=$(CRONTAB_DIR="$W6T" CRON_LOCK_DIR="$W_LOCKS" CRON_INVENTORY_DIR="$W_LOCKS" REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$TMPD/w.conf" --install 2>&1); rc6=$?
if [ "$rc6" -ne 0 ] && printf '%s' "$out" | grep -q 'root@h:tank/c' && ! grep -q '^# BEGIN zfs-backup-managed' "$W6T/$me6"; then
    ok "S7 a live snapget line refuses the install, and is named"
else
    bad "S7 a live snapget line refuses the install" "rc=$rc6 $out"
fi

# ---- CA. another account: its own alert scripts, and no second copy of its jobs --
# Lab 2026-12-06, 1.0.44. `id` is a PATH stub that answers -u only (every other form
# goes to the real one), so the suite does not depend on who runs it.
CA="$TMPD/ca"; mkdir -p "$CA/bin" "$CA/spool"
CA_REAL_ID="$(command -v id)"
cat > "$CA/bin/id" <<EOF
#!/bin/bash
[ "\${1:-}" = "-u" ] && { echo "\${FAKE_UID:-1000}"; exit 0; }
[ "\${1:-}" = "-un" ] && [ -n "\${FAKE_UNAME:-}" ] && { echo "\$FAKE_UNAME"; exit 0; }
exec "$CA_REAL_ID" "\$@"
EOF
chmod +x "$CA/bin/id"
cat > "$CA/a.conf" <<'EOF'
[defaults]
	host_label = ca
[template:hourly]
	send_schedule  = 7 * * * *
	prefix         = automated_
	prune_schedule = 9 * * * *
	pattern        = automated_
	retain         = -H24
	tier_label     = hourly
	monitor_warn   = 90m
	monitor_crit   = 3h
[dataset:tank/ca]
	use_template = hourly
EOF
sed 's/host_label = ca/host_label = cb/' "$CA/a.conf" > "$CA/b.conf"

# CA1: a non-root uid with HOME, nothing in the environment or the config about the
# alert scripts: the delegated account's own scripts, and no digest of its own.
out=$(env -u NOTIFY_SCRIPT -u WARN_SCRIPT -u DIGEST_SCRIPT -u CRON_LOG PATH="$CA/bin:$PATH" FAKE_UID=1000 HOME=/home/ca \
      REPO_DIR=/R "$GEN" -c "$CA/a.conf" 2>&1)
if printf '%s\n' "$out" | grep -q -- '--notify=/home/ca/notify-fail.sh' \
   && ! printf '%s\n' "$out" | grep -q '/root/scripts/notify-fail.sh' \
   && ! printf '%s\n' "$out" | grep -q 'alert-digest' \
   && printf '%s\n' "$out" | grep -q '/home/ca/notify-warn.sh'; then
    ok "CA1 as a non-root account the jobs name that account's own notify/warn scripts, no digest"
else
    bad "CA1 as a non-root account the jobs name that account's own notify/warn scripts, no digest" "$out"
fi

# CA2: root's --install refuses a job another account's crontab already runs. The
# spool dir holds the account's name (the first directory that exists is the one read).
if ! getent passwd nobody >/dev/null 2>&1; then
    echo "SKIP CA2/CA3 no 'nobody' account here -- verify on Linux"
else
    CAT="$CA/tabs"; mkdir -p "$CAT"; : > "$CA/spool/nobody"
    printf '%s\n' '# a human wrote this' > "$CAT/$(id -un)"
    cat > "$CAT/nobody" <<EOF
# BEGIN zfs-backup-managed (generated by gen-cron.sh)
$(REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$CA/a.conf" 2>/dev/null | grep 'zfs-job\.sh')
# END zfs-backup-managed
EOF
    ca_install() {   # <config> -> output; rc in $ca_rc
        PATH="$CA/bin:$TMPD/bin:$PATH" FAKE_UID=0 CRONTAB_DIR="$CAT" CRON_LOCK_DIR="$W_LOCKS" CRON_INVENTORY_DIR="$W_LOCKS" ZFS_CRON_SPOOL_DIRS="$CA/spool" \
            REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$1" --install 2>&1
    }
    ca_before="$(cksum < "$CAT/$(id -un)")"
    out=$(ca_install "$CA/a.conf"); ca_rc=$?
    if [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q 'already run from another account' \
       && [ "$(cksum < "$CAT/$(id -un)")" = "$ca_before" ]; then
        ok "CA2 the same job already in another account's crontab refuses the install, and nothing is written"
    else
        bad "CA2 the same job already in another account's crontab refuses the install, and nothing is written" "rc=$ca_rc $out"
    fi
    # CA3 (control): a DIFFERENT job name in the other account installs.
    out=$(ca_install "$CA/b.conf"); ca_rc=$?
    if [ "$ca_rc" -eq 0 ] && grep -q '^# BEGIN zfs-backup-managed' "$CAT/$(id -un)"; then
        ok "CA3 a different job name in the other account does not block the install (control)"
    else
        bad "CA3 a different job name in the other account does not block the install (control)" "rc=$ca_rc $out"
    fi
fi

# CA4-CA6 (REV-20261206-B02 F2, the other direction): a delegated account cannot read root's
# crontab, so it compares against the job names root PUBLISHED in the shared lock directory --
# and without that list it refuses, because it cannot prove there is no duplicate.
CAL="$TMPD/ca-locks"; CAT2="$CA/tabs2"; mkdir -p "$CAL" "$CAT2"; chmod +t "$CAL"  # sticky, as deploy.sh makes it (B02 F2)
inv_fixture "$CAL"; rm -f "$CAL/jobs.root.names"   # the index names root; its list is what CA4 lacks
ca_names() {   # <config> -> the job names gen-cron renders for it
    REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$1" 2>/dev/null \
        | grep -oE 'zfs-job\.sh "[^"]+"' | sed 's/^zfs-job\.sh "//; s/"$//' | LC_ALL=C sort -u
}
ca_install_user() {   # <config> -> output, as uid 1000
    PATH="$CA/bin:$TMPD/bin:$PATH" FAKE_UID=1000 FAKE_UNAME=causer CRONTAB_DIR="$CAT2" CRON_LOCK_DIR="$CAL" CRON_INVENTORY_DIR="$CAL" \
        REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$1" --install 2>&1
}
printf '%s\n' '# a human wrote this' > "$CAT2/causer"
ca_b="$(cksum < "$CAT2/causer")"
out=$(ca_install_user "$CA/a.conf"); ca_rc=$?
if [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q 'cannot be seen' && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ]; then
    ok "CA4 a delegated install with no list of root's jobs refuses, and nothing is written"
else
    bad "CA4 a delegated install with no list of root's jobs refuses, and nothing is written" "rc=$ca_rc $out"
fi
ca_names "$CA/a.conf" > "$CAL/jobs.root.names"
out=$(ca_install_user "$CA/a.conf"); ca_rc=$?
if [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q 'already run from another account' \
   && printf '%s' "$out" | grep -q '  root: ' && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ]; then
    ok "CA5 a delegated install of a job root's list already names refuses, whatever the minute, and nothing is written"
else
    bad "CA5 a delegated install of a job root's list already names refuses, whatever the minute, and nothing is written" "rc=$ca_rc $out"
fi
ca_names "$CA/b.conf" > "$CAL/jobs.root.names"
out=$(ca_install_user "$CA/a.conf"); ca_rc=$?
if [ "$ca_rc" -eq 0 ] && grep -q '^# BEGIN zfs-backup-managed' "$CAT2/causer" \
   && [ -s "$CAL/jobs.causer.names" ] && grep -qxF "$(ca_names "$CA/a.conf" | head -1)" "$CAL/jobs.causer.names"; then
    ok "CA6 root's list naming other jobs lets the delegated install through, and it publishes its own list (control)"
else
    bad "CA6 root's list naming other jobs lets the delegated install through, and it publishes its own list (control)" "rc=$ca_rc $out"
fi

# CA7 (B02 F2 round 2): a publication that cannot be made refuses BEFORE the crontab is written
# (a directory where the account's list goes: `mv -fT` cannot replace it).
rm -f "$CAL/jobs.causer.names"; mkdir -p "$CAL/jobs.causer.names"
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
ca_names "$CA/b.conf" > "$CAL/jobs.root.names"
out=$(ca_install_user "$CA/a.conf"); ca_rc=$?
if [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q 'before installing' && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ]; then
    ok "CA7 a job list that cannot be published refuses the install, and nothing is written"
else
    bad "CA7 a job list that cannot be published refuses the install, and nothing is written" "rc=$ca_rc $out"
fi
rmdir "$CAL/jobs.causer.names"
# CA8: a root list that is not root's own file (here a second hard link to it: a list an account
# could have linked in before the directory was sticky) is not root's list: refused, and the
# message says so. (Round 3: the lock itself is checked against root's uid, so the uid stand-in
# can no longer be moved for the list alone.)
ln "$CAL/jobs.root.names" "$CAL/.root-list-link"
out=$(ca_install_user "$CA/a.conf"); ca_rc=$?
rm -f "$CAL/.root-list-link"
if [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q 'not their account' && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ]; then
    ok "CA8 a root list not owned by root refuses the install, and nothing is written"
else
    bad "CA8 a root list not owned by root refuses the install, and nothing is written" "rc=$ca_rc $out"
fi
# CA10: an EMPTY crontab publishes an empty list, rc 0 (pipefail turned grep's "nothing found"
# into a failed publication -- every uninstall to an empty crontab then exited 1).
: > "$CAT2/causer"; rm -f "$CAL/jobs.causer.names"
out=$(PATH="$CA/bin:$TMPD/bin:$PATH" FAKE_UID=1000 FAKE_UNAME=causer CRONTAB_DIR="$CAT2" CRON_LOCK_DIR="$CAL" CRON_INVENTORY_DIR="$CAL" \
      "$GEN" --publish-inventory 2>&1); ca_rc=$?
if [ "$ca_rc" -eq 0 ] && [ -f "$CAL/jobs.causer.names" ] && [ ! -s "$CAL/jobs.causer.names" ]; then
    ok "CA10 an empty crontab publishes an empty job list (rc 0)"
else
    bad "CA10 an empty crontab publishes an empty job list (rc 0)" "rc=$ca_rc $out"
fi
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
# CA9: a lock directory without the sticky bit refuses an account's install (any member could
# delete another account's list there).
chmod -t "$CAL"
out=$(ca_install_user "$CA/a.conf"); ca_rc=$?
chmod +t "$CAL"
if [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q 'no sticky bit' && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ]; then
    ok "CA9 a lock directory without the sticky bit refuses an account's install, and nothing is written"
else
    bad "CA9 a lock directory without the sticky bit refuses an account's install" "rc=$ca_rc $out"
fi

# ---- CC1-CC10 (REV-20261206-B02 F2 round 3): the lock, the lists, the pause shapes, the choke point
# Stub level. ca_as_root is the "fake root" branch of lib-cron (id -u answers 0, id -un answers
# root), so root's crontab is the stub file $CAT2/root; the files this suite creates count as
# root's (ZFS_CRON_INVENTORY_ROOT_UID). PAUSE_STATE_DIR defaults to a directory that does not
# exist, so a root run of this suite never reads the host's real saved pauses.
ca_as_root() {
    PATH="$CA/bin:$TMPD/bin:$PATH" FAKE_UID=0 FAKE_UNAME=root PAUSE_STATE_DIR="${PAUSE_STATE_DIR:-$CA/no-pause}" \
        CRONTAB_DIR="$CAT2" CRON_LOCK_DIR="$CAL" CRON_INVENTORY_DIR="$CAL" REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" "$@" 2>&1
}
ca_job_lines() {   # the zfs-job.sh lines gen-cron renders for a.conf
    REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$CA/a.conf" 2>/dev/null | grep 'zfs-job\.sh'
}
: > "$CAT2/root"
: > "$CAL/jobs.root.names"; chmod 0644 "$CAL/jobs.root.names"
printf 'root\n' > "$CAL/inventory.accounts"; chmod 0644 "$CAL/inventory.accounts"
chmod 0644 "$CAL/cron-inventory.lock"
ca_first_job="$(ca_names "$CA/a.conf" | head -1)"

# CC1: round 3 -- an account finding NO lock refuses (it cannot create one: a lock any account
# made proves nothing), and nothing is written.
mv "$CAL/cron-inventory.lock" "$CAL/.lock-away"
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
out=$(ca_install_user "$CA/a.conf"); ca_rc=$?
mv "$CAL/.lock-away" "$CAL/cron-inventory.lock"
if [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q "not root's own" && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ]; then
    ok "CC1 an account install with no lock refuses, and nothing is written"
else
    bad "CC1 an account install with no lock refuses, and nothing is written" "rc=$ca_rc $out"
fi

# CC2: round 3 -- a lock the account could have made (group-writable) is not root's: the account
# refuses; root's publication REPLACES an invalid lock (a root-owned 0644 file, one link).
chmod 0664 "$CAL/cron-inventory.lock"
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
out=$(ca_install_user "$CA/a.conf"); ca_rc=$?
out2=$(ca_as_root --publish-inventory); ca_rc2=$?
if [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q "not root's own" && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ] \
   && [ "$ca_rc2" -eq 0 ] && [ "$(stat -c %a "$CAL/cron-inventory.lock")" = 644 ] && [ "$(stat -c %h "$CAL/cron-inventory.lock")" = 1 ]; then
    ok "CC2 a group-writable lock refuses an account's install; root's publication replaces it with a 0644 one-link file"
else
    bad "CC2 a group-writable lock refuses an account's install; root's publication replaces it with a 0644 one-link file" "rc=$ca_rc $out | root rc=$ca_rc2 $out2 mode=$(stat -c %a "$CAL/cron-inventory.lock") links=$(stat -c %h "$CAL/cron-inventory.lock")"
fi

# CC3: round 3 -- a VALID lock is never replaced (another root process may be holding it).
ca_ino="$(stat -c %i "$CAL/cron-inventory.lock")"
out=$(ca_as_root --publish-inventory); ca_rc=$?
out2=$(ca_as_root --publish-inventory); ca_rc2=$?
if [ "$ca_rc" -eq 0 ] && [ "$ca_rc2" -eq 0 ] && [ "$(stat -c %i "$CAL/cron-inventory.lock")" = "$ca_ino" ]; then
    ok "CC3 a valid lock keeps its inode across two root publications"
else
    bad "CC3 a valid lock keeps its inode across two root publications" "rc=$ca_rc/$ca_rc2 before=$ca_ino after=$(stat -c %i "$CAL/cron-inventory.lock") $out $out2"
fi

# CC3b: round 3 (counterexample pass) -- a root-owned 0600 lock no account can open is not a valid
# lock (it would refuse every account forever): the account refuses, root's publication replaces it.
chmod 0600 "$CAL/cron-inventory.lock"
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
out=$(ca_install_user "$CA/a.conf"); ca_rc=$?
out2=$(ca_as_root --publish-inventory); ca_rc2=$?
if [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q "not root's own" && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ] \
   && [ "$ca_rc2" -eq 0 ] && [ "$(stat -c %a "$CAL/cron-inventory.lock")" = 644 ]; then
    ok "CC3b a 0600 lock refuses an account's install; root's publication replaces it with a 0644 one"
else
    bad "CC3b a 0600 lock refuses an account's install; root's publication replaces it with a 0644 one" "rc=$ca_rc $out | root rc=$ca_rc2 $out2 mode=$(stat -c %a "$CAL/cron-inventory.lock")"
fi

# CC4: round 3 -- a SYMLINK where the lock goes is not a lock: the account refuses; root replaces
# the link itself (rename never follows it) and the target is left alone.
cp -p "$CAL/cron-inventory.lock" "$CAL/.real-lock"; rm -f "$CAL/cron-inventory.lock"; ln -s "$CAL/.real-lock" "$CAL/cron-inventory.lock"
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
out=$(ca_install_user "$CA/a.conf"); ca_rc=$?
out2=$(ca_as_root --publish-inventory); ca_rc2=$?
if [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q "not root's own" && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ] \
   && [ "$ca_rc2" -eq 0 ] && [ -f "$CAL/cron-inventory.lock" ] && [ ! -L "$CAL/cron-inventory.lock" ] && [ -e "$CAL/.real-lock" ]; then
    ok "CC4 a symlink lock refuses an account's install; root's publication replaces the link and leaves its target"
else
    bad "CC4 a symlink lock refuses an account's install; root's publication replaces the link and leaves its target" "rc=$ca_rc $out | root rc=$ca_rc2 $out2"
fi
rm -f "$CAL/.real-lock"

# CC5: round 3 -- the inode swapped WHILE an install waits for it: it opened and locked the old
# one, so it refuses ("was replaced while"). Needs real flock(2): the dev-machine shim locks by
# path, which cannot tell the two inodes apart.
if [ -e "$TMPD/bin/flock" ]; then
    echo "NOT RUN CC5: no real flock(1) here (the suite's path-keyed shim is in use)"
else
    printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
    rm -f "$CA/held" "$CA/swapped"
    (   exec {ca_h}<"$CAL/cron-inventory.lock"; flock "$ca_h"; : > "$CA/held"
        for _w in $(seq 1 100); do [ -e "$CA/swapped" ] && break; sleep 0.1; done
    ) &
    ca_holder=$!
    for _w in $(seq 1 100); do [ -e "$CA/held" ] && break; sleep 0.1; done
    CRON_INVENTORY_LOCK_WAIT=20 ca_install_user "$CA/a.conf" > "$CA/cc5.out" 2>&1 &
    ca_inst=$!
    sleep 1
    cp -p "$CAL/cron-inventory.lock" "$CAL/.new-lock"; mv -f "$CAL/.new-lock" "$CAL/cron-inventory.lock"
    : > "$CA/swapped"
    wait "$ca_holder"; wait "$ca_inst"; ca_rc=$?
    if [ -e "$CA/held" ] && [ "$ca_rc" -ne 0 ] && grep -q 'was replaced while' "$CA/cc5.out" && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ]; then
        ok "CC5 a lock swapped while an install waits for it refuses that install, and nothing is written"
    else
        bad "CC5 a lock swapped while an install waits for it refuses that install, and nothing is written" "held=$([ -e "$CA/held" ] && echo y || echo n) rc=$ca_rc $(cat "$CA/cc5.out")"
    fi
fi

# CC6: round 3 -- a block-PAUSED job keeps its name in root's list (the pause comments the line
# out, it does not free the name): another account's install of it still refuses.
{ echo '# BEGIN zfs-backup-managed'
  echo '# ZSA-PAUSED at 2020-01-01 -- run: deploy.sh --resume'
  ca_job_lines | sed 's/^/#ZSA-PAUSED#/'
  echo '# END zfs-backup-managed'
} > "$CAT2/root"
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
out=$(ca_as_root --publish-inventory); ca_rc=$?
out2=$(ca_install_user "$CA/a.conf"); ca_rc2=$?
if [ "$ca_rc" -eq 0 ] && grep -qxF "$ca_first_job" "$CAL/jobs.root.names" \
   && [ "$ca_rc2" -ne 0 ] && printf '%s' "$out2" | grep -q 'already run from another account' && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ]; then
    ok "CC6 a block-paused job stays in root's list and another account's install of it refuses"
else
    bad "CC6 a block-paused job stays in root's list and another account's install of it refuses" "publish rc=$ca_rc $out | install rc=$ca_rc2 $out2 | list: $(cat "$CAL/jobs.root.names")"
fi

# CC7: round 3 -- a FULL pause keeps its names: root's crontab is only the placeholder, the jobs
# are in <pause dir>/root.saved, and the list is built from there. A saved pause that cannot be
# read (here a directory) is no proof: the publication fails instead of publishing an empty list.
printf '%s\n' '# zfs-snapshot-all: PAUSED by deploy.sh --pause at 2020-01-01 -- run: deploy.sh --resume' > "$CAT2/root"
rm -rf "$CA/pause"; mkdir -p "$CA/pause"; ca_job_lines > "$CA/pause/root.saved"
: > "$CAL/jobs.root.names"; chmod 0644 "$CAL/jobs.root.names"
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
out=$(PAUSE_STATE_DIR="$CA/pause" ca_as_root --publish-inventory); ca_rc=$?
ca_listed=0; grep -qxF "$ca_first_job" "$CAL/jobs.root.names" && ca_listed=1
out2=$(ca_install_user "$CA/a.conf"); ca_rc2=$?
rm -f "$CA/pause/root.saved"; mkdir "$CA/pause/root.saved"
out3=$(PAUSE_STATE_DIR="$CA/pause" ca_as_root --publish-inventory); ca_rc3=$?
if [ "$ca_rc" -eq 0 ] && [ "$ca_listed" -eq 1 ] \
   && [ "$ca_rc2" -ne 0 ] && printf '%s' "$out2" | grep -q 'already run from another account' && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ] \
   && [ "$ca_rc3" -ne 0 ]; then
    ok "CC7 a full pause keeps its names in root's list, and an unreadable saved pause fails the publication"
else
    bad "CC7 a full pause keeps its names in root's list, and an unreadable saved pause fails the publication" "publish rc=$ca_rc listed=$ca_listed $out | install rc=$ca_rc2 $out2 | unreadable rc=$ca_rc3 $out3"
fi
rm -rf "$CA/pause"; : > "$CAT2/root"
out=$(ca_as_root --publish-inventory)

# CC8: round 3 -- the index of accounts. (a) an account in it without a list of its own, and
# (b) no index at all, are "cannot be seen" -- a refusal, not an empty list. Nothing is written.
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
printf 'root\nnobody\n' > "$CAL/inventory.accounts"; chmod 0644 "$CAL/inventory.accounts"
out=$(ca_install_user "$CA/a.conf"); ca_rc=$?
rm -f "$CAL/inventory.accounts"
out2=$(ca_install_user "$CA/a.conf"); ca_rc2=$?
printf 'root\n' > "$CAL/inventory.accounts"; chmod 0644 "$CAL/inventory.accounts"
if [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q 'cannot be seen' && printf '%s' "$out" | grep -q 'nobody' \
   && [ "$ca_rc2" -ne 0 ] && printf '%s' "$out2" | grep -q 'cannot be seen' && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ]; then
    ok "CC8 an indexed account without a list, and a missing index, both refuse the install with nothing written"
else
    bad "CC8 an indexed account without a list, and a missing index, both refuse the install with nothing written" "(a) rc=$ca_rc $out | (b) rc=$ca_rc2 $out2"
fi

# CC9: round 3 -- the choke point: cron_write itself refuses a job line when its caller does not
# hold the inventory lock (no caller is trusted to have taken it). Control: a crontab that
# starts no job needs no lock and is written.
ca_job_lines > "$CA/cc9.jobs"
printf '%s\n' '# a comment' '1 * * * * true' > "$CA/cc9.ctl"
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
out=$(PATH="$CA/bin:$TMPD/bin:$PATH" FAKE_UID=1000 FAKE_UNAME=causer CRONTAB_DIR="$CAT2" CRON_LOCK_DIR="$CAL" CRON_INVENTORY_DIR="$CAL" \
      bash -c 'source "$1"; cron_write causer "$2"; rc=$?; echo "$CRON_ERR"; exit "$rc"' _ "$LIB" "$CA/cc9.jobs" 2>&1); ca_rc=$?
ca_after="$(cksum < "$CAT2/causer")"
out2=$(PATH="$CA/bin:$TMPD/bin:$PATH" FAKE_UID=1000 FAKE_UNAME=causer CRONTAB_DIR="$CAT2" CRON_LOCK_DIR="$CAL" CRON_INVENTORY_DIR="$CAL" \
       bash -c 'source "$1"; cron_write causer "$2"; rc=$?; echo "$CRON_ERR"; exit "$rc"' _ "$LIB" "$CA/cc9.ctl" 2>&1); ca_rc2=$?
if [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q 'without holding the cross-account inventory lock' && [ "$ca_after" = "$ca_b" ] \
   && [ "$ca_rc2" -eq 0 ] && cmp -s "$CA/cc9.ctl" "$CAT2/causer"; then
    ok "CC9 cron_write refuses a job line without the inventory lock, and writes a crontab that starts no job (control)"
else
    bad "CC9 cron_write refuses a job line without the inventory lock, and writes a crontab that starts no job (control)" "rc=$ca_rc $out | control rc=$ca_rc2 $out2"
fi

# CC10: round 3 -- zfs-backup.sh's failed-install restore puts the old crontab back under the lock,
# so it refuses a job another account took meanwhile (pre-image kept by the caller). Control:
# with root's list empty the same restore is written.
sed -n '/^_restore_target_crontab() {/,/^}/p' "$REPO/zfs-backup.sh" > "$CA/rtc.fn"
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
ca_names "$CA/a.conf" > "$CAL/jobs.root.names"; chmod 0644 "$CAL/jobs.root.names"
out=$(PATH="$CA/bin:$TMPD/bin:$PATH" FAKE_UID=1000 FAKE_UNAME=causer CRONTAB_DIR="$CAT2" CRON_LOCK_DIR="$CAL" CRON_INVENTORY_DIR="$CAL" \
      bash -c 'source "$1"; source "$2"; cron_target_user() { echo causer; }; _restore_target_crontab "$3"; rc=$?; echo "$CRON_ERR"; exit "$rc"' _ "$LIB" "$CA/rtc.fn" "$CA/cc9.jobs" 2>&1); ca_rc=$?
ca_after="$(cksum < "$CAT2/causer")"
: > "$CAL/jobs.root.names"; chmod 0644 "$CAL/jobs.root.names"
out2=$(PATH="$CA/bin:$TMPD/bin:$PATH" FAKE_UID=1000 FAKE_UNAME=causer CRONTAB_DIR="$CAT2" CRON_LOCK_DIR="$CAL" CRON_INVENTORY_DIR="$CAL" \
       bash -c 'source "$1"; source "$2"; cron_target_user() { echo causer; }; _restore_target_crontab "$3"; rc=$?; echo "$CRON_ERR"; exit "$rc"' _ "$LIB" "$CA/rtc.fn" "$CA/cc9.jobs" 2>&1); ca_rc2=$?
if [ -s "$CA/rtc.fn" ] && [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q 'already run from another account' && [ "$ca_after" = "$ca_b" ] \
   && [ "$ca_rc2" -eq 0 ] && cmp -s "$CA/cc9.jobs" "$CAT2/causer"; then
    ok "CC10 the failed-install restore refuses a job another account took, and restores when none did (control)"
else
    bad "CC10 the failed-install restore refuses a job another account took, and restores when none did (control)" "rc=$ca_rc $out | control rc=$ca_rc2 $out2"
fi

# CC11: round 4 (reviewer, round 3) -- deploy.sh's generic lock repair made every *.lock 0664, the
# inventory lock included; that made the valid lock invalid, and root's provisioning then replaced
# the inode an installer was holding, so a second contender got the lock at once. Now: a held,
# valid lock goes through cron_lock_files_repair and a root publication with mode, owner and inode
# unchanged, and that publication waits for the holder (times out). The audit accepts the valid lock
# under its own rule and names a group-writable one. Needs real flock(2), as CC5.
sed -n '/^cron_lock_files_repair() {/,/^}/p; /^cron_lock_files_audit() {/,/^}/p' "$REPO/deploy.sh" > "$CA/lockfns.fn"
if [ -e "$TMPD/bin/flock" ]; then
    echo "NOT RUN CC11: no real flock(1) here (the suite's path-keyed shim is in use)"
else
    chmod 0644 "$CAL/cron-inventory.lock"
    ca_st="$(stat -c '%i %a %u %h' "$CAL/cron-inventory.lock")"
    rm -f "$CA/held" "$CA/released"
    (   exec {ca_h}<"$CAL/cron-inventory.lock"; flock "$ca_h"; : > "$CA/held"
        for _w in $(seq 1 300); do [ -e "$CA/released" ] && break; sleep 0.1; done
    ) &
    ca_holder=$!
    for _w in $(seq 1 100); do [ -e "$CA/held" ] && break; sleep 0.1; done
    ( warn() { :; }; source "$CA/lockfns.fn"; cron_lock_files_repair "$CAL" "$(id -gn)" ) >/dev/null 2>&1
    ca_st2="$(stat -c '%i %a %u %h' "$CAL/cron-inventory.lock")"
    out=$(CRON_INVENTORY_LOCK_WAIT=2 ca_as_root --publish-inventory); ca_rc=$?
    ca_st3="$(stat -c '%i %a %u %h' "$CAL/cron-inventory.lock")"
    out2=$( warn() { echo "$*"; }; source "$CA/lockfns.fn"; cron_lock_files_audit "$CAL" "$(id -gn)" 2>&1 )
    : > "$CA/released"; wait "$ca_holder"
    chmod 0664 "$CAL/cron-inventory.lock"
    out3=$( warn() { echo "$*"; }; source "$CA/lockfns.fn"; cron_lock_files_audit "$CAL" "$(id -gn)" 2>&1 ); ca_rc3=$?
    chmod 0644 "$CAL/cron-inventory.lock"
    if [ -s "$CA/lockfns.fn" ] && [ -e "$CA/held" ] && [ "$ca_st2" = "$ca_st" ] && [ "$ca_st3" = "$ca_st" ] \
       && [ "$ca_rc" -ne 0 ] && printf '%s' "$out" | grep -q 'retry once it finishes' \
       && ! printf '%s' "$out2" | grep -q 'cron-inventory.lock' \
       && [ "$ca_rc3" -ne 0 ] && printf '%s' "$out3" | grep -q "inventory lock is NOT root's own"; then
        ok "CC11 a held valid inventory lock keeps mode, owner and inode through deploy's lock repair and a root publication, which waits for it"
    else
        bad "CC11 a held valid inventory lock keeps mode, owner and inode through deploy's lock repair and a root publication, which waits for it" "before=$ca_st repair=$ca_st2 publish=$ca_st3 rc=$ca_rc $out | audit: $out2 | 0664 audit rc=$ca_rc3 $out3"
    fi
fi

# CC12: round 4 (reviewer note, round 3) -- a root publication that fails for an account removes
# that account's OLD list: a stale list is still the account's own and was still believed. Here
# root's list is stale (it omits the job) and root's saved pause is unreadable: the install of
# that job must refuse ("cannot be seen"), not pass on the stale list. Control: once the
# publication succeeds the list exists again.
printf '%s\n' '# zfs-snapshot-all: PAUSED by deploy.sh --pause at 2020-01-01 -- run: deploy.sh --resume' > "$CAT2/root"
rm -rf "$CA/pause"; mkdir -p "$CA/pause/root.saved"
: > "$CAL/jobs.root.names"; chmod 0644 "$CAL/jobs.root.names"
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
out=$(PAUSE_STATE_DIR="$CA/pause" ca_as_root --publish-inventory); ca_rc=$?
ca_gone=1; [ -e "$CAL/jobs.root.names" ] && ca_gone=0
out2=$(ca_install_user "$CA/a.conf"); ca_rc2=$?
ca_after="$(cksum < "$CAT2/causer")"
rm -rf "$CA/pause"; : > "$CAT2/root"
out3=$(ca_as_root --publish-inventory); ca_rc3=$?
if [ "$ca_rc" -ne 0 ] && [ "$ca_gone" -eq 1 ] \
   && [ "$ca_rc2" -ne 0 ] && printf '%s' "$out2" | grep -q 'cannot be seen' && [ "$ca_after" = "$ca_b" ] \
   && [ "$ca_rc3" -eq 0 ] && [ -e "$CAL/jobs.root.names" ]; then
    ok "CC12 a failed publication removes the account's stale list, so an install refuses instead of trusting it"
else
    bad "CC12 a failed publication removes the account's stale list, so an install refuses instead of trusting it" "publish rc=$ca_rc gone=$ca_gone $out | install rc=$ca_rc2 $out2 | control rc=$ca_rc3 $out3"
fi

# CC13: REV-20261206-B03 -- the host layout. The lock directory sits in the shared alert directory,
# which is 2775 (group-writable, no sticky bit) on every real host; an inventory under it was
# refused, so root could not publish and every delegated install of a new job refused (lab,
# 2026-12-06). The inventory has its own directory now: root publishes, and the account's install
# of a new job is written. Control: an inventory placed under that alert directory still refuses.
cc13() {   # <inventory dir> <uid> <uname> <gen-cron args...>
    local inv="$1" uid="$2" un="$3"; shift 3
    PATH="$CA/bin:$TMPD/bin:$PATH" FAKE_UID="$uid" FAKE_UNAME="$un" PAUSE_STATE_DIR="$CA/no-pause" \
        CRONTAB_DIR="$CAT2" CRON_LOCK_DIR="$CC13/alert/locks" CRON_INVENTORY_DIR="$inv" \
        REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" "$@" 2>&1
}
CC13="$CA/cc13"; rm -rf "$CC13"; mkdir -p "$CC13/alert/locks" "$CC13/inv"
chmod 2775 "$CC13/alert" "$CC13/alert/locks"; chmod 3775 "$CC13/inv"
: > "$CAT2/root"
printf '%s\n' '# a human wrote this' > "$CAT2/causer"
out=$(cc13 "$CC13/inv" 0 root --publish-inventory); ca_rc=$?
out2=$(cc13 "$CC13/inv" 1000 causer -c "$CA/a.conf" --install); ca_rc2=$?
ca_written=0; grep -qF "$ca_first_job" "$CAT2/causer" && ca_written=1
printf '%s\n' '# a human wrote this' > "$CAT2/causer"; ca_b="$(cksum < "$CAT2/causer")"
chmod 3775 "$CC13/alert/locks"
out3=$(cc13 "$CC13/alert/locks" 0 root --publish-inventory); ca_rc3=$?
out4=$(cc13 "$CC13/alert/locks" 1000 causer -c "$CA/a.conf" --install); ca_rc4=$?
if [ "$ca_rc" -eq 0 ] && [ -f "$CC13/inv/cron-inventory.lock" ] && [ -f "$CC13/inv/jobs.root.names" ] \
   && [ "$ca_rc2" -eq 0 ] && [ "$ca_written" -eq 1 ] && [ -f "$CC13/inv/jobs.causer.names" ] \
   && [ ! -e "$CC13/alert/locks/jobs.causer.names" ] \
   && [ "$ca_rc3" -ne 0 ] && printf '%s' "$out3" | grep -q 'without the sticky bit' \
   && [ "$ca_rc4" -ne 0 ] && [ "$(cksum < "$CAT2/causer")" = "$ca_b" ]; then
    ok "CC13 with the lock directory in a group-writable alert directory, the inventory's own directory lets root publish and the account install; under that directory it still refuses"
else
    bad "CC13 with the lock directory in a group-writable alert directory, the inventory's own directory lets root publish and the account install; under that directory it still refuses" "publish rc=$ca_rc $out | install rc=$ca_rc2 written=$ca_written $out2 | control publish rc=$ca_rc3 $out3 | control install rc=$ca_rc4 $out4"
fi
rm -rf "$CC13"; : > "$CAT2/root"; printf '%s\n' '# a human wrote this' > "$CAT2/causer"
: > "$CAL/jobs.root.names"; chmod 0644 "$CAL/jobs.root.names"

# CB1-CB4 (B02 F2 round 2): REAL permissions -- root and a second real account (nobody), a lock
# directory any of them may write (2777, as the 2775 group directory is for its members), no
# stand-in uid. Only as root: the CI runner is not root, the pve9 run of this suite is.
CB_USER=nobody
if [ "$(id -u)" -ne 0 ] || ! command -v runuser >/dev/null 2>&1 || ! id -u "$CB_USER" >/dev/null 2>&1 \
   || ! command -v flock >/dev/null 2>&1; then
    echo "NOT RUN CB1-CB4: they need root, runuser, real flock and the account '$CB_USER'"
else
    CB=$(mktemp -d /tmp/cb.XXXXXX); chmod 0755 "$CB"
    mkdir -p "$CB/locks" "$CB/tabs" "$CB/bin" "$CB/repo" "$CB/spool" "$CB/pause"
    chmod 2777 "$CB/locks"; chmod 1777 "$CB/tabs"; : > "$CB/spool/$CB_USER"   # sticky comes from root's first lock
    runuser -u "$CB_USER" -- sh -c ": > '$CB/tabs/$CB_USER'"   # its (empty) crontab, its own file
    tar -C "$REPO" --exclude=.git -cf - . | tar -C "$CB/repo" -xf -; chmod -R a+rX "$CB/repo"
    cp "$TMPD/bin/crontab" "$CB/bin/crontab"; chmod 0755 "$CB/bin" "$CB/bin/crontab"
    cp "$CA/a.conf" "$CB/a.conf"; chmod 0644 "$CB/a.conf"
    cb_names() { ca_names "$CB/a.conf"; }
    cb_as() {   # <root|user> <gen-cron args...> -- no stand-in uid, no inherited environment
        local who="$1"; shift
        local envv=(PATH="$CB/bin:/usr/sbin:/usr/bin:/sbin:/bin" HOME="$CB" CRONTAB_DIR="$CB/tabs" CRON_LOCK_DIR="$CB/locks" CRON_INVENTORY_DIR="$CB/locks"
                    ZFS_CRON_SPOOL_DIRS="$CB/spool" PAUSE_STATE_DIR="$CB/pause" GEN_CRON_LOCKFILE="$CB/locks/gen.$who.lock" CRON_INVENTORY_LOCK_WAIT=20
                    REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L)
        if [ "$who" = root ]; then env -i "${envv[@]}" bash "$CB/repo/gen-cron.sh" "$@"
        else runuser -u "$who" -- env -i "${envv[@]}" bash "$CB/repo/gen-cron.sh" "$@"; fi
    }
    cb_block() { [ -f "$CB/tabs/$1" ] && grep -q '^# BEGIN zfs-backup-managed' "$CB/tabs/$1"; }

    # CB1: root installs J; the account's install of J refuses -- the root side of the check
    # (crontabs read) and the account side (root's list, owned by uid 0) agree.
    out=$(cb_as root -c "$CB/a.conf" --install 2>&1); r1=$?
    out2=$(cb_as "$CB_USER" -c "$CB/a.conf" --install 2>&1); r2=$?
    if [ "$r1" -eq 0 ] && [ "$(stat -c %u "$CB/locks/jobs.root.names" 2>/dev/null)" = 0 ] \
       && [ "$r2" -ne 0 ] && printf '%s' "$out2" | grep -q 'already run from another account' && ! cb_block "$CB_USER"; then
        ok "CB1 real accounts: root runs J, the account's install of J refuses, nothing written for it"
    else
        bad "CB1 real accounts: root runs J, the account's install of J refuses" "root rc=$r1 $out" "acct rc=$r2 $out2"
    fi

    # CB2: root's install made the directory sticky; the account can neither delete root's list nor
    # rename root's lock over it, and its install of J still refuses.
    runuser -u "$CB_USER" -- sh -c "rm -f '$CB/locks/jobs.root.names'" 2>/dev/null; rm_rc=$?
    runuser -u "$CB_USER" -- sh -c "mv -f '$CB/locks/cron-inventory.lock' '$CB/locks/jobs.root.names'" 2>/dev/null; mv_rc=$?
    out2=$(cb_as "$CB_USER" -c "$CB/a.conf" --install 2>&1); r2=$?
    if [ -k "$CB/locks" ] && [ "$rm_rc" -ne 0 ] && [ "$mv_rc" -ne 0 ] && [ "$(stat -c %u "$CB/locks/jobs.root.names")" = 0 ] \
       && [ "$r2" -ne 0 ] && ! cb_block "$CB_USER"; then
        ok "CB2 sticky lock directory: the account cannot delete or replace root's list, and its install of J refuses"
    else
        bad "CB2 sticky lock directory: the account cannot delete or replace root's list" "sticky=$([ -k "$CB/locks" ] && echo y) rm=$rm_rc mv=$mv_rc rc=$r2 $out2" "$(ls -l "$CB/locks")"
    fi

    # CB3: on a directory that is NOT sticky (a host deploy.sh has not touched since) the account's
    # install refuses; root's next lock sets the bit.
    chmod -t "$CB/locks"
    out2=$(cb_as "$CB_USER" -c "$CB/a.conf" --install 2>&1); r2=$?
    cb_as root --publish-inventory >/dev/null 2>&1
    if [ "$r2" -ne 0 ] && printf '%s' "$out2" | grep -q 'no sticky bit' && ! cb_block "$CB_USER" && [ -k "$CB/locks" ]; then
        ok "CB3 a lock directory without the sticky bit refuses the account's install; root's publication sets it"
    else
        bad "CB3 a lock directory without the sticky bit refuses the account's install" "rc=$r2 $out2" "$(ls -ld "$CB/locks")"
    fi

    # CB4: two installs of J at once, root's and the account's. Root's is held in the middle of its
    # write (the inventory lock taken, its list not yet naming J); the account's starts then. It must
    # wait and then see J -- before the lock, it checked the old list and installed J as well.
    cb_as root --uninstall >/dev/null 2>&1; rm -f "$CB/locks/jobs.root.names" "$CB/locks/jobs.root.names".*
    cb_as root --publish-inventory >/dev/null 2>&1
    cb_names > "$CB/j.names"; chmod 0644 "$CB/j.names"
    [ -e "$CB/locks/cron-inventory.lock" ] || install -m 0644 -o root /dev/null "$CB/locks/cron-inventory.lock"   # old code never creates it
    (   exec {hold}<"$CB/locks/cron-inventory.lock"; flock "$hold"
        : > "$CB/held"; sleep 3
        install -m 0644 -o root "$CB/j.names" "$CB/locks/jobs.root.names"   # root's write lands
    ) &
    holder=$!
    for _w in $(seq 1 100); do [ -e "$CB/held" ] && break; sleep 0.1; done   # bounded: on code without the lock nothing waits
    cb_as "$CB_USER" -c "$CB/a.conf" --install > "$CB/acct.out" 2>&1 &
    acct=$!
    sleep 1; waited=0; kill -0 "$acct" 2>/dev/null && waited=1
    wait "$holder"; wait "$acct"; r2=$?
    if [ "$waited" -eq 1 ] && [ "$r2" -ne 0 ] && grep -q 'already run from another account' "$CB/acct.out" && ! cb_block "$CB_USER"; then
        ok "CB4 two installs of J at once: the account's waits for root's and then refuses J"
    else
        bad "CB4 two installs of J at once: the account's waits for root's and then refuses J" "waited=$waited rc=$r2 $(cat "$CB/acct.out")"
    fi

    # CB5 (REV-20261206-B02 F2 round 3): the FIRST deploy over an existing delegated install -- the
    # account installed with an older version, so no list and no index exist. Root's publication
    # builds them from the account's crontab (the list owned by the account, its own file), and root's
    # install of the same job then refuses.
    cb_lines() { REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$CB/a.conf" 2>/dev/null | grep 'zfs-job\.sh'; }
    cb_first="$(cb_names | head -1)"
    : > "$CB/spool/$CB_USER"   # the account has a crontab in cron's spool
    cb_as root --uninstall >/dev/null 2>&1
    rm -f "$CB/locks"/jobs.*.names "$CB/locks/inventory.accounts"
    { echo '# BEGIN zfs-backup-managed (written by an older version)'; cb_lines; echo '# END zfs-backup-managed'; } \
        | runuser -u "$CB_USER" -- sh -c "cat > '$CB/tabs/$CB_USER'"
    out=$(cb_as root --publish-inventory 2>&1); r1=$?
    out2=$(cb_as root -c "$CB/a.conf" --install 2>&1); r2=$?
    if [ "$r1" -eq 0 ] && [ "$(stat -c %u "$CB/locks/jobs.$CB_USER.names" 2>/dev/null)" = "$(id -u "$CB_USER")" ] \
       && grep -qxF "$cb_first" "$CB/locks/jobs.$CB_USER.names" && grep -qxF "$CB_USER" "$CB/locks/inventory.accounts" \
       && [ "$r2" -ne 0 ] && printf '%s' "$out2" | grep -q 'already run from another account' && ! cb_block root; then
        ok "CB5 first deploy over a delegated install: root's publication builds the account's own list and the index, and root's install of its job refuses"
    else
        bad "CB5 first deploy over a delegated install: root's publication builds the account's own list and the index, and root's install of its job refuses" "publish rc=$r1 $out | install rc=$r2 $out2" "$(ls -l "$CB/locks")"
    fi
    runuser -u "$CB_USER" -- sh -c ": > '$CB/tabs/$CB_USER'"
    cb_as root --publish-inventory >/dev/null 2>&1

    # CB6 (REV-20261206-B02 F2 round 3): no gap across a pause, real permissions. Root's block is turned
    # into the shape deploy.sh --pause leaves (header after BEGIN, every body line prefixed); root's
    # list still names the job, so the account's install refuses.
    cb_as root --uninstall >/dev/null 2>&1
    out=$(cb_as root -c "$CB/a.conf" --install 2>&1); r1=$?
    cb_tmp=$(mktemp "$CB/paused.XXXXXX")
    awk '/^# BEGIN zfs-backup-managed/ { print; print "# ZSA-PAUSED at 2020-01-01 -- run: deploy.sh --resume"; inb = 1; next }
         /^# END zfs-backup-managed/ { inb = 0 }
         inb { print "#ZSA-PAUSED#" $0; next }
         { print }' "$CB/tabs/root" > "$cb_tmp" && cat "$cb_tmp" > "$CB/tabs/root"
    rm -f "$cb_tmp"
    out2=$(cb_as root --publish-inventory 2>&1); r2=$?
    out3=$(cb_as "$CB_USER" -c "$CB/a.conf" --install 2>&1); r3=$?
    if [ "$r1" -eq 0 ] && grep -q '^#ZSA-PAUSED#' "$CB/tabs/root" && [ "$r2" -eq 0 ] \
       && [ "$r3" -ne 0 ] && printf '%s' "$out3" | grep -q 'already run from another account' && ! cb_block "$CB_USER"; then
        ok "CB6 a block-paused job of root's still refuses the account's install of it (no reservation gap across a pause)"
    else
        bad "CB6 a block-paused job of root's still refuses the account's install of it (no reservation gap across a pause)" "install rc=$r1 $out | publish rc=$r2 $out2 | account rc=$r3 $out3" "$(cat "$CB/tabs/root")"
    fi
    : > "$CB/tabs/root"
    cb_as root --publish-inventory >/dev/null 2>&1

    # CB7 (REV-20261206-B02 F2 round 3): account-first on a fresh directory -- the lock is the
    # account's own file (it created it first): it refuses; root's publication then replaces it with
    # a root-owned one, and the account can neither delete nor rename it (sticky directory).
    rm -f "$CB/locks/cron-inventory.lock"
    runuser -u "$CB_USER" -- sh -c ": > '$CB/locks/cron-inventory.lock'"
    out=$(cb_as "$CB_USER" -c "$CB/a.conf" --install 2>&1); r1=$?
    out2=$(cb_as root --publish-inventory 2>&1); r2=$?
    runuser -u "$CB_USER" -- rm -f "$CB/locks/cron-inventory.lock" 2>/dev/null; rm_rc=$?
    if [ "$r1" -ne 0 ] && printf '%s' "$out" | grep -q "not root's own" && [ "$r2" -eq 0 ] \
       && [ "$(stat -c %u "$CB/locks/cron-inventory.lock" 2>/dev/null)" = 0 ] && [ "$rm_rc" -ne 0 ] && [ -e "$CB/locks/cron-inventory.lock" ]; then
        ok "CB7 an account-made lock refuses its install; root's publication replaces it and the account cannot remove the root-owned one"
    else
        bad "CB7 an account-made lock refuses its install; root's publication replaces it and the account cannot remove the root-owned one" "account rc=$r1 $out | publish rc=$r2 $out2 | rm rc=$rm_rc" "$(ls -l "$CB/locks")"
    fi
    rm -rf "$CB"
fi

# ---- X. the emitted job line witnesses its own run --------------------------
#
# Found live 2026-08-17. On 2026-08-09 pve2's weekly job for CT 103 fired and
# left NO trace in ANY of this project's three instruments at once: nothing in
# cron.log, no record in the stats log (so it never reached emit_stats, which
# fires even for skipped_lock/skipped_paused), and no failure mail (rc was never
# non-zero). The dataset went 14 days without a weekly copy; check-snap-age
# going CRITICAL five days later was the only reason anyone found out.
#
# Every instrument lives INSIDE the engine, so a run that dies before the engine
# starts is invisible to all of them simultaneously. Only the cron line itself
# can witness that, which is what section X pins.

X_CONF="$TMPD/x.conf"
cat > "$X_CONF" <<'EOF'
[defaults]
	host_label = x
[template:hourly]
	send_schedule  = 7 * * * *
	prefix         = automated_
	prune_schedule = 9 * * * *
	pattern        = automated_
	retain         = -H24
	tier_label     = hourly
	monitor_warn   = 90m
	monitor_crit   = 3h
[dataset:tank/x]
	use_template = hourly
EOF

X_OUT=$(REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L \
        "$GEN" -c "$X_CONF" 2>/dev/null)

# X0: this config emits exactly two engine lines (one backup, one prune). Pinned
# as a LITERAL, because every other assertion in this section is a count and a
# count of nothing satisfies most of them: an empty $X_OUT has no missing
# markers, no bare mktemp and no stray '%', so X1/X4/X5 all go green while
# proving nothing whatsoever. That is not hypothetical -- running section X
# against an older gen-cron.sh through $GEN did exactly this, and the four
# spurious passes looked identical to real ones.
x_jobs=$(printf '%s\n' "$X_OUT" | grep -cE '(snapsend|snapget|delsnaps)\.sh')
check "X0 the probe config really did emit its engine lines" "2" "$x_jobs"

# X1: every line that RUNS an engine goes through the envelope, and carries a
# label. Counted, not grepped for presence: one wrapped line out of two would
# pass a presence check and leave the other mute.
#
# THE MARKERS ARE NO LONGER IN THE LINE. Since 2026-08-30 the envelope is
# zfs-job.sh -- 336 characters repeated in every job had put an ordinary host
# at 890 of cron's 1000-byte limit -- so BEGIN/END are written at RUN time.
# What the line can still be asked is that every engine job is wrapped; that
# the markers and the rc actually appear is asserted by EXECUTION in X6 below,
# which is a stronger claim than the grep it replaces.
x_wrapped=$(printf '%s\n' "$X_OUT" | grep -cE '/zfs-job[.]sh "[^"]+" ')
check "X1 every engine job line goes through the envelope, with a label" \
      "jobs=2 wrapped=2" \
      "jobs=$x_jobs wrapped=$x_wrapped"

# X2: the line hands the envelope everything it needs -- where to log, whom to
# call, how much detail. Without any one of them the envelope silently falls
# back to ITS OWN defaults, which are derived from where it sits and are not
# necessarily this config's paths: the job would run and its record would go
# somewhere nobody is reading.
x_flags=$(printf '%s\n' "$X_OUT" | grep -cE ' --log=[^ ]+ --notify=[^ ]+ --detail=[0-9]+ -- ')
check "X2 the envelope is told the log, the notify script and the detail depth" \
      "2" "$x_flags"

# X3: the monitor line is deliberately NOT marked. It runs every 15 minutes and
# already reports its own state through the rc arms; marking it would add ~192
# lines a day per dataset to cron.log and drown the signal X1 exists to give.
x_mon=$(printf '%s\n' "$X_OUT" | grep 'check-snap-age' | grep -c 'ZFS-JOB')
check "X3 the monitor line is deliberately left unmarked" "0" "$x_mon"

# X4: no bare `e=$(mktemp);`. When mktemp fails that leaves $e EMPTY, an empty
# redirect target makes `2>"$e"` fail, and a failed redirection means the engine
# never runs at all -- silently. That is a mechanism which reproduces the
# 2026-08-09 signature exactly (proved in X6 below).
case "$X_OUT" in
    *'e=$(mktemp);'*) bad "X4 mktemp failure cannot silently swallow the run" "bare 'e=\$(mktemp);' is back" ;;
    *) ok "X4 mktemp failure cannot silently swallow the run" ;;
esac

# X5: no unescaped '%' anywhere in the block. cron reads '%' as end-of-command
# plus stdin, so one stray format string truncates the job it appears in -- and
# the truncated line still installs cleanly and still looks right in `crontab -l`
# to anyone not counting characters.
x_pct=$(printf '%s\n' "$X_OUT" | grep -v '^#' | grep -c '%')
check "X5 no unescaped % in the emitted block" "0" "$x_pct"

# X6: the property itself, executed rather than pattern-matched -- and executed
# against a mktemp that FAILS, since a probe under a working mktemp passes for
# every shape and so proves nothing.
#
# THE ENVELOPE IS A SCRIPT NOW, so the line is regenerated with REPO_DIR
# pointing at a directory holding the REAL zfs-job.sh beside a stub engine.
# That is closer to the intent this case always had than the sed it replaces:
# swapping the engine path textually only ever existed to leave the rest of the
# line untouched, and a sed that stops matching leaves the whole thing running
# against nothing -- engine=0, markers=0, silently, which is the exact
# signature X6 exists to catch. It has now caught it twice, both times as its
# own harness rotting rather than the code.
X_W="$TMPD/x-work"; mkdir -p "$X_W/bin" "$X_W/repo"
printf '#!/usr/bin/env bash\nexit 1\n' > "$X_W/bin/mktemp"; chmod +x "$X_W/bin/mktemp"
printf '#!/usr/bin/env bash\necho \"engine ran\" >&2\nexit 0\n' > "$X_W/repo/snapsend.sh"
chmod +x "$X_W/repo/snapsend.sh"
cp "$REPO/zfs-job.sh" "$X_W/repo/zfs-job.sh"; chmod +x "$X_W/repo/zfs-job.sh"
X_LOG="$X_W/cron.log"

X_OUT6=$(REPO_DIR="$X_W/repo" NOTIFY_SCRIPT=/bin/true WARN_SCRIPT=/bin/true DIGEST_SCRIPT=none \
         CRON_LOG="$X_LOG" bash "$GEN" -c "$TMPD/x.conf" 2>&1)
x_line=$(printf '%s\n' "$X_OUT6" | grep 'snapsend.sh' | head -1 |
         sed -e 's|^[^ ]* [^ ]* [^ ]* [^ ]* [^ ]* ||')
: > "$X_LOG"
( PATH="$X_W/bin:$PATH"; eval "$x_line" ) >/dev/null 2>&1
x_ran=$(grep -c 'engine ran' "$X_LOG" 2>/dev/null); x_ran="${x_ran:-0}"
x_marks=$(grep -c 'ZFS-JOB' "$X_LOG" 2>/dev/null); x_marks="${x_marks:-0}"
check "X6 a failing mktemp no longer swallows the run" \
      "engine=1 markers=2" "engine=$x_ran markers=$x_marks"

# X7: the positive control. The OLD shape under the IDENTICAL failure must come
# out mute -- engine never run, log empty. Without this X6 could be green
# because the stub engine is easy to run, not because the fallback works.
X_OLDLOG="$X_W/old.log"; : > "$X_OLDLOG"
x_old='e=$(mktemp); '"$X_W"'/engine.sh 2>"$e"; rc=$?; cat "$e" >>'"$X_OLDLOG"'; rm -f "$e"'
( PATH="$X_W/bin:$PATH"; eval "$x_old" ) >/dev/null 2>&1
x_old_ran=$(grep -c 'engine ran' "$X_OLDLOG" 2>/dev/null); x_old_ran="${x_old_ran:-0}"
check "X7 control: the old shape IS mute under the same failure" \
      "engine=0" "engine=$x_old_ran"

# X8/X9: exit 75 is not a failure (owner, 2026-10-06), and since 2026-11-25 not a
# warning mail either (owner rule: a skip is information, the daily report says it).
# The engines exit 75 when the previous run still holds the lock; the REAL zfs-job.sh
# calls NEITHER script for it -- and a real failure still goes to the failure script only.
X_N="$X_W/notes"; mkdir -p "$X_N"
printf '#!/bin/sh\necho "FAIL|$1" >> %s/calls\n' "$X_N" > "$X_N/notify-fail.sh"
printf '#!/bin/sh\necho "WARN|$1" >> %s/calls\n' "$X_N" > "$X_N/notify-warn.sh"
printf '#!/bin/sh\necho "skipping this run" >&2\nexit "$1"\n' > "$X_N/engine.sh"
chmod +x "$X_N/notify-fail.sh" "$X_N/notify-warn.sh" "$X_N/engine.sh"
: > "$X_N/calls"
bash "$REPO/zfs-job.sh" "lbl" --log="$X_N/log" --notify="$X_N/notify-fail.sh" -- "$X_N/engine.sh" 75
check "X8 exit 75 calls neither notify-warn.sh nor notify-fail (a skip is in the report, no mail)" \
      "" "$(cat "$X_N/calls")"
check "X8b ...and the END marker still records the real status" \
      "1" "$(grep -c 'ZFS-JOB END lbl rc=75' "$X_N/log")"
: > "$X_N/calls"
bash "$REPO/zfs-job.sh" "lbl" --log="$X_N/log" --notify="$X_N/notify-fail.sh" -- "$X_N/engine.sh" 1
check "X9 control: exit 1 still goes to notify-fail.sh only" "FAIL|lbl" "$(cat "$X_N/calls")"
# A-W3 (audit 2026-12-04): a failed run whose notify script is missing left only the END
# marker -- no alert and no word that none went out. The log now says so.
: > "$X_N/calls"; : > "$X_N/log"
bash "$REPO/zfs-job.sh" "lbl" --log="$X_N/log" --notify="$X_N/no-such-notify.sh" -- "$X_N/engine.sh" 1
check "A-W3 a failure with no notify script says ALERT NOT SENT in the log" \
      "1" "$(grep -c 'ALERT NOT SENT -- lbl failed (rc=1)' "$X_N/log")"
# A-W3b: the same for exit 8 (snapshots without quiescing the guest) with no warnings script.
: > "$X_N/calls"; : > "$X_N/log"
bash "$REPO/zfs-job.sh" "lbl" --log="$X_N/log" --notify="$X_N/notify-fail.sh" --warn="$X_N/no-such-warn.sh" -- "$X_N/engine.sh" 8
check "A-W3b exit 8 with no warnings script says WARNING NOT SENT in the log, and no failure alert" \
      "1|" "$(grep -c 'WARNING NOT SENT -- lbl ran without quiescing the guest (rc=8)' "$X_N/log")|$(cat "$X_N/calls")"
# A-G1 (audit 2026-12-04): `gen-cron.sh -c` with no value spun forever (shift 2 with one argument).
timeout 20 bash "$GEN" -c >/dev/null 2>&1; g1_rc=$?
check "A-G1 gen-cron.sh -c with no value refuses (rc 1) instead of looping" "1" "$g1_rc"
# A-S1b (audit 2026-12-04): monitor thresholds with a leading zero were octal -- 030m was 24 min.
csa_fn="$(sed -n '/^parse_duration() {/,/^}/p' "$REPO/check-snap-age.sh")"
check "A-S1b check-snap-age: 030m is 30 minutes, 08h is 8 hours (decimal, not octal)" \
      "1800 28800" "$(bash -c "$csa_fn"'
printf "%s %s" "$(parse_duration 030m)" "$(parse_duration 08h)"' 2>&1)"
# X9b (U159): exit 8 -- snapshots taken without quiescing the guest -- is a warning too.
: > "$X_N/calls"
bash "$REPO/zfs-job.sh" "lbl" --log="$X_N/log" --notify="$X_N/notify-fail.sh" -- "$X_N/engine.sh" 8
check "X9b exit 8 calls notify-warn.sh (without quiescing), never notify-fail" \
      "WARN|lbl -- without quiescing the guest (rc=8)" "$(cat "$X_N/calls")"
# X9c-X9f (#50): a good run that names a dataset it did not copy is a WARNING of its own.
cat > "$X_N/nc.sh" <<'NC'
#!/bin/bash
for ((i = 0; i < $2; i++)); do
    echo "NOT COPIED: tank/vm-$i -- it holds only snapshots of skipped families (-E)" >&2
    echo "NOT COPIED: tank/vm-$i -- it holds only snapshots of skipped families (-E)" >&2
done
for ((i = 0; i < 12; i++)); do echo "later line $i" >&2; done
exit "$1"
NC
sed 's/echo "WARN|$1"/printf "WARN|%s|%s\n" "$1" "$2"/' "$X_N/notify-warn.sh" > "$X_N/w" && cat "$X_N/w" > "$X_N/notify-warn.sh"
nc_run() { : > "$X_N/calls"; bash "$REPO/zfs-job.sh" "lbl" --log="$X_N/log" --notify="$X_N/notify-fail.sh" -- bash "$X_N/nc.sh" "$@"; cat "$X_N/calls"; }
check "X9c rc 0 and a dataset not copied (said twice, far from the end): one WARNING naming it once" \
      "WARN|lbl -- datasets not copied|NOT COPIED: tank/vm-0 -- it holds only snapshots of skipped families (-E)" "$(nc_run 0 1)"
check "X9d nothing named: no call (control)" "" "$(nc_run 0 0)"
check "X9e rc 8: the quiesce WARNING and this one, both" "1 1 0"       "$(nc_run 8 1 >/dev/null; grep -c 'without quiescing' "$X_N/calls") $(grep -c 'datasets not copied' "$X_N/calls") $(grep -c '^FAIL' "$X_N/calls")"
check "X9f a failed run is an alert, no second call" "FAIL|lbl" "$(nc_run 1 1)"
check "X9g more than 20: the first 20 and the count of the rest" "20 1"       "$(nc_run 0 23 >/dev/null; grep -c 'NOT COPIED: ' "$X_N/calls") $(grep -c '^\.\.\. and 3 more' "$X_N/calls")"
# 2026-10-12: started by a human (run-replicas, F8 on F2) the wrapper hands back the
# command's status; for cron (variable unset) it stays 0.
ZFS_JOB_PROPAGATE_RC=1 bash "$REPO/zfs-job.sh" "lbl" --log="$X_N/log" --notify="$X_N/notify-fail.sh" -- "$X_N/engine.sh" 3; x10=$?
bash "$REPO/zfs-job.sh" "lbl" --log="$X_N/log" --notify="$X_N/notify-fail.sh" -- "$X_N/engine.sh" 3; x10c=$?
check "X10 ZFS_JOB_PROPAGATE_RC=1 exits with the command's rc; unset (cron) exits 0" "3:0" "$x10:$x10c"
# X11 (U18, 2026-11-18): cron starts every job with PATH=/usr/bin:/bin, and ZFS before
# 2.1 (PVE 6.4, Debian 10) has zfs/zpool only in /sbin and /usr/sbin -- every job of the
# delegated account died "zfs: command not found". The wrapper must hand its command a
# PATH holding both; an already complete PATH is left as it was.
printf '#!/bin/sh\necho "$PATH" > %s/path\n' "$X_N" > "$X_N/showpath.sh"; chmod +x "$X_N/showpath.sh"
env -i PATH=/usr/bin:/bin HOME="$X_N" /bin/bash "$REPO/zfs-job.sh" "lbl" --log="$X_N/log" --notify="$X_N/notify-fail.sh" -- "$X_N/showpath.sh"
check "X11 zfs-job.sh under cron's PATH gives its command /usr/sbin and /sbin" \
      "/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin" "$(cat "$X_N/path")"
env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin HOME="$X_N" /bin/bash "$REPO/zfs-job.sh" "lbl" --log="$X_N/log" --notify="$X_N/notify-fail.sh" -- "$X_N/showpath.sh"
check "X11b a PATH that already holds them is not changed" \
      "/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin" "$(cat "$X_N/path")"
# X11c: the scripts cron calls directly (not through zfs-job.sh) carry the same line.
# A new script called straight from a crontab line belongs on this list.
U18_LINE='for _u18 in /usr/local/sbin /usr/sbin /sbin; do case ":${PATH:-}:" in *":$_u18:"*) ;; *) PATH="${PATH:-/usr/bin:/bin}:$_u18" ;; esac; done; unset _u18; export PATH'
u18_miss=""
for f in zfs-job.sh check-snap-age.sh zfs-media-gate.sh update-control.sh hostscripts/alert-digest.sh \
         hostscripts/capacity-guard.sh hostscripts/growth-guard.sh hostscripts/check-pool-capacity.sh; do
    grep -qxF -- "$U18_LINE" "$REPO/$f" || u18_miss="$u18_miss $f"
done
check "X11c every script cron starts directly widens PATH for zfs/zpool" "" "$u18_miss"

# ===========================================================================
# PG. PVE GUEST GUARD (owner 2026-10-28, 1.0.x). zfs-job.sh --pve-guests=HOST:IDS
# runs the command only where the guests' configs say they run (/etc/pve/nodes);
# a guest under another node of this cluster -> NOT RUN, END rc=76, notify-fail.sh.
# Unknown is not decided: no cluster, a host that is no node, a guest defined
# nowhere -> the command runs as before. The fake cluster: pveA (this host,
# /etc/pve/local -> nodes/pveA) holds VM 101, pveB holds CT 102.
PG="$TMPD/pveguard"; mkdir -p "$PG/nodes/pveA/qemu-server" "$PG/nodes/pveA/lxc" "$PG/nodes/pveB/qemu-server" "$PG/nodes/pveB/lxc"
: > "$PG/nodes/pveA/qemu-server/101.conf"; : > "$PG/nodes/pveB/lxc/102.conf"
ln -s nodes/pveA "$PG/local"
printf '#!/bin/sh\necho "FAIL|$1|$2" >> %s/calls\n' "$PG" > "$PG/notify-fail.sh"; chmod +x "$PG/notify-fail.sh"
pg_run() {   # [--pve-guests=...] -> "rc ran" ; the command appends to $PG/ran
    : > "$PG/ran"
    ZFS_JOB_PVE_NODES="${PG_NODES:-$PG/nodes}" ZFS_JOB_PVE_LOCAL="$PG/local" ZFS_JOB_PROPAGATE_RC=1 \
        bash "$REPO/zfs-job.sh" "lbl" --log="$PG/log" --notify="$PG/notify-fail.sh" "$@" -- sh -c "echo ran >> '$PG/ran'"
    echo "$? $(wc -l < "$PG/ran" | tr -d ' ')"
}
: > "$PG/calls"
check "PG1 local guest that runs here: the command runs"            "0 1"  "$(pg_run --pve-guests=:101)"
check "PG2 local guest that runs on another node: NOT RUN, rc 76"   "76 0" "$(pg_run --pve-guests=:102)"
check "PG3 remote guest on the host the line names: runs"           "0 1"  "$(pg_run --pve-guests=pveB:102)"
check "PG4 one of two guests moved (account@host spec): NOT RUN"   "76 0" "$(pg_run --pve-guests=zbk@pveB:101,102)"
check "PG5 a guest defined nowhere (destroyed): runs"               "0 1"  "$(pg_run --pve-guests=:999)"
check "PG6 a host that is no node of this cluster: not decided, runs" "0 1" "$(pg_run --pve-guests=other:101)"
check "PG7 no --pve-guests: runs"                                   "0 1"  "$(pg_run)"
check "PG8 not a cluster member (no /etc/pve/nodes): runs"          "0 1"  "$(PG_NODES="$PG/none" pg_run --pve-guests=:102)"
check "PG9 the refusals reached notify-fail.sh, naming guest and node" "2" \
      "$(grep -c '^FAIL|lbl|zfs-job: NOT RUN -- guest 10[12] runs on pve[AB], not on pve[AB]' "$PG/calls")"
check "PG9b ...and the END marker records rc=76" "2" "$(grep -c 'ZFS-JOB END lbl rc=76' "$PG/log")"

# PG10-PG14: the generator marks only live SOURCE guest disks. Two guests and a
# second disk of one of them, a plain dataset, a passive (-e) copy of a replica
# and a guest with the guard switched off; an inline prune on the same tier.
cat > "$PG/g.conf" <<'EOF'
[defaults]
	host_label = pg
	dst        = backup/pg
[template:hourly]
	send_schedule  = 59 * * * *
	prefix         = automated_
	prune_schedule = 5 * * * *
	pattern        = automated_
	retain         = -H24
[dataset:tank/vm-201-disk-0]
	use_template = hourly
	notify       = vm201
[dataset:tank/vm-201-disk-1]
	use_template = hourly
	notify       = vm201
[dataset:tank/vm-202-disk-0]
	use_template = hourly
	notify       = vm202
[dataset:tank/plain]
	use_template = hourly
	notify       = plain
[dataset:tank/subvol-203-disk-0]
	use_template = hourly
	flags        = -e
	notify       = ct203
[dataset:tank/vm-204-disk-0]
	use_template    = hourly
	pve_guest_guard = no
	notify          = vm204
EOF
pg_out="$(bash "$GEN" -c "$PG/g.conf" 2>&1)"
pg_send() { printf '%s\n' "$pg_out" | grep '^59 ' | grep -F -- "$1"; }
pg_prune() { printf '%s\n' "$pg_out" | grep '^5 ' | grep -F -- "$1"; }
check "PG10 two disks of guest 201 share one line, marked :201; guest 202 has its own, marked :202" "1 1 0" \
      "$(pg_send '"tank/vm-201-disk-0,tank/vm-201-disk-1"' | grep -c -- '--pve-guests=:201 ') $(pg_send '"tank/vm-202-disk-0"' | grep -c -- '--pve-guests=:202 ') $(pg_send 'vm-202' | grep -c 'vm-201')"
check "PG11 a plain dataset, a passive -e copy and a guest with pve_guest_guard = no carry no mark" "0 0 0" \
      "$(pg_send '"tank/plain"' | grep -c -- '--pve-guests') $(pg_send 'subvol-203' | grep -c -- '--pve-guests') $(pg_send 'vm-204' | grep -c -- '--pve-guests')"
check "PG12 the inline prune of a guest's disks is marked like its send" "1 1" \
      "$(pg_prune 'tank/vm-201-disk-0' | grep -c -- '--pve-guests=:201 ') $(pg_prune 'tank/vm-202-disk-0' | grep -c -- '--pve-guests=:202 ')"
check "PG13 the inline prune of a plain dataset carries no mark" "0" "$(pg_prune 'tank/plain' | grep -c -- '--pve-guests')"
sed -i 's/pve_guest_guard = no/pve_guest_guard = maybe/' "$PG/g.conf"
check "PG14 pve_guest_guard takes yes or no only" "1" "$(bash "$GEN" -c "$PG/g.conf" 2>&1 | grep -c "pve_guest_guard = 'maybe' -- expected 'yes' or 'no'")"

# PG15/PG16: a source given by ADDRESS. A delegated account cannot map an address
# to a node (pve2, 2026-10-28), so pve_node names it and the snapshot AND prune
# lines carry the node; without it the guard runs the command and WARNs.
sed '/^\[snaponly:/a\	pve_node = pveB' "$REPO/test/fixtures/snaponly-basic.conf" > "$PG/n.conf"
pg_n="$(bash "$GEN" -c "$PG/n.conf" 2>&1)"
check "PG15 pve_node replaces the host in the mark of the snapshot and the prune lines" "4 0" \
      "$(printf '%s\n' "$pg_n" | grep -c -- '--pve-guests=pveB:990 ') $(printf '%s\n' "$pg_n" | grep -c -- '--pve-guests=hostA:')"
printf '#!/bin/sh\necho "WARN|$1|$2" >> %s/calls\n' "$PG" > "$PG/notify-warn.sh"; chmod +x "$PG/notify-warn.sh"
: > "$PG/calls"
check "PG16 an address that is no node, guest in this cluster: runs" "0 1" "$(pg_run --pve-guests=10.9.9.9:101)"
check "PG16b ...and WARNs that the guard was not checked, naming pve_node" "1" \
      "$(grep -c "^WARN|lbl -- guest guard not checked|.*cannot tell which PVE node '10.9.9.9' is.*guest 101 (on pveA).*pve_node" "$PG/calls")"

# PG17-PG24: TREES (owner 2026-10-29, variant A). A recursive line over a parent is
# marked `tree`; zfs-job.sh lists the tree (zfs list -r, over the line's ssh options
# for a remote one), takes the guest id from each disk's name and leaves out --
# -X on a -R snapshot -- the disks whose guest runs on another node; a prune or an
# atomic -r cannot leave a child out and is NOT RUN. Fake pool: tank/data holds
# vm-101 (runs on pveA = here) and vm-102 (CT 102 runs on pveB: a replica here).
mkdir -p "$PG/zbin" "$PG/eng"
cat > "$PG/zbin/zfs" <<ZF
#!/bin/bash
# zfs list -H -o name -r -- DS  ->  the fake tree
[ "\$1 \$2 \$3 \$4 \$5 \$6" = "list -H -o name -r --" ] || exit 1
f="$PG/tree.\$(printf '%s' "\$7" | tr / _)"
[ -f "\$f" ] && cat "\$f" || exit 1
ZF
cat > "$PG/zbin/ssh" <<SF
#!/bin/bash
printf '%s\\n' "\$*" >> "$PG/ssh.log"
[ -n "\${PG_SSH_FAIL:-}" ] && exit 255
PATH="$PG/zbin:\$PATH" exec bash -c "\${!#}"
SF
for e in snapget.sh snapsend.sh delsnaps.sh; do
    printf '#!/bin/sh\necho "$*" > %s/argv\n' "$PG" > "$PG/eng/$e"
done
# (No 'NL' marker turned into newlines by sed over the files: a random $TMPD holding
# the letters NL broke the engine paths -- rc 127 in PG17-PG29, pve9 2026-12-06.)
chmod +x "$PG/zbin/zfs" "$PG/zbin/ssh" "$PG/eng/"*.sh
printf 'tank/data\ntank/data/vm-101-disk-0\ntank/data/vm-102-disk-0\ntank/data/vm-1020-disk-0\n' > "$PG/tree.tank_data"
printf 'tank/only\ntank/only/vm-101-disk-0\n' > "$PG/tree.tank_only"
printf 'tank/only:c\ntank/only:c/vm-102-disk-0\n' > "$PG/tree.tank_only:c"
pg_tree() {   # <engine> <args...> -> "rc ran|argv" ; WARN/FAIL calls in $PG/calls
    : > "$PG/argv"; : > "$PG/calls"; : > "$PG/ssh.log"
    local eng="$1"; shift
    PATH="$PG/zbin:$PATH" ZFS_JOB_PVE_NODES="$PG/nodes" ZFS_JOB_PVE_LOCAL="$PG/local" ZFS_JOB_PROPAGATE_RC=1 \
        bash "$REPO/zfs-job.sh" "lbl" --log="$PG/log" --notify="$PG/notify-fail.sh" --pve-guests=:tree -- "$PG/eng/$eng" "$@"
    echo "$? $(cat "$PG/argv")"
}
check "PG17 tree with only this node's guests: runs unchanged, no WARN" "0 -s -m p_ -R tank/only|0" \
      "$(pg_tree snapget.sh -s -m p_ -R tank/only)|$(grep -c . "$PG/calls")"
check "PG18 tree holding a replica of CT 102 (runs on pveB): -R snapshot runs with -X on that disk alone" \
      "0 -X ^tank/data/vm-102-disk-0(/|\$) -s -m p_ -R tank/data" "$(pg_tree snapget.sh -s -m p_ -R tank/data)"
check "PG18b ...and WARNs naming the disk and the node" "1" \
      "$(grep -c '^WARN|lbl -- guest disks left out|.*tank/data/vm-102-disk-0 (guest 102 runs on pveB)' "$PG/calls")"
x18="$(cut -d' ' -f2 "$PG/argv")"
check "PG18c the -X pattern takes the disk and its children, not vm-1020" "1 1 0" \
      "$(printf 'tank/data/vm-102-disk-0' | grep -cE "$x18") $(printf 'tank/data/vm-102-disk-0/x' | grep -cE "$x18") $(printf 'tank/data/vm-1020-disk-0' | grep -cE "$x18")"
check "PG19 the same tree in a prune (delsnaps -R): NOT RUN, rc 76, notified" "76 |1" \
      "$(pg_tree delsnaps.sh -R tank/data p_ -H24)|$(grep -c '^FAIL|lbl|zfs-job: NOT RUN -- .*vm-102-disk-0 (guest 102 runs on pveB)' "$PG/calls")"
# PG19b: the prune as gen-cron writes it -- -L and -P "family:N" BEFORE the dataset. The
# value "__replicate_:2" was taken for the source and the tree was never listed (pve10,
# 2026-10-29: the prune ran over a pvesr replica disk, rc 0).
check "PG19b a generated prune (-L lbl -P __replicate_:2 -P vzdump:2 tank/data): NOT RUN, rc 76" "76 " \
      "$(pg_tree delsnaps.sh -R -L lbl -P __replicate_:2 -P vzdump:2 tank/data p_ -H24)"
check "PG20 an atomic -r snapshot cannot leave a child out: NOT RUN" "76 " "$(pg_tree snapget.sh -s -m p_ -r tank/data)"
check "PG21 a REMOTE tree is listed over the line's own ssh options" "0 -X ^tank/data/vm-102-disk-0(/|\$) -s -m p_ -K /k/a -k /k/kh -O HostKeyAlias=h -R zb@pveA:tank/data|1" \
      "$(pg_tree snapget.sh -s -m p_ -K /k/a -k /k/kh -O HostKeyAlias=h -R zb@pveA:tank/data)|$(grep -c -- '-i /k/a -o UserKnownHostsFile=/k/kh -o HostKeyAlias=h zb@pveA zfs list -H -o name -r -- .tank/data.' "$PG/ssh.log")"
check "PG22 a remote tree that cannot be listed: runs unchanged and WARNs" "0 -s -m p_ -R zb@pveA:tank/data|1" \
      "$(PG_SSH_FAIL=1 pg_tree snapget.sh -s -m p_ -R zb@pveA:tank/data)|$(grep -c '^WARN|lbl -- guest guard not checked|.*could not list the tree zb@pveA:tank/data' "$PG/calls")"
check "PG22b a copy's TARGET is not read: other nodes' guests under hdd/backups are copies, not replicas" "0 -s -m p_ -R tank/only tank/data|0" \
      "$(pg_tree snapget.sh -s -m p_ -R tank/only tank/data)|$(grep -c . "$PG/calls")"
check "PG23 key and known_hosts PATHS are not taken for trees (no zfs list of a file)" "0" \
      "$(pg_tree snapget.sh -s -m p_ -K /k/a -R tank/only >/dev/null; grep -c . "$PG/calls")"
# PG25-PG29 (REV-20261030-184): the account is optional -- host:dataset is a remote tree as
# much as user@host:dataset (the engines' rule: a ':' with no '/' before it). main skipped
# host:dataset, so the tree was never listed and a prune ran over a migrated guest's disk.
check "PG25 host:dataset -R snapshot: listed over the line's ssh options, -X on the replica disk" \
      "0 -X ^tank/data/vm-102-disk-0(/|\$) -s -m p_ -K /k/a -R pveA:tank/data|1" \
      "$(pg_tree snapget.sh -s -m p_ -K /k/a -R pveA:tank/data)|$(grep -c -- 'ConnectTimeout=10 -i /k/a pveA zfs list -H -o name -r -- .tank/data.$' "$PG/ssh.log")"
check "PG26 host:dataset in a generated prune (-L, -P __replicate_:2 first): NOT RUN, rc 76, notified" "76 |1|1" \
      "$(pg_tree delsnaps.sh -R -L lbl -P __replicate_:2 -P vzdump:2 pveA:tank/data p_ -H24)|$(grep -c 'ConnectTimeout=10 pveA zfs list -H -o name -r -- .tank/data.$' "$PG/ssh.log")|$(grep -c '^FAIL|lbl|zfs-job: NOT RUN -- .*vm-102-disk-0 (guest 102 runs on pveB)' "$PG/calls")"
check "PG26b user@host:dataset in the same prune: NOT RUN, rc 76" "76 |1" \
      "$(pg_tree delsnaps.sh -R -L lbl -P __replicate_:2 zb@pveA:tank/data p_ -H24)|$(grep -c 'ConnectTimeout=10 zb@pveA zfs list -H -o name -r -- .tank/data.$' "$PG/ssh.log")"
check "PG27 host:dataset that cannot be listed: same policy as user@host (runs unchanged, WARNs)" "0 -s -m p_ -R pveA:tank/data|1" \
      "$(PG_SSH_FAIL=1 pg_tree snapget.sh -s -m p_ -R pveA:tank/data)|$(grep -c '^WARN|lbl -- guest guard not checked|.*could not list the tree pveA:tank/data' "$PG/calls")"
# PG27b: the whole result -- rc, the wrapped command and every WARN/FAIL call -- with the
# account removed from the user@host side, so only the spelling differs
pg27u="$(PG_SSH_FAIL=1 pg_tree delsnaps.sh -R zb@pveA:tank/data p_ -H24 | sed 's/zb@//g')|$(sed 's/zb@//g' "$PG/calls")"
pg27h="$(PG_SSH_FAIL=1 pg_tree delsnaps.sh -R pveA:tank/data p_ -H24)|$(cat "$PG/calls")"
check "PG27b ...and a prune over it: the same rc, command and notices as user@host" "$pg27u" "$pg27h"
check "PG27c ...which is: the prune runs and the WARN names the tree" "0 -R pveA:tank/data p_ -H24|1" \
      "$(printf '%s' "$pg27h" | head -1 | cut -d'|' -f1)|$(grep -c '^WARN|lbl -- guest guard not checked|.*could not list the tree pveA:tank/data' "$PG/calls")"
check "PG28 a local name with a ':' after its pool/ stays local (zfs list here, no ssh)" \
      "0 -X ^tank/only:c/vm-102-disk-0(/|\$) -s -m p_ -R tank/only:c|0" \
      "$(pg_tree snapget.sh -s -m p_ -R tank/only:c)|$(grep -c . "$PG/ssh.log")"
check "PG29 a remote copy TARGET (host:dataset) is not read as the source" "0 -s -m p_ -R tank/only pveA:tank/data|0|0" \
      "$(pg_tree snapget.sh -s -m p_ -R tank/only pveA:tank/data)|$(grep -c . "$PG/ssh.log")|$(grep -c . "$PG/calls")"
# gen-cron: the recursive snaponly over a PARENT is marked `tree`, snapshot and prune alike;
# the same parent without recursion carries no mark.
sed -e 's#hdd/vm-disks/subvol-990-disk-0#hdd/vm-disks#' "$REPO/test/fixtures/snaponly-basic.conf" > "$PG/t.conf"
pg_t="$(bash "$GEN" -c "$PG/t.conf" 2>&1)"
check "PG24 a recursive snaponly over a parent: snapshot and prune lines carry --pve-guests=hostA:tree" "2 2" \
      "$(printf '%s\n' "$pg_t" | grep 'snapget.sh -s' | grep -c -- '--pve-guests=hostA:tree ') $(printf '%s\n' "$pg_t" | grep 'delsnaps.sh' | grep -c -- '--pve-guests=hostA:tree ')"
sed -e '/recursive    = flat/d' "$PG/t.conf" > "$PG/t2.conf"
check "PG24b ...and the same parent without recursion carries no mark" "0" \
      "$(bash "$GEN" -c "$PG/t2.conf" 2>&1 | grep 'snapget.sh -s' | grep -c -- '--pve-guests')"

# ===========================================================================
# MIR. SYNC IS A MIRROR (owner 2026-10-06). A pull tier carrying -M makes the
# target hold what the source holds, so the generator drops that tier's own
# target prune and keeps its monitor; a [prune:] ladder with prune = no is a
# monitor-only section. -M on a push or with recursive = atomic is refused.
MIR="$TMPD/mirror"; mkdir -p "$MIR"
mir_conf() {   # <dataset flags> <extra dataset lines> -> $MIR/c.conf
    cat > "$MIR/c.conf" <<EOF
[defaults]
	host_label = m
[template:flat_hourly]
	send_schedule  = 31 * * * *
	prune_schedule = 21 * * * *
	pattern        = -
	retain         = -H168
	monitor_warn   = 3h
	monitor_crit   = 5h
[dataset:hdd/x]
	use_template = flat_hourly
	src          = zb@10.0.0.1:hdd/x
	flags        = $1
$2
EOF
}
mir_conf "-e -M" ""
mo=$(REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$MIR/c.conf" 2>&1); mrc=$?
check "MIR1 a mirrored pull renders, rc=0" "0" "$mrc"
check "MIR2 ...its pull line carries -M" "1" "$(printf '%s\n' "$mo" | grep -c 'snapget.sh -m "" -e -M ')"
check "MIR3 ...and NO target prune line (the mirror is the retention)" "0" "$(printf '%s\n' "$mo" | grep -c 'delsnaps.sh')"
check "MIR4 ...while the monitor stays" "1" "$(printf '%s\n' "$mo" | grep -c 'check-snap-age.sh')"
mir_conf "-e" ""
mo=$(REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$MIR/c.conf" 2>&1)
check "MIR5 control: the same tier WITHOUT -M keeps its target prune" "1" "$(printf '%s\n' "$mo" | grep -c 'delsnaps.sh')"
mir_conf "-e -M" "	recursive    = atomic"
mo=$(REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$MIR/c.conf" 2>&1); mrc=$?
case "$mrc:$mo" in
    0:*) bad "MIR6 -M with recursive = atomic is refused" "$mo" ;;
    *"cannot go with recursive = atomic"*) ok "MIR6 -M with recursive = atomic is refused" ;;
    *) bad "MIR6 -M with recursive = atomic is refused" "$mo" ;;
esac
sed -i 's#^\tsrc          = zb@10.0.0.1:hdd/x$#\tdst          = zb@10.0.0.1:hdd/y#' "$MIR/c.conf"
sed -i '/^\trecursive    = atomic$/d' "$MIR/c.conf"
mo=$(REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$MIR/c.conf" 2>&1); mrc=$?
case "$mrc:$mo" in
    0:*) bad "MIR7 -M on a PUSH section is refused (snapsend.sh has no -M)" "$mo" ;;
    *"is a PULL option"*) ok "MIR7 -M on a PUSH section is refused (snapsend.sh has no -M)" ;;
    *) bad "MIR7 -M on a PUSH section is refused (snapsend.sh has no -M)" "$mo" ;;
esac
cat > "$MIR/p.conf" <<'EOF'
[defaults]
	host_label = m
[template:k1]
	pattern = automated_hourly
	keep = 24
	prune_schedule = 21 * * * *
	monitor_warn = 90m
	monitor_crit = 150m
[template:k2]
	pattern = automated_daily
	keep = 7
	prune_schedule = 31 1 * * *
[prune:hdd/x]
	use_template = k1,k2
	gfs = yes
	gfs_pattern = automated_
	prune = no
	recursive = no
	notify = x
EOF
mo=$(REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$MIR/p.conf" 2>&1); mrc=$?
# This shape was test/negative/gfs-empty-ladder until 2026-10-06 (refused). Its
# stated worry -- a -G line with no retain flags -- still holds: MIR9 pins that
# no delsnaps line is emitted at all. What changed is that the section is now
# legitimate: a mirrored sync landing whose ladder only carries monitors.
check "MIR8 a ladder with prune = no is a monitor-only section: rc=0" "0" "$mrc"
check "MIR9 ...no delsnaps -G line" "0" "$(printf '%s\n' "$mo" | grep -c 'delsnaps.sh')"
check "MIR10 ...the tier that carries a monitor still monitors" "1" "$(printf '%s\n' "$mo" | grep -c 'check-snap-age.sh')"
sed -i '/monitor_warn = 90m/d; /monitor_crit = 150m/d' "$MIR/p.conf"
mo=$(REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$MIR/p.conf" 2>&1); mrc=$?
case "$mrc:$mo" in
    0:*) bad "MIR11 a prune = no section with no monitor on ANY tier is still refused" "$mo" ;;
    *"on any tier -- the section would emit nothing at all"*) ok "MIR11 a prune = no section with no monitor on ANY tier is still refused" ;;
    *) bad "MIR11 a prune = no section with no monitor on ANY tier is still refused" "$mo" ;;
esac

# ===========================================================================
# FOR. FOREIGN SNAPSHOTS ARE PRUNED LIKE OUR OWN (U4, owner 2026-10-06: "obce
# migawki powinny byc ciete jak wlasne"). prune_foreign = yes on a landing:
# the FINEST tier's line drops its pattern (delsnaps then takes every snapshot
# not protected) and protects every OTHER family pruned on that path with
# :all, plus the replica families with :2. The other tiers are untouched; a
# GFS ladder is the carrier when there is one; a remote [prune:] refuses.
FOR="$TMPD/foreign"; mkdir -p "$FOR"
for_conf() {   # <dataset extra lines> <extra sections> -> $FOR/c.conf
    cat > "$FOR/c.conf" <<EOF
[defaults]
	host_label = f
[template:hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	keep           = 24
[template:daily]
	send_schedule  = 11 1 * * *
	prefix         = automated_daily_
	prune_schedule = 31 1 * * *
	pattern        = automated_daily
	keep           = 7
[dataset:tank/b/rpool/vm]
	use_template = daily,hourly
	src          = zb@10.0.0.1:rpool/vm
	pair_label   = r1
$1
$2
EOF
}
for_run() { REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$FOR/c.conf" 2>&1; }
for_conf "	prune_foreign = yes" ""
fo=$(for_run); frc=$?
check "FOR1 a prune_foreign landing renders, rc=0" "0" "$frc"
check "FOR2 ...the FINEST tier (hourly, listed second) loses its pattern and protects the daily family and replica_:2" "1" \
      "$(printf '%s\n' "$fo" | grep -c 'delsnaps.sh -L r1 -P "automated_daily:all" -P "replica_:2" "tank/b/rpool/vm" "" -H24')"
check "FOR3 ...the daily tier keeps its own line, pattern and count" "1" \
      "$(printf '%s\n' "$fo" | grep -c 'delsnaps.sh -L r1 "tank/b/rpool/vm" "automated_daily" -D7')"
check "FOR4 ...and nothing else prunes there" "2" "$(printf '%s\n' "$fo" | grep -c 'delsnaps.sh')"
# REV-20261024-174: with GEN_CRON_FOREIGN_REPORT gen-cron reports exactly the -P set it added,
# keyed by the scope the line names -- the installer's guard compares against this, not shape.
rm -f "$FOR/report"
GEN_CRON_FOREIGN_REPORT="$FOR/report" REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$FOR/c.conf" >/dev/null 2>&1
check "FOR4a GEN_CRON_FOREIGN_REPORT names the carrier's scope and exactly the protections it added" \
      'tank/b/rpool/vm	-P "automated_daily:all" -P "replica_:2" ' "$(cat "$FOR/report" 2>/dev/null)"
for_conf "" ""
rm -f "$FOR/report"
GEN_CRON_FOREIGN_REPORT="$FOR/report" REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$FOR/c.conf" >/dev/null 2>&1
check "FOR4b ...and without prune_foreign it reports nothing" "" "$(cat "$FOR/report" 2>/dev/null)"
fo=$(for_run)
check "FOR5 control: without the field the hourly line keeps its pattern and carries no extra -P" "1" \
      "$(printf '%s\n' "$fo" | grep -c 'delsnaps.sh -L r1 "tank/b/rpool/vm" "automated_hourly" -H24')"
for_conf "	prune_foreign = yes" "[replica:usb]
	source   = tank/b/rpool/vm
	dst      = usb/rep
	schedule = 30 2 * * *
	prefix   = kopia_
	media    = removable
[excluded:vzdump]
	keep = 2"
fo=$(for_run)
check "FOR6 a [replica:] prefix in the config is protected :2 too, and the [excluded:] floor still rides every line after it" "1" \
      "$(printf '%s\n' "$fo" | grep -c '"automated_daily:all" -P "kopia_:2" -P "replica_:2" -P "vzdump:2" "tank/b/rpool/vm" "" -H24')"
cat > "$FOR/c.conf" <<'EOF'
[defaults]
	host_label = f
[template:hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	pattern        = automated_hourly
	retain         = -H24
[template:daily]
	send_schedule  = 11 1 * * *
	prefix         = automated_daily_
	pattern        = automated_daily
	retain         = -D7
[dataset:tank/b/rpool/vm]
	use_template = hourly,daily
	src          = zb@10.0.0.1:rpool/vm
	pair_label   = r1
[prune:tank/b/rpool/vm]
	use_template   = hourly,daily
	gfs            = yes
	gfs_pattern    = automated_
	prune_schedule = 21 * * * *
	pair_label     = r1
	prune_foreign  = yes
EOF
fo=$(for_run)
check "FOR7 a GFS ladder is the carrier: no pattern, replica_:2, the same rungs" "1" \
      "$(printf '%s\n' "$fo" | grep -c 'delsnaps.sh -G -L r1 -P "replica_:2" "tank/b/rpool/vm" "" -H24 -D7')"
cat > "$FOR/c.conf" <<'EOF'
[defaults]
	host_label = f
[template:t]
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	retain         = -H24
[prune:zb@10.0.0.1:rpool/vm]
	use_template  = t
	prune_foreign = yes
EOF
fo=$(for_run); frc=$?
case "$frc:$fo" in
    0:*) bad "FOR8 prune_foreign on a REMOTE scope is refused (foreign snapshots there belong to the source)" "$fo" ;;
    *"prune_foreign = yes on a REMOTE scope"*) ok "FOR8 prune_foreign on a REMOTE scope is refused (foreign snapshots there belong to the source)" ;;
    *) bad "FOR8 prune_foreign on a REMOTE scope is refused" "$fo" ;;
esac

# K3 (2026-10-06): a [prune:] section accepts prune_schedule_<tier> and each
# tier's line runs at ITS OWN spread minute; a tier without the field keeps its
# template's schedule (control).
cat > "$FOR/c.conf" <<'EOF'
[defaults]
	host_label = f
[template:src_hourly]
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	retain         = -H24
[template:src_daily]
	prune_schedule = 31 1 * * *
	pattern        = automated_daily
	retain         = -D7
[prune:zb@10.0.0.1:rpool/vm]
	use_template   = src_hourly,src_daily
	prune_schedule_src_hourly = 5 * * * *
	ssh_flags      = -p 22
EOF
fo=$(for_run); frc=$?
check "SPK1 a [prune:] with prune_schedule_<tier> renders, rc=0" "0" "$frc"
check "SPK2 ...the hourly source prune runs at its own spread minute" "1" "$(printf '%s\n' "$fo" | grep -c '^5 \* \* \* \* .*delsnaps.sh .*"automated_hourly" -H24')"
check "SPK3 ...the daily one, given no field, keeps its template's schedule" "1" "$(printf '%s\n' "$fo" | grep -c '^31 1 \* \* \* .*delsnaps.sh .*"automated_daily" -D7')"

# #224 (Site-A pve2 -> pve1, 2026-12-09): the remote monitors of one peer no longer start in
# the same second (the source's sshd throttled them, MaxStartups): */15, 1-59/15, 2-59/15.
# Control: the same tiers on a LOCAL scope keep */15 on every line.
spr_conf() {   # <scope>
    cat > "$FOR/c.conf" <<EOF
[defaults]
	host_label = f
[template:m_hourly]
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	retain         = -H24
	monitor_warn   = 2h
	monitor_crit   = 3h
[template:m_daily]
	prune_schedule = 31 1 * * *
	pattern        = automated_daily
	retain         = -D7
	monitor_warn   = 30h
	monitor_crit   = 48h
[template:m_weekly]
	prune_schedule = 41 1 * * 0
	pattern        = automated_weekly
	retain         = -W4
	monitor_warn   = 8d
	monitor_crit   = 10d
[prune:$1]
	use_template   = m_hourly,m_daily,m_weekly
	ssh_flags      = -p 22
EOF
}
spr_conf "zb@10.0.0.1:rpool/vm"
fo=$(for_run); frc=$?
check "#224 a remote scope with three monitored tiers renders, rc=0" "0" "$frc"
check "#224 ...its monitors start at */15, 1-59/15, 2-59/15" "*/15 1-59/15 2-59/15" \
      "$(printf '%s\n' "$fo" | grep 'check-snap-age.sh' | awk '{print $1}' | sort -t- -k1,1n | tr '\n' ' ' | sed 's/ $//')"
spr_conf "rpool/vm"
sed -i '/ssh_flags/d' "$FOR/c.conf"
fo=$(for_run)
check "#224 control: a LOCAL scope keeps */15 on every monitor" "*/15 */15 */15" \
      "$(printf '%s\n' "$fo" | grep 'check-snap-age.sh' | awk '{print $1}' | tr '\n' ' ' | sed 's/ $//')"

# ON-INSERT (2026-10-07, owner: "replika ma swoj harmonogram ... after connect"):
# a replica with no time renders as a COMMENT carrying the job -- cron never
# fires it, run-replicas (the udev rule's verb) does. A real schedule keeps its
# ordinary line (control); anything else is still linted.
oi_conf() {   # <schedule>
    cat > "$FOR/c.conf" <<EOF
[defaults]
	host_label = f
[replica:usb1]
	source   = tank/data
	dst      = usb/rep
	schedule = $1
	prefix   = replica_
	media    = removable
EOF
}
oi_conf on-insert
fo=$(for_run); frc=$?
check "ONI1 schedule = on-insert renders, rc=0" "0" "$frc"
check "ONI2 ...as ONE '#on-insert' comment line carrying the bracketed replica job" "1" \
      "$(printf '%s\n' "$fo" | grep -c '^#on-insert /R/zfs-job.sh "f replica copy (usb1)" .*zfs-media-gate.sh attach usb usb1 ')"
check "ONI3 ...and no line cron would fire for it" "0" \
      "$(printf '%s\n' "$fo" | grep -E '^[0-9*@]' | grep -c 'replica copy (usb1)')"
oi_conf "30 2 * * *"
fo=$(for_run)
check "ONI4 control: a real schedule keeps its ordinary cron line" "1" \
      "$(printf '%s\n' "$fo" | grep -c '^30 2 \* \* \* /R/zfs-job.sh "f replica copy (usb1)"')"
oi_conf "on-insertx"
fo=$(for_run); frc=$?
check "ONI5 any other word is still linted as a cron schedule and refused" "1" "$([ "$frc" -ne 0 ] && echo 1 || echo 0)"

# REPLICA STALENESS (2026-10-08, owner: two weekly replicas and a monthly one --
# a threshold per medium by hand?). Not by hand: derived from the schedule,
# overridable in the section; on-insert only when the section says so. A
# removable medium is watched by the gate's age, a fixed one by check-snap-age
# on the copy itself.
rm_conf() {   # <name> <schedule> <media line or empty> <extra lines>
    cat > "$FOR/c.conf" <<EOF
[defaults]
	host_label = f
[replica:$1]
	source   = tank/a,tank/b
	dst      = usb/rep
	schedule = $2
	prefix   = replica_
$3
$4
EOF
}
rm_conf wk "30 3 * * 0" "" ""
fo=$(for_run)
check "RMON1 a FIXED weekly replica is watched by check-snap-age on the copy, 9d/14d from its schedule" "1" \
      "$(printf '%s\n' "$fo" | grep -c '^\*/15 \* \* \* \* d=\$(/R/check-snap-age\.sh -L wk "usb/rep/tank/a,usb/rep/tank/b" "replica_" 9d 14d ')"
# A RECURSIVE fixed replica is watched with -R: a source that is a container
# (hdd/backups) holds no snapshot of its own and, read as a leaf, was CRITICAL
# on every run however current the copy (pve10 lab, 2026-10-28).
rm_conf wr "30 3 * * 0" "" "	recursive = yes"
fo=$(for_run)
check "RMON1b a RECURSIVE fixed replica is watched with check-snap-age -R" "1" \
      "$(printf '%s\n' "$fo" | grep -c '^\*/15 \* \* \* \* d=\$(/R/check-snap-age\.sh -R -L wr "usb/rep/tank/a,usb/rep/tank/b" "replica_" 9d 14d ')"
rm_conf mo "30 4 1 * *" "	media    = removable" ""
fo=$(for_run)
check "RMON2 a REMOVABLE monthly one by the gate's age, 35d/45d" "1" \
      "$(printf '%s\n' "$fo" | grep -c '^\*/15 \* \* \* \* d=\$(/R/zfs-media-gate\.sh age "usb" "mo" --warn 35d --crit 45d ')"
rm_conf dy "30 2 * * *" "	media    = removable" ""
fo=$(for_run)
check "RMON3 ...a daily one 2d/4d" "1" "$(printf '%s\n' "$fo" | grep -c -- '--warn 2d --crit 4d')"
rm_conf oi on-insert "	media    = removable" ""
fo=$(for_run)
check "RMON4 an on-insert replica WITHOUT thresholds has no monitor line" "0" "$(printf '%s\n' "$fo" | grep -c 'zfs-media-gate\.sh age')"
rm_conf oi on-insert "	media    = removable" "	monitor_warn = 10d
	monitor_crit = 16d"
fo=$(for_run)
check "RMON5 ...WITH them it is watched, at exactly those" "1" "$(printf '%s\n' "$fo" | grep -c -- 'age "usb" "oi" --warn 10d --crit 16d')"
check "RMON6 ...rc 1 warns (getting stale), rc 2 alerts (stale), rc>=3 is a broken monitor" "1" \
      "$(printf '%s\n' "$fo" | grep 'age "usb" "oi"' | grep -c '/W "f replica getting stale (oi)".*/N "f replica stale (oi)".*/N "f replica monitor BROKEN (oi)"')"
rm_conf oi on-insert "	media    = removable" "	monitor_warn = 10d"
fo=$(for_run); frc=$?
check "RMON7 monitor_warn without monitor_crit is refused" "1" "$([ "$frc" -ne 0 ] && echo 1 || echo 0)"
rm_conf oi on-insert "	media    = removable" "	monitor_warn = 14d
	monitor_crit = 9d"
fo=$(for_run); frc=$?
check "RMON8 warn not below crit is refused where it is written, not at run time" "1" "$([ "$frc" -ne 0 ] && echo 1 || echo 0)"
rm_conf oi on-insert "	media    = removable" "	monitor_warn = 9dd
	monitor_crit = 14d"
fo=$(for_run); frc=$?
check "RMON9 a threshold with two units (9dd) is refused" "1" "$([ "$frc" -ne 0 ] && echo 1 || echo 0)"
rm_conf wk "30 3 * * 0" "" "	monitor = no"
fo=$(for_run); frc=$?
check "RMON10 monitor = no (what cron2conf writes for a replica found without one) switches the derived monitor off" "0:0" \
      "$frc:$(printf '%s\n' "$fo" | grep -c 'check-snap-age')"
rm_conf wk "30 3 * * 0" "" "	monitor = no
	monitor_warn = 9d
	monitor_crit = 14d"
fo=$(for_run); frc=$?
check "RMON11 ...and refuses to be combined with thresholds" "1" "$([ "$frc" -ne 0 ] && echo 1 || echo 0)"

# rotate_every (owner 2026-12-12): a removable replica whose disk must be swapped within D
# gets a monitor line of its own (zfs-media-gate.sh rotation), mail "disk not swapped".
rm_conf mo "30 4 1 * *" "	media    = removable" "	rotate_every = 7d
	media_guids = 1234567890,987654321"
fo=$(for_run); frc=$?
check "RROT1 rotate_every = 7d on a removable replica renders the rotation line with --every 7d --guids <G>" "0:1" \
      "$frc:$(printf '%s\n' "$fo" | grep -c -- 'zfs-media-gate\.sh rotation "usb" "mo" --every 7d --guids 1234567890,987654321')"
check "RROT1b ...rc 2 mails 'disk not swapped'" "1" \
      "$(printf '%s\n' "$fo" | grep 'zfs-media-gate\.sh rotation' | grep -c '\[ \$rc -eq 2 \] && /N "f replica disk not swapped (mo)"')"
# rotate_every (owner 2026-12-12): a fixed medium is never swapped -- refused where written.
rm_conf wk "30 3 * * 0" "" "	rotate_every = 7d"
fo=$(for_run); frc=$?
check "RROT2 rotate_every on a FIXED medium is refused, saying why" "1:1" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s\n' "$fo" | grep -c 'rotate_every only means something for a REMOVABLE medium')"
# rotate_every (owner 2026-12-12): a number and ONE unit.
rm_conf mo "30 4 1 * *" "	media    = removable" "	rotate_every = 7x"
fo=$(for_run); frc=$?
check "RROT3 rotate_every = 7x is refused, saying a number and ONE unit" "1:1" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s\n' "$fo" | grep -c -- "rotate_every='7x' -- a number and ONE unit")"
# rotate_every (owner 2026-12-12): control -- the field absent, no rotation line at all.
rm_conf mo "30 4 1 * *" "	media    = removable" ""
fo=$(for_run); frc=$?
check "RROT4 no rotate_every: no 'zfs-media-gate.sh rotation' anywhere in the output" "0:0" \
      "$frc:$(printf '%s\n' "$fo" | grep -c 'zfs-media-gate\.sh rotation')"
# REV-20261214-B16 RBEEP: rotate_beep -- yes is 08-16, HH-HH as given, no/absent adds nothing;
# without rotate_every or with bad hours it is refused, saying why.
rm_conf mo "30 4 1 * *" "	media    = removable" "	rotate_every = 7d
	rotate_beep = yes"
fo=$(for_run); frc=$?
check "RBEEP1 rotate_beep = yes renders --beep 08-16 on the rotation line" "0:1" \
      "$frc:$(printf '%s\n' "$fo" | grep -c -- 'zfs-media-gate\.sh rotation "usb" "mo" --every 7d --beep 08-16')"
rm_conf mo "30 4 1 * *" "	media    = removable" "	rotate_every = 7d
	rotate_beep = 07-15"
fo=$(for_run); frc=$?
check "RBEEP2 rotate_beep = 07-15 renders --beep 07-15" "0:1" \
      "$frc:$(printf '%s\n' "$fo" | grep -c -- 'rotation "usb" "mo" --every 7d --beep 07-15')"
rm_conf mo "30 4 1 * *" "	media    = removable" "	rotate_every = 7d
	rotate_beep = no"
fo=$(for_run); frc=$?
check "RBEEP3 rotate_beep = no: the rotation line has no --beep" "0:1:0" \
      "$frc:$(printf '%s\n' "$fo" | grep -c 'zfs-media-gate\.sh rotation')":"$(printf '%s\n' "$fo" | grep -c -- '--beep')"
rm_conf mo "30 4 1 * *" "	media    = removable" "	rotate_beep = yes"
fo=$(for_run); frc=$?
check "RBEEP4 rotate_beep without rotate_every is refused, saying why" "1:1" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s\n' "$fo" | grep -c 'rotate_beep needs rotate_every')"
for _bv in 16-08 8-16 08-25 tak; do
    rm_conf mo "30 4 1 * *" "	media    = removable" "	rotate_every = 7d
	rotate_beep = $_bv"
    fo=$(for_run); frc=$?
    check "RBEEP5 rotate_beep = $_bv is refused, saying yes, no or HH-HH" "1:1" \
          "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s\n' "$fo" | grep -c -- "rotate_beep='$_bv' -- yes, no, or hours HH-HH")"
done

# PASSIVE REPLICA (owner note 20, 2026-10-08): a replica of a relationship's
# copies takes no snapshots of its own -- replica_ on a landing was discarded by
# the next pull (P-0). passive = yes: snapget -e (no -m), the gate's family and
# the fixed-media monitor's pattern are "-" (any snapshot).
pv_conf() {   # <media line or empty> <extra lines>
    cat > "$FOR/c.conf" <<EOF
[defaults]
	host_label = f
[replica:pv]
	source   = tank/a
	dst      = usb/rep
	schedule = 30 2 * * *
	passive  = yes
$1
$2
EOF
}
pv_conf "	media    = removable" ""
fo=$(for_run); frc=$?
check "PRV1 passive = yes with no prefix renders, rc=0" "0" "$frc"
check "PRV2 ...the engine runs -e -M with no -m (no snapshot of its own)" "1" \
      "$(printf '%s\n' "$fo" | grep 'replica copy (pv)' | grep -c '/R/snapget\.sh -e -M "tank/a" "usb/rep"')"
check "PRV3 ...the gate is told any family: --source tank/a --prefix - (attach and detach)" "2" \
      "$(printf '%s\n' "$fo" | grep 'replica copy (pv)' | grep -o -- '--source tank/a --prefix -' | grep -c .)"
pv_conf "" ""
fo=$(for_run)
check "PRV4 a FIXED passive replica's monitor reads any snapshot on the copy (pattern '-')" "1" \
      "$(printf '%s\n' "$fo" | grep -c '^\*/15 \* \* \* \* d=\$(/R/check-snap-age\.sh -L pv "usb/rep/tank/a" "-" 2d 4d ')"
pv_conf "" "	prefix   = replica_"
fo=$(for_run); frc=$?
check "PRV5 passive = yes together with a prefix is refused (say one of them)" "1" "$([ "$frc" -ne 0 ] && echo 1 || echo 0)"
oi_conf "30 2 * * *"
fo=$(for_run)
check "PRV6 control: a replica with a prefix still stamps its own family (-m \"replica_\" -M)" "1" \
      "$(printf '%s\n' "$fo" | grep 'replica copy (usb1)' | grep -c 'snapget\.sh -m "replica_" -M')"

# PASSIVE LOCAL COPY (local-backup --passive): a LOCAL [dataset:] whose section says
# passive = yes adopts the snapshots already on the source, so the tier adds NO
# inline prune of the source (nothing of ours to count there). The send is
# snapget -e and the tier's monitor still rides the dataset. The landing prune
# (a [prune:] on the copy) is a separate section and is not under test here.
pl_conf() {   # <extra dataset lines> -> $FOR/c.conf
    cat > "$FOR/c.conf" <<EOF
[defaults]
	host_label = f
[template:hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	keep           = 24
	monitor_warn   = 90m
	monitor_crit   = 150m
[dataset:rpool/data]
	use_template = hourly
	dst          = hdd/backups
$1
EOF
}
pl_conf "	passive      = yes"
fo=$(for_run); frc=$?
check "PLC1 a passive local [dataset:] renders, rc=0" "0" "$frc"
check "PLC2 ...the send is snapget -e" "1" \
      "$(printf '%s\n' "$fo" | grep -cE 'snapget\.sh( .*)? -e( |$)')"
check "PLC3 ...NO delsnaps line for the source dataset (the tier prune is not inlined)" "0" \
      "$(printf '%s\n' "$fo" | grep 'delsnaps\.sh' | grep -c '"rpool/data"')"
check "PLC4 ...the monitor still covers it (check-snap-age on the source)" "1" \
      "$(printf '%s\n' "$fo" | grep 'check-snap-age\.sh' | grep -c '"rpool/data"')"
# #D10 pkt 5 (a production host 2026-12-14): a passive LOCAL relation whose copy has its own
# monitored [prune:] -- the tier's age is measured on the copy only. The source keeps only what
# others leave (pvesr, a short source retention): a source with no monthly snapshot raised
# CRITICAL while the copy held five. Control: PLC4 (no monitored copy) keeps the source.
cat > "$FOR/c.conf" <<'EOF'
[defaults]
	host_label = f
[relation:lok]
	tiers = monthly
	monthly.send_schedule  = 31 3 1 * *
	monthly.prefix         = automated_monthly_
	monthly.notify_word    = snapshot
	monthly.prune_schedule = 51 3 1 * *
	monthly.pattern        = automated_monthly
	monthly.target_retain  = -M12
	monthly.source_retain  = -M1
	monthly.monitor        = 35d 40d
[relation:lok2]
	tiers = monthly
	monthly.send_schedule  = 31 3 1 * *
	monthly.prefix         = automated_monthly_
	monthly.notify_word    = snapshot
	monthly.prune_schedule = 51 3 1 * *
	monthly.pattern        = automated_monthly
	monthly.target_retain  = -M12
	monthly.source_retain  = -M1
	monthly.monitor        = 35d 40d
[dataset:rpool/data]
	relation     = lok
	side         = source
	dst          = hdd/backups/pve1
	recursive    = flat
	passive      = yes
[prune:hdd/backups/pve1/rpool/data]
	relation     = lok
	side         = target
	recursive    = yes
[dataset:tank/other]
	relation     = lok2
	side         = source
	dst          = hdd/backups/x
	recursive    = flat
[prune:hdd/backups/x/tank/other]
	relation     = lok2
	side         = target
	recursive    = yes
EOF
fo=$(for_run); frc=$?
_d10=$(printf '%s\n' "$fo" | grep 'check-snap-age\.sh' | grep 'automated_monthly')
check "D10a passive source with a monitored copy: monitor on the copy only; a non-passive source still monitored" "0|1|0|1" \
      "$frc|$(printf '%s\n' "$_d10" | grep -c '"hdd/backups/pve1/rpool/data"')|$(printf '%s\n' "$_d10" | grep -c 'rpool/data,')|$(printf '%s\n' "$_d10" | grep -c '"tank/other,hdd/backups/x/tank/other"')"
pl_conf ""
fo=$(for_run); frc=$?
check "PLC5 control: the same section without passive prunes the source (delsnaps line) and does not send with -e" "0:1:0" \
      "$frc:$(printf '%s\n' "$fo" | grep 'delsnaps\.sh' | grep -c '"rpool/data"'):$(printf '%s\n' "$fo" | grep -cE 'snapget\.sh( .*)? -e( |$)')"

# A passive scope creates no snapshot, so a freezing section adds no -q (and no -q/-e
# warning); the same section without passive keeps its freeze (campaign 1.0, 2026-10-25).
pl_conf "	passive      = yes
	quiesce      = auto"
fo=$(for_run); frc=$?
check "PLC6 passive + quiesce: rc=0, no -q on the snapget line, no '-q has no effect' warning" "0:0:0" \
      "$frc:$(printf '%s\n' "$fo" | grep 'snapget\.sh' | grep -cE ' -q( |$)'):$(printf '%s\n' "$fo" | grep -c 'q has no effect')"
pl_conf "	quiesce      = auto"
fo=$(for_run); frc=$?
check "PLC7 control: the same section without passive freezes (-q on the snapget line)" "0:1" \
      "$frc:$(printf '%s\n' "$fo" | grep 'snapget\.sh' | grep -cE ' -q( |$)')"

# #R3 (a production host 2026-12-15): a freezing local source over a VM without the agent enabled
# in its config is named at render, once per dataset (not per tier). VM 100 'agent: 0', VM 101
# 'agent: enabled=1,fstrim_cloned_disks=1', VM 102 'agent: 1' only in a snapshot section, a
# container 200 (no qemu-server conf). Control: quiesce off -> no warning.
QA="$FOR/qa"; mkdir -p "$QA/bin" "$QA/pve/qemu-server"
printf '#!/bin/sh\nprintf "%%s\\n" rpool/data rpool/data/vm-100-disk-0 rpool/data/vm-100-disk-1 rpool/data/vm-101-disk-0 rpool/data/vm-102-disk-0 rpool/data/subvol-200-disk-0\n' > "$QA/bin/zfs"; chmod +x "$QA/bin/zfs"
printf 'cores: 2\nagent: 0\n' > "$QA/pve/qemu-server/100.conf"
printf 'agent: enabled=1,fstrim_cloned_disks=1\n' > "$QA/pve/qemu-server/101.conf"
printf 'cores: 1\n[snap1]\nagent: 1\n' > "$QA/pve/qemu-server/102.conf"
pl_conf "	quiesce      = auto"
fo=$(PATH="$QA/bin:$PATH" QUIESCE_PVE_DIR="$QA/pve" for_run); frc=$?
check "R3a quiesce=auto on a local source: VM 100 and 102 (no agent enabled) named once, 101 and the container not" "0|1|1" \
      "$frc|$(printf '%s\n' "$fo" | grep -c 'quiesce is set, but VM 100 102 has no qemu-guest-agent enabled')|$(printf '%s\n' "$fo" | grep -c 'qemu-guest-agent enabled')"
pl_conf ""
fo=$(PATH="$QA/bin:$PATH" QUIESCE_PVE_DIR="$QA/pve" for_run); frc=$?
check "R3b control: no quiesce -> no agent warning" "0|0" "$frc|$(printf '%s\n' "$fo" | grep -c 'qemu-guest-agent')"
# #P11/#D13 (2026-12-20): quiesce_skip on the section rides on -q as ',skip=ID:ID' (one list,
# duplicates dropped); a skipped VM is not named by the agent check; anything but guest numbers
# is refused; without a freezing mode it asks for nothing.
pl_conf "	quiesce      = auto
	quiesce_skip = 106, 101 106"
fo=$(PATH="$QA/bin:$PATH" QUIESCE_PVE_DIR="$QA/pve" for_run); frc=$?
check "P11a quiesce_skip renders as -q auto,skip=106:101" "0|1" \
      "$frc|$(printf '%s\n' "$fo" | grep 'snapget\.sh' | grep -cE -- '-q auto,skip=106:101( |"|$)')"
pl_conf "	quiesce      = auto
	quiesce_skip = 100"
fo=$(PATH="$QA/bin:$PATH" QUIESCE_PVE_DIR="$QA/pve" for_run); frc=$?
check "P11b the agent check leaves the skipped VM 100 out, still names 102" "0|1" \
      "$frc|$(printf '%s\n' "$fo" | grep -c 'quiesce is set, but VM 102 has no qemu-guest-agent enabled')"
pl_conf "	quiesce      = auto
	quiesce_skip = 10a"
fo=$(for_run); frc=$?
check "P11c quiesce_skip that is not guest numbers is refused" "1|1" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0)|$(printf '%s\n' "$fo" | grep -c 'Proxmox guest numbers only')"
pl_conf "	quiesce_skip = 106"
fo=$(for_run); frc=$?
check "P11d quiesce_skip without a freezing mode: no -q" "0|0" "$frc|$(printf '%s\n' "$fo" | grep 'snapget\.sh' | grep -cE ' -q( |$)')"
# REV-20261220-B38 F2: a -q written in flags wins over 'quiesce', so a skip list next to it
# would never reach the engine. Refused at render, whatever the spelling (separate, attached);
# without a list the raw -q stays as it was (control).
pl_conf "	flags        = -q auto
	quiesce_skip = 106"
fo=$(for_run); frc=$?
check "P11e quiesce_skip next to a raw '-q auto' in flags is refused" "1|1" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0)|$(printf '%s\n' "$fo" | grep -c 'next to a -q in flags')"
pl_conf "	flags        = -qauto,strict
	quiesce_skip = 106"
fo=$(for_run); frc=$?
check "P11f ...and next to an attached '-qauto,strict'" "1|1" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0)|$(printf '%s\n' "$fo" | grep -c 'next to a -q in flags')"
pl_conf "	flags        = -q auto,strict"
fo=$(for_run); frc=$?
check "P11g control: a raw -q without quiesce_skip renders as before" "0|1" \
      "$frc|$(printf '%s\n' "$fo" | grep 'snapget\.sh' | grep -cE -- '-q auto,strict( |"|$)')"
pl_conf "	quiesce      = auto
	quiesce_skip = 0106 106"
fo=$(PATH="$QA/bin:$PATH" QUIESCE_PVE_DIR="$QA/pve" for_run); frc=$?
check "P11h '0106' is VM 106, once" "0|1" \
      "$frc|$(printf '%s\n' "$fo" | grep 'snapget\.sh' | grep -cE -- '-q auto,skip=106( |"|$)')"
# B38 F4: 2^64+106 once became VM 106 by arithmetic wrap; not a Proxmox VMID -> refused.
pl_conf "	quiesce      = auto
	quiesce_skip = 18446744073709551722"
fo=$(PATH="$QA/bin:$PATH" QUIESCE_PVE_DIR="$QA/pve" for_run); frc=$?
check "P11i a number past 2^64 is refused, never wrapped onto VM 106" "1|1|0" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0)|$(printf '%s\n' "$fo" | grep -c '100..999999999')|$(printf '%s\n' "$fo" | grep -c 'skip=106')"
# B38 F6: the value is checked before it is split; '*' and '10?' once expanded against the
# working directory, so a file named 106 there excluded VM 106.
mkdir -p "$QA/glob" && : > "$QA/glob/106"
p11j=""
for g in '*' '10?'; do
    pl_conf "	quiesce      = auto
	quiesce_skip = $g"
    fo=$(cd "$QA/glob" && PATH="$QA/bin:$PATH" QUIESCE_PVE_DIR="$QA/pve" for_run); frc=$?
    p11j="$p11j $g:$([ "$frc" -ne 0 ] && echo 1 || echo 0)$(printf '%s\n' "$fo" | grep -c 'skip=106')"
done
check "P11j '*' and '10?' are refused, never matched to a file named 106" " *:10 10?:10" "$p11j"
# #P12 (2026-12-20): run as the delegated account the guest config is unreadable (0640
# root:www-data); that VM was named as having no agent although it had one. Unreadable is now
# "not checked", and only VMs whose config WAS read and lacks the agent are named.
mkdir -p "$QA/bin2"; _realsed=$(command -v sed)
printf '#!/bin/sh\ncase "$*" in *100.conf*) echo "sed: can'"'"'t read $*: Permission denied" >&2; exit 2 ;; esac\nexec %s "$@"\n' "$_realsed" > "$QA/bin2/sed"; chmod +x "$QA/bin2/sed"
pl_conf "	quiesce      = auto"
fo=$(PATH="$QA/bin2:$QA/bin:$PATH" QUIESCE_PVE_DIR="$QA/pve" for_run); frc=$?
check "P12 an unreadable guest config is 'not checked', not 'no agent'; a read one without the agent is still named" "0|1|1" \
      "$frc|$(printf '%s\n' "$fo" | grep -c 'quiesce is set, but VM 102 has no qemu-guest-agent enabled')|$(printf '%s\n' "$fo" | grep -c 'the agent setting of VM 100 was NOT checked')"

# MONITOR LINE UNDER CRON'S LIMIT (Site-A pve2 -> pve1, 2026-10-25): one monitor group
# lists every member dataset on ONE check-snap-age line; with long paths (or a remote
# group's ssh options) the line passed cron's 1000-byte command limit and crontab(1)
# refused the whole install. gen-cron splits such a group over as many lines as it needs.
ms_conf() {   # <dataset name stem> -> $FOR/c.conf with six datasets in one monitor group
    {
        printf '[defaults]\n\thost_label = f\n[template:hourly]\n\tsend_schedule  = 1 * * * *\n'
        printf '\tprefix         = automated_hourly_\n\tprune_schedule = 21 * * * *\n\tpattern        = automated_hourly\n'
        printf '\tkeep           = 24\n\tmonitor_warn   = 90m\n\tmonitor_crit   = 150m\n'
        for i in 1 2 3 4 5 6; do printf '[dataset:rpool/data/%s-%s]\n\tuse_template = hourly\n' "$1" "$i"; done
    } > "$FOR/c.conf"
}
ms_conf "$(printf 'v%.0s' $(seq 150))"
fo=$(for_run); frc=$?
mon=$(printf '%s\n' "$fo" | grep 'check-snap-age\.sh')
longest=$(printf '%s\n' "$mon" | LC_ALL=C awk '{ sub(/^([^ ]+ +){5}/, ""); if (length($0) > m) m = length($0) } END { print m + 0 }')
covered=0; for i in 1 2 3 4 5 6; do printf '%s\n' "$mon" | grep -qE "rpool/data/v+-$i[\",]" && covered=$((covered + 1)); done
check "MLS1 six long datasets: rc=0, split over more than one monitor line, each command <= 998 bytes, all six covered" "0:1:1:6" \
      "$frc:$([ "$(printf '%s\n' "$mon" | grep -c .)" -gt 1 ] && echo 1 || echo 0):$([ "$longest" -le 998 ] && echo 1 || echo 0):$covered"
ms_conf "vm"
fo=$(for_run); frc=$?
check "MLS2 control: short names keep ONE monitor line for the group" "0:1" \
      "$frc:$(printf '%s\n' "$fo" | grep -c 'check-snap-age\.sh')"

# DISKS BY GUID AND ON-INSERT PER REPLICA (P5, owner 2026-10-09). media_guids goes to
# the gate's ATTACH only (--guids), never to detach (cron's 1000 bytes); on_insert =
# yes on a scheduled replica adds a commented '#on-insert' copy of its line for
# run-replicas --on-insert; bad GUIDs and GUIDs on a fixed medium are refused.
pv_conf "	media    = removable" "	media_guids = 111,222
	on_insert = yes"
fo=$(for_run); frc=$?
check "PRG1 media_guids + on_insert render, rc=0" "0" "$frc"
check "PRG2 ...attach is told --guids 111,222, detach is not" "1:0" \
      "$(printf '%s\n' "$fo" | grep -v '^#on-insert' | grep 'replica copy (pv)' | grep -o 'attach [^;]*' | grep -c -- '--guids 111,222'):$(printf '%s\n' "$fo" | grep -v '^#on-insert' | grep 'replica copy (pv)' | grep -o 'detach [^;]*' | grep -c -- '--guids')"
check "PRG3 ...the scheduled line stays and a '#on-insert' copy is added" "1:1" \
      "$(printf '%s\n' "$fo" | grep -c '^30 2 \* \* \* .*replica copy (pv)'):$(printf '%s\n' "$fo" | grep -c '^#on-insert .*replica copy (pv)')"
pv_conf "	media    = removable" ""
fo=$(for_run)
check "PRG4 control: without on_insert there is no '#on-insert' copy, without media_guids no --guids" "0:0" \
      "$(printf '%s\n' "$fo" | grep -c '^#on-insert .*replica copy (pv)'):$(printf '%s\n' "$fo" | grep -c -- '--guids')"

# U182 (Site-A 2026-11-09): a replica run killed as a whole (TERM to its process group)
# never reached detach -- the pool was left to a hand export and the run's markers
# stayed behind. The rendered bracket itself is run under /bin/sh with stub scripts in
# place of /R/*: the engine stand-in sleeps, the group is killed, and detach must still
# be called, told the engine's 143. Control: the same body without its trap.
u182() {   # <body> -> what the gate stub logged
    local d; d=$(mktemp -d)
    local n
    for n in $(printf '%s' "$1" | grep -o '/R/[A-Za-z0-9._-]*' | sort -u); do
        case "$n" in
            */zfs-media-gate.sh) printf '#!/bin/sh\necho "$1 $*" >> %s/gate.log\nexit 0\n' "$d" > "$d/${n#/R/}" ;;
            *) printf '#!/bin/sh\nexec sleep 20\n' > "$d/${n#/R/}" ;;
        esac
        chmod +x "$d/${n#/R/}"
    done
    setsid /bin/sh -c "$(printf '%s' "$1" | sed "s|/R/|$d/|g")" >/dev/null 2>&1 &
    local i pg=""
    for i in 1 2 3 4 5 6 7 8 9 10; do
        pg=$(pgrep -f "^sleep 20" | head -1); [ -n "$pg" ] && break; sleep 0.3
    done
    [ -n "$pg" ] && kill -TERM -- "-$(ps -o pgid= -p "$pg" | tr -d ' ')" 2>/dev/null
    sleep 1
    grep -o 'detach .*--engine-rc [0-9]*' "$d/gate.log" 2>/dev/null | sed 's/.*--engine-rc /detach rc=/'
    rm -rf "$d"
}
# U183: attach sizes a first copy by the whole source tree only when the replica is
# recursive -- so the flag has to reach the rendered line (R1), and only then.
pv_conf "	media    = removable" "	recursive = yes"
fo=$(for_run)
u183_r=$(printf '%s\n' "$fo" | grep '^30 2 .*replica copy (pv)' | grep -o 'attach [^;]*' | grep -c -- ' --recursive')
pv_conf "	media    = removable" "	recursive = no"
fo2=$(for_run)
u183_n=$(printf '%s\n' "$fo2" | grep '^30 2 .*replica copy (pv)' | grep -o 'attach [^;]*' | grep -c -- ' --recursive')
check "U183 a recursive replica's attach carries --recursive; control: recursive = no does not" "1:0" "$u183_r:$u183_n"
pv_conf "	media    = removable" "	media_guids = 111,222
	on_insert = yes"
fo=$(for_run)
u182_body=$(printf '%s\n' "$fo" | grep '^30 2 .*replica copy (pv)' | head -1 | sed "s|.*/bin/sh -c '\(.*\)'\$|\1|")
if command -v setsid >/dev/null 2>&1 && command -v pgrep >/dev/null 2>&1 && [ -n "$u182_body" ]; then
    check "U182 a replica run killed as a group still detaches, told the engine's 143; control: no trap, no detach" \
          "detach rc=143|" \
          "$(u182 "$u182_body")|$(u182 "$(printf '%s' "$u182_body" | sed 's/^( trap : TERM INT HUP; /( /')")"
else
    echo "SKIP U182: no setsid/pgrep here, or no rendered bracket"
fi
pv_conf "	media    = removable" "	media_guids = 11x"
fo=$(for_run); frc=$?
check "PRG5 media_guids that is not digits is refused" "1" "$([ "$frc" -ne 0 ] && echo 1 || echo 0)"
pv_conf "" "	media_guids = 111"
fo=$(for_run); frc=$?
check "PRG6 media_guids on a FIXED replica is refused (no gate reads it)" "1" "$([ "$frc" -ne 0 ] && echo 1 || echo 0)"

# W11 (owner GUI test, pve9b 2026-10-11): ten sources made a replica line of 1029
# bytes and the install rolled back -- the source list rides in it three times. A
# line over cron's limit now names the replica (run-replicas --name --inner), and
# --replica-full (what run-replicas renders) still gives the full command.
_pl=""; for _i in $(seq 1 14); do _pl="${_pl:+$_pl,}tank/backups/192.168.28.96/hdd/dataset-$_i"; done
cat > "$FOR/c.conf" <<EOF
[defaults]
	host_label = f
[replica:pl]
	source   = $_pl
	dst      = usb/rep
	schedule = 30 2 * * *
	passive  = yes
	media    = removable
	on_insert = yes
EOF
fo=$(for_run); frc=$?
_l=$(printf '%s\n' "$fo" | grep '^30 2 \* \* \* .*replica copy (pl)' | sed -E 's/^([^ ]+ ){5}//')
check "PRL1 a replica over cron's limit renders rc=0 as 'run-replicas --name=pl --inner', within 998 bytes, label kept" "0:1:0:1" \
      "$frc:$(printf '%s' "$_l" | grep -c -- '-- /R/zfs-backup.sh run-replicas --name=pl --inner$'):$(printf '%s' "$_l" | grep -c snapget):$([ "$(printf '%s' "$_l" | LC_ALL=C wc -c)" -le 998 ] && echo 1 || echo 0)"
check "PRL2 ...its '#on-insert' copy names it the same way" "1" \
      "$(printf '%s\n' "$fo" | grep '^#on-insert .*replica copy (pl)' | grep -c -- 'run-replicas --name=pl --inner$')"
fo=$(REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$FOR/c.conf" --replica-full 2>&1)
_l=$(printf '%s\n' "$fo" | grep '^30 2 \* \* \* .*replica copy (pl)' | sed -E 's/^([^ ]+ ){5}//')
check "PRL3 control: --replica-full renders the full command (snapget, over 998 bytes)" "1:1" \
      "$(printf '%s' "$_l" | grep -c 'snapget.sh'):$([ "$(printf '%s' "$_l" | LC_ALL=C wc -c)" -gt 998 ] && echo 1 || echo 0)"
fo=$(REPO_DIR=/R NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG=/L "$GEN" -c "$FOR/c.conf" --replica-full --install 2>&1); frc=$?
check "PRL4 --replica-full with --install is refused" "1:1" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s' "$fo" | grep -c -- '--replica-full cannot be combined with --install')"

# #Z20261224-1 (Site-B 2026-12-24): THE BOUNDARY. Debian's cron takes a command of at most 998
# bytes (entry.c, crontab(5)); the package shortened a line only over 1000, so the second disk of
# a rotating replica made a line of 999 bytes and crontab(1) refused the install. The replica is
# the shape of that host; the log path sets the length to the byte. CRONTAB_MODE=debian is the
# stand-in with cron's own rule.
cat > "$FOR/c.conf" <<'EOC'
[defaults]
	host_label = site-b-a
[replica:WEEKLY-DISK-ROTATE]
	source   = hdd/backups,rpool/ROOT
	dst      = sitebn-WEEKLY-ROTATE-SSD/replica
	schedule = 1 23 * * *
	passive  = yes
	media    = removable
	recursive = yes
	flags    = -E __replicate_ -E vzdump -E __migration__
	media_guids = 17000000000000000001,14000000000000000002
	on_insert = yes
	first_copy = second-oldest
EOC
lim_gen() {   # <log path> [gen-cron options...]
    local _log="$1"; shift
    REPO_DIR=/root/scripts/zfs-snapshot-all NOTIFY_SCRIPT=/N WARN_SCRIPT=/W DIGEST_SCRIPT=none CRON_LOG="$_log" \
        PATH="$TMPD/bin:$PATH" "$GEN" -c "$FOR/c.conf" "$@" 2>&1
}
lim_cmd() { grep '^1 23 \* \* \* .*replica copy (WEEKLY-DISK-ROTATE)' | sed -E 's/^([^ ]+ ){5}//' | tr -d '\n'; }
_base=$(lim_gen /L --replica-full | lim_cmd | LC_ALL=C wc -c)
_got=""
for _n in 998 999 1000 1001; do
    _log="/L$(printf '%*s' "$((_n - _base))" '' | tr ' ' x)"
    _full=$(lim_gen "$_log" --replica-full | lim_cmd | LC_ALL=C wc -c)
    _c=$(lim_gen "$_log" | lim_cmd)
    case "$_c" in *" -- /root/scripts/zfs-snapshot-all/zfs-backup.sh run-replicas --name=WEEKLY-DISK-ROTATE --inner") _k=short ;; *snapget.sh*) _k=full ;; *) _k=none ;; esac
    _got="$_got $((_full)):$_k:$([ "$(printf '%s' "$_c" | LC_ALL=C wc -c)" -le 998 ] && echo fits || echo over)"
done
check "LIM1 a replica line of 998 bytes stays whole, 999, 1000 and 1001 become the short line; none is over 998" \
      " 998:full:fits 999:short:fits 1000:short:fits 1001:short:fits" "$_got"
LIMC="$TMPD/limcron"; mkdir -p "$LIMC"
_log="/L$(printf '%*s' "$((999 - _base))" '' | tr ' ' x)"
_o=$(CRONTAB_DIR="$LIMC" CRONTAB_MODE=debian lim_gen "$_log" --install); _rc=$?
check "LIM2 the two-disk replica of 999 bytes INSTALLS into a crontab with Debian's limit" "0:1" \
      "$_rc:$(cat "$LIMC/$ME" 2>/dev/null | grep -c '^1 23 .*run-replicas --name=WEEKLY-DISK-ROTATE --inner$')"
# The refusal names the line by cron's real limit, in bytes, and passes crontab(1)'s own words on.
lim_write() {   # <command> -> rc and CRON_ERR
    printf '# no job of this package\n0 3 * * * %s\n' "$1" > "$TMPD/lim.in"
    CRONTAB_DIR="$LIMC" CRONTAB_MODE=debian PATH="$TMPD/bin:$PATH" LC_ALL=C.UTF-8 \
        bash -c 'source "$1"; cron_write "$2" "$3"; echo "rc=$? $CRON_ERR"' _ "$LIB" "$ME" "$TMPD/lim.in" 2>&1
}
_998="/bin/true $(printf '%*s' 988 '' | tr ' ' a)"
_utf="/bin/true $(printf '%*s' 989 '' | sed 's/ /a/g; s/a$//')ą"
_o1=$(lim_write "$_998"); _o2=$(lim_write "${_998}a"); _o3=$(lim_write "$_utf")
check "LIM3 cron_write: 998 bytes written; 999 refused with the length, the limit and crontab's words; a two-byte letter counts as two" \
      "1:1:1:1" \
      "$(printf '%s' "$_o1" | grep -c '^rc=0'):$(printf '%s' "$_o2" | grep -c 'command too long'):$(printf '%s' "$_o2" | grep -c "line 2: the command is 999 bytes; cron's limit is 998"):$(printf '%s' "$_o3" | grep -c 'the command is 1000 bytes')"
# The monitor of a FIXED replica joins its landings like any other monitor: 16 sources made a line
# of 1057 bytes. It is split; every landing is watched once. Control: two sources keep one line.
lim_fix() {   # <number of sources>
    local _s="" _i; for _i in $(seq 1 "$1"); do _s="${_s:+$_s,}rpool/data/vm-1$(printf '%02d' "$_i")-disk-0"; done
    printf '[defaults]\n\thost_label = f\n[replica:fx]\n\tsource = %s\n\tdst = backup/replica\n\tschedule = 0 1 * * *\n\tprefix = replica_\n\tmonitor_warn = 2d\n\tmonitor_crit = 4d\n' "$_s" > "$FOR/c.conf"
    lim_gen /var/log/zfs-cron.log | grep 'check-snap-age\.sh'
}
_m=$(lim_fix 16); _m2=$(lim_fix 2)
check "LIM4 a fixed replica's monitor of 16 sources is split, no line over 998 bytes, each landing once; two sources = one line" "1:1:16:1" \
      "$([ "$(printf '%s\n' "$_m" | grep -c .)" -gt 1 ] && echo 1 || echo 0):$(printf '%s\n' "$_m" | sed -E 's/^([^ ]+ +){5}//' | LC_ALL=C awk 'length($0) > 998 { b = 1 } END { print b ? 0 : 1 }'):$(printf '%s\n' "$_m" | grep -o 'backup/replica/rpool/data/vm-1[0-9]*-disk-0' | sort | uniq -u | grep -c .):$(printf '%s\n' "$_m2" | grep -c .)"

# W18 (owner 2026-10-11): keep = N -- the medium keeps its own N newest replica_
# snapshots (delsnaps after a good copy), and the engine runs WITHOUT the mirror -M.
cat > "$FOR/c.conf" <<EOF
[defaults]
	host_label = f
[replica:mies]
	source   = tank/a
	dst      = usb/rep
	schedule = on-insert
	prefix   = replica_
	media    = removable
	recursive = yes
	keep     = 12
EOF
fo=$(for_run); frc=$?
_l=$(printf '%s\n' "$fo" | grep 'replica copy (mies)')
check "PRK1 keep = 12 renders rc=0: snapget with --source-keep=1 (W5), without -M and with -i (only its own snapshot travels), then delsnaps -R usb/rep/tank/a replica_ -M12 only after a good copy" "0:1:0:1" \
      "$frc:$(printf '%s' "$_l" | grep -c 'snapget.sh -m "replica_" --source-keep=1 -R -i "tank/a"'):$(printf '%s' "$_l" | grep -c 'snapget.sh -m "replica_" -M'):$(printf '%s' "$_l" | grep -c '\[ \$m -eq 0 \] && { /R/delsnaps.sh -A -R "usb/rep/tank/a" "replica_" -M12; m=\$?; }')"
printf '\thistory  = all\n' >> "$FOR/c.conf"
fo=$(for_run); frc=$?
_l=$(printf '%s\n' "$fo" | grep 'replica copy (mies)')
check "PRK1b keep with history = all (no -i): no --source-keep (REV-20261112-197: it needs -i), no -M, delsnaps still prunes the medium" "0:0:1:0:1" \
      "$frc:$(printf '%s' "$_l" | grep -c -- '--source-keep'):$(printf '%s' "$_l" | grep -c 'snapget.sh -m "replica_" -R "tank/a"'):$(printf '%s' "$_l" | grep -c 'snapget.sh -m "replica_" -M'):$(printf '%s' "$_l" | grep -c 'delsnaps.sh -A -R "usb/rep/tank/a" "replica_" -M12')"
sed -i '/^\thistory  = all$/d' "$FOR/c.conf"
sed -i 's/^\tkeep     = 12$//' "$FOR/c.conf"
fo=$(for_run)
check "PRK2 control: without keep the engine mirrors (-M), nothing prunes the medium, and no --source-keep (-M would carry a pruned source onto the medium)" "1:0:0" \
      "$(printf '%s\n' "$fo" | grep 'replica copy (mies)' | grep -c 'snapget.sh -m "replica_" -M'):$(printf '%s\n' "$fo" | grep 'replica copy (mies)' | grep -c delsnaps):$(printf '%s\n' "$fo" | grep 'replica copy (mies)' | grep -c -- '--source-keep')"
printf '[defaults]\n\thost_label = f\n[replica:pk]\n\tsource = tank/a\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tpassive = yes\n\tkeep = 3\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
check "PRK3 keep with passive = yes is refused (nothing of its own to keep)" "1:1" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s' "$fo" | grep -c 'nothing of its own to keep')"
# #42 (owner 2026-11-29): the vacuum -- passive WITHOUT -M, then one delsnaps per family on
# the medium after a good copy, joined with &&. Measured chain: pve10 the same day.
printf '[defaults]\n\thost_label = f\n[replica:vac]\n\tsource = tank/a\n\tdst = usb/rep\n\tschedule = 0 * * * *\n\tpassive = yes\n\tmedia = removable\n\trecursive = yes\n\tflags = -E __replicate_\n\tvacuum = automated_hourly:48 automated_daily:30\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
_l=$(printf '%s\n' "$fo" | grep 'replica copy (vac)')
check "PVAC1 vacuum renders rc=0: snapget -e -R without -M, then delsnaps per family on usb/rep/tank/a only after a good copy" "0:1:0:1" \
      "$frc:$(printf '%s' "$_l" | grep -c 'snapget.sh -e -R -E __replicate_ ":\{0,1\}tank/a" "usb/rep"'):$(printf '%s' "$_l" | grep -c 'snapget.sh -e -M'):$(printf '%s' "$_l" | grep -c '\[ \$m -eq 0 \] && { /R/delsnaps.sh -A -R "usb/rep/tank/a" "automated_hourly" -M48 && /R/delsnaps.sh -A -R "usb/rep/tank/a" "automated_daily" -M30 && /R/delsnaps.sh -A -R -S "usb/rep/tank/a" "prev_" -M7; m=\$?; }')"
check "PVAC1b the vacuum line parses as shell" "0" \
      "$(sh -n -c "$(printf '%s' "$_l" | sed -E 's/^([^ ]+ ){5}//')" 2>/dev/null; echo $?)"
# Each case starts from the same good config and must be refused for ITS reason (the
# message), not for one a previous case left behind. REV-20261129-B01: B1 the count range
# (a 19-digit count wrapped delsnaps' arithmetic and destroyed the family), B2 -M/-i/-T in
# flags, compact forms included.
cp "$FOR/c.conf" "$FOR/vac-base.conf"
while IFS='|' read -r _bad _why; do
    cp "$FOR/vac-base.conf" "$FOR/c.conf"
    case "$_bad" in
        vacuum*)  sed -i "s/^\tvacuum = .*/\t$_bad/" "$FOR/c.conf" ;;
        passive*) sed -i "s/^\tpassive = yes/\t$_bad\n\tprefix = replica_/" "$FOR/c.conf" ;;
        flags*)  sed -i "s/^\tflags = .*/\t$_bad/" "$FOR/c.conf" ;;
        *)        printf '\t%s\n' "$_bad" >> "$FOR/c.conf" ;;
    esac
    fo=$(for_run); frc=$?
    check "PVAC2 '$_bad' with a vacuum is refused ($_why) and no replica line is emitted" "1:1:0" \
          "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s\n' "$fo" | grep -c -- "$_why"):$(printf '%s\n' "$fo" | grep -c 'replica copy (vac)')"
done <<'PVAC2'
passive = no|needs passive = yes
history = newest|vacuum with history=
vacuum = automated_hourly:0|from 1 to 999999
vacuum = automated_hourly:9223372036854775808|from 1 to 999999
vacuum = automated_hourly:1000000|from 1 to 999999
vacuum = auto;id:3|letters, digits, dot
vacuum = automated_hourly|expected <family>:<count>
vacuum = automated_daily:3 automated_daily_x:4|one is the start of the other
vacuum = p:3 automated_hourly:2|one is the start of the other
vacuum = prev_x:3|one is the start of the other
keep = 3|keep
flags = -E __replicate_ -M|vacuum with -M
flags = -eM|vacuum with -M
flags = -E __replicate_ -i|vacuum with -i
flags = -T 3|vacuum with -T
PVAC2
cp "$FOR/vac-base.conf" "$FOR/c.conf"
fo=$(for_run); frc=$?
check "PVAC2 control: the same base config renders (rc 0, one replica line)" "0:1" \
      "$frc:$(printf '%s\n' "$fo" | grep -c 'replica copy (vac)')"
# #S1 (REV-20261208-B17): prev_:N sets the count of the renamed copies (default 7, PVAC1);
# it is the -S family, never a plain one, and the default does not repeat.
sed -i "s/^\tvacuum = .*/\tvacuum = automated_hourly:48 prev_:9/" "$FOR/c.conf"
fo=$(for_run); frc=$?
_l=$(printf '%s\n' "$fo" | grep 'replica copy (vac)')
check "PVACS prev_:9 renders the -S prune with -M9, once, and no plain prev_ family" "0:1:1:0" \
      "$frc:$(printf '%s' "$_l" | grep -c -- '-S "usb/rep/tank/a" "prev_" -M9; m='):$(printf '%s' "$_l" | grep -o 'prev_' | grep -c .):$(printf '%s' "$_l" | grep -c -- '-M7')"
printf '[defaults]\n\thost_label = f\n[replica:vm]\n\tsource = tank/a,tank/b\n\tdst = disk/rep\n\tschedule = 0 * * * *\n\tpassive = yes\n\tvacuum = automated_hourly:24\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
_l=$(printf '%s\n' "$fo" | grep 'replica copy (vm)')
check "PVAC3 vacuum with several sources: one loop, the prune per source (\$s), parses as shell" "0:1:0" \
      "$frc:$(printf '%s' "$_l" | grep -c 'delsnaps.sh -A "disk/rep/\$s" "automated_hourly" -M24'):$(sh -n -c "$(printf '%s' "$_l" | sed -E 's/^([^ ]+ ){5}//')" 2>/dev/null; echo $?)"
# A22 (field 2026-11-06): a passive replica's -E (add-replica --exclude-family, in flags)
# reaches the engine, so the pickup skips pvesr's __replicate_ as a relationship does.
printf '[defaults]\n\thost_label = f\n[replica:pe]\n\tsource = tank/a\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tpassive = yes\n\tflags = -E __replicate_ -E vzdump\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
check "A22 passive replica with -E in flags: rc=0 and snapget -e carries both -E" "0:1" \
      "$frc:$(printf '%s\n' "$fo" | grep 'replica copy (pe)' | grep -c 'snapget.sh -e -M .*-E __replicate_ -E vzdump')"
# REV-20261106-190: flags is pasted into root's crontab as written, so shell syntax
# in it is refused, and an -E value must be a family name. Render only -- nothing
# generated here is ever run. On d89e4cc4 this line rendered with the ';' intact.
for _bad in '-E foo;touch>/tmp/rev190-proof' '-E foo|id' '-E $(id)' '-E foo&' '-E a*b'; do
    printf '[defaults]\n\thost_label = f\n[replica:pe]\n\tsource = tank/a\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tpassive = yes\n\tflags = %s\n' "$_bad" > "$FOR/c.conf"
    fo=$(for_run); frc=$?
    check "REV190 flags='$_bad' is refused and no replica line is emitted" "1:0" \
          "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s\n' "$fo" | grep -c 'replica copy (pe)')"
done
# REV-190 r2: the verdict depended on the working directory -- '-E a*b' globbed to a
# file named axb there and passed. The same refusal with such a file present.
_g190=$(mktemp -d); : > "$_g190/axb"
printf '[defaults]\n\thost_label = f\n[replica:pe]\n\tsource = tank/a\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tpassive = yes\n\tflags = -E a*b\n' > "$FOR/c.conf"
fo=$(cd "$_g190" && for_run); frc=$?
rm -rf "$_g190"
check "REV190 r2 flags='-E a*b' is refused even with a file named axb in the working directory" "1:0" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s\n' "$fo" | grep -c 'replica copy (pe)')"
printf '[defaults]\n\thost_label = f\n[replica:pe]\n\tsource = tank/a\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tpassive = yes\n\tflags = -E autosnap_:x.1 -E __migration__\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
check "REV190 control: valid families render literally" "0:1" \
      "$frc:$(printf '%s\n' "$fo" | grep 'replica copy (pe)' | grep -c -- '-E autosnap_:x.1 -E __migration__ ')"
# A FIXED replica with several sources (found 2026-10-12 testing W18 on pve9b): its
# subshell sat bare after zfs-job's "--" -- a syntax error in cron and in run-replicas.
# The command part of every replica line must parse as shell.
printf '[defaults]\n\thost_label = f\n[replica:fx]\n\tsource = tank/a,tank/b\n\tdst = disk/rep\n\tschedule = 0 1 * * *\n\tprefix = replica_\n[replica:fk]\n\tsource = tank/c\n\tdst = disk/rep\n\tschedule = 0 2 * * *\n\tprefix = replica_\n\tkeep = 4\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
_bad=0
while IFS= read -r _ln; do
    sh -n -c "$(printf '%s' "$_ln" | sed -E 's/^([^ ]+ ){5}//')" 2>/dev/null || _bad=$((_bad + 1))
done < <(printf '%s\n' "$fo" | grep -E 'replica copy \((fx|fk)\)')
check "PRK4 FIXED replicas (several sources; keep with one source) render as lines that parse as shell" "0:0:2" \
      "$frc:$_bad:$(printf '%s\n' "$fo" | grep -cE "replica copy \((fx|fk)\).* -- /bin/sh -c '\( ")"
# R194 F1 (REV-20261112-194): a replica source is LOCAL, and ZFS allows ':' in a dataset
# name. snapget.sh reads what precedes the first ':' as [user@]host, so a list holding a
# ':' goes to the engine with an empty host part (':tank/data:part' = local), while the
# media gate gets the names literally. A list without ':' renders byte-identical.
printf '[defaults]\n\thost_label = f\n[replica:c1]\n\tsource = tank/data:part\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tprefix = replica_\n\tmedia = removable\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
_l="$(printf '%s\n' "$fo" | grep 'replica copy (c1)')"
check "R194-F1a: a source with ':' reaches the engine as local (':tank/data:part'), the gate literally" "0:1:1:0" \
      "$frc:$(printf '%s' "$_l" | grep -c -- '-M ":tank/data:part" "usb/rep"'):$(printf '%s' "$_l" | grep -c -- '--source tank/data:part '):$(printf '%s' "$_l" | grep -c -- '--source :')"
printf '[defaults]\n\thost_label = f\n[replica:c2]\n\tsource = backupnode:tank/data\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tprefix = replica_\n\tmedia = removable\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
_l="$(printf '%s\n' "$fo" | grep 'replica copy (c2)')"
check "R194-F1b: 'backupnode:tank/data' is ONE local name for engine and gate alike -- never an ssh host" "0:1:1" \
      "$frc:$(printf '%s' "$_l" | grep -c -- '-M ":backupnode:tank/data" "usb/rep"'):$(printf '%s' "$_l" | grep -c -- '--source backupnode:tank/data ')"
printf '[defaults]\n\thost_label = f\n[replica:c3]\n\tsource = tank/a,tank/b:x\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tprefix = replica_\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
_l="$(printf '%s\n' "$fo" | grep 'replica copy (c3)')"
check "R194-F1c: several sources, one with ':' -- every engine argument gets the local prefix" "0:1" \
      "$frc:$(printf '%s' "$_l" | grep -c -- '-M ":\$s" "usb/rep"')"
printf '[defaults]\n\thost_label = f\n[replica:c4]\n\tsource = tank/a,tank/b\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tprefix = replica_\n[replica:c5]\n\tsource = tank/c\n\tdst = usb/rep2\n\tschedule = 0 2 * * *\n\tprefix = replica_\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
check "R194-F1d: control -- sources without ':' render as before, no prefix" "0:1:1:0" \
      "$frc:$(printf '%s\n' "$fo" | grep 'replica copy (c4)' | grep -c -- '-M "\$s" "usb/rep"'):$(printf '%s\n' "$fo" | grep 'replica copy (c5)' | grep -c -- '-M "tank/c" "usb/rep2"'):$(printf '%s\n' "$fo" | grep 'replica copy' | grep -c '":')"
# W16 (owner 2026-10-11): history in a relationship's [dataset:] -- all (default, -I),
# newest -> -i, auto:N -> -T N, on every send line of the section; a second answer
# in flags is refused.
for_conf "	history = newest" ""
fo=$(for_run); frc=$?
check "PDH1 history = newest renders -i on both send lines of the section, rc=0" "0:2" \
      "$frc:$(printf '%s\n' "$fo" | grep 'snapget.sh' | grep -v delsnaps | grep -c ' -i ')"
for_conf "	history = auto:3" ""
fo=$(for_run)
check "PDH2 history = auto:3 renders -T 3" "2" "$(printf '%s\n' "$fo" | grep 'snapget.sh' | grep -c ' -T 3 ')"
for_conf "	history = newest
	flags = -i" ""
fo=$(for_run); frc=$?
check "PDH3 history together with -i in flags is refused" "1:1" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s' "$fo" | grep -c 'both decide how much of the gap travels')"
for_conf "" ""
fo=$(for_run)
check "PDH4 control: without history neither -i nor -T" "0" "$(printf '%s\n' "$fo" | grep 'snapget.sh' | grep -cE ' -i | -T ')"
# W17 (owner 2026-10-11): raw = yes in a relationship's [dataset:] -- the engines' -w.
for_conf "	raw = yes" ""
fo=$(for_run); frc=$?
check "PRW1 raw = yes renders -w on both send lines, rc=0" "0:2" "$frc:$(printf '%s\n' "$fo" | grep 'snapget.sh' | grep -c ' -w ')"
for_conf "	raw = yes
	flags = -w" ""
fo=$(for_run); frc=$?
check "PRW2 raw together with -w in flags is refused" "1:1" "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s' "$fo" | grep -c 'say it once, keep')"
for_conf "" ""
check "PRW3 control: without raw no -w" "0" "$(for_run | grep 'snapget.sh' | grep -c ' -w ')"
# Replica raw (owner 2026-10-12): a relationship pulled raw leaves its copy without the
# key; the replica of it must send raw too.
printf '[defaults]\n\thost_label = f\n[replica:rr]\n\tsource = tank/b\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tpassive = yes\n\tmedia = removable\n\traw = yes\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
check "PRW4 [replica:] raw = yes -> snapget -w inside the bracket, rc=0" "0:1" "$frc:$(printf '%s\n' "$fo" | grep 'replica copy (rr)' | grep -c 'snapget.sh -e -M -w ')"
sed -i 's/^\traw = yes$/\traw = yes\n\tflags = -w/' "$FOR/c.conf"
fo=$(for_run); frc=$?
check "PRW5 replica raw together with -w in flags is refused" "1:1" "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s' "$fo" | grep -c 'say it once, keep')"

# ===========================================================================
# Y. A MERGED PRUNE LINE MUST NOT BORROW SOMEBODY ELSE'S NAME
#
# Inline prune entities are grouped so that datasets sharing a schedule, a
# family, a retention and a scope become ONE delsnaps.sh call. The render then
# takes the notify label from members[0] and drops the rest.
#
# Measured on pve9, 2026-08-25, two prod relationships on one collector: four
# merged prune lines, every one announcing itself as "(p1-at)" -- including the
# ones sweeping p2's dataset. A failure pruning p2 would have sent an operator
# to look at p1. The file already carries this exact argument for `recursive`
# ("merging ... would silently give one of them the wrong scope"); notify was
# the field it forgot.
#
# The config below is the shape that produced it: two relationships, same tier,
# same retention, different notify.
YD="$TMPD/mergelabel"; mkdir -p "$YD"
cat > "$YD/jobs.conf" <<'YCONF'
[defaults]
	host_label = ytest

[template:hourly]
	send_schedule  = 37 * * * *
	prefix         = automated_hourly_
	notify_word    = snapshot
	prune_schedule = 51 * * * *
	pattern        = automated_hourly
	keep           = 24

[dataset:tank/a/tank/src]
	use_template = hourly
	src          = acct@10.0.0.1:tank/src
	recursive    = flat
	pair_label   = r1
	notify       = r1-at

[dataset:tank/b/tank/src]
	use_template = hourly
	src          = acct@10.0.0.2:tank/src
	recursive    = flat
	pair_label   = r2
	notify       = r2-at
YCONF

y_render()  { bash "$1" -c "$YD/jobs.conf" 2>/dev/null; }
y_count()   { printf '%s\n' "$1" | grep -c "delsnaps.sh"; }
y_wrong()   { printf '%s\n' "$1" | grep "delsnaps.sh" | grep -c 'tank/b/tank/src[^|]*(r1-at)'; }
y_merged()  { printf '%s\n' "$1" | grep "delsnaps.sh" | grep -c 'tank/a/tank/src,tank/b/tank/src'; }

y_new="$(y_render "$GEN")"
check "Y1: two relationships get two prune lines, not one shared one" \
      "lines=2 merged=0" "lines=$(y_count "$y_new") merged=$(y_merged "$y_new")"

check "Y2: no prune line sweeps one relationship's dataset under another's name" \
      "wrong=0" "wrong=$(y_wrong "$y_new")"

# CONTROL: the datasets of ONE relationship must still merge. Without this, Y1
# would pass against a build that stopped grouping altogether -- which would
# turn every collector's prune section into one line per dataset.
cat > "$YD/same.conf" <<'YCONF'
[defaults]
	host_label = ytest

[template:hourly]
	send_schedule  = 37 * * * *
	prefix         = automated_hourly_
	notify_word    = snapshot
	prune_schedule = 51 * * * *
	pattern        = automated_hourly
	keep           = 24

[dataset:tank/a/tank/src]
	use_template = hourly
	src          = acct@10.0.0.1:tank/src
	recursive    = flat
	pair_label   = r1
	notify       = r1-at

[dataset:tank/a/tank/src2]
	use_template = hourly
	src          = acct@10.0.0.1:tank/src2
	recursive    = flat
	pair_label   = r1
	notify       = r1-at
YCONF
y_same="$(bash "$GEN" -c "$YD/same.conf" 2>/dev/null)"
check "Y3 control: datasets of the SAME relationship still merge into one call" \
      "lines=1" "lines=$(printf '%s\n' "$y_same" | grep -c delsnaps.sh)"

# ============================================================================
# Z -- settings.ini: THE FILE THE READER HAS BEEN READING SINCE NOBODY HAD ONE.
#
# settings_get has looked in /etc/zfs-snapshot-all/settings.ini since 2026-08-26.
# No host had the file, so its two keys -- `catchup_max_age` and `quiesce` --
# existed only in the code that looked for them. Owner direction, 2026-08-27:
# the file must exist, and it must say what a failed freeze now does.
#
# Tested as a ROUND TRIP, deliberately: the writer's output is fed back to
# settings_get, the real reader, instead of being grepped for the strings this
# suite expects. A template that documented a key the parser cannot parse would
# pass every grep and fail every host.
# ============================================================================
ZD="$TMPD/settingsini"
mkdir -p "$ZD"

( source "$LIB" >/dev/null 2>&1
  settings_write_default "$ZD/etc/settings.ini" ) \
  && ok "Z1 the writer creates the file" \
  || bad "Z1 the writer creates the file" "settings_write_default returned non-zero"

# Z2 -- it NEVER overwrites. This runs from every deploy, and the file exists to
# be hand-edited; a writer that refreshed it would silently discard the edit.
printf 'catchup_max_age = 42\n' > "$ZD/etc/settings.ini"
if ( source "$LIB" >/dev/null 2>&1; settings_write_default "$ZD/etc/settings.ini" ); then
    bad "Z2 an existing file is never overwritten" "the writer reported success on an existing path"
else
    ok "Z2 an existing file is never overwritten"
fi
z_kept="$( source "$LIB" >/dev/null 2>&1
           SETTINGS_FILE="$ZD/etc/settings.ini" settings_get catchup_max_age 1800 )"
check "Z2b ...and the hand-edited value survives it" "42" "$z_kept"

# Back to a fresh template for the round trip.
rm -f "$ZD/etc/settings.ini"
( source "$LIB" >/dev/null 2>&1; settings_write_default "$ZD/etc/settings.ini" ) >/dev/null 2>&1

# Z3 -- readable by somebody who is not root. gen-cron.sh and zfs-backup.sh read
# this file AS THE DELEGATED ACCOUNT, and an unreadable settings file does not
# fail: settings_get falls back to the built-in default, silently. Mode is the
# only thing standing between an edited policy and a silently ignored one.
z_mode="$(ls -l "$ZD/etc/settings.ini" | cut -c1-10)"
case "$z_mode" in
    -rw-r--r--) ok "Z3 the file is world-readable, so a non-root reader gets what it says" ;;
    *)          bad "Z3 the file is world-readable, so a non-root reader gets what it says" "mode=$z_mode" ;;
esac

# Z4 -- A FRESH FILE CHANGES NOTHING. Every key in the template is commented, so
# a host that has just been deployed behaves exactly as it did before it had the
# file. This is the assertion that lets Phase 2a run on production unattended.
z_q="$( source "$LIB" >/dev/null 2>&1
        SETTINGS_FILE="$ZD/etc/settings.ini" settings_get quiesce "BUILTIN" )"
check "Z4 a fresh file leaves quiesce at the built-in default" "BUILTIN" "$z_q"
z_c="$( source "$LIB" >/dev/null 2>&1
        SETTINGS_FILE="$ZD/etc/settings.ini" settings_get catchup_max_age 1800 )"
check "Z4b ...and catchup_max_age too" "1800" "$z_c"

# Z5 -- POSITIVE CONTROL, and the one that makes Z4 mean something: uncommenting
# the documented line must actually take effect. Without this pair, a template
# whose `quiesce` line was misspelled -- or commented in a way settings_get could
# not later parse -- would pass Z4 for the wrong reason.
sed -i 's/^#quiesce = auto$/quiesce = auto,strict/' "$ZD/etc/settings.ini"
z_q2="$( source "$LIB" >/dev/null 2>&1
         SETTINGS_FILE="$ZD/etc/settings.ini" settings_get quiesce "BUILTIN" )"
check "Z5 uncommenting the documented quiesce line takes effect" "auto,strict" "$z_q2"
sed -i 's/^#catchup_max_age = 1800$/catchup_max_age = 900/' "$ZD/etc/settings.ini"
z_c2="$( source "$LIB" >/dev/null 2>&1
         SETTINGS_FILE="$ZD/etc/settings.ini" settings_get catchup_max_age 1800 )"
check "Z5b ...and so does catchup_max_age" "900" "$z_c2"

# Z6 -- what the template SAYS about the value it documents. The whole point of
# the file is that an operator reads it before uncommenting, and the one thing
# they must not miss is that `quiesce` here reaches the tier that deliberately
# has none. Checked as a property of the shipped text, not of a fixture copy.
z_text="$( rm -f "$ZD/fresh.ini"
           source "$LIB" >/dev/null 2>&1
           settings_write_default "$ZD/fresh.ini" >/dev/null 2>&1
           cat "$ZD/fresh.ini" )"
case "$z_text" in
    *HOURLY*) ok "Z6 the template warns that this key reaches the hourly tier" ;;
    *)        bad "Z6 the template warns that this key reaches the hourly tier" "no mention of the hourly tier" ;;
esac
case "$z_text" in
    *",strict"*) ok "Z6b ...and names ',strict' as the way to refuse a failed freeze" ;;
    *)           bad "Z6b ...and names ',strict' as the way to refuse a failed freeze" "no mention of ,strict" ;;
esac
# The value the engines now use by default, stated in the file an operator reads.
case "$z_text" in
    *_crash_*) ok "Z6c ...and says a degraded snapshot is named '_crash_'" ;;
    *)         bad "Z6c ...and says a degraded snapshot is named '_crash_'" "no mention of the marker" ;;
esac

# Z7 -- SECTIONS (owner 2026-10-19: "nowy plik ustawień z sekcjami"). A bare key is
# [engine], and so is every line before the first [section] -- the flat files of
# 2026-08-26 read unchanged. settings_set writes ONE key into its section, keeps
# comments, replaces a live line in place and never touches a commented example.
ZS="$ZD/etc/sect.ini"
printf '# head\ncatchup_max_age = 600\n\n[alerts]\n#digest_time = 07:00   # example\nemail = a@b.pl\n\n[gui]\nlanguage = pl\n' > "$ZS"
z7() { ( source "$LIB" >/dev/null 2>&1; SETTINGS_FILE="$ZS" settings_get "$@" ); }
check "Z7 a bare key reads the lines before the first section" "600" "$(z7 catchup_max_age 1800)"
check "Z7b section.key reads its section" "a@b.pl" "$(z7 alerts.email root)"
check "Z7c the same key name in another section is not read" "fallback" "$(z7 gui.email fallback)"
check "Z7d a commented example is not a value" "07:00x" "$(z7 alerts.digest_time 07:00x)"
( source "$LIB" >/dev/null 2>&1
  settings_set alerts.digest_time 06:30 "$ZS"; settings_set alerts.email c@d.pl "$ZS"
  settings_set monitor.interval 10m "$ZS"; settings_set catchup_max_age 900 "$ZS" )
check "Z7e set: a new key of an existing section" "06:30" "$(z7 alerts.digest_time x)"
check "Z7f set: a live key replaced in place" "c@d.pl" "$(z7 alerts.email x)"
check "Z7g set: a missing section is appended" "10m" "$(z7 monitor.interval x)"
check "Z7h set: a bare key stays in the head" "900" "$(z7 catchup_max_age x)"
if [ "$(grep -c '^email' "$ZS")" = 1 ] && grep -q '^#digest_time = 07:00' "$ZS" && grep -q '^# head' "$ZS" \
   && [ "$(grep -c '^\[alerts\]' "$ZS")" = 1 ]; then
    ok "Z7i set: one live line per key, comments and examples kept, no duplicated section"
else
    bad "Z7i set: file shape" "$(cat "$ZS")"
fi
check "Z7j HH:MM -> daily cron" "30 6 * * *" "$( source "$LIB" >/dev/null 2>&1; settings_time_to_cron 06:30 )"
check "Z7k :MM -> hourly cron" "15 * * * *" "$( source "$LIB" >/dev/null 2>&1; settings_time_to_cron :15 )"
check "Z7l 15m -> */15" "*/15 * * * *" "$( source "$LIB" >/dev/null 2>&1; settings_interval_to_cron 15m )"
check "Z7m 25m does not divide an hour -> refused" "NO" "$( source "$LIB" >/dev/null 2>&1; settings_interval_to_cron 25m || echo NO )"
check "Z7n 24:00 -> refused" "NO" "$( source "$LIB" >/dev/null 2>&1; settings_time_to_cron 24:00 || echo NO )"
# The shipped template carries every section the GUI shows, all commented: a fresh
# host still behaves as before (Z4), now for the new keys too.
rm -f "$ZD/fresh2.ini"; ( source "$LIB" >/dev/null 2>&1; settings_write_default "$ZD/fresh2.ini" ) >/dev/null 2>&1
check "Z7o a fresh template leaves alerts.digest_time at the built-in" "BUILTIN" "$( source "$LIB" >/dev/null 2>&1; SETTINGS_FILE="$ZD/fresh2.ini" settings_get alerts.digest_time BUILTIN )"
if [ "$(grep -cE '^\[(gui|alerts|capacity|monitor|new_relation|update)\]$' "$ZD/fresh2.ini")" = 6 ]; then
    ok "Z7p the template has the six sections of the F10 window"
else
    bad "Z7p template sections" "$(grep -n '^\[' "$ZD/fresh2.ini")"
fi

echo "--------------------------------------------"
# B17 (#204, owner 2026-12-08): first_copy on a replica -- second-oldest renders
# --first-copy=second-oldest on the passive replica's line; it needs passive; newest
# (the default) and an absent field render nothing; another value is refused.
printf '[defaults]\n\thost_label = f\n[replica:fc1]\n\tsource = tank/a\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tpassive = yes\n\tfirst_copy = second-oldest\n[replica:fc2]\n\tsource = tank/b\n\tdst = usb/rep2\n\tschedule = 0 2 * * *\n\tpassive = yes\n\tfirst_copy = newest\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
check "PFC1 first_copy = second-oldest renders --first-copy=second-oldest on the passive replica only; newest renders nothing" "0:1:0" \
      "$frc:$(printf '%s\n' "$fo" | grep 'replica copy (fc1)' | grep -c -- '-e -M --first-copy=second-oldest "tank/a" "usb/rep"'):$(printf '%s\n' "$fo" | grep 'replica copy (fc2)' | grep -c -- '--first-copy')"
printf '[defaults]\n\thost_label = f\n[replica:fc3]\n\tsource = tank/a\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tprefix = replica_\n\tfirst_copy = second-oldest\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
check "PFC2 first_copy = second-oldest without passive is refused" "1:1" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s\n' "$fo" | grep -c 'first_copy = second-oldest needs passive = yes')"
printf '[defaults]\n\thost_label = f\n[replica:fc4]\n\tsource = tank/a\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tpassive = yes\n\tfirst_copy = oldest\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
check "PFC3 first_copy = oldest is refused, naming both values" "1:1" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s\n' "$fo" | grep -c "first_copy='oldest' -- expected newest")"
# #D11 round 2: first_copy = second-oldest carries the whole history, so a replica that sends
# only its newest (history = newest -> -i) is refused at install; history = all renders.
printf '[defaults]\n\thost_label = f\n[replica:fc5]\n\tsource = tank/a\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tpassive = yes\n\thistory = newest\n\tfirst_copy = second-oldest\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
check "PFC4 first_copy = second-oldest with history = newest is refused" "1:1" \
      "$([ "$frc" -ne 0 ] && echo 1 || echo 0):$(printf '%s\n' "$fo" | grep -c 'first_copy = second-oldest carries the whole history to the medium')"
printf '[defaults]\n\thost_label = f\n[replica:fc6]\n\tsource = tank/a\n\tdst = usb/rep\n\tschedule = 0 1 * * *\n\tpassive = yes\n\thistory = all\n\tfirst_copy = second-oldest\n' > "$FOR/c.conf"
fo=$(for_run); frc=$?
check "PFC5 ...with history = all it renders, no -i" "0:1:0" \
      "$frc:$(printf '%s\n' "$fo" | grep 'replica copy (fc6)' | grep -c -- '--first-copy=second-oldest'):$(printf '%s\n' "$fo" | grep 'replica copy (fc6)' | grep -c -- ' -i ')"

echo "--------------------------------------------"
# ---- #97: gen-cron without per-line subshells ----
# The functions are cut out of gen-cron.sh and run alone: cron_max_gap_minutes (one awk
# walk instead of ~30k bash steps), trim_v / resolve_field_v (no $(...) per call).
_gc_fns=$(sed -n '/^_cron_name2num()/,/^}/p; /^_cron_expand()/,/^}/p; /^declare -A CRON_GAP_CACHE/p; /^cron_max_gap_minutes()/,/^}/p; /^trim_v()/,/^}/p; /^resolve_field_v()/,/^}/p' "$GEN")
while IFS='=' read -r _gs _gw; do
    [ -n "$_gs" ] || continue
    _gw="${_gw#@}"
    _gg=$( eval "$_gc_fns"; cron_max_gap_minutes "$_gs" </dev/null )
    check "#97 gap of '$_gs'" "$_gw" "$_gg"
done <<'GAPS'
0 * * * *=60
*/15 * * * *=15
7 3 * * *=1440
31 3 1 * *=44640
0 0 * * 0=10080
0 0 1 1 *=527040
0 0 29 2 *=@
0 12 * * 1-5=4320
30 2 1,15 * *=24480
0 0 1 * 1=10080
*/7 */3 * * *=124
0 6 * * sun=10080
0 6 * jan,jul *=221760
0 0 31 * *=87840
0 0 * * 7=10080
10 0 1 */3 *=132480
0 9-17 * * 1-5=3840
0 0 13 * 5=10080
* * * * *=1
59 23 31 12 *=525600
20 4 * 2 *=486720
0 1 1-7 * 0=10080
GAPS
check "#97 trim_v strips both ends, keeps the inside" "[a b]" \
      "$( eval "$_gc_fns"; trim_v x $'   a b\t '; printf '[%s]' "$x" )"
check "#97 trim_v of an all-space input is empty" "[]" \
      "$( eval "$_gc_fns"; trim_v x '    '; printf '[%s]' "$x" )"
_gc_rf() {   # <field> <ds> -> "rc:value" ; v starts as "old"
    ( eval "$_gc_fns"; SEP=$'\x1f'; declare -A INI=()
      INI["dataset:a${SEP}f"]=1; INI["template:t${SEP}f"]=2; INI["defaults${SEP}g"]=3
      v=old; resolve_field_v v "$1" "$2" template:t defaults; echo "$?:$v" )
}
check "#97 resolve_field_v: the dataset layer wins" "0:1" "$(_gc_rf f dataset:a)"
check "#97 resolve_field_v: an empty DS skips to the template" "0:2" "$(_gc_rf f '')"
check "#97 resolve_field_v: falls through to defaults" "0:3" "$(_gc_rf g dataset:a)"
check "#97 resolve_field_v: unresolved is status 1 and an empty var" "1:" "$(_gc_rf h dataset:a)"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
