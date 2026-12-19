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

# B35 (#232-#235, a fresh PVE 6.4 / Debian 10 host 2026-12-18): deploy.sh --check-only's new
# audits, extracted from deploy.sh (its root checks would stop a whole run) and run against stubs:
# curl answers from a table, apt-get --print-uris from a file, pvesr/crontab/zfs/hostname too.
B35="$T/b35"; mkdir -p "$B35/bin" "$B35/lists" "$B35/src.d" "$B35/pve/nodes" "$B35/cron.d"
cat > "$B35/bin/curl" <<'EOF'
#!/bin/bash
u="${*: -1}"; c="$(awk -v u="$u" '$1 == u { print $2; exit }' "$STUB_HTTP" 2>/dev/null)"
printf '%s' "${c:-200}"
EOF
# Per package (the last argument): $STUB_URIS.<pkg> is the answer, $STUB_URIS.<pkg>.rc its status.
cat > "$B35/bin/apt-get" <<'EOF'
#!/bin/bash
echo "$*" >> "$STUB_URIS.log"
p="${*: -1}"; cat "$STUB_URIS.$p" 2>/dev/null; exit "$(cat "$STUB_URIS.$p.rc" 2>/dev/null || echo 0)"
EOF
cat > "$B35/bin/pvesr" <<'EOF'
#!/bin/bash
[ "${1:-}" = list ] && cat "$STUB_PVESR"
EOF
cat > "$B35/bin/crontab" <<'EOF'
#!/bin/bash
cat "$STUB_CRON" 2>/dev/null
EOF
cat > "$B35/bin/zfs" <<'EOF'
#!/bin/bash
cat "$STUB_ZFS" 2>/dev/null
EOF
cat > "$B35/bin/hostname" <<'EOF'
#!/bin/bash
echo pve
EOF
chmod +x "$B35/bin/"*
{ sed -n '/^grep_q() {/p; /^warn() {/p; /^audit_note() {/,/^}/p; /^warn_fix()/p; /^warn_block()/p; /^warn_may()/p; /^warn_found()/p; /^audit_summary() {/,/^}/p' "$DEPLOY"
  sed -n '/^url_status() {/,/^}/p; /^audit_apt_reach() {/,/^}/p; /^audit_apt_sources() {/,/^}/p' "$DEPLOY"
  sed -n '/^audit_pve_leftovers() {/,/^}/p; /^OLD_SET_RE=/p; /^audit_old_set() {/,/^}/p' "$DEPLOY"; } > "$B35/fns.sh"
b35run() {   # <bash code> -> stdout+stderr of the code run over the extracted functions
    PATH="$B35/bin:$PATH" STUB_HTTP="$B35/http" STUB_URIS="$B35/uris" STUB_PVESR="$B35/pvesr" STUB_CRON="$B35/crontab" \
    STUB_ZFS="$B35/zfs" bash -c 'set -uo pipefail
log() { echo ">>> $*"; }
PROBLEMS=0; AUDIT_FIX=0; AUDIT_BLOCK_LIST=""; AUDIT_MAY_LIST=""; AUDIT_FOUND_LIST=""; AUDIT_LOOK_LIST=""
MISSING_REQ=""; MISSING_OPT=""; NOCHECK_HINT="install.sh without --check"
PVE_DIR="'"$B35"'/pve"; APT_LISTS_DIR="'"$B35"'/lists"; APT_SOURCES="'"$B35"'/sources.list"
APT_SOURCES_D="'"$B35"'/src.d"; OS_RELEASE="'"$B35"'/os-release"; CRON_SYS_FILES="'"$B35"'/cron.d"
. "'"$B35"'/fns.sh"
'"$1" 2>&1
}
check "B35 the audit functions were extracted from deploy.sh" \
      [ "$(grep -cE '^(grep_q|warn|audit_note|warn_fix|warn_block|warn_may|warn_found|audit_summary|url_status|audit_apt_reach|audit_apt_sources|audit_pve_leftovers|audit_old_set)\(\)' "$B35/fns.sh")" = 13 ]
# #233: the last lines split the count: block / the install fixes / found / to look at.
o=$(b35run 'warn_fix "  [MISSING] mbuffer"; warn_fix "no command link"; warn_block "apt cannot fetch X"
warn_found "replication job 100-0"; warn "checkout has local modifications"; warn "    a continuation"; audit_summary')
check "B35 #233 summary: 5 issues (a continuation is not one)" grep -qF '!!! audit found 5 issue(s) on pve:' <<<"$o"
check "B35 #233 summary: 1 BLOCK, listed" grep -qF '!!!   1 BLOCK the install -- a person fixes these first:' <<<"$o"
check "B35 #233 summary: the blocker's text" grep -qF '!!!       apt cannot fetch X' <<<"$o"
check "B35 #233 summary: 2 the install fixes, not listed again" grep -qF '!!!   2 the install creates or repairs by itself (install.sh without --check)' <<<"$o"
check "B35 #233 summary: 1 found, 1 to look at" bash -c 'grep -qF "!!!   1 found on this host" <<<"$1" && grep -qF "!!!   1 to look at:" <<<"$1" && grep -qF "!!!       checkout has local modifications" <<<"$1"' _ "$o"
# #232: one of two files 404 on a buster host with 2-year-old lists; a dead Debian source is
# reported, Proxmox's enterprise repository (401) is not.
# F5 (review): severity per package -- mbuffer and gawk required, mc optional.
printf "'http://ftp.debian.org/debian/pool/main/m/mbuffer/mbuffer_1.deb' mbuffer_1.deb 1 SHA256:a\n" > "$B35/uris.mbuffer"
printf "'http://ftp.debian.org/debian/pool/main/g/gawk/gawk_1.deb' gawk_1.deb 1 SHA256:b\n" > "$B35/uris.gawk"
printf "'http://ftp.debian.org/debian/pool/main/m/mc/mc_1.deb' mc_1.deb 1 SHA256:c\n" > "$B35/uris.mc"
printf '%s\n' 'http://ftp.debian.org/debian/pool/main/m/mbuffer/mbuffer_1.deb 404' 'http://archive.debian.org/debian/dists/buster/Release 200' \
    'http://ftp.debian.org/debian/pool/main/m/mc/mc_1.deb 404' \
    'http://ftp.debian.org/debian/dists/buster/InRelease 404' 'http://ftp.debian.org/debian/dists/buster/Release 404' \
    'https://enterprise.proxmox.com/debian/pve/dists/buster/InRelease 401' > "$B35/http"
printf 'PRETTY_NAME="Debian GNU/Linux 10 (buster)"\nVERSION_CODENAME=buster\n' > "$B35/os-release"
printf 'deb http://ftp.debian.org/debian buster main contrib\n# deb http://old.example/debian buster main\n' > "$B35/sources.list"
printf 'deb [arch=amd64] https://enterprise.proxmox.com/debian/pve buster pve-enterprise\n' > "$B35/src.d/pve.list"
: > "$B35/lists/ftp.debian.org_debian_dists_buster_InRelease"; touch -d '2023-06-10' "$B35/lists/ftp.debian.org_debian_dists_buster_InRelease"
o=$(b35run 'MISSING_REQ=" mbuffer gawk"; MISSING_OPT=" mc"; audit_apt_reach; echo "P=$PROBLEMS"; audit_summary')
check "B35 #232 F6 a required 404 file next to a DEAD source MAY block, never BLOCK (design B35-F6)" \
      bash -c 'grep -qF "mbuffer (required): apt cannot fetch 1 of 1 file(s) now (404)" <<<"$1" && grep -qF "!!!   1 MAY BLOCK the install" <<<"$1" && ! grep -qF "BLOCK the install -- a person" <<<"$1"' _ "$o"
check "B35 #232 the 404 file is named" grep -qF '!!!     http://ftp.debian.org/debian/pool/main/m/mbuffer/mbuffer_1.deb' <<<"$o"
check "B35 #232 F5 an optional 404 (mc) does not block: the install goes on" \
      bash -c 'grep -qF "mc (optional): apt cannot fetch 1 of 1 file(s) (404) -- the install goes on without it" <<<"$1" && grep -qF "!!!   1 to look at:" <<<"$1" && grep -qF "!!!       mc (optional)" <<<"$1"' _ "$o"
check "B35 #232 F5 apt is asked as the install asks (--no-install-recommends, one package)" \
      grep -qxF 'install --print-uris -qq -y --no-install-recommends mbuffer' "$B35/uris.log"
check "B35 #232 the file that answers is not named" bash -c '! grep -qF "!!!     http://ftp.debian.org/debian/pool/main/g/gawk" <<<"$1"' _ "$o"
check "B35 #232 old lists are said" grep -qE 'the package lists are [0-9]+ days old' <<<"$o"
check "B35 #232 end-of-life release: archive.debian.org named, nothing changed" \
      bash -c 'grep -qF "Debian buster is end-of-life" <<<"$1" && grep -qF "Nothing was changed." <<<"$1"' _ "$o"
check "B35 #232 the dead Debian source is found, the commented and the 401 ones are not" \
      bash -c 'grep -qF "apt source http://ftp.debian.org/debian buster" <<<"$1" && ! grep -q "old.example\|enterprise.proxmox" <<<"$1"' _ "$o"
check "B35 #232 counted: one may-block, one found, one optional (P=3)" grep -qx 'P=3' <<<"$o"
# F6 (the Reviewer's reproduction): a dead suite (buster) shares its archive with a live one
# (bookworm). A pool/ URL names no suite, so the 404 proves nothing permanent: MAY BLOCK.
printf '%s\n' 'deb http://ftp.debian.org/debian buster main' 'deb http://ftp.debian.org/debian bookworm main' > "$B35/sources.list"
printf '%s\n' 'http://ftp.debian.org/debian/dists/buster/InRelease 404' 'http://ftp.debian.org/debian/dists/buster/Release 404' \
    'http://ftp.debian.org/debian/pool/main/m/mbuffer/mbuffer_1.deb 404' > "$B35/http"
o=$(b35run 'MISSING_REQ=" mbuffer"; MISSING_OPT=""; audit_apt_reach; audit_summary')
check "B35 F6 shared archive, dead buster + live bookworm: MAY BLOCK, no BLOCK" \
      bash -c '! grep -qF "BLOCK the install -- a person" <<<"$1" && grep -qF "!!!   1 MAY BLOCK the install" <<<"$1"' _ "$o"
check "B35 F6 the dead buster source is still found, the live bookworm one is not" \
      bash -c 'grep -qF "apt source http://ftp.debian.org/debian buster" <<<"$1" && ! grep -qF "debian bookworm (" <<<"$1"' _ "$o"
printf 'deb http://ftp.debian.org/debian buster main contrib\n# deb http://old.example/debian buster main\n' > "$B35/sources.list"
# F5: the same 404, but the source is alive (its Release answers) -- apt-get update may bring
# the file back, so a required package MAY block, not BLOCK.
printf '%s\n' 'http://ftp.debian.org/debian/pool/main/m/mbuffer/mbuffer_1.deb 404' > "$B35/http"
o=$(b35run 'MISSING_REQ=" mbuffer"; audit_apt_reach; echo "P=$PROBLEMS"; audit_summary')
check "B35 #232 F5 a required 404 from a live source MAY block (the install retries)" \
      bash -c 'grep -qF "!!!   1 MAY BLOCK the install" <<<"$1" && ! grep -qF "BLOCK the install -- a person" <<<"$1" && grep -qx "P=1" <<<"$1"' _ "$o"
: > "$B35/http"
o=$(b35run 'MISSING_REQ=" mbuffer gawk"; audit_apt_reach; echo "P=$PROBLEMS"')
check "B35 #232 control: every file answers -- no block" bash -c 'grep -qF "apt can fetch all 1 file(s) of mbuffer" <<<"$1" && grep -qx "P=0" <<<"$1"' _ "$o"
printf "'mirror+file:/etc/apt/mirrors/debian.list/pool/main/c/cowsay/cowsay_3.deb' cowsay_3.deb 1 SHA256:c\n" > "$B35/uris.cowsay"
o=$(b35run 'MISSING_OPT=" cowsay"; audit_apt_reach; echo "P=$PROBLEMS"')
check "B35 #232 a mirror+file: source (Debian 13) is not asked and not counted (lab .94)" \
      bash -c 'grep -qF "cowsay: 1 file(s) come from a mirror list" <<<"$1" && ! grep -qF "apt can fetch all" <<<"$1" && grep -qx "P=0" <<<"$1"' _ "$o"
# F5 mixed: no candidate for a required and for an optional package -- neither is a sure BLOCK.
printf 'E: Unable to locate package mbuffer\n' > "$B35/uris.mbuffer"; echo 100 > "$B35/uris.mbuffer.rc"
printf 'E: Unable to locate package mc\n' > "$B35/uris.mc"; echo 100 > "$B35/uris.mc.rc"
o=$(b35run 'MISSING_REQ=" mbuffer"; MISSING_OPT=" mc"; audit_apt_reach; echo "P=$PROBLEMS"; audit_summary')
check "B35 #232 F5 no candidate: required MAY block, with apt's line" \
      grep -qF 'mbuffer (required): apt has no candidate now -- E: Unable to locate package mbuffer' <<<"$o"
check "B35 #232 F5 no candidate: optional mc goes on (the reviewer's case), no BLOCK at all" \
      bash -c 'grep -qF "mc (optional): apt has no candidate now -- the install goes on without it" <<<"$1" && ! grep -qF "BLOCK the install -- a person" <<<"$1" && grep -qx "P=2" <<<"$1"' _ "$o"
# #235: a node directory and an enabled replication job to a node not in this (one-node) cluster.
mkdir -p "$B35/pve/nodes/pve" "$B35/pve/nodes/pve0"
printf 'JobID                Target                 Schedule  Rate  Enabled\n100-0                local/pve0               */15     -      yes\n101-0                local/pve0           sun 01:00     -       no\n' > "$B35/pvesr"
o=$(b35run 'audit_pve_leftovers; echo "P=$PROBLEMS"')
check "B35 #235 node directory pve0 found, own node pve not" \
      bash -c 'grep -qF "/pve/nodes/pve0: no node of this cluster" <<<"$1" && ! grep -qF "/pve/nodes/pve:" <<<"$1"' _ "$o"
check "B35 #235 enabled job 100-0 to pve0 found, disabled 101-0 not" \
      bash -c 'grep -qF "replication job 100-0 (pvesr) targets '"'"'pve0'"'"'" <<<"$1" && ! grep -qF "101-0" <<<"$1" && grep -qx "P=2" <<<"$1"' _ "$o"
printf 'totem {\n  cluster_name: c1\n}\nnodelist {\n  node {\n    name: pve\n  }\n  node {\n    name: pve0\n  }\n}\n' > "$B35/pve/corosync.conf"
o=$(b35run 'audit_pve_leftovers; echo "P=$PROBLEMS"')
check "B35 #235 control: both nodes in corosync.conf -- nothing found" grep -qx 'P=0' <<<"$o"
# #234: the old set's lines wherever the scripts lie (root crontab, /etc/cron.d), not commented
# ones, not the package's own; the automated_* families counted.
printf '%s\n' '0 * * * * /root/skrypty/zfs-snapshot-all/zfs-clone-all.sh -p automated_hourly_ rpool/data' \
    '# 0 2 * * * /root/skrypty/zincrsend.sh' '0 * * * * /root/scripts/zfs-snapshot-all/snapsend.sh -x' > "$B35/crontab"
printf '%s\n' '30 1 1 * * root /root/skrypty/zfs-snapshot-all/zfs-prune-snapshots.sh -Rp automated_monthly_ 1y rpool/data' > "$B35/cron.d/old"
for i in 01 02 03 04 05 06 07 08 09 10 11 12; do echo "rpool/data/subvol-102-disk-0@automated_monthly_2026-$i-01_00.00.01--1y"; done > "$B35/zfs"
o=$(b35run 'audit_old_set; echo "P=$PROBLEMS"')
check "B35 #234 the old set found in cron, counted once" \
      bash -c 'grep -qF "the old snapshot scripts (v1.x) still run from cron" <<<"$1" && grep -qx "P=1" <<<"$1"' _ "$o"
check "B35 #234 both live lines named (root crontab and cron.d), in any directory" \
      bash -c 'grep -qF "/root/skrypty/zfs-snapshot-all/zfs-clone-all.sh" <<<"$1" && grep -qF "zfs-prune-snapshots.sh -Rp automated_monthly_" <<<"$1"' _ "$o"
check "B35 #234 a commented line and the package's own line are not" \
      bash -c '! grep -qF "zincrsend" <<<"$1" && ! grep -qF "snapsend.sh" <<<"$1"' _ "$o"
check "B35 #234 the family is counted: automated_monthly_ 12" grep -qF 'automated_monthly_* now: 12 snapshot(s)' <<<"$o"
: > "$B35/crontab"; rm -f "$B35/cron.d/old"
o=$(b35run 'audit_old_set; echo "P=$PROBLEMS"')
check "B35 #234 control: no old lines -- nothing" grep -qx 'P=0' <<<"$o"
check "B35 deploy.sh runs the three audits after the dependency summary" \
      bash -c 'grep -qF "[ \"\$CHECK_ONLY\" -eq 1 ] && audit_apt_reach" "$1" && grep -qx "audit_old_set" "$1" && grep -qF "[ \"\$CHECK_ONLY\" -eq 1 ] && audit_pve_leftovers" "$1" && grep -qF "        audit_summary" "$1"' _ "$DEPLOY"

echo
echo "install: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
