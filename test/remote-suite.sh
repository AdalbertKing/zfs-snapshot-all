#!/bin/bash
# remote-suite.sh -- run ONE named test suite on the test host, and nothing else.
#
#   ./test/remote-suite.sh <suite> [ref] [only=<word>]
#
# Why this exists rather than a plink call written out at each call site:
#
# An unattended agent needs to run suites on the test host (pve9), because they are too slow
# under MSYS. Granting it `plink -batch root@<host> *` in a permission rule would
# be the obvious way, and it is the wrong one: permission rules match a PREFIX of
# the command string, so everything after the matched prefix is unconstrained. A
# rule shaped like that is indistinguishable from unattended root on a production
# host.
#
# So the constraint lives in code instead. This script accepts a suite NAME, and
# builds the remote command itself. The name is validated against the suites that
# actually exist in this checkout, so it cannot carry shell metacharacters, a
# path, or a second command -- there is no argument an unattended caller can pass
# that turns this into "run something else on the test host".
#
# What it deliberately does NOT do: no writes outside the throwaway test clone, no
# crontab, no zpool, no zfs on production datasets. A suite that needs any of that
# is a suite a human runs.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"

# The test host is pve9 (lab). It used to default to a CUSTOMER production host (found
# 2026-11-03) -- suites never run there.
HOST="${REMOTE_SUITE_HOST:-192.168.28.99}"
CLONE="${REMOTE_SUITE_CLONE:-/tmp/tt/zfs-snapshot-all}"

die() { echo "remote-suite: $*" >&2; exit 1; }

# DEV SOURCE (owner 2026-11-15: the dev repository goes private). With the read-only
# deploy key /root/.ssh/zfs-dev-readonly on the test host the clone is fetched over ssh
# with that key; without it, over anonymous https as before. Same lines in
# test/remote-suite.sh, test/ship.sh and release/publish-via-pve9.sh.
DEVSRC="k=/root/.ssh/zfs-dev-readonly; u=https://github.com/AdalbertKing/zfs-snapshot-all.git
if [ -f \$k ]; then u=git@github.com:AdalbertKing/zfs-snapshot-all.git; export GIT_SSH_COMMAND=\"ssh -i \$k -o IdentitiesOnly=yes -o BatchMode=yes\"; fi
"
# ONE USER OF A CLONE AT A TIME (Reviewer, PR #1821 F2). Every command below checks out its own ref
# in the clone, so a second one must not start while a first still works there: it would test the
# wrong tree and store the result under the first one's key. The lock is taken on the test host
# before the checkout and held until the command ends. Its descriptor is inherited, so a suite
# that outlives a dropped connection still holds it. Whoever waits an hour gives up: no result.
lockwait="${REMOTE_SUITE_LOCK_WAIT:-3600}"
case "$lockwait" in ""|*[!0-9]*) die "REMOTE_SUITE_LOCK_WAIT is a number of seconds" ;; esac
LOCKSRC="mkdir -p \$(dirname $CLONE); exec 8>$CLONE.lock
flock -n 8 || { echo 'remote-suite: waiting, $CLONE is in use' >&2; flock -w $lockwait 8 || { echo 'remote-suite: $CLONE is still in use, nothing was run' >&2; exit 75; }; }
"
# The code tree a result belongs to (test/code-tree.sh; an older ref: the tree without docs/, *.md).
KEYSRC="key=\$([ -x test/code-tree.sh ] && ./test/code-tree.sh) || key=
[ -n \"\$key\" ] || key=\$(git ls-tree -r HEAD | grep -vP '\t(docs/|.*\.md\$)' | git hash-object --stdin)
"

suite="${1:-}"
ref="${2:-origin/main}"
[ -n "$suite" ] || die "usage: $0 <suite> [ref] [only=<word>] | $0 derive [ref] [threads] | $0 list <ref> [base]"

# PROTOCOL V4.4: `derive [ref] [threads]` prints the review state of <ref>
# (`reviewctl.sh --derive`), computed on the test host -- a whole derivation takes
# minutes under MSYS (E130). The driver is fresh main's reviewctl; the generator is
# <ref>'s own. Fixed words only, like the suite names.
if [ "$suite" = derive ]; then
    extra=""; driver="${REMOTE_DERIVE_DRIVER:-origin/main}"
    case "$driver" in *[!A-Za-z0-9./_-]*) die "'$driver' is not a plain git ref" ;; esac
    case "${3:-}" in "") ;; threads) extra=" --threads" ;; *) die "derive takes [ref] [threads], not '$3'" ;; esac
    case "$ref" in *[!A-Za-z0-9./_-]*) die "'$ref' is not a plain git ref" ;; esac
    remote_cmd="set -e
$DEVSRC$LOCKSRC[ -d $CLONE/.git ] || git clone -q \$u $CLONE
cd $CLONE
git remote set-url origin \$u
git fetch -q origin '+refs/heads/*:refs/remotes/origin/*'
git checkout -q -f -B remotesuite $driver
./test/reviewctl.sh --derive $ref$extra"
    MSYS_NO_PATHCONV=1 plink -batch "root@$HOST" "$remote_cmd"
    exit $?
fi

# `list <ref> [base]` (owner 2026-11-15, CI limited on the private dev repository): prints
# `test/impact.sh --suites <base>...<ref>` computed on the test host -- the suites that
# test/remote-battery.sh then runs one by one. Fixed words and plain refs only.
if [ "$suite" = list ]; then
    base="${3:-origin/main}"
    case "$ref$base" in *[!A-Za-z0-9./_-]*) die "'$ref' / '$base' is not a plain git ref" ;; esac
    remote_cmd="set -e
$DEVSRC$LOCKSRC[ -d $CLONE/.git ] || git clone -q \$u $CLONE
cd $CLONE
git remote set-url origin \$u
git fetch -q origin '+refs/heads/*:refs/remotes/origin/*'
git checkout -q -f -B remotesuite $ref
# REV-20261116-199: a base that does not resolve, or that IS the ref, selects nothing
# and proves nothing -- refuse it rather than report an empty, successful selection.
b=\$(git rev-parse --verify -q '$base^{commit}') || { echo 'remote-suite: base $base does not resolve' >&2; exit 2; }
[ \"\$b\" != \"\$(git rev-parse HEAD)\" ] || { echo 'remote-suite: base $base and ref $ref are the same commit; a regression run needs a distinct base' >&2; exit 2; }
sel=\$(./test/impact.sh --suites $base...$ref)
printf '%s\n' \"\$sel\"
# The tree every result of this selection must name (PR #1821 F1); no suite name has a colon.
${KEYSRC}echo tree:\$key
# __ALL__: name every suite of the CANDIDATE checkout (all:<suite>), so the battery never
# enumerates its own, possibly stale, runners (Reviewer, PR #1391 B2).
if printf '%s\n' \"\$sel\" | grep -qx __ALL__; then
    echo all:gencron
    for d in test/*/; do d=\${d%/}; if [ -x \$d/run.sh ]; then echo all:\${d#test/}; fi; done
fi"
    MSYS_NO_PATHCONV=1 plink -batch "root@$HOST" "$remote_cmd"
    exit $?
fi

# The name is a bare word of [a-z0-9]. That is what makes it a NAME and not an argument:
# `foo; rm -rf /` is no such word, and neither is `../..`. Whether the suite EXISTS is
# asked on the test host, in the clone checked out at <ref> (reviewer E-R1, #1391): a
# suite that only the candidate has is a suite, even when this checkout is older.
# `gencron` is the one suite whose runner is test/run.sh (test/deps.conf; CI has the same case).
runner="./test/$suite/run.sh"; [ "$suite" = gencron ] && runner="./test/run.sh"
# NON-ROOT SUITES (owner 2026-11-15, pve9 battery): these model a delegated account or a
# non-root caller and refuse, or assert the wrong thing, as root (measured on main the same
# day: cleanclone, quiesce, restoregrant, alertmail). They run as the lab user
# `tester` on a copy of the clone; every other suite runs as root as before.
asuser=""
case " alertmail cleanclone quiesce restoregrant " in *" $suite "*) asuser=tester ;; esac
case "$suite" in
    ''|*[!a-z0-9]*) die "'$suite' is not a bare suite name" ;;
esac

# Same for the ref: a branch/tag/SHA, nothing that could continue the command.
case "$ref" in
    *[!A-Za-z0-9./_-]*) die "'$ref' is not a plain git ref" ;;
esac

# Optional third word `only=<word>`: the suite runs only the sections whose header
# contains <word> (SUITE_ONLY, test/snapsend/run.sh). A plain word, like the rest.
only=""
case "${3:-}" in
    "") ;;
    only=*) only="${3#only=}"
            case "$only" in ""|*[!A-Za-z0-9_.-]*) die "'$3' is not only=<plain word>" ;; esac ;;
    *) die "third word may only be only=<word>, not '$3'" ;;
esac

fresh="${REMOTE_SUITE_FRESH:-}"
case "$fresh" in ""|1) ;; *) die "REMOTE_SUITE_FRESH is 1 or unset" ;; esac
budget="${REMOTE_SUITE_BUDGET:-600}"
case "$budget" in ""|*[!0-9]*) die "REMOTE_SUITE_BUDGET is a number of seconds" ;; esac

# The full refspec matters. `git fetch origin main` writes only FETCH_HEAD, and
# several suites resolve origin/main as a ref -- without it dozens of assertions
# fail for a reason that has nothing to do with the code under test.
# The clone lives in /tmp and is gone after a reboot of the test host (2026-11-07):
# recreate it instead of failing with an empty answer.
if [ -n "$asuser" ]; then
    runline="tdir=/home/$asuser/remote-suite; rm -rf /home/$asuser/remote-suite; cp -a $CLONE \$tdir
chown -R $asuser: \$tdir; chown $asuser: \$pd
su - $asuser -c \"cd \$tdir && ZFS_PROGRESS_DIR=\$pd ${only:+SUITE_ONLY=$only }$runner\" 2>&1 | tee \"\$cache.part\""
else
    runline="ZFS_PROGRESS_DIR=\$pd ${only:+SUITE_ONLY=$only }$runner 2>&1 | tee \"\$cache.part\""
fi
remote_cmd="set -e
$DEVSRC$LOCKSRC[ -d $CLONE/.git ] || git clone -q \$u $CLONE
cd $CLONE
git remote set-url origin \$u
git fetch -q origin '+refs/heads/*:refs/remotes/origin/*'
git checkout -q -f -B remotesuite $ref
[ -x $runner ] || { echo \"remote-suite: '$suite' is not a suite at $ref (expected test/$suite/run.sh)\" >&2; exit 1; }
set +e
# Owner, 2026-11-13: the rules were written down and still broken, so the code
# enforces two of them.
# 1. The same code never runs twice. The key is the code tree of test/code-tree.sh:
#    the tree without the docs and Markdown that no suite reads, so a commit that
#    changes only prose returns the stored result at once, and a change to
#    docs/examples/ (configexamples) or release/README.md (release) does not. A ref
#    older than that script keeps the old key (the tree without docs/ and *.md).
#    REMOTE_SUITE_FRESH=1 forces a new run.
# 2. Every run is timed; past ${budget}s it says SLOW -- a slow suite is a defect
#    to measure (one engine call), not a wait.
${KEYSRC}cache=/var/tmp/remote-suite-cache/$suite${only:+-$only}-\$key
mkdir -p /var/tmp/remote-suite-cache
# 3. One run of a suite at a time on this host, whatever the clone, and one \`tester\` suite of any
#    name (they share its home): whoever waited finds the stored result, or runs alone.
exec 9>/var/tmp/remote-suite-cache/${asuser:-$suite}.lock
flock -n 9 || { echo 'remote-suite: waiting, ${asuser:-$suite} runs on this host' >&2; flock -w $lockwait 9 || { echo 'remote-suite: ${asuser:-$suite} still runs here, nothing was run' >&2; exit 75; }; }
# 4. RESULT is the receipt test/remote-battery.sh asks for (PR #1821 F1): printed only for a suite
#    that ended, left output and an rc, on the tree it was asked for. Stored and new runs alike;
#    a stored result without both parts is not a result, the suite runs again.
receipt() { echo \"remote-suite: RESULT suite=$suite tree=\$key rc=\$1\"; }
if [ -z \"$fresh\" ] && [ -s \"\$cache.log\" ] && grep -qxE '[0-9]+' \"\$cache.rc\" 2>/dev/null; then
    echo \"remote-suite: CACHED -- same code (tree \${key:0:12}) as the run of \$(date -r \"\$cache.log\" '+%F %T'); REMOTE_SUITE_FRESH=1 reruns\"
    rc=\$(cat \"\$cache.rc\"); cat \"\$cache.log\"; receipt \$rc; exit \$rc
fi
head=\$(git rev-parse HEAD)
# A fresh progress directory per run (2026-11-13): suites left their records in the
# host's real one, and 2999 of them made every engine call 9.7 s instead of 0.4 s.
pd=\$(mktemp -d); t0=\$(date +%s)
$runline
st=(\"\${PIPESTATUS[@]}\"); rc=\${st[0]}
rm -rf \"\$pd\"
bad=
[ \"\${st[1]}\" = 0 ] || bad='its output could not be stored'
[ -s \"\$cache.part\" ] || bad='it printed nothing'
[ \"\$(git rev-parse HEAD)\" = \"\$head\" ] || bad='the clone changed during the run'
# The log goes last: a stored log means its rc is stored too.
[ -n \"\$bad\" ] || { rm -f \"\$cache.log\"; echo \$rc > \"\$cache.rc\" && mv -f \"\$cache.part\" \"\$cache.log\"; } || bad='the result could not be stored'
[ -z \"\$bad\" ] || { echo \"remote-suite: $suite gave NO RESULT: \$bad (its rc was \$rc)\"; exit 1; }
receipt \$rc
el=\$(( \$(date +%s) - t0 ))
echo \"remote-suite: $suite${only:+ only=$only} took \${el}s, rc=\$rc (tree \${key:0:12})\"
[ \$el -le $budget ] || echo \"remote-suite: SLOW -- \${el}s is over ${budget}s. Measure one engine call before running it again.\"
exit \$rc"

MSYS_NO_PATHCONV=1 plink -batch "root@$HOST" "$remote_cmd"
