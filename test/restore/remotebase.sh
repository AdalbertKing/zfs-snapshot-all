#!/bin/bash
# `restore_remote_base` (A-R2, audit 2026-12-04): the target no longer holds the
# recovery point -- does it hold an OLDER snapshot the copy also has (by guid)?
#
#   ./test/restore/remotebase.sh                                      # standalone
#   ZB=/path/to/mutated/zfs-restore.sh ./test/restore/remotebase.sh   # negative control
#
# Sourced by test/restore/run.sh. As in hasguid.sh, the remote CLASSIFICATION is
# proven on the lab, not here; this file holds the probe's contract:
#   0 + the TARGET's snapshot name  -- the newest copy guid at or before the point
#   1                               -- no common snapshot (or no dataset): full replace is right
#   2                               -- the question could not be asked; never read as 1
# and a guid the target carries twice is skipped for the next older one: a rollback
# goes by name, and two names for one base is not one base.

if ! declare -F ok >/dev/null 2>&1; then
    set -u
    _rb_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    REPO="${REPO:-$(cd "$_rb_dir/../.." && pwd)}"
    ZB="${ZB:-$REPO/zfs-restore.sh}"
    [ -r "$ZB" ] || { echo "cannot find zfs-restore.sh at $ZB" >&2; exit 1; }
    PASS=0; FAIL=0
    ok()  { echo "PASS $1"; PASS=$((PASS+1)); }
    bad() { echo "FAIL $1"; shift; printf '  %s\n' "$@"; FAIL=$((FAIL+1)); }
    _rb_standalone=1
fi

# <ssh: ok|dead> <what the far side prints> <copy rows> -> "rc name"
rb_probe() {
    local t; t=$(mktemp)
    {
        echo 'set -u'
        printf 'SAYS=%q\nROWS=%q\n' "$2" "$3"
        if [ "$1" = dead ]; then echo 'ssh() { return 255; }'; else echo 'ssh() { printf "%s\n" "$SAYS"; return 0; }'; fi
        echo 'SSH_OPTS=()'
        awk -v want="restore_remote_base() {" 'index($0, want)==1 {f=1} f{print} f&&/^\}$/{exit}' "$ZB"
        echo 'n=$(restore_remote_base acct@host rpool/data "$ROWS"); echo "$? $n"'
    } > "$t"
    bash "$t" 2>/dev/null
    rm -f "$t"
}

TAB=$'\t'
# copy: a (guid 111), b (222), p = the recovery point (333); 64-bit guids as text
ROWS="c/data@a${TAB}1${TAB}111
c/data@b${TAB}2${TAB}12279236860074163308
c/data@p${TAB}3${TAB}333"

r="$(rb_probe ok "LIST
rpool/data@a${TAB}111
rpool/data@damage${TAB}999
rpool/data@b${TAB}12279236860074163308" "$ROWS")"
[ "$r" = "0 b" ] && ok "remotebase: no point on the target -> the NEWEST common snapshot (b, 64-bit guid as text), rc 0" \
                 || bad "remotebase: newest common base" "got '$r', want '0 b'"

r="$(rb_probe ok "LIST
rpool/data@x${TAB}444" "$ROWS")"
[ "$r" = "1 " ] && ok "remotebase: nothing in common -> 1 (full replace is the honest answer)" \
                || bad "remotebase: nothing in common" "got '$r', want '1 '"

r="$(rb_probe ok "NODS" "$ROWS")"
[ "$r" = "1 " ] && ok "remotebase: no dataset -> 1" || bad "remotebase: no dataset" "got '$r'"

r="$(rb_probe dead "" "$ROWS")"
[ "$r" = "2 " ] && ok "remotebase: AN UNANSWERED QUESTION IS 2, NOT 'NO BASE' (which would be a full replace)" \
                || bad "remotebase: unanswered" "got '$r', want '2 '"

r="$(rb_probe ok "bash: zfs: command not found" "$ROWS")"
[ "$r" = "2 " ] && ok "remotebase: an answer that is not LIST/NODS is 2" || bad "remotebase: garbled answer" "got '$r'"

r="$(rb_probe ok "LIST
rpool/data@a${TAB}111
rpool/data@b${TAB}12279236860074163308
rpool/data@b2${TAB}12279236860074163308" "$ROWS")"
[ "$r" = "0 a" ] && ok "remotebase: a guid the target carries twice is skipped -> the next older base (a)" \
                 || bad "remotebase: duplicate guid" "got '$r', want '0 a'"

# The rows end AT the point: a copy snapshot newer than it is not a base for it.
r="$(rb_probe ok "LIST
rpool/data@a${TAB}111" "c/data@a${TAB}1${TAB}111")"
[ "$r" = "0 a" ] && ok "remotebase: base found among the rows given (the caller cuts them at the point)" \
                 || bad "remotebase: cut rows" "got '$r'"

if [ "${_rb_standalone:-0}" = 1 ]; then
    echo "--------------------------------------------"
    echo "PASS=$PASS FAIL=$FAIL"
    [ "$FAIL" -eq 0 ]
fi
