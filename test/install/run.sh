#!/bin/bash
# Tests for install.sh (first install: git clone + deploy.sh).
#
# No root, no network: id, git and crontab are stubs on PATH. The stub git "clones" by creating
# <dest>/.git and a deploy.sh that records its arguments; the stub crontab keeps the table in a
# file. What is checked is install.sh's own decisions: when it refuses, what it moves, which
# crontab lines it repoints, whether it clones, and what reaches deploy.sh.
#
#   ./test/install/run.sh
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
INSTALL="${INSTALL:-$REPO/install.sh}"
[ -r "$INSTALL" ] || { echo "cannot find install.sh at $INSTALL" >&2; exit 1; }

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok   $*"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
BIN="$T/bin"; mkdir -p "$BIN"

cat > "$BIN/id" <<'EOF'
#!/bin/bash
[ "${1:-}" = -u ] && { echo "${STUB_UID:-0}"; exit 0; }
exec /usr/bin/id "$@"
EOF
cat > "$BIN/crontab" <<'EOF'
#!/bin/bash
case "${1:-}" in
    -l) [ -f "$STUB_CRON" ] && cat "$STUB_CRON" || exit 1 ;;
    *)  cp -- "$1" "$STUB_CRON" ;;
esac
EOF
cat > "$BIN/git" <<'EOF'
#!/bin/bash
if [ "${1:-}" = -C ]; then echo "abc1234 2026-11-19"; exit 0; fi
if [ "${1:-}" = clone ]; then
    shift; [ "${1:-}" = -q ] && shift
    dest="$2"; echo "clone $1 $dest" >> "$STUB_LOG"
    mkdir -p "$dest/.git" || exit 1
    printf '#!/bin/bash\necho "deploy $*" >> "%s"\nexit "${STUB_DEPLOY_RC:-0}"\n' "$STUB_LOG" > "$dest/deploy.sh"
    chmod +x "$dest/deploy.sh"; exit 0
fi
exit 0
EOF
chmod +x "$BIN"/*

# run <case> [install.sh args...]: fresh HOME, log; crontab file is kept between setup and run
run() {
    local c="$1"; shift
    export HOME="$T/$c/home" STUB_LOG="$T/$c/log" STUB_CRON="$T/$c/cron"
    mkdir -p "$HOME"; : > "$STUB_LOG"
    PATH="$BIN:$PATH" bash "$INSTALL" "$@" > "$T/$c/out" 2>&1
}

echo "== 1. old scripts without .git: refused, nothing changed"
c=c1; D="$T/$c/scripts/zfs-snapshot-all"; mkdir -p "$D"; echo old > "$D/snapsend.sh"
printf '29 * * * * %s/snapsend.sh -x\n0 1 * * * /bin/true\n' "$D" > "$T/$c/cron"; cp "$T/$c/cron" "$T/$c/cron.before"
run $c --dir="$D"; rc=$?
check "rc=1"                         [ "$rc" = 1 ]
check "directory still in place"     [ -f "$D/snapsend.sh" ]
check "crontab unchanged"            cmp -s "$T/$c/cron" "$T/$c/cron.before"
check "no clone, no deploy"          [ ! -s "$T/$c/log" ]
check "names --move-old"             grep -q -- "--move-old" "$T/$c/out"

echo "== 2. --move-old: crontab saved, directory moved, exactly its lines repointed, then clone + deploy"
c=c2; D="$T/$c/scripts/zfs-snapshot-all"; mkdir -p "$D"; echo old > "$D/snapsend.sh"
printf '29 * * * * %s/snapsend.sh -x\n0 1 * * * %s-other/job.sh\n# 5 5 * * * %s/delsnaps.sh\n39 1 * * * cd %s && ./snapget.sh -y\n' "$D" "$D" "$D" "$D" > "$T/$c/cron"
cp "$T/$c/cron" "$T/$c/cron.before"
run $c --dir="$D" --move-old; rc=$?
old="$(ls -d "$D".old-* 2>/dev/null | head -1)"
check "rc=0"                         [ "$rc" = 0 ]
check "old directory moved"          [ -n "$old" ] && [ -f "$old/snapsend.sh" ]
check "crontab backup = original"    cmp -s "$(ls "$HOME"/crontab.bak-* | head -1)" "$T/$c/cron.before"
check "job line repointed"           grep -qxF "29 * * * * $old/snapsend.sh -x" "$T/$c/cron"
check "commented line repointed"     grep -qxF "# 5 5 * * * $old/delsnaps.sh" "$T/$c/cron"
check "cd <dir> line repointed"     grep -qxF "39 1 * * * cd $old && ./snapget.sh -y" "$T/$c/cron"
check "prefix-only line untouched"   grep -qxF "0 1 * * * $D-other/job.sh" "$T/$c/cron"
check "says 3 lines repointed"       grep -q "3 line(s) now point" "$T/$c/out"
check "no line names the new dir"    sh -c '! grep -qF -- "$1/" "$2"' _ "$D" "$T/$c/cron"
check "cloned into the directory"    grep -q "^clone .* $D\$" "$T/$c/log"
check "deploy --backup-user"         grep -qx "deploy --backup-user=zfsbackup" "$T/$c/log"
check "old zfs line listed at end"   grep -q "$old/snapsend.sh" "$T/$c/out"

echo "== 3. an existing clone is not cloned again; options reach deploy.sh"
c=c3; D="$T/$c/scripts/zfs-snapshot-all"; mkdir -p "$D/.git"
printf '#!/bin/bash\necho "deploy $*" >> "$STUB_LOG"\n' > "$D/deploy.sh"
run $c --dir="$D" --allow-quiesce --grant-datasets=hdd; rc=$?
check "rc=0"                         [ "$rc" = 0 ]
check "no clone"                     sh -c '! grep -q ^clone "$1"' _ "$T/$c/log"
check "options passed through"       grep -qx "deploy --backup-user=zfsbackup --allow-quiesce --grant-datasets=hdd" "$T/$c/log"
run $c --dir="$D" --no-account
check "--no-account: no --backup-user" grep -qx "deploy " "$T/$c/log"

echo "== 4. --check: package directory untouched, deploy.sh --check-only in a temporary clone"
c=c4; D="$T/$c/scripts/zfs-snapshot-all"
run $c --dir="$D" --check; rc=$?
check "rc=0"                         [ "$rc" = 0 ]
check "directory not created"        [ ! -e "$D" ]
check "deploy --check-only"          grep -qx "deploy --check-only" "$T/$c/log"
check "no --backup-user in check"    sh -c '! grep -q backup-user "$1"' _ "$T/$c/log"

echo "== 5. not root: refused"
c=c5; D="$T/$c/scripts/zfs-snapshot-all"
STUB_UID=1000 run $c --dir="$D"; rc=$?
check "rc=1"                         [ "$rc" = 1 ]
check "nothing cloned"               [ ! -e "$D" ]

echo "== 6. deploy.sh fails: install.sh fails"
c=c6; D="$T/$c/scripts/zfs-snapshot-all"
STUB_DEPLOY_RC=3 run $c --dir="$D"; rc=$?
check "rc=1"                         [ "$rc" = 1 ]
check "says deploy.sh failed"        grep -q "deploy.sh failed" "$T/$c/out"

echo
echo "install: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
