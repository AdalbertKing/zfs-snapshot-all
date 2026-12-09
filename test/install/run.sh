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
# Like Debian's cron: "no crontab for root" (rc 1) when there is none. STUB_CRON_READ_FAIL=1: an
# operational read failure (spool, I/O); STUB_CRON_WRITE_FAIL=1: installing a table fails.
cat > "$BIN/crontab" <<'EOF'
#!/bin/bash
[ "${1:-}" = -u ] && shift 2
case "${1:-}" in
    -l) if [ "${STUB_CRON_READ_FAIL:-0}" = 1 ]; then
            echo "crontab: cannot open /var/spool/cron/crontabs/root: Input/output error" >&2; exit 1
        fi
        [ -f "$STUB_CRON" ] || { echo "no crontab for root" >&2; exit 1; }
        cat "$STUB_CRON" ;;
    -r) rm -f "$STUB_CRON" ;;
    *)  [ "${STUB_CRON_WRITE_FAIL:-0}" = 1 ] && { echo "crontab: write error" >&2; exit 1; }
        cp -- "$1" "$STUB_CRON" ;;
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

# #1313 (Reviewer, 2026-11-19): a crontab read failure was taken for "no crontab" -- the
# directory moved, no line was repointed, and the clone put new scripts under the old paths.
echo "== 7. --move-old, crontab unreadable (not 'no crontab'): stops before anything moves"
c=c7; D="$T/$c/scripts/zfs-snapshot-all"; mkdir -p "$D"; echo old > "$D/snapsend.sh"
printf '29 * * * * %s/snapsend.sh -x\n' "$D" > "$T/$c/cron"; cp "$T/$c/cron" "$T/$c/cron.before"
STUB_CRON_READ_FAIL=1 run $c --dir="$D" --move-old; rc=$?
check "rc=1"                         [ "$rc" = 1 ]
check "directory still in place"     [ -f "$D/snapsend.sh" ] && [ ! -d "$D/.git" ]
check "nothing moved aside"          sh -c '! ls -d "$1".old-* >/dev/null 2>&1' _ "$D"
check "no clone, no deploy"          [ ! -s "$T/$c/log" ]
check "crontab unchanged"            cmp -s "$T/$c/cron" "$T/$c/cron.before"
check "says cron's error"            grep -q "Input/output error" "$T/$c/out"

echo "== 8. --move-old, root has no crontab: a real empty table, the install goes on"
c=c8; D="$T/$c/scripts/zfs-snapshot-all"; mkdir -p "$D"; echo old > "$D/snapsend.sh"
run $c --dir="$D" --move-old; rc=$?
check "rc=0"                         [ "$rc" = 0 ]
check "old directory moved"          sh -c 'ls -d "$1".old-*/snapsend.sh >/dev/null 2>&1' _ "$D"
check "no crontab created"           [ ! -e "$T/$c/cron" ]
check "cloned and deployed"          grep -qx "deploy --backup-user=zfsbackup" "$T/$c/log"

echo "== 9. --move-old, installing the repointed crontab fails: directory and crontab back, no clone"
c=c9; D="$T/$c/scripts/zfs-snapshot-all"; mkdir -p "$D"; echo old > "$D/snapsend.sh"
printf '29 * * * * %s/snapsend.sh -x\n' "$D" > "$T/$c/cron"; cp "$T/$c/cron" "$T/$c/cron.before"
STUB_CRON_WRITE_FAIL=1 run $c --dir="$D" --move-old; rc=$?
check "rc=1"                         [ "$rc" = 1 ]
check "directory back in place"      [ -f "$D/snapsend.sh" ] && [ ! -d "$D/.git" ]
check "nothing left aside"           sh -c '! ls -d "$1".old-* >/dev/null 2>&1' _ "$D"
check "no clone, no deploy"          [ ! -s "$T/$c/log" ]
check "crontab unchanged"            cmp -s "$T/$c/cron" "$T/$c/cron.before"
check "says what was restored"       grep -q "Restored: crontab unchanged, directory ok. Nothing was cloned." "$T/$c/out"

# #79 (pve1, 2026-12-03): a fresh host was told to switch off the package's own lines -- the
# hourly self-update under ~/.zfs-snapshot-all-update-state/ and a PATH= line naming the
# package directory. Only a real job outside the package is an old backup job.
echo "== 10. the closing list names old jobs only, not the package's own lines"
c=c10; D="$T/$c/scripts/zfs-snapshot-all"; mkdir -p "$D/.git" "$T/$c"
printf '#!/bin/bash\necho "deploy $*" >> "$STUB_LOG"\n' > "$D/deploy.sh"
printf '%s\n' "PATH=/usr/bin:/bin:/root/scripts:$D" "MAILTO=root" \
    "# BEGIN zfs-backup-host (written by deploy.sh)" \
    "15 * * * * /root/.zfs-snapshot-all-update-state/update-control.sh --self-update >>/root/scripts/git-pull.log 2>&1" \
    "# END zfs-backup-host" \
    "0 3 * * * /usr/sbin/syncoid rpool/data backup/data" > "$T/$c/cron"
run $c --dir="$D"; rc=$?
check "rc=0"                         [ "$rc" = 0 ]
check "old syncoid job listed"       grep -q "syncoid rpool/data" "$T/$c/out"
check "self-update line not listed"  sh -c '! grep -q "update-control.sh --self-update" "$1"' _ "$T/$c/out"
check "PATH= line not listed"        sh -c '! grep -q "PATH=" "$1"' _ "$T/$c/out"

# #82 (pve1, 2026-12-03): on a fresh Proxmox git is missing, and --check stopped there with
# nothing else to say. It fetches the package archive and runs deploy.sh --check-only from it.
# A PATH without git: every command of /usr/bin and /bin except git, plus the stubs; wget
# serves an archive whose deploy.sh records its arguments.
echo "== 11. --check without git: the archive instead of a clone, deploy.sh --check-only runs"
c=c11; D="$T/$c/scripts/zfs-snapshot-all"; NG="$T/nogit"; mkdir -p "$NG" "$T/$c/arc/zfsbackup-main"
# The names the stubs take get NO link: a stub copied over a link to /usr/bin/id would be
# written into /usr/bin/id itself (it was, on a lab host run as root, 2026-12-03).
for f in /usr/bin/* /bin/*; do
    n="${f##*/}"
    case "$n" in git|id|crontab|wget|curl) continue ;; esac
    [ -e "$NG/$n" ] || [ -L "$NG/$n" ] || ln -s "$f" "$NG/$n" 2>/dev/null
done
cp "$BIN/id" "$BIN/crontab" "$NG/"
printf '#!/bin/bash\necho "deploy $*" >> "%s"\n' "$T/$c/log" > "$T/$c/arc/zfsbackup-main/deploy.sh"; chmod +x "$T/$c/arc/zfsbackup-main/deploy.sh"
tar -czf "$T/$c/arc.tar.gz" -C "$T/$c/arc" zfsbackup-main
printf '#!/bin/bash\necho "wget $*" >> "%s"\nwhile [ $# -gt 1 ]; do [ "$1" = -qO ] && { cp "%s" "$2"; exit 0; }; shift; done; exit 1\n' "$T/$c/log" "$T/$c/arc.tar.gz" > "$NG/wget"; chmod +x "$NG/wget"
export HOME="$T/$c/home" STUB_LOG="$T/$c/log" STUB_CRON="$T/$c/cron"; mkdir -p "$HOME"
PATH="$NG" bash "$INSTALL" --dir="$D" --check > "$T/$c/out" 2>&1; rc=$?
check "rc=0"                         [ "$rc" = 0 ]
check "says git is missing"          grep -q "git is missing" "$T/$c/out"
check "fetched the main archive"     grep -q "wget .*zfsbackup/archive/refs/heads/main.tar.gz" "$T/$c/log"
check "deploy --check-only ran"      grep -qx "deploy --check-only" "$T/$c/log"
check "directory not created"        [ ! -e "$D" ]

# Static text checks over install.sh and deploy.sh; nothing is run.
echo "== 12. #85 #86 #88 #89: installer and deploy text"
DEPLOY="$REPO/deploy.sh"
# #85: the command lines (not the say/comment text) -- install, then update, all before the die.
l85i=$(awk '/^[[:space:]]+apt-get install -y git \|\| \{/ { print NR; exit }' "$INSTALL")
l85u=$(awk '/^[[:space:]]+apt-get update/ { print NR; exit }' "$INSTALL")
l85d=$(awk '/die "apt-get install git failed/ { print NR; exit }' "$INSTALL")
if [ -n "$l85i" ] && [ -n "$l85u" ] && [ -n "$l85d" ] && [ "$l85i" -lt "$l85u" ] && [ "$l85u" -lt "$l85d" ]; then
    ok "#85 apt-get update runs after the first apt-get install -y git and before the die"
else
    bad "#85 apt-get update runs after the first apt-get install -y git and before the die (install=$l85i update=$l85u die=$l85d)"
fi
check "#86 install.sh names its own flag for deploy.sh --check-only" \
      grep -qF 'ZSA_NOCHECK_HINT="install.sh without --check" ./deploy.sh --check-only' "$INSTALL"
check "#86 deploy.sh takes the hint from ZSA_NOCHECK_HINT" \
      grep -qF 'NOCHECK_HINT="${ZSA_NOCHECK_HINT:-without --check-only}"' "$DEPLOY"
# the comment above the default also quotes the phrase; only the code line counts
check "#86 'without --check-only' is only the default (code lines)" \
      [ "$(grep -v '^[[:space:]]*#' "$DEPLOY" | grep -c 'without --check-only')" = 1 ]
check "#88 deploy.sh phase headers are in file order" \
      [ "$(grep -oE '^log "Phase [0-9]+[a-z]?:' "$DEPLOY" | sed 's/^log "Phase //; s/:$//' | tr '\n' ' ')" = "1 1b 2 2a 2b 3 4 4a 4b 5 6 7 7a 8 " ]
check "#88 deploy.sh has no 'Part' headers left" \
      [ "$(grep -c 'log "Part ' "$DEPLOY")" = 0 ]
b89=$(awk '/log "Phase 8f:/ { f = 1 } /log "Phase 8g:/ { f = 0 } f' "$DEPLOY")
check "#89 Phase 8f compares the account's copy with root's" \
      grep -qF 'cmp -s "/root/scripts/$s.sh" "$HOMEDIR/$s.sh"' <<<"$b89"
check "#89 Phase 8f says when a copy is up to date" \
      grep -qF "up to date (copy of root's)" <<<"$b89"

echo
echo "install: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
