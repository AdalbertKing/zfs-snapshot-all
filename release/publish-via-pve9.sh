#!/bin/bash
# release/publish-via-pve9.sh -- publish a release: pve9 builds it, this PC pushes it.
#
#   release/publish-via-pve9.sh [<dev-ref>] [--dry-run] [--no-lab] [--accept-open-review=REV-...[,REV-...]]
#
#   <dev-ref>   default origin/main (fetched first); resolved here to a full SHA
#   --dry-run   build and check on pve9, fetch the commit here, do not push
#   --no-lab    do not self-update the lab hosts after the push
#   --accept-open-review=REV-...  the Owner's named risk acceptance (V3.7), passed to publish.sh
#
#   rc 0  published, and every lab host is at it (unless --no-lab); --dry-run: checked
#   rc 1  NOT published: refused before the push, or the push failed and the release main
#         still reads the previous release (any rc other than 0, 3 and 4 is also "not published":
#         it can only come from a step before the push)
#   rc 3  PUBLISHED (read back), but a lab host failed or could not be proven updated
#   rc 4  OUTCOME UNKNOWN: the push's result could not be read back (see the message)
#
# Why (WORKFLOW W11, 2026-11-13): publish.sh's gates take 10+ minutes on Windows and seconds on
# pve9, but only this PC holds the GitHub credentials and the private name list. So:
#   1. pve9: a dev checkout at <dev-sha> runs release/publish-stage.sh, which runs publish.sh
#      --push with every gate; its push goes to a bare repository on pve9, not to GitHub. The
#      name list is sent on stdin and deleted there on exit.
#   2. here: the staged commit comes back as a git bundle; it must be exactly one commit on top
#      of the release repository's current main, with RELEASE-OF = <dev-sha>; then a plain
#      `git push` (never --force).
#   3. lab hosts self-update at once; production follows its update cron (W11.3).
#
# Needs: plink/pscp with the lab key (Pageant), ZFS_NAME_DENYLIST or the default path below.
set -euo pipefail
die() { echo "publish-via-pve9: $*" >&2; exit 1; }
HOST="${PUBLISH_HOST:-192.168.28.99}"
# PUBLISH_DEV_URL / PUBLISH_REL_URL / PUBLISH_STAGE: stand-ins for the release suite only.
DEV_URL="${PUBLISH_DEV_URL:-https://github.com/AdalbertKing/zfs-snapshot-all.git}"
REL_URL="${PUBLISH_REL_URL:-https://github.com/AdalbertKing/zfsbackup.git}"
DL="${ZFS_NAME_DENYLIST:-/d/projekty/zfs-cron-configs/release-name-denylist.txt}"
LAB_HOSTS="${PUBLISH_LAB_HOSTS:-192.168.28.98 192.168.28.96 192.168.28.92}"  # pve10 moved from .97, 2026-12-10 (#230)
STAGE="${PUBLISH_STAGE:-/root/relstage}"

ref="origin/main" dry=0 lab=1 acc=""
for a in "$@"; do
    case "$a" in
        --dry-run) dry=1 ;;
        --no-lab) lab=0 ;;
        --accept-open-review=*)
            # Owner risk acceptance (V3.7), passed through to publish.sh's review gate. Data,
            # not a command: REV ids only, or refused.
            acc="${a#*=}"
            [[ "$acc" =~ ^REV-[0-9]{8}-[A-Z0-9]+(,REV-[0-9]{8}-[A-Z0-9]+)*$ ]] \
                || die "--accept-open-review needs REV ids (REV-YYYYMMDD-NNN[,...]), got '$acc'" ;;
        -*) die "unknown option '$a'" ;;
        *) ref="$a" ;;
    esac
done
[ -r "$DL" ] && grep -qvE '^[[:space:]]*(#|$)' "$DL" || die "the private name list '$DL' is missing or empty"
repo="$(cd "$(dirname "$0")/.." && pwd)"
git -C "$repo" fetch -q origin main
rev=$(git -C "$repo" rev-parse --verify "$ref^{commit}") || die "'$ref' is not a commit"
# REV-20261113-B01 F1: a real release is the CURRENT dev main, read from GitHub now -- not any
# ancestor of it (an older candidate carries an older review state). Read again right before
# the push: main may move while pve9 builds. What is left is the gap between that read and the
# push itself (seconds); two repositories cannot be updated atomically. A dry run may try any
# commit (nothing is pushed).
dev_main() {   # the dev repository's main as GitHub has it now, or refuse
    local m
    m=$(git ls-remote "$DEV_URL" refs/heads/main 2>/dev/null | cut -f1) || m=""
    case "$m" in
        [0-9a-f]*) [ "${#m}" -eq 40 ] && [ -z "${m//[0-9a-f]/}" ] && { printf '%s' "$m"; return 0; } ;;
    esac
    die "cannot read the dev repository's main from $DEV_URL (got '${m:0:60}') -- not publishing"
}
if [ "$dry" -eq 0 ]; then
    now=$(dev_main)
    [ "$rev" = "$now" ] || die "$rev is not the current dev main ($now) -- a release is fresh main; nothing pushed"
fi
t0=$(date +%s)
pl() { MSYS_NO_PATHCONV=1 plink -batch "root@$HOST" "$@"; }

echo "== 1/3 pve9 ($HOST): build ${rev:0:12} with every gate"
# DEV SOURCE (owner 2026-11-15: the dev repository goes private). With the read-only
# deploy key /root/.ssh/zfs-dev-readonly on the test host the clone is fetched over ssh
# with that key; without it, over anonymous https as before. Same lines in
# test/remote-suite.sh, test/ship.sh and release/publish-via-pve9.sh.
# Here the https URL is $DEV_URL (PUBLISH_DEV_URL names a stand-in for the release suite);
# only the real dev repository switches to ssh.
remote="set -e; d=$STAGE/dev; mkdir -p $STAGE
k=/root/.ssh/zfs-dev-readonly; u=$DEV_URL
if [ -f \$k ] && [ \"\$u\" = https://github.com/AdalbertKing/zfs-snapshot-all.git ]; then u=git@github.com:AdalbertKing/zfs-snapshot-all.git; export GIT_SSH_COMMAND=\"ssh -i \$k -o IdentitiesOnly=yes -o BatchMode=yes\"; fi
[ -d \$d/.git ] || git clone -q \$u \$d
git -C \$d remote set-url origin \$u
git -C \$d fetch -q origin
git -C \$d checkout -q --detach $rev
bash \$d/release/publish-stage.sh $rev $STAGE${acc:+ --accept-open-review=$acc}"
out=$(pl "$remote" < "$DL") || die "the pve9 stage failed (its output is above)"
line=$(printf '%s\n' "$out" | grep '^STAGED ' | tail -n 1)
[ -n "$line" ] || die "pve9 did not report a staged commit"
read -r _ relsha base <<<"$line"
echo "   staged $relsha on top of $base ($(( $(date +%s) - t0 )) s)"

echo "== 2/3 here: fetch, check, push"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
lb="$tmp/out.bundle"; command -v cygpath >/dev/null && lb=$(cygpath -w "$lb")   # pscp is a Windows program
MSYS_NO_PATHCONV=1 pscp -batch -q "root@$HOST:$STAGE/out.bundle" "$lb" || die "cannot copy the bundle from pve9"
git clone -q "$REL_URL" "$tmp/rel"
cur=$(git -C "$tmp/rel" rev-parse HEAD)
[ "$cur" = "$base" ] || die "the release repository moved since pve9 built on it ($base -> $cur); run again"
git -C "$tmp/rel" fetch -q "$tmp/out.bundle" "refs/heads/main:refs/heads/staged"
[ "$(git -C "$tmp/rel" rev-parse staged)" = "$relsha" ] || die "the bundle does not hold $relsha"
[ "$(git -C "$tmp/rel" rev-parse staged^)" = "$base" ] || die "$relsha is not one commit on top of $base"
[ "$(git -C "$tmp/rel" show staged:RELEASE-OF | head -n 1)" = "$rev" ] || die "RELEASE-OF of $relsha is not $rev"
git -C "$tmp/rel" log -1 --format='   %h %s' staged
if [ "$dry" -eq 1 ]; then
    echo "   --dry-run: not pushed"
    exit 0
fi
now=$(dev_main)
[ "$rev" = "$now" ] || die "the dev main moved while pve9 built ($rev -> $now) -- nothing pushed; run again"
# REV-20261113-B01 round 3 (I3): the outcome is what the release repository's main reads after
# the push, not the push's exit code -- an accepted push can still report a failure. Read up
# to $PUBLISH_READBACK_TRIES times, $PUBLISH_READBACK_DELAY s apart. Each read is a separate
# moment; nothing here is atomic across the two repositories.
prc=0
git -C "$tmp/rel" push -q origin staged:main || prc=$?
rb=""
for i in $(seq 1 "${PUBLISH_READBACK_TRIES:-3}"); do
    rb=$(git ls-remote "$REL_URL" refs/heads/main 2>/dev/null | cut -f1) || rb=""
    { [ "${#rb}" -eq 40 ] && [ -z "${rb//[0-9a-f]/}" ]; } || rb=""
    [ "$rb" != "$relsha" ] || break
    [ "$i" -eq "${PUBLISH_READBACK_TRIES:-3}" ] || sleep "${PUBLISH_READBACK_DELAY:-2}"
done
if [ "$rb" = "$relsha" ]; then
    [ "$prc" -eq 0 ] || echo "   note: git push returned rc $prc, but the release main reads ${relsha:0:7}: PUBLISHED"
elif [ "$rb" = "$base" ] && [ "$prc" -ne 0 ]; then
    die "the push failed (rc $prc) and the release main still reads the previous release ${base:0:7}: NOT PUBLISHED; it is safe to run again"
else
    echo "publish-via-pve9: OUTCOME UNKNOWN: git push rc $prc; the release main reads '${rb:-nothing}' (published would be $relsha, unchanged would be $base)." >&2
    echo "publish-via-pve9: check 'git ls-remote $REL_URL refs/heads/main' by hand; run again only when it reads $base. Nothing is rolled back." >&2
    exit 4
fi
# From here the release IS published: a later failure is reported as such, never undone --
# even an unexpected one in the lab step ends as rc 3, not as "not published".
trap 'rc=$?; rm -rf "$tmp"; if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ]; then echo "publish-via-pve9: PUBLISHED ${relsha:0:7}; the lab step stopped with rc $rc -- check the lab hosts by hand" >&2; exit 3; fi' EXIT
echo "   pushed: zfsbackup main = ${relsha:0:7} ($(( $(date +%s) - t0 )) s)"

[ "$lab" -eq 1 ] || exit 0
# REV-20261113-B01 round 3 (I4): each lab host answers in a fixed shape, one line each:
#   update-rc:<n>    root:<40-hex>|root:none    account:absent|account:present <40-hex>|account:unknown
# account:absent only when getent says "not found" (rc 2), the host's passwd source is local files
# only (nsswitch.conf "passwd: files", optionally "systemd"), and /etc/passwd is readable and has
# no such line. The account this checks, zfsbackup, is the one `--local-user=zfsbackup` makes,
# a local /etc/passwd account; with no network user source a not-found answer is final. Measured 2026-11-14 on pve9b and pve11: "passwd: files".
# Any other combination is unknown, and an unknown host fails.
# A host is ok only with ssh rc 0, update rc 0, root = the release, and the account absent or
# at the release. Missing, repeated or malformed lines, or unknown, fail the host: rc 3 --
# published, lab incomplete.
# The root checkout is read from /root/scripts/zfs-snapshot-all first, the path root's cron
# runs; /root/zfs-snapshot-all only where that does not exist. On pve10 an old test clone in
# /root/zfs-snapshot-all (2026-11-17) was read instead, and 1.0.28 and 1.0.29 reported a lab
# failure that was not one.
echo "== 3/3 lab hosts: self-update now (production: its update cron)"
labcmd='u=0; /root/.zfs-snapshot-all-update-state/update-control.sh --self-update >/dev/null 2>&1 || u=$?; echo "update-rc:$u"
r=none; for d in /root/scripts/zfs-snapshot-all /root/zfs-snapshot-all; do if [ -d $d/.git ]; then r=$(git -C $d rev-parse HEAD 2>&1 | head -n 1); break; fi; done; echo "root:$r"
g=0; getent passwd zfsbackup >/dev/null 2>&1 || g=$?
if [ $g -eq 0 ]; then echo "account:present $(su -s /bin/sh zfsbackup -c "cd ~/zfs-snapshot-all && git pull -q --ff-only origin main >/dev/null 2>&1; git rev-parse HEAD" 2>&1 | head -n 1)"
elif [ $g -eq 2 ] && grep -Eq "^passwd:[[:space:]]+files([[:space:]]+systemd)?[[:space:]]*$" /etc/nsswitch.conf && [ -r /etc/passwd ] && ! grep -q "^zfsbackup:" /etc/passwd; then echo account:absent
else echo account:unknown; fi; true'
is_sha() { [ "${#1}" -eq 40 ] && [ -z "${1//[0-9a-f]/}" ]; }
labfail=""
for h in $LAB_HOSTS; do
    prc=0
    v=$(MSYS_NO_PATHCONV=1 timeout 120 plink -batch "root@$h" "$labcmd" 2>&1 | tr -d '\r') || prc=$?
    why=""
    [ "$prc" -eq 0 ] || why="$why ssh/timeout rc $prc;"
    for k in update-rc root account; do
        n=$(printf '%s\n' "$v" | grep -c "^$k:" || true)
        [ "$n" -eq 1 ] || why="$why $n '$k:' lines (want 1);"
    done
    urc=$(printf '%s\n' "$v" | sed -n 's/^update-rc://p' | head -n 1)
    root=$(printf '%s\n' "$v" | sed -n 's/^root://p' | head -n 1)
    acc=$(printf '%s\n' "$v" | sed -n 's/^account://p' | head -n 1)
    [ "$urc" = 0 ] || why="$why update rc '${urc:0:20}';"
    [ "$root" = "$relsha" ] || why="$why root checkout '${root:0:40}';"
    case "$acc" in
        absent) acct="no zfsbackup account" ;;
        "present "*) acct="account at ${relsha:0:7}"; a="${acc#present }"
            { is_sha "$a" && [ "$a" = "$relsha" ]; } || why="$why account checkout '${a:0:40}';" ;;
        *) acct=""; why="$why account '${acc:0:40}' (not absent/present);" ;;
    esac
    if [ -z "$why" ]; then
        echo "   $h: ok, root at ${relsha:0:7}; $acct"
    else
        echo "   $h: FAILED (expected ${relsha:0:7}):$why"
        labfail="$labfail $h"
    fi
done
if [ -n "$labfail" ]; then
    echo "publish-via-pve9: PUBLISHED ${relsha:0:7}; the lab update failed on:$labfail -- the release stays published, update those hosts by hand" >&2
    exit 3
fi
