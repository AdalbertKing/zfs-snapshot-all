#!/bin/bash
# release/publish-via-pve9.sh -- publish a release: pve9 builds it, this PC pushes it.
#
#   release/publish-via-pve9.sh [<dev-ref>] [--dry-run] [--no-lab]
#
#   <dev-ref>   default origin/main (fetched first); resolved here to a full SHA
#   --dry-run   build and check on pve9, fetch the commit here, do not push
#   --no-lab    do not self-update the lab hosts after the push
#
#   rc 0  published (and every lab host updated, unless --no-lab); --dry-run: checked
#   rc 3  PUBLISHED, but the release read-back or a lab host update failed (named in the output)
#   any other non-zero rc: not published -- refused, or failed before or at the push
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
DEV_URL="https://github.com/AdalbertKing/zfs-snapshot-all.git"
REL_URL="https://github.com/AdalbertKing/zfsbackup.git"
DL="${ZFS_NAME_DENYLIST:-/d/projekty/zfs-cron-configs/release-name-denylist.txt}"
LAB_HOSTS="${PUBLISH_LAB_HOSTS:-192.168.28.98 192.168.28.96 192.168.28.97}"
STAGE=/root/relstage

ref="origin/main" dry=0 lab=1
for a in "$@"; do
    case "$a" in
        --dry-run) dry=1 ;;
        --no-lab) lab=0 ;;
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
remote="set -e; d=$STAGE/dev; mkdir -p $STAGE
[ -d \$d/.git ] || git clone -q $DEV_URL \$d
git -C \$d fetch -q origin
git -C \$d checkout -q --detach $rev
bash \$d/release/publish-stage.sh $rev $STAGE"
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
git -C "$tmp/rel" push -q origin staged:main || die "the push to the release repository failed -- nothing published"
# From here the release IS published: a later failure is reported as such, never undone.
[ "$(git ls-remote "$REL_URL" refs/heads/main | cut -f1)" = "$relsha" ] \
    || { echo "publish-via-pve9: PUSHED $relsha, but the release repository's main does not read back as it -- check it by hand" >&2; exit 3; }
echo "   pushed: zfsbackup main = ${relsha:0:7} ($(( $(date +%s) - t0 )) s)"

[ "$lab" -eq 1 ] || exit 0
# REV-20261113-B01 F2: each host's update result and BOTH checkouts are checked against the
# published commit. A failed or stale host is listed and the run ends with rc 3: published,
# lab incomplete. Every other non-zero rc means nothing was published by this run.
echo "== 3/3 lab hosts: self-update now (production: its update cron)"
labcmd='u=0; /root/.zfs-snapshot-all-update-state/update-control.sh --self-update >/dev/null 2>&1 || u=$?; echo "update-rc:$u"; for d in /root/zfs-snapshot-all /root/scripts/zfs-snapshot-all; do [ -d $d/.git ] && { echo "root:$(git -C $d rev-parse HEAD)"; break; }; done; id zfsbackup >/dev/null 2>&1 && echo "account:$(su -s /bin/sh zfsbackup -c "cd ~/zfs-snapshot-all && git pull -q --ff-only origin main >/dev/null 2>&1; git rev-parse HEAD" 2>&1)"; true'
labfail=""
for h in $LAB_HOSTS; do
    prc=0
    v=$(MSYS_NO_PATHCONV=1 timeout 120 plink -batch "root@$h" "$labcmd" 2>&1 | tr -d '\r') || prc=$?
    urc=$(printf '%s\n' "$v" | sed -n 's/^update-rc://p' | head -n 1)
    root=$(printf '%s\n' "$v" | sed -n 's/^root://p' | head -n 1)
    acc=$(printf '%s\n' "$v" | sed -n 's/^account://p' | head -n 1)
    why=""
    [ "$prc" -eq 0 ] || why="$why ssh/timeout rc $prc;"
    [ "$urc" = 0 ] || why="$why update rc ${urc:-unknown};"
    [ "$root" = "$relsha" ] || why="$why root checkout ${root:-unread};"
    if printf '%s\n' "$v" | grep -q '^account:'; then
        [ "$acc" = "$relsha" ] || why="$why account checkout ${acc:0:40};"
    fi
    if [ -z "$why" ]; then
        echo "   $h: ok, root${acc:+ and account} at ${relsha:0:7}"
    else
        echo "   $h: FAILED (expected ${relsha:0:7}):$why"
        labfail="$labfail $h"
    fi
done
if [ -n "$labfail" ]; then
    echo "publish-via-pve9: PUBLISHED ${relsha:0:7}; the lab update failed on:$labfail -- the release stays published, update those hosts by hand" >&2
    exit 3
fi
