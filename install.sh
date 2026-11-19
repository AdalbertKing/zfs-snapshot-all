#!/bin/bash
# install.sh -- first install of zfsbackup on a Proxmox / Debian host, in one command.
#
# Fetch it alone and run it as root:
#
#   wget -O install.sh https://raw.githubusercontent.com/AdalbertKing/zfsbackup/main/install.sh
#   bash install.sh --check      # nothing is changed: dependencies and what is still missing
#   bash install.sh              # the install itself
#
# What it does, in this order (the same steps as docs/pl/ESENCJA.md "Pierwsze uruchomienie"):
#   1. git: installed with apt-get when missing (--check refuses instead: it changes nothing).
#   2. The package directory (default /root/scripts/zfs-snapshot-all):
#      - missing             -> git clone of the release repository;
#      - a git clone already -> left as it is (updates come from update-control.sh, hourly);
#      - old scripts, no .git -> refused, unless --move-old: the root crontab is saved to
#        $HOME/crontab.bak-<time> (/root for root), the directory is moved to <dir>.old-<time>
#        and every root crontab line that names <dir> -- "<dir>/x" or "cd <dir> && ./x", also
#        commented out -- is pointed at <dir>.old-<time>. Those jobs keep running the old
#        scripts and do not start the new package's scripts of the same name (snapsend.sh)
#        with their old arguments. A job that reaches <dir> another way (a variable, a
#        symlink, another user's crontab) is not seen: check those yourself.
#   3. deploy.sh --backup-user=zfsbackup, plus every option this script does not know
#      (--allow-quiesce, --grant-datasets=..., --test-mail, ...). --no-account: deploy.sh
#      without --backup-user.
#   4. Prints what is left to the admin: the first relation (zfs-backup gui, F3, Ins) and the
#      root crontab lines outside the package that mention zfs, snapsend, snapget, syncoid or
#      zrep -- old backup jobs to be
#      switched off once the relation runs. It never edits those itself.
#
# Exit status: 0 done; 1 refused or failed (the message says which step); with --check,
# deploy.sh --check-only's own status.
set -u

URL="https://github.com/AdalbertKing/zfsbackup.git"
DIR="/root/scripts/zfs-snapshot-all"
CHECK=0
MOVE_OLD=0
ACCOUNT="zfsbackup"
DEPLOY_ARGS=()

usage() {
    cat <<'EOF'
usage: install.sh [--check] [--move-old] [--no-account] [--dir=DIR] [--url=URL] [deploy.sh options...]

  --check        change nothing: clone into a temporary directory and run deploy.sh --check-only
  --move-old     DIR holds old scripts without .git: move it aside and repoint the root crontab
  --no-account   run deploy.sh without --backup-user=zfsbackup (the jobs then run as root)
  --dir=DIR      package directory (default /root/scripts/zfs-snapshot-all)
  --url=URL      repository to clone (default https://github.com/AdalbertKing/zfsbackup.git)
  any other option is passed to deploy.sh, e.g. --allow-quiesce, --grant-datasets=hdd
EOF
}

for a in "$@"; do
    case "$a" in
        --check)       CHECK=1 ;;
        --move-old)    MOVE_OLD=1 ;;
        --no-account)  ACCOUNT="" ;;
        --dir=?*)      DIR="${a#--dir=}" ;;
        --url=?*)      URL="${a#--url=}" ;;
        -h|--help)     usage; exit 0 ;;
        *)             DEPLOY_ARGS+=("$a") ;;
    esac
done
DIR="${DIR%/}"

say()  { printf 'install: %s\n' "$*"; }
die()  { printf 'install: ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root (the package installs into /root, /etc and /usr/local/bin)"
case "$DIR" in /*) ;; *) die "--dir must be an absolute path: $DIR" ;; esac

# --- 1. git -------------------------------------------------------------------------------------
if ! command -v git >/dev/null 2>&1; then
    [ "$CHECK" = 1 ] && die "git is missing; --check changes nothing -- install it first: apt-get install -y git"
    say "git is missing: apt-get install -y git"
    apt-get install -y git || die "apt-get install git failed"
    command -v git >/dev/null 2>&1 || die "git is still missing after apt-get"
fi

# --- --check: a throw-away clone, nothing on the host changes ------------------------------------
if [ "$CHECK" = 1 ]; then
    tmp="$(mktemp -d)" || die "mktemp failed"
    trap 'rm -rf "$tmp"' EXIT
    say "check: git clone $URL (temporary, $tmp)"
    git clone -q "$URL" "$tmp/zfsbackup" || die "git clone $URL failed"
    say "check: version $(git -C "$tmp/zfsbackup" log -1 --format='%h %cd' --date=short)"
    if [ -d "$DIR/.git" ]; then
        say "check: $DIR is a git clone already -- install.sh would leave it and re-run deploy.sh"
    elif [ -e "$DIR" ]; then
        say "check: $DIR exists without .git -- install.sh refuses without --move-old"
    else
        say "check: $DIR does not exist -- install.sh would clone there"
    fi
    ( cd "$tmp/zfsbackup" && ./deploy.sh --check-only )
    exit $?
fi

# --- 2. the package directory --------------------------------------------------------------------
# repoint LINE FROM TO: every occurrence of the path FROM that ends there -- followed by "/", a
# blank, ; & | ' " ) or the end of the line -- becomes TO. "cd FROM && ./snapsend.sh" is caught
# as well as "FROM/snapsend.sh"; "FROM-other/x" and "FROM.old/x" are not.
repoint() {
    local rest="$1" from="$2" to="$3" out="" pre c
    while [[ $rest == *"$from"* ]]; do
        pre="${rest%%"$from"*}"
        rest="${rest#*"$from"}"
        c="${rest:0:1}"
        case "$c" in
            ''|/|' '|$'\t'|';'|'&'|'|'|"'"|'"'|')') out+="$pre$to" ;;
            *) out+="$pre$from" ;;
        esac
    done
    printf '%s\n' "$out$rest"
}

names_dir() { [ "$(repoint "$1" "$DIR" "$DIR.x")" != "$1" ]; }   # LINE names $DIR

crontab_lines_naming_dir() {
    local l
    crontab -l 2>/dev/null | while IFS= read -r l || [ -n "$l" ]; do
        if names_dir "$l"; then printf '%s\n' "$l"; fi
    done
}

move_old() {
    local ts old bak new l n=0
    ts="$(date +%Y%m%d-%H%M%S)"
    old="$DIR.old-$ts"
    bak="${HOME:-/root}/crontab.bak-$ts"
    [ -e "$old" ] && die "$old exists already"
    crontab -l > "$bak" 2>/dev/null || : > "$bak"
    say "root crontab saved to $bak ($(wc -l < "$bak") lines)"
    mv -- "$DIR" "$old" || die "mv $DIR $old failed"
    say "old scripts moved: $DIR -> $old"
    new="$(mktemp)" || die "mktemp failed"
    while IFS= read -r l || [ -n "$l" ]; do
        if names_dir "$l"; then n=$((n+1)); fi
        repoint "$l" "$DIR" "$old"
    done < "$bak" > "$new"
    if [ "$n" -gt 0 ]; then
        crontab "$new" || { rm -f "$new"; die "crontab could not be installed; the saved one is $bak"; }
        if ! crontab -l 2>/dev/null | cmp -s - "$new"; then
            rm -f "$new"; die "crontab read back differs from what was written; the saved one is $bak"
        fi
        say "root crontab: $n line(s) now point at $old (read back)"
    fi
    rm -f "$new"
}

if [ -d "$DIR/.git" ]; then
    say "$DIR is a git clone already ($(git -C "$DIR" log -1 --format=%h 2>/dev/null)) -- not cloned again"
elif [ -e "$DIR" ]; then
    if [ "$MOVE_OLD" != 1 ]; then
        lines="$(crontab_lines_naming_dir)"
        if [ -n "$lines" ]; then
            say "root crontab lines that use it:"
            printf '%s\n' "$lines" | sed 's/^/    /'
        fi
        die "$DIR exists without .git (old scripts?). Re-run with --move-old to move it aside and repoint the root crontab, or move it yourself."
    fi
    move_old
fi

if [ ! -e "$DIR" ]; then
    mkdir -p -- "$(dirname -- "$DIR")" || die "cannot create $(dirname -- "$DIR")"
    say "git clone $URL $DIR"
    git clone -q "$URL" "$DIR" || die "git clone $URL failed"
fi

# --- 3. deploy.sh --------------------------------------------------------------------------------
[ -x "$DIR/deploy.sh" ] || [ -f "$DIR/deploy.sh" ] || die "$DIR/deploy.sh not found -- is $URL the zfsbackup repository?"
set -- ${ACCOUNT:+"--backup-user=$ACCOUNT"} ${DEPLOY_ARGS[@]+"${DEPLOY_ARGS[@]}"}
say "deploy.sh $*"
( cd "$DIR" && bash ./deploy.sh "$@" ) || die "deploy.sh failed (rc=$?); its log says why"

# --- 4. what is left -----------------------------------------------------------------------------
say "done. Next:"
say "  1. the first relation: zfs-backup gui -> F3 Relations, Ins (the wizard shows the plan before Run)"
others="$(crontab -l 2>/dev/null | grep -v '^[[:space:]]*#' | grep -i 'zfs\|snapsend\|snapget\|syncoid\|zrep' | grep -vF -- "$DIR/")"
if [ -n "$others" ]; then
    say "  2. root crontab lines outside the package that mention zfs/snapsend/snapget/syncoid/zrep -- switch the old backup jobs off once the relation runs:"
    printf '%s\n' "$others" | sed 's/^/       /'
fi
exit 0
