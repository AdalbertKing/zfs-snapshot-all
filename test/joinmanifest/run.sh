#!/bin/bash
# Tests for deploy.sh's verify_join_manifest() -- the read-back check
# do_join() runs both on its manifest temp file (before it is trusted) and
# again on the final path (after the atomic rename), REV-20260804-038.
#
# F1 of that review: the live campaign's first mode-based --join hit an
# unbound-variable abort mid-heredoc (the missing PEER_CONF_MODE local, fixed
# separately in 0131c74) and left a ZERO-BYTE manifest on disk -- yet
# do_join() still printed "Join zakonczony" and only the exit code disagreed.
# A real account and trusted key existed with no durable relationship record.
# do_join()'s own render/write/chmod/rename sequence still needs root (the
# account/key mutations that precede it do), so it has no local test here, by
# the same established choice as every other do_join()/do_pair() real action
# (see test/join/run.sh's own header). verify_join_manifest() itself is pure
# read-back comparison against explicit arguments, extracted the same way
# remote_scope_stage() was for REV-20260804-037 F1 -- exactly the boundary
# that makes this piece testable without root at all.
#
#   ./test/joinmanifest/run.sh
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
DEPLOY_SRC="${DEPLOY_SRC:-$REPO/deploy.sh}"
[ -r "$DEPLOY_SRC" ] || { echo "cannot read deploy.sh at $DEPLOY_SRC" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { echo "PASS $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; shift; printf '  %s\n' "$@"; FAIL=$((FAIL+1)); }

# The extracted function reads the manifest through record_load, exactly as
# deploy.sh does; test/harness.sh loads the libraries lifted product code may
# call, from the tree DEPLOY_SRC comes from (so a negative control against an
# older deploy.sh gets that tree's libraries, or none). die() is the lib's one
# dependency on its includer.
die() { echo "FATAL: $*" >&2; exit 1; }
# shellcheck disable=SC1091
. "$SCRIPT_DIR/../harness.sh"
product_libs "$(dirname "$DEPLOY_SRC")"
eval "$(product_fn "$DEPLOY_SRC" verify_join_manifest)"
if ! declare -F verify_join_manifest >/dev/null; then
    echo "FATAL: could not extract verify_join_manifest from $DEPLOY_SRC -- the sed anchors no longer match, update this suite" >&2
    exit 1
fi

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT

# A correctly rendered manifest, matching what do_join() itself writes.
GOOD="$TMPD/good.conf"
cat > "$GOOD" <<'EOF'
# peer pairing manifest (join side) -- managed by deploy.sh --join, do not edit by hand
PEER_JOIN_ROLE="pull"
PEER_JOIN_AS="delegated"
PEER_JOIN_MODE="backup"
PEER_JOIN_DATASETS=""
PEER_JOIN_TARGET="tank/backups"
PEER_JOIN_ACCOUNT="zfsbackup-pve1"
PEER_JOIN_FINGERPRINT="SHA256:abc123"
EOF

# THE MANIFEST IS DATA. A field carrying a command substitution must reach the
# verifier as text and run nothing -- on main the read-back `.`-sourced the
# file, so this touch fired as root during every --join. Discriminating
# control: DEPLOY_SRC=<deploy.sh @ main> fails this assertion.
EVIL="$TMPD/evil.conf"
printf '# peer pairing manifest (join side)\nPEER_JOIN_ROLE=$(touch "%s/MANIFEST-EXECUTED")\nPEER_JOIN_AS="delegated"\n' "$TMPD" > "$EVIL"
verify_join_manifest "$EVIL" pull delegated backup tank/backups zfsbackup-pve1 SHA256:abc123 "" >/dev/null 2>&1
if [ ! -e "$TMPD/MANIFEST-EXECUTED" ]; then
    ok "a command substitution inside a manifest field is data -- the read-back runs nothing"
else
    bad "a command substitution inside a manifest field is data -- the read-back runs nothing" "the substitution was executed"
fi

if verify_join_manifest "$GOOD" pull delegated backup tank/backups zfsbackup-pve1 SHA256:abc123 ""; then
    ok "a correctly rendered manifest verifies against the exact values it was rendered from"
else
    bad "a correctly rendered manifest verifies against the exact values it was rendered from" "expected success"
fi

# The remote-origin fields, when present.
REMOTE="$TMPD/remote.conf"
cat > "$REMOTE" <<'EOF'
PEER_JOIN_ROLE="pull"
PEER_JOIN_AS="delegated"
PEER_JOIN_MODE="sync"
PEER_JOIN_DATASETS=""
PEER_JOIN_TARGET=""
PEER_JOIN_ACCOUNT="zfsbackup-pve1"
PEER_JOIN_FINGERPRINT="SHA256:def456"
PEER_JOIN_REMOTE="yes"
PEER_JOIN_REMOTE_FROM="pve1"
PEER_JOIN_REMOTE_AT="2026-08-04 01:00:00"
PEER_JOIN_REMOTE_SESSION="root@pve2"
EOF
if verify_join_manifest "$REMOTE" pull delegated sync "" zfsbackup-pve1 SHA256:def456 yes; then
    ok "a remote-origin manifest verifies including PEER_JOIN_REMOTE=yes"
else
    bad "a remote-origin manifest verifies including PEER_JOIN_REMOTE=yes" "expected success"
fi

# ---------------------------------------------------------------------------
# The exact live incident: a manifest that renders empty (a set -u abort
# mid-heredoc left nothing on disk before do_join()'s own chmod ran). Every
# field reads back blank -- must be refused, not treated as "close enough".
# ---------------------------------------------------------------------------
EMPTY="$TMPD/empty.conf"
: > "$EMPTY"
if verify_join_manifest "$EMPTY" pull delegated backup tank/backups zfsbackup-pve1 SHA256:abc123 ""; then
    bad "an empty manifest (the live incident's own shape) is refused, not treated as valid" "verify_join_manifest returned success against a 0-byte file"
else
    ok "an empty manifest (the live incident's own shape) is refused, not treated as valid"
fi

# A single wrong field (fingerprint) -- must refuse. Proves the check
# compares EVERY field, not just presence/absence.
WRONGFP="$TMPD/wrongfp.conf"
cp "$GOOD" "$WRONGFP"
sed -i 's/SHA256:abc123/SHA256:WRONG/' "$WRONGFP"
if verify_join_manifest "$WRONGFP" pull delegated backup tank/backups zfsbackup-pve1 SHA256:abc123 ""; then
    bad "a manifest with one wrong field (fingerprint) is refused" "verify_join_manifest returned success despite a fingerprint mismatch"
else
    ok "a manifest with one wrong field (fingerprint) is refused"
fi

# A wrong account -- the identity field a hostile or stale package could
# most plausibly disagree with.
WRONGACCT="$TMPD/wrongacct.conf"
cp "$GOOD" "$WRONGACCT"
sed -i 's/zfsbackup-pve1/zfsbackup-someoneelse/' "$WRONGACCT"
if verify_join_manifest "$WRONGACCT" pull delegated backup tank/backups zfsbackup-pve1 SHA256:abc123 ""; then
    bad "a manifest naming the wrong account is refused" "verify_join_manifest returned success despite an account mismatch"
else
    ok "a manifest naming the wrong account is refused"
fi

# A file that does not exist at all.
if verify_join_manifest "$TMPD/does-not-exist.conf" pull delegated backup tank/backups zfsbackup-pve1 SHA256:abc123 ""; then
    bad "a missing manifest file is refused" "verify_join_manifest returned success against a nonexistent path"
else
    ok "a missing manifest file is refused"
fi

# A legacy-shaped manifest (no PEER_JOIN_REMOTE field at all, want_remote="")
# still verifies -- REMOTE_JOIN is optional, absence is the expected legacy
# shape, not a mismatch.
LEGACY="$TMPD/legacy.conf"
cp "$GOOD" "$LEGACY"
if verify_join_manifest "$LEGACY" pull delegated backup tank/backups zfsbackup-pve1 SHA256:abc123 ""; then
    ok "a legacy manifest with no PEER_JOIN_REMOTE field verifies when none was expected"
else
    bad "a legacy manifest with no PEER_JOIN_REMOTE field verifies when none was expected" "expected success"
fi

# ---------------------------------------------------------------------------
# REV-20260804-040: PEER_JOIN_ACCOUNT_UID, the durable principal binding
# --leave uses instead of ever scanning `zfs allow` for "the first unknown
# uid" (REV-20260804-039 F3's own first, wrong attempt at this -- caught by
# review before it shipped as accepted, not live, but the same class of bug).
# ---------------------------------------------------------------------------
WITHUID="$TMPD/withuid.conf"
cp "$GOOD" "$WITHUID"
printf 'PEER_JOIN_ACCOUNT_UID="1001"\n' >> "$WITHUID"
if verify_join_manifest "$WITHUID" pull delegated backup tank/backups zfsbackup-pve1 SHA256:abc123 "" 1001; then
    ok "a manifest with the recorded uid verifies when the expected uid matches"
else
    bad "a manifest with the recorded uid verifies when the expected uid matches" "expected success"
fi

if verify_join_manifest "$WITHUID" pull delegated backup tank/backups zfsbackup-pve1 SHA256:abc123 "" 9999; then
    bad "a manifest with a mismatched recorded uid is refused" "verify_join_manifest returned success despite a uid mismatch (1001 recorded, 9999 expected)"
else
    ok "a manifest with a mismatched recorded uid is refused"
fi

# A legacy manifest (no PEER_JOIN_ACCOUNT_UID field at all) still verifies
# when no uid is expected either -- absence is the expected legacy shape.
if verify_join_manifest "$GOOD" pull delegated backup tank/backups zfsbackup-pve1 SHA256:abc123 ""; then
    ok "a legacy manifest with no PEER_JOIN_ACCOUNT_UID field verifies when no uid was expected"
else
    bad "a legacy manifest with no PEER_JOIN_ACCOUNT_UID field verifies when no uid was expected" "expected success"
fi

# ---------------------------------------------------------------------------
# Simple join orchestration: a single --join owns draft -> preview/edit ->
# commit, while a byte-identical completed scope makes a rerun a no-op.
# Extract only the two orchestration helpers; account/key/ZFS mutations remain
# outside this root-free suite and are represented by the existing stubs.
# ---------------------------------------------------------------------------
eval "$(product_fn "$DEPLOY_SRC" join_scope_is_committed)"
eval "$(product_fn "$DEPLOY_SRC" guided_join_scope)"
eval "$(product_fn "$DEPLOY_SRC" deploy_exit_cleanup)"
eval "$(product_fn "$DEPLOY_SRC" join_scope_enumerate)"
eval "$(product_fn "$DEPLOY_SRC" join_scope_summary)"
eval "$(product_fn "$DEPLOY_SRC" join_human_bytes)"
# join_scope_enumerate is absent from any deploy.sh older than REV #117 F2, and
# running THIS suite against such a copy is the documented way to show the F2
# cases failing on the reviewed base:
#
#     DEPLOY_SRC=/path/to/old/deploy.sh ./test/joinmanifest/run.sh
#
# So a missing extraction is fatal for the repo's own deploy.sh and merely
# noted for an overridden one -- otherwise the control aborts before reaching
# the cases it exists to demonstrate.
for fn in join_scope_is_committed guided_join_scope join_scope_summary join_human_bytes; do
    declare -F "$fn" >/dev/null && continue
    echo "FATAL: could not extract $fn from $DEPLOY_SRC -- the sed anchors no longer match, update this suite" >&2
    exit 1
done
if ! declare -F join_scope_enumerate >/dev/null; then
    if [ "$DEPLOY_SRC" = "$REPO/deploy.sh" ]; then
        echo "FATAL: could not extract join_scope_enumerate from $DEPLOY_SRC -- the sed anchors no longer match, update this suite" >&2
        exit 1
    fi
    echo "NOTE $DEPLOY_SRC predates join_scope_enumerate -- running the F2 cases against it as a control"
fi

out="$( (
    JOIN_WORKDIR="$TMPD/cleanup-work"; mkdir -p "$JOIN_WORKDIR"
    JOIN_RERUN_NEEDED=1
    JOIN_RERUN_COMMAND='./deploy.sh --join=/root/pve1-package.tgz'
    trap deploy_exit_cleanup EXIT
    false
) 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] \
        && [ "$(printf '%s\n' "$out" | grep -c '^RE-RUN EXACTLY:')" -eq 1 ] \
        && printf '%s' "$out" | grep -qF 'RE-RUN EXACTLY: ./deploy.sh --join=/root/pve1-package.tgz' \
        && [ ! -e "$TMPD/cleanup-work" ]; then
    ok "guided join: an interrupted run prints exactly one full rerun command and cleans its workdir"
else
    bad "guided join: an interrupted run prints exactly one full rerun command and cleans its workdir" "rc=$rc out=$out"
fi

GUIDED="$TMPD/guided"; mkdir -p "$GUIDED"
GUIDED_CALLS="$GUIDED/calls"; : > "$GUIDED_CALLS"
peer_scope_path() { echo "$GUIDED/$1.scope"; }
peer_scope_granted_hash_path() { echo "$GUIDED/$1.scope.sha256"; }
log() { printf 'LOG %s\n' "$*"; }
warn() { printf 'WARN %s\n' "$*" >&2; }
# EXITS, like the real one. A stub that merely returns turns every refusal in
# guided_join_scope into another turn of its `while :` loop, so a test for
# "this must refuse" hangs instead of failing -- which is how this line was
# found. Each case below runs the function in a command substitution, so the
# exit is contained to that subshell.
die() { printf 'FATAL %s\n' "$*" >&2; exit 1; }
do_draft_scope() {
    printf '[dataset:tank/data]\ninclude_parent = no\ninclude_children = yes\n' > "$(peer_scope_path "$1")"
    printf 'draft\n' >> "$GUIDED_CALLS"
}
do_commit_scope_check() { printf 'check\n' >> "$GUIDED_CALLS"; return 0; }
do_commit_scope() {
    local s; s=$(peer_scope_path "$1")
    sha256sum -- "$s" | awk '{print $1}' > "$(peer_scope_granted_hash_path "$1")"
    printf 'commit\n' >> "$GUIDED_CALLS"
}

# ---------------------------------------------------------------------------
# A CONTROLLABLE ZFS. The consent preview and the grant both measure the pool,
# and REV #117 F2 is entirely about what happens when that measurement fails or
# moves. None of it is reachable without being able to make `zfs` misbehave on
# demand, so the inventory, each read's exit status, and a drift point between
# the preview and the grant are all knobs here.
# ---------------------------------------------------------------------------
ZFS_LOG="$GUIDED/zfs.calls"; : > "$ZFS_LOG"
ZFS_LISTR_COUNT="$GUIDED/listr.count"; : > "$ZFS_LISTR_COUNT"
SCOPE_READ_RC=0; ZFS_LIST_RC=0; ZFS_LISTR_RC=0; ZFS_GET_RC=0
ZFS_GET_USED=1024
ZFS_INVENTORY=$'tank/data\ntank/data/a\ntank/data/b'
ZFS_INVENTORY_DRIFT="$ZFS_INVENTORY"
ZFS_DRIFT_AFTER=0          # 0 = the pool never moves
SCOPE_ROOTS=()
scope_read() { SCOPE_ROOTS=(tank/data); SCOPE_ERR="scope stub refused"; return "$SCOPE_READ_RC"; }
scope_includes() { return 0; }
zfs() {
    local sub="$1"; shift
    printf '%s %s\n' "$sub" "$*" >> "$ZFS_LOG"
    case "$sub" in
        list)
            local rec=0 a n
            for a in "$@"; do [ "$a" = "-r" ] && rec=1; done
            if [ "$rec" -eq 0 ]; then
                [ "$ZFS_LIST_RC" -eq 0 ] || return "$ZFS_LIST_RC"
                # REV-164 R1: tank/old, granted last time and narrowed away now.
                if [ "${*: -1}" = tank/old ]; then
                    case " $* " in
                        *" snapshot "*) [ "$ZFS_OLD_MODE" = snapfail ] && { echo "cannot iterate: permission denied" >&2; return 1; }
                                        echo "tank/old@s1"; return 0 ;;
                    esac
                    case "$ZFS_OLD_MODE" in
                        gone)     echo "cannot open 'tank/old': dataset does not exist" >&2; return 1 ;;
                        listfail) echo "cannot open 'tank/old': permission denied" >&2; return 1 ;;
                    esac
                fi
                printf '%s\n' "${*: -1}"
                return 0
            fi
            [ "$ZFS_LISTR_RC" -eq 0 ] || return "$ZFS_LISTR_RC"
            n=$(( $(cat "$ZFS_LISTR_COUNT" 2>/dev/null || echo 0) + 1 ))
            printf '%s' "$n" > "$ZFS_LISTR_COUNT"
            if [ "$ZFS_DRIFT_AFTER" -gt 0 ] && [ "$n" -gt "$ZFS_DRIFT_AFTER" ]; then
                printf '%s\n' "$ZFS_INVENTORY_DRIFT"
            else
                printf '%s\n' "$ZFS_INVENTORY"
            fi
            ;;
        get)
            [ "$ZFS_GET_RC" -eq 0 ] || return "$ZFS_GET_RC"
            printf '%s\n' "$ZFS_GET_USED"
            ;;
        allow|unallow) return 0 ;;
        holds)
            [ "$ZFS_OLD_MODE" = holdsfail ] && { echo "permission denied" >&2; return 1; }
            [ "$ZFS_OLD_MODE" = held ] && printf 'tank/old@s1\t%s\tWed Oct 21 2026\n' "$COMMIT_SCOPE_HOLD_TAG"
            return 0 ;;
    esac
    return 0
}
ZFS_OLD_MODE=""
zfs_allow_count() { grep -c '^allow ' "$ZFS_LOG" 2>/dev/null || true; }
zfs_reset() { : > "$ZFS_LOG"; : > "$ZFS_LISTR_COUNT"; ZFS_DRIFT_AFTER=0
              SCOPE_READ_RC=0; ZFS_LIST_RC=0; ZFS_LISTR_RC=0; ZFS_GET_RC=0; }

SCOPE="$(peer_scope_path pve1)"; HASH="$(peer_scope_granted_hash_path pve1)"
printf '[dataset:tank/data]\ninclude_parent = no\ninclude_children = yes\n' > "$SCOPE"
sha256sum -- "$SCOPE" | awk '{print $1}' > "$HASH"
: > "$GUIDED_CALLS"
out="$(guided_join_scope pve1 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ ! -s "$GUIDED_CALLS" ] && printf '%s' "$out" | grep -q 'already committed'; then
    ok "guided join: a completed byte-identical scope makes package resubmission a no-op"
else
    bad "guided join: a completed byte-identical scope makes package resubmission a no-op" "rc=$rc calls=$(cat "$GUIDED_CALLS") out=$out"
fi

# U1 (2026-10-06): the one-command enrolment with --grant-remotely runs this
# --join with no terminal and signs the scope from the collector afterwards.
# With JOIN_SCOPE_BY_COLLECTOR=1 the join neither drafts, nor asks, nor
# grants -- and says so; with stdin closed and WITHOUT the flag it still
# stops at the consent question, exactly as before (the control).
rm -f "$SCOPE" "$HASH"; : > "$GUIDED_CALLS"
out="$(JOIN_SCOPE_BY_COLLECTOR=1 guided_join_scope pve1 < /dev/null 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ ! -s "$GUIDED_CALLS" ] && [ ! -e "$SCOPE" ] \
        && ! join_scope_is_committed pve1 \
        && printf '%s' "$out" | grep -q 'committed by the collector itself'; then
    ok "guided join: with JOIN_SCOPE_BY_COLLECTOR=1 it drafts nothing, asks nothing, grants nothing, and says the collector signs"
else
    bad "guided join: with JOIN_SCOPE_BY_COLLECTOR=1 it drafts nothing, asks nothing, grants nothing, and says the collector signs" "rc=$rc calls=$(cat "$GUIDED_CALLS") out=$out"
fi
rm -f "$SCOPE" "$SCOPE.request" "$HASH"; : > "$GUIDED_CALLS"
out="$(guided_join_scope pve1 < /dev/null 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && ! join_scope_is_committed pve1 \
        && printf '%s' "$out" | grep -q 'join interrupted before scope acceptance'; then
    ok "guided join: control -- without the flag and with no terminal it still stops at the consent question and grants nothing"
else
    bad "guided join: control -- without the flag and with no terminal it still stops at the consent question and grants nothing" "rc=$rc calls=$(cat "$GUIDED_CALLS") out=$out"
fi

rm -f "$SCOPE" "$SCOPE.request" "$HASH"; : > "$GUIDED_CALLS"
out="$(guided_join_scope pve1 <<< '3' 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$GUIDED_CALLS")" = $'draft\ncommit' ] \
        && join_scope_is_committed pve1; then
    ok "guided join: one acceptance drafts and commits the proposed source scope"
else
    bad "guided join: one acceptance drafts and commits the proposed source scope" "rc=$rc calls=$(cat "$GUIDED_CALLS") out=$out"
fi

rm -f "$HASH"; : > "$GUIDED_CALLS"
EDITOR_STUB="$GUIDED/editor.sh"
cat > "$EDITOR_STUB" <<'EOF'
#!/bin/bash
printf '# edited\n' >> "$1"
printf 'edit\n' >> "$GUIDED_CALLS"
EOF
chmod +x "$EDITOR_STUB"; export GUIDED_CALLS
out="$(VISUAL="$EDITOR_STUB" guided_join_scope pve1 <<< $'e\n3' 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$GUIDED_CALLS")" = $'edit\ncheck\ncommit' ] \
        && grep -qF '# edited' "$SCOPE" && join_scope_is_committed pve1; then
    ok "guided join: edit returns to preview/accept, validates, then commits"
else
    bad "guided join: edit returns to preview/accept, validates, then commits" "rc=$rc calls=$(cat "$GUIDED_CALLS") out=$out"
fi


# ---------------------------------------------------------------------------
# WHAT THE OPERATOR ACCEPTED MUST BE WHAT GETS GRANTED  (REV #117 F2)
#
# The hotfix asks the operator to type the dataset COUNT to accept a join. That
# only means anything if the number is (a) measured, not guessed after a failed
# read, and (b) binding on the grant that follows. Neither held: the preview
# turned a failed scope_read into a successful "0 0 0", skipped any root whose
# `zfs list` failed, and read a failed `zfs get used` as zero bytes -- every one
# of them shrinking the number in the direction that buys consent too cheaply.
# do_commit_scope then re-enumerated the pool on its own and granted whatever it
# found.
#
# These four cases drive the WHOLE verb -- guided_join_scope calling the REAL
# do_commit_scope -- and the assertion that matters is the same in all of them:
# how many times `zfs allow` ran. A refusal that still delegated is not a
# refusal, and no amount of correct log wording substitutes for that count.
# ---------------------------------------------------------------------------
eval "$(product_fn "$DEPLOY_SRC" do_commit_scope)"
if ! declare -F do_commit_scope >/dev/null; then
    echo "FATAL: could not extract do_commit_scope from $DEPLOY_SRC" >&2
    exit 1
fi

COMMIT_MPATH="$GUIDED/manifest"
COMMIT_SCOPE_HOLD_TAG="zsa-inflight"
ALLOW_QUIESCE=0
PEER_JOIN_GRANTED_DATASETS=""
PEER_JOIN_ACCOUNT_UID=""
do_commit_scope_check() {
    COMMIT_SCOPE_MPATH="$COMMIT_MPATH"
    COMMIT_SCOPE_SFILE="$(peer_scope_path "$1")"
    COMMIT_SCOPE_ACCOUNT="zfsbackup-pve1"
    # The real one calls scope_read here, and do_commit_scope on any deploy.sh
    # older than REV #117 F2 depends on that side effect for SCOPE_ROOTS. A stub
    # that skipped it made the old code refuse for a reason of the stub's own
    # making -- a contaminated control, which reads exactly like a pass.
    scope_read "$COMMIT_SCOPE_SFILE" || return 1
    printf 'check\n' >> "$GUIDED_CALLS"
    return 0
}
commit_scope_dataset_held() { return 1; }
install_quiesce_grant() { :; }
id() { return 1; }   # no live delegated account exists in this root-free suite

join_case_reset() {
    zfs_reset
    rm -f "$SCOPE" "$HASH"
    : > "$GUIDED_CALLS"
    printf 'PEER_JOIN_GRANTED_DATASETS=""\n' > "$COMMIT_MPATH"
    PEER_JOIN_GRANTED_DATASETS=""
}

# 1. `t` -- the old accept token -- must no longer buy anything.
join_case_reset
out="$(guided_join_scope pve1 <<< 't' 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && [ "$(zfs_allow_count)" -eq 0 ]         && ! grep -q '^commit$' "$GUIDED_CALLS" && ! join_scope_is_committed pve1; then
    ok "consent: 't' no longer accepts -- no commit, no zfs allow"
else
    bad "consent: 't' no longer accepts -- no commit, no zfs allow"         "rc=$rc allow=$(zfs_allow_count) calls=$(cat "$GUIDED_CALLS")" "out=$out"
fi

# 2. The exact count DOES accept, and grants exactly those datasets.
join_case_reset
out="$(guided_join_scope pve1 <<< '3' 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(zfs_allow_count)" -eq 3 ] && join_scope_is_committed pve1         && grep -q 'tank/data tank/data/a tank/data/b' "$COMMIT_MPATH"; then
    ok "consent: the exact count accepts and delegates exactly those 3 datasets"
else
    bad "consent: the exact count accepts and delegates exactly those 3 datasets"         "rc=$rc allow=$(zfs_allow_count) manifest=$(cat "$COMMIT_MPATH")" "out=$out"
fi

# 3. A measurement that failed must refuse, not present a smaller scope. One
#    case per read the preview makes -- each was its own fail-open.
for probe in scope_read zfs_list zfs_get; do
    join_case_reset
    case "$probe" in
        scope_read) SCOPE_READ_RC=1 ;;
        zfs_list)   ZFS_LIST_RC=1 ;;
        zfs_get)    ZFS_GET_RC=1 ;;
    esac
    # The scope file must exist, or do_draft_scope's stub would be the thing
    # under test rather than the measurement.
    printf '[dataset:tank/data]\ninclude_parent = no\ninclude_children = yes\n' > "$SCOPE"
    out="$(guided_join_scope pve1 <<< '3' 2>&1)"; rc=$?
    if [ "$rc" -ne 0 ] && [ "$(zfs_allow_count)" -eq 0 ] && ! join_scope_is_committed pve1             && printf '%s' "$out" | grep -q 'refusing to ask for consent'; then
        ok "consent: a failed $probe refuses instead of showing a smaller scope"
    else
        bad "consent: a failed $probe refuses instead of showing a smaller scope"             "rc=$rc allow=$(zfs_allow_count)" "out=$out"
    fi
done
zfs_reset

# 4. Inventory drift between the question and the grant. Two shapes, because
#    checking only the count would miss the second: the pool can change
#    membership without changing size.
join_case_reset
ZFS_DRIFT_AFTER=2   # preview reads twice; the grant's read is the third
ZFS_INVENTORY_DRIFT=$'tank/data\ntank/data/a\ntank/data/b\ntank/data/c'
out="$(guided_join_scope pve1 <<< '3' 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && [ "$(zfs_allow_count)" -eq 0 ]         && printf '%s' "$out" | grep -q 'accepted 3 dataset'; then
    ok "consent: a dataset appearing after acceptance stops the grant"
else
    bad "consent: a dataset appearing after acceptance stops the grant"         "rc=$rc allow=$(zfs_allow_count)" "out=$out"
fi

join_case_reset
ZFS_DRIFT_AFTER=2
ZFS_INVENTORY_DRIFT=$'tank/data\ntank/data/a\ntank/data/c'
out="$(guided_join_scope pve1 <<< '3' 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && [ "$(zfs_allow_count)" -eq 0 ]         && printf '%s' "$out" | grep -q 'not the ones the operator accepted'; then
    ok "consent: a swapped dataset with the same count stops the grant"
else
    bad "consent: a swapped dataset with the same count stops the grant"         "rc=$rc allow=$(zfs_allow_count)" "out=$out"
fi
zfs_reset

# ---------------------------------------------------------------------------
# REV-20261021-164 R1: narrowing (revoke-on-narrow) must not read a failed zfs read as
# "gone" (dropped from the record) or as "no hold" (revoked mid-transfer). tank/old was
# granted last time and is not in the new scope. The SHIPPED commit_scope_dataset_held
# (and zfs_ds_presence) run here; the suite's own stub is put back afterwards.
# ---------------------------------------------------------------------------
eval "$(product_fn "$DEPLOY_SRC" commit_scope_dataset_held)"
grep -q '^zfs_ds_presence() {' "$DEPLOY_SRC" && eval "$(product_fn "$DEPLOY_SRC" zfs_ds_presence)"
narrow_case() {   # <mode> -> rc in $rc, output in $out
    join_case_reset
    ZFS_OLD_MODE="$1"
    PEER_JOIN_GRANTED_DATASETS="tank/data tank/data/a tank/data/b tank/old"
    printf 'PEER_JOIN_GRANTED_DATASETS="%s"\n' "$PEER_JOIN_GRANTED_DATASETS" > "$COMMIT_MPATH"
    out="$(guided_join_scope pve1 <<< '3' 2>&1)"; rc=$?
    ZFS_OLD_MODE=""
}
old_unallowed() { grep -q '^unallow .*tank/old' "$ZFS_LOG"; }
old_recorded()  { grep -q 'tank/old' "$COMMIT_MPATH"; }
for m in listfail snapfail holdsfail; do
    narrow_case "$m"
    if [ "$rc" -ne 0 ] && [ "$(zfs_allow_count)" -eq 0 ] && ! old_unallowed && old_recorded \
       && printf '%s' "$out" | grep -q "refusing to commit the scope for 'pve1'"; then
        ok "REV-164 R1 narrowing: $m on a previously granted dataset -> refused before any allow/unallow, record kept"
    else
        bad "REV-164 R1 narrowing: $m -> refused, nothing changed" "rc=$rc allow=$(zfs_allow_count) unallow_old=$(old_unallowed && echo yes || echo no) manifest=$(cat "$COMMIT_MPATH")" "out=$(printf '%s' "$out" | tail -3)"
    fi
done
narrow_case held
if [ "$rc" -eq 0 ] && ! old_unallowed && old_recorded; then
    ok "REV-164 R1 narrowing: held -> left granted and recorded, not revoked"
else
    bad "REV-164 R1 narrowing: held" "rc=$rc unallow_old=$(old_unallowed && echo yes || echo no) manifest=$(cat "$COMMIT_MPATH")" "out=$(printf '%s' "$out" | tail -3)"
fi
narrow_case clean
if [ "$rc" -eq 0 ] && old_unallowed && ! old_recorded; then
    ok "REV-164 R1 narrowing: not held -> revoked and dropped from the record"
else
    bad "REV-164 R1 narrowing: not held" "rc=$rc unallow_old=$(old_unallowed && echo yes || echo no) manifest=$(cat "$COMMIT_MPATH")" "out=$(printf '%s' "$out" | tail -3)"
fi
narrow_case gone
if [ "$rc" -eq 0 ] && ! old_unallowed && ! old_recorded; then
    ok "REV-164 R1 narrowing: 'dataset does not exist' -> nothing to revoke, dropped from the record"
else
    bad "REV-164 R1 narrowing: gone" "rc=$rc unallow_old=$(old_unallowed && echo yes || echo no) manifest=$(cat "$COMMIT_MPATH")" "out=$(printf '%s' "$out" | tail -3)"
fi
commit_scope_dataset_held() { return 1; }
zfs_reset

# ---------------------------------------------------------------------------
# A REUSED DRAFT MUST STILL ANSWER THE CURRENT REQUEST
#
# The draft is deliberately reused rather than regenerated: it is a consent
# document the administrator may have edited, and rebuilding it would discard
# those edits. But the collector's request can change between join attempts,
# and then the acceptance screen showed the CURRENT request directly above a
# count and a grant computed from the STALE draft.
#
# Measured on pve9, 2026-08-29, while building the move-to-client lab: a first
# join with no --datasets drafted the whole estate; add-client was re-run with
# --datasets=hdd/movelab/src; the next join printed "the collector asked for
# hdd/movelab/src" and, four lines below, "acceptance grants rights on 9
# dataset(s)". A one-dataset ask, a nine-dataset grant, both on screen at once,
# with nothing saying the draft predated the request.
# ---------------------------------------------------------------------------
zfs_reset
SCOPE="$(peer_scope_path pve1)"; HASH="$(peer_scope_granted_hash_path pve1)"
rm -f "$SCOPE" "$HASH" "$SCOPE.request"
printf '[dataset:tank/data]\ninclude_parent = no\ninclude_children = yes\n' > "$SCOPE"

# 1. the draft was built when the collector named NOTHING; now it names one.
printf '%s\n' "" > "$SCOPE.request"
: > "$GUIDED_CALLS"
out="$(PEER_JOIN_DATASETS='tank/only-this' guided_join_scope pve1 <<< '3' 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$GUIDED_CALLS" ]; then
    ok "STALE DRAFT: A GRANT IS NOT OFFERED FROM A DRAFT THAT PREDATES THE REQUEST"
else
    bad "STALE DRAFT: A GRANT IS NOT OFFERED FROM A DRAFT THAT PREDATES THE REQUEST" "rc=$rc calls=$(cat "$GUIDED_CALLS")"
fi
case "$out" in
    *"DIFFERENT request"*) ok "stale draft: ...and says the draft was built for a different request" ;;
    *) bad "stale draft: ...and says the draft was built for a different request" "$out" ;;
esac
case "$out" in
    *"the host's whole estate"*) ok "stale draft: ...naming what it was built for, not just that it differs" ;;
    *) bad "stale draft: ...naming what it was built for, not just that it differs" "$out" ;;
esac

# 2. THE POSITIVE SIDE. A draft whose recorded request matches proceeds, or the
#    check above would be indistinguishable from a blanket refusal.
printf '%s\n' "tank/only-this" > "$SCOPE.request"
: > "$GUIDED_CALLS"
out="$(PEER_JOIN_DATASETS='tank/only-this' guided_join_scope pve1 <<< '3' 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "matching draft: a draft built for THIS request is still accepted"
else
    bad "matching draft: a draft built for THIS request is still accepted" "rc=$rc out=$out"
fi

# 3. A draft from before this check exists on every host mid-join at upgrade
#    time. Unknown provenance is said out loud, never turned into a refusal on
#    evidence nobody has.
rm -f "$SCOPE.request" "$HASH"
printf '[dataset:tank/data]\ninclude_parent = no\ninclude_children = yes\n' > "$SCOPE"
: > "$GUIDED_CALLS"
out="$(PEER_JOIN_DATASETS='tank/only-this' guided_join_scope pve1 <<< '3' 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "legacy draft: no recorded request is a warning, not a refusal"
else
    bad "legacy draft: no recorded request is a warning, not a refusal" "rc=$rc out=$out"
fi
case "$out" in
    *"was NOT checked"*) ok "legacy draft: ...and the operator is told it was not checked" ;;
    *) bad "legacy draft: ...and the operator is told it was not checked" "$out" ;;
esac
rm -f "$SCOPE" "$HASH" "$SCOPE.request"
zfs_reset

# ---- re-pairing must not produce a package --join refuses ------------------
#
# parse_peer_conf refuses a peer.conf carrying BOTH PEER_CONF_MODE and
# PEER_CONF_DATASETS -- they are alternative ways of saying what to back up.
# Until 2026-09-01 do_pair's RE-PAIR branch could produce exactly that: it
# inherited PEER_SAVED_MODE unconditionally, so re-pairing a peer that ONCE had
# a mode while naming an explicit dataset list wrote both fields. Measured on
# pve9 the same day -- the collector could not enrol a second dataset from a
# peer it had already paired with, and the refusal came from the JOINING side,
# about a package this side had just written:
#
#     peer.conf carries both PEER_CONF_MODE and PEER_CONF_DATASETS
#
# The caller was never at fault: zfs-backup.sh passes --mode OR
# --peer-datasets. The fresh-pairing branch enforces the alternative too; only
# the re-pair branch forgot.
#
# Extracted from the real deploy.sh, like the lock helpers in test/join: the
# call site is deep inside do_pair, whose scp/ssh orchestration needs a real
# second host and root.
PM_SRC="$TMPD/pairmode.sh"
# product_fn's FATAL replaces the old pairmode/0 "can be extracted" assertion,
# which could no longer fail.
product_fn "$DEPLOY_SRC" pair_mode_after_inheritance > "$PM_SRC"
{
    # shellcheck disable=SC1090
    . "$PM_SRC"

    # THE DEFECT: a saved mode, and this run names datasets. Datasets win, so
    # the package carries a list and no mode -- one alternative, not both.
    _got="$(pair_mode_after_inheritance "" "hdd/labsrc2" "backup")"
    if [ -z "$_got" ]; then
        ok "pairmode/1: naming datasets on a re-pair drops the inherited mode"
    else
        bad "pairmode/1: naming datasets on a re-pair drops the inherited mode" "got '$_got'"
    fi

    # CONTROL, and the reason this is not just "always clear the mode": a
    # re-pair that names NEITHER must keep what the relationship was paired
    # with. Clearing it there would let --role/--as style CLI defaults silently
    # redefine an existing relationship -- the drift the inheritance exists to
    # prevent.
    _got="$(pair_mode_after_inheritance "" "" "backup")"
    if [ "$_got" = "backup" ]; then
        ok "pairmode/2: a re-pair naming neither still inherits the saved mode"
    else
        bad "pairmode/2: a re-pair naming neither still inherits the saved mode" "got '$_got'"
    fi

    # ...and a mode named on THIS command line wins over the saved one, which is
    # the other half of "the invocation decides".
    _got="$(pair_mode_after_inheritance "sync" "" "backup")"
    if [ "$_got" = "sync" ]; then
        ok "pairmode/3: a mode named on this command line wins over the saved one"
    else
        bad "pairmode/3: a mode named on this command line wins over the saved one" "got '$_got'"
    fi

    # A peer that never had a mode keeps not having one -- no field is invented.
    _got="$(pair_mode_after_inheritance "" "hdd/labsrc" "")"
    if [ -z "$_got" ]; then
        ok "pairmode/4: a dataset-driven peer stays dataset-driven"
    else
        bad "pairmode/4: a dataset-driven peer stays dataset-driven" "got '$_got'"
    fi
}

# ============================================================================
# K6 (2026-10-07): --leave's userdel met "currently used by process" -- the tail
# of the last SSH session or the account's systemd --user. The shipped
# leave_end_account_processes, lifted from deploy.sh, over stub
# pgrep/pkill/loginctl/usermod/sleep: a process that survives TERM goes on KILL,
# the account is expired first (PAM refuses a new key login meanwhile), and a
# process that never dies is reported, not waited on for ever.
# ============================================================================
K6="$(mktemp -d)"; mkdir -p "$K6/bin"
k6fn=$(sed -n '/^leave_end_account_processes() {/,/^}$/p' "$REPO/deploy.sh")
[ -n "$k6fn" ] || bad "K6: could not lift leave_end_account_processes from deploy.sh -- anchors changed"
# State: $K6/alive holds "yes" while the account has a process; $K6/dies_on says
# which signal ends it (TERM, KILL or never). Every call is logged.
cat > "$K6/bin/pgrep" <<EOF
#!/bin/bash
[ "\$(cat $K6/alive)" = yes ] && { echo 4242; exit 0; }; exit 1
EOF
cat > "$K6/bin/pkill" <<EOF
#!/bin/bash
echo "pkill \$*" >> $K6/log
case "\$1" in -TERM) [ "\$(cat $K6/dies_on)" = TERM ] && echo no > $K6/alive ;;
              -KILL) [ "\$(cat $K6/dies_on)" = KILL ] && echo no > $K6/alive ;; esac
exit 0
EOF
printf '#!/bin/bash\necho "loginctl $*" >> %s/log\n' "$K6" > "$K6/bin/loginctl"
printf '#!/bin/bash\necho "usermod $*" >> %s/log\n' "$K6" > "$K6/bin/usermod"
printf '#!/bin/bash\nexit 0\n' > "$K6/bin/sleep"
chmod +x "$K6/bin/"*
k6run() {   # <alive yes|no> <dies_on> -> rc ; log in $K6/log
    echo "$1" > "$K6/alive"; echo "$2" > "$K6/dies_on"; : > "$K6/log"
    PATH="$K6/bin:$PATH" bash -c "log() { echo \">>> \$*\"; }; $k6fn
leave_end_account_processes acct" >/dev/null 2>&1
    echo "$?"
}
rc=$(k6run no TERM)
if [ "$rc" = 0 ] && grep -qx 'usermod -e 1 acct' "$K6/log" && ! grep -q pkill "$K6/log"; then
    ok "K6: an account with nothing running is only expired -- no signal sent"
else
    bad "K6: idle account" "rc=$rc" "$(cat "$K6/log")"
fi
rc=$(k6run yes TERM)
if [ "$rc" = 0 ] && grep -qx 'loginctl terminate-user acct' "$K6/log" && grep -qx 'pkill -TERM -u acct' "$K6/log" && ! grep -q KILL "$K6/log"; then
    ok "K6: a lingering session is ended (loginctl, then TERM) and the wait stops as soon as it is gone"
else
    bad "K6: TERM path" "rc=$rc" "$(cat "$K6/log")"
fi
rc=$(k6run yes KILL)
if [ "$rc" = 0 ] && [ "$(grep -c 'pkill -TERM' "$K6/log")" -eq 3 ] && grep -qx 'pkill -KILL -u acct' "$K6/log"; then
    ok "K6: ...one that ignores TERM gets KILL after three tries"
else
    bad "K6: KILL path" "rc=$rc" "$(cat "$K6/log")"
fi
rc=$(k6run yes never)
if [ "$rc" != 0 ] && [ "$(grep -c '^pkill' "$K6/log")" -eq 10 ]; then
    ok "K6: ...one that never goes is reported (rc != 0) after a bounded ten attempts"
else
    bad "K6: never dies" "rc=$rc" "$(cat "$K6/log")"
fi
grep -q 'leave_end_account_processes "$account"' "$REPO/deploy.sh" \
    && [ "$(grep -c 'leave_end_account_processes "$account"' "$REPO/deploy.sh")" -ge 2 ] \
    && ok "K6: --leave calls it before userdel and again before the one retry" \
    || bad "K6: --leave does not call leave_end_account_processes before userdel and its retry"
rm -rf "$K6"

# ---------------------------------------------------------------------------
# REV-20261021-164: --leave on a delegated account must not read a failed zfs read as
# "gone" or "no grant left" and go on to userdel. The SHIPPED do_leave (with
# commit_scope_dataset_held and leave_ds_exists) runs over stub account/zfs commands.
# Datasets: tank/a (granted to uid 1003, account acct) and tank/gone ("dataset does not
# exist" -- the documented absence). LV_MODE picks the failure; listfail_N fails the Nth
# plain `zfs list` of tank/a (1 = hold check, 2 = revoke, 3 = verification).
# ---------------------------------------------------------------------------
eval "$(product_fn "$DEPLOY_SRC" commit_scope_dataset_held)"
# leave_ds_exists is absent from a deploy.sh older than REV-164 (the negative control).
grep -q '^leave_ds_exists() {' "$DEPLOY_SRC" && eval "$(product_fn "$DEPLOY_SRC" leave_ds_exists)"
eval "$(product_fn "$DEPLOY_SRC" do_leave)"
L4="$TMPD/rev164"
lv_run() {   # <mode> -> "rc|userdel|manifest|out" ; manifest = kept|removed
    rm -rf "$L4"; mkdir -p "$L4"; : > "$L4/m.conf"; : > "$L4/grant"; : > "$L4/userdel"; echo 0 > "$L4/n"
    local out rc
    out=$( (
        LV_MODE="$1"
        die() { echo "DIE $*"; exit 1; }; warn() { echo "WARN $*"; }; log() { :; }
        peer_manifest_path() { echo "$L4/m.conf"; }
        record_load() { PEER_JOIN_ROLE=pull; PEER_JOIN_ACCOUNT=acct; PEER_JOIN_ACCOUNT_UID=1003; PEER_JOIN_GRANTED_DATASETS="tank/a tank/gone"; PEER_JOIN_AS=""; }
        id() { [ "$1" = -u ] && { echo 1003; return 0; }; return 0; }
        passwd() { :; }; revoke_quiesce_grant() { :; }; leave_end_account_processes() { :; }
        userdel() { echo "$*" >> "$L4/userdel"; }
        peer_scope_path() { echo "$L4/scope"; }; peer_scope_granted_hash_path() { echo "$L4/hash"; }
        PAIR_GATE_STATE_DIR="$L4/gate"; COMMIT_SCOPE_HOLD_TAG=zfs-commit-hold
        zfs() {
            local last="${*: -1}" n
            case "$1" in
                list)
                    [ "$last" = tank/gone ] && { echo "cannot open 'tank/gone': dataset does not exist" >&2; return 1; }
                    case " $* " in
                        *" snapshot "*) [ "$LV_MODE" = holdfail ] && { echo "cannot iterate: permission denied" >&2; return 1; }
                                        echo "tank/a@s1"; return 0 ;;
                    esac
                    n=$(( $(cat "$L4/n") + 1 )); echo "$n" > "$L4/n"
                    [ "$LV_MODE" = "listfail_$n" ] && { echo "cannot open 'tank/a': permission denied" >&2; return 1; }
                    echo "tank/a" ;;
                holds)   return 0 ;;
                unallow) case "$LV_MODE" in unallowfail|unallowallowfail) return 1 ;; esac; rm -f "$L4/grant" ;;
                allow)   case "$LV_MODE" in *allowfail) [ "$LV_MODE" != unallowfail ] && { echo "permission denied" >&2; return 1; } ;; esac
                         [ -e "$L4/grant" ] && printf -- '---- Permissions on tank/a ----\nLocal+Descendent permissions:\n\tuser acct snapshot,destroy,mount\n'
                         return 0 ;;
            esac
        }
        do_leave lbl
    ) 2>&1 ); rc=$?
    printf '%s|%s|%s|%s' "$rc" "$(cat "$L4/userdel")" "$([ -e "$L4/m.conf" ] && echo kept || echo removed)" "$out"
}
lv_check() {   # <mode> <want rc|userdel|manifest prefix> <want text in output> <name>
    local r; r="$(lv_run "$1")"
    case "$r" in "$2"*"$3"*) ok "REV-164 --leave: $4" ;; *) bad "REV-164 --leave: $4" "got: $r" ;; esac
}
lv_check clean            "0|-r acct|removed|" ""                                "clean: grant revoked and verified gone, account removed, manifest removed (tank/gone = documented absence)"
lv_check unallowfail      "1||kept|"           "still show a grant for uid 1003"  "revoke fails, grant still read back -> refused, account/manifest kept"
lv_check listfail_1       "1||kept|"           "could not tell whether tank/a exists" "zfs list fails at the hold check -> refused, nothing changed"
lv_check holdfail         "1||kept|"           "could not read the snapshots or holds of tank/a" "snapshot/hold read fails -> refused, not 'no hold'"
lv_check listfail_2       "1||kept|"           "could not tell whether tank/a exists" "zfs list fails at the revoke -> refused, not 'gone'"
lv_check listfail_3       "1||kept|"           "could not tell whether tank/a exists" "zfs list fails at the verification -> refused, no userdel"
lv_check allowfail        "1||kept|"           "could not read the zfs delegations on tank/a" "zfs allow fails at the verification -> refused, no userdel"
lv_check unallowallowfail "1||kept|"           "could not read the zfs delegations on tank/a" "revoke fails AND the re-read fails -> refused, no userdel"
rm -rf "$L4"

# ---------------------------------------------------------------------------
# --uninstall (first install, 2026-11-04: there was no inverse of deploy.sh).
# do_uninstall runs for real against files in a temp tree; only the boundary is
# stubbed -- getent (accounts, the group), zfs (two datasets, one granted to the
# account), userdel/groupdel, the cron block removal and the two account helpers.
# A live relationship record or a joined peer refuses --yes with the verb that
# removes it; without --yes it is the plan only; with --yes everything listed is
# gone, the checkout and every dataset stay.
# ---------------------------------------------------------------------------
if grep -q '^do_uninstall() {' "$DEPLOY_SRC"; then
UN=$(mktemp -d)
un_tree() {
    rm -rf "$UN/t"; mkdir -p "$UN/t/clients" "$UN/t/peers" "$UN/t/scripts" "$UN/t/var/locks" "$UN/t/qallow" "$UN/t/upd" "$UN/t/repo" "$UN/t/keys" "$UN/t/scripts/pairing" "$UN/t/linktune"
    : > "$UN/t/scripts/pairing/pve1-to-pve0.tgz"; : > "$UN/t/scripts/cron.log"
    for s in alert-env notify-fail notify-warn alert-digest check-pool-capacity capacity-guard growth-guard; do : > "$UN/t/scripts/$s.sh"; done
    : > "$UN/t/scripts/someone-elses.sh"; : > "$UN/t/alert.conf"; : > "$UN/t/logrotate"; : > "$UN/t/logrotate-zfsbackup"
    : > "$UN/t/repo/zfs-backup.sh"; ln -s "$UN/t/repo/zfs-backup.sh" "$UN/t/link"
    printf "CLIENT_NAME=old\nSTATE=active\nSOURCE_LEAVE_PENDING=10.0.0.7\nSTATE=removed\nSOURCE_LEAVE_PENDING=''\n" > "$UN/t/clients/old.conf"
}
un_run() {   # <yes> -> rc; output in $UN/out, calls in $UN/calls
    : > "$UN/calls"
    (
        log()  { echo ">>> $*"; }
        warn() { echo "!!! $*"; }
        die()  { echo "FATAL: $*"; exit 1; }
        getent() {
            case "$1" in
                passwd) echo "root:x:0:0:root:/root:/bin/bash"; echo "zfsbackup:x:1001:1001:zfs-snapshot-all delegated backup account:/home/zfsbackup:/bin/bash"
                        [ -e "$UN/peer-account" ] && echo "zfsbackup-pve1:x:1002:1002:zfs-snapshot-all peer account for pve1:/home/zfsbackup-pve1:/bin/bash"
                        echo "bkp:x:1004:1004:zfs-snapshot-all collector account:/home/bkp:/bin/bash"
                        echo "alice:x:1003:1003:Alice:/home/alice:/bin/bash" ;;
                group)  [ -e "$UN/group-gone" ] || echo "zfsalert:x:999:root" ;;
            esac
        }
        zfs() {
            echo "zfs $*" >> "$UN/calls"
            case "$1" in
                list) printf 'rpool/data\nhdd/data\n' ;;
                allow) if [ "$2" = rpool/data ]; then printf 'Local+Descendent permissions:\n\tuser zfsbackup snapshot,send\n'; fi ;;
                unallow) return 0 ;;
            esac
        }
        userdel()  { echo "userdel $*" >> "$UN/calls"; }
        groupdel() { echo "groupdel $*" >> "$UN/calls"; touch "$UN/group-gone"; }
        hostname() { echo testhost; }
        # as lib-cron: no lock directory, no crontab edit
        cron_block_remove() { [ -d "$CRON_LOCK_DIR" ] || { CRON_ERR="lock dir $CRON_LOCK_DIR missing"; return 1; }; echo "cron_block_remove $*" >> "$UN/calls"; }
        revoke_quiesce_grant() { echo "revoke_quiesce_grant $*" >> "$UN/calls"; }
        leave_end_account_processes() { echo "end_processes $*" >> "$UN/calls"; }
        eval "$(product_fn "$DEPLOY_SRC" uninstall_last_state)"
        eval "$(product_fn "$DEPLOY_SRC" uninstall_source_pending)"
        eval "$(product_fn "$DEPLOY_SRC" do_uninstall)"
        UNINSTALL_ACCOUNT_GECOS="zfs-snapshot-all delegated backup account"
        UNINSTALL_PEER_GECOS="zfs-snapshot-all peer account for "
        UNINSTALL_COLLECTOR_GECOS="zfs-snapshot-all collector account"
        CRON_HOST_BLOCK=zfs-backup-host REPO_DIR="$UN/t/repo"
        CLIENTS_DIR="$UN/t/clients" PEER_STATE_DIR="$UN/t/peers" PEER_KEY_DIR="$UN/t/keys"
        ZFS_CMD_LINK="$UN/t/link" PAIR_GATE_PATH="$UN/t/gate" QUIESCE_HELPER_PATH="$UN/t/helper"
        QUIESCE_ALLOW_DIR="$UN/t/qallow" HOST_SCRIPTS_DEST="$UN/t/scripts" UNINSTALL_ETC_DIR="$UN/t/clients"
        ALERT_CONF="$UN/t/alert.conf" LOGROTATE_CONF="$UN/t/logrotate" ALERT_SHARED_DIR="$UN/t/var"
        UPDATE_STATE_DIR="$UN/t/upd" PAUSE_STATE_DIR="$UN/t/pause" UNINSTALL_LINKTUNE_DIR="$UN/t/linktune" CRON_LOCK_DIR="$UN/t/var/locks" CRON_INVENTORY_DIR="$UN/t/inventory"
        GROWTH_VERDICTS_DIR="$UN/t/verdicts"   # B30: never the host's real directory
        do_uninstall "$1"
    ) > "$UN/out" 2>&1
}
# 1. a live relationship refuses --yes, names delete-relation, changes nothing
un_tree; rm -f "$UN/peer-account" "$UN/group-gone"
printf 'CLIENT_NAME=r1\nSTATE=active\n' > "$UN/t/clients/r1.conf"
u1=0; un_run 1 || u1=$?
u1_ok=0; [ "$u1" -ne 0 ] && grep -q 'zfs-backup.sh delete-relation r1 --yes' "$UN/out" && ! grep -q 'delete-relation old' "$UN/out" \
    && grep -q 'Nothing was changed' "$UN/out" && [ ! -s "$UN/calls" ] && [ -e "$UN/t/alert.conf" ] && [ -L "$UN/t/link" ] && u1_ok=1
# 2. a joined peer (manifest role=pull, its account) refuses with --leave
un_tree; touch "$UN/peer-account"; printf 'PEER_JOIN_ROLE=pull\nPEER_JOIN_ACCOUNT=zfsbackup-pve1\n' > "$UN/t/peers/pve1.conf"
u2=0; un_run 1 || u2=$?
u2_ok=0; [ "$u2" -ne 0 ] && grep -q 'joined peer pve1 (this host is its source): deploy.sh --leave=pve1' "$UN/out" \
    && grep -q 'peer account zfsbackup-pve1: deploy.sh --leave=pve1' "$UN/out" && [ ! -s "$UN/calls" ] && [ -e "$UN/t/scripts/notify-fail.sh" ] && u2_ok=1
rm -f "$UN/peer-account"
# 3. no --yes: the plan, nothing touched
un_tree
u3=0; un_run 0 || u3=$?
u3_ok=0; [ "$u3" -eq 0 ] && grep -q 'plan only' "$UN/out" && grep -q 'account zfsbackup: its zfs delegations' "$UN/out" \
    && grep -q "KEPT: .*rm -rf $UN/t/repo" "$UN/out" && [ ! -s "$UN/calls" ] && [ -e "$UN/t/alert.conf" ] && u3_ok=1
# 4. --yes: cron blocks of root and the account, the account's grant where it has one,
#    the account, files, dirs, link, group -- the checkout, a foreign script and alice stay
un_tree
u4=0; un_run 1 || u4=$?
u4_ok=0
if [ "$u4" -eq 0 ] && grep -qx 'cron_block_remove root zfs-backup-host' "$UN/calls" && grep -qx 'cron_block_remove root zfs-backup-managed' "$UN/calls" \
        && grep -qx 'cron_block_remove zfsbackup zfs-backup-managed' "$UN/calls" && ! grep -q 'cron_block_remove alice' "$UN/calls" \
        && grep -qx 'cron_block_remove bkp zfs-backup-managed' "$UN/calls" && grep -qx 'userdel -r bkp' "$UN/calls" \
        && grep -qx 'zfs unallow -u zfsbackup rpool/data' "$UN/calls" && ! grep -q 'unallow -u zfsbackup hdd/data' "$UN/calls" \
        && grep -qx 'revoke_quiesce_grant zfsbackup' "$UN/calls" && grep -qx 'userdel -r zfsbackup' "$UN/calls" && ! grep -q 'userdel.*alice' "$UN/calls" \
        && grep -qx 'groupdel zfsalert' "$UN/calls" && ! grep -q 'zfs destroy' "$UN/calls" \
        && [ ! -e "$UN/t/link" ] && [ ! -e "$UN/t/scripts/notify-fail.sh" ] && [ -e "$UN/t/scripts/someone-elses.sh" ] \
        && [ ! -e "$UN/t/alert.conf" ] && [ ! -e "$UN/t/logrotate" ] && [ ! -e "$UN/t/logrotate-zfsbackup" ] \
        && [ ! -e "$UN/t/var" ] && [ ! -e "$UN/t/upd" ] && [ ! -e "$UN/t/clients" ] && [ ! -e "$UN/t/keys" ] && [ -d "$UN/t/repo" ] \
        && [ ! -e "$UN/t/scripts/pairing" ] && [ ! -e "$UN/t/linktune" ] && [ -e "$UN/t/scripts/cron.log" ]; then
    u4_ok=1
fi
# 5. re-run after it: nothing left to do is success
u5=0; un_run 1 || u5=$?
if [ "$u1_ok$u2_ok$u3_ok$u4_ok" = 1111 ] && [ "$u5" -eq 0 ]; then
    ok "--uninstall: a live relationship or a joined peer refuses with its own verb and changes nothing; no --yes is the plan; --yes removes cron blocks, the account (grant, quiesce, home), files and state, keeps the checkout, datasets and foreign files; a re-run is a no-op"
else
    bad "--uninstall" "refuse-rel=$u1_ok refuse-peer=$u2_ok plan=$u3_ok yes=$u4_ok rerun-rc=$u5" "$(cat "$UN/out")" "$(cat "$UN/calls")"
fi
# U1 (fresh install on pve10, 2026-11-16): delete-relation stopped at the source's half
# keeps a STATE=removed record for its retry; --uninstall took it for history and
# deleted it. Marked SOURCE_LEAVE_PENDING it refuses; cleared (empty, last wins) it does not.
un_tree; rm -f "$UN/peer-account" "$UN/group-gone"
printf "CLIENT_NAME=p9\nSTATE=active\nSTATE=removed\nSOURCE_LEAVE_PENDING=10.98.0.2\n" > "$UN/t/clients/p9.conf"
u6=0; un_run 1 || u6=$?
u6_ok=0; [ "$u6" -ne 0 ] && grep -q "relationship p9 (removed here, the source's half on 10.98.0.2 is not done): zfs-backup.sh delete-relation p9 --yes" "$UN/out" \
    && grep -q 'Nothing was changed' "$UN/out" && [ ! -s "$UN/calls" ] && [ -e "$UN/t/clients/p9.conf" ] && u6_ok=1
un_tree; printf "CLIENT_NAME=p9\nSTATE=removed\nSOURCE_LEAVE_PENDING=10.98.0.2\nSOURCE_LEAVE_PENDING=''\n" > "$UN/t/clients/p9.conf"
u7=0; un_run 0 || u7=$?
if [ "$u6_ok" = 1 ] && [ "$u7" -eq 0 ] && ! grep -q 'relationship p9' "$UN/out"; then
    ok "--uninstall U1: a removed record whose source half delete-relation still owes refuses and keeps the record; once cleared it is history again"
else
    bad "--uninstall U1: pending source half" "refuse=$u6_ok rc=$u6 cleared-rc=$u7" "$(cat "$UN/out")"
fi
# REV-20261116-B02 F1: a removed record WITHOUT the field (an older release, or a write that
# never happened) proves nothing about the source -- it blocks with the triage command.
un_tree; printf 'CLIENT_NAME=lg\nSTATE=active\nSTATE=removed\n' > "$UN/t/clients/lg.conf"
u8=0; un_run 1 || u8=$?
if [ "$u8" -ne 0 ] && grep -q "relationship lg (removed here; the record does not say whether the source's half was done): zfs-backup.sh delete-relation lg --yes  (it checks the source; if that host is gone for good: --keep-source)" "$UN/out" \
   && grep -q 'Nothing was changed' "$UN/out" && [ ! -s "$UN/calls" ] && [ -e "$UN/t/clients/lg.conf" ] && ! grep -q 'relationship old' "$UN/out"; then
    ok "--uninstall B02 F1: a removed record with no SOURCE_LEAVE_PENDING (older release) refuses, keeps the record and names delete-relation (--keep-source if the source is gone); a record saying its source half is done does not"
else
    bad "--uninstall B02 F1: legacy removed record" "rc=$u8" "$(cat "$UN/out")"
fi
rm -rf "$UN"
else
    bad "--uninstall" "deploy.sh has no do_uninstall"
fi

# ============================================================================
# T2 (install test, 2026-11-05): a directory of old scripts without .git. The
# shipped pregit_checkout, lifted from deploy.sh, against a local origin: every
# top-level entry the checkout brings and the old copy already has moves aside
# (a script AND a directory, not only three named scripts), a file the
# checkout does not have (a config) stays, and the checkout is main. A failed
# fetch leaves the old directory exactly as it was, with no .git.
# ============================================================================
PG="$(mktemp -d)"
pgfn=$(sed -n '/^pregit_checkout() {/,/^}$/p' "$REPO/deploy.sh")
[ -n "$pgfn" ] || bad "T2: could not lift pregit_checkout from deploy.sh -- anchors changed"
git init -q "$PG/origin" && mkdir -p "$PG/origin/tui" \
    && printf 'new\n' > "$PG/origin/zfs-backup.sh" && printf 'new\n' > "$PG/origin/snapsend.sh" && printf 'new\n' > "$PG/origin/tui/a.sh" \
    && git -C "$PG/origin" add -A && git -C "$PG/origin" -c user.email=t@t -c user.name=t commit -qm o && git -C "$PG/origin" branch -qM main
mkdir -p "$PG/old/tui"; printf 'old\n' > "$PG/old/zfs-backup.sh"; printf 'old\n' > "$PG/old/snapsend.sh"
printf 'old\n' > "$PG/old/tui/a.sh"; printf 'cfg\n' > "$PG/old/jobs.local.conf"
pg_run() {   # <dir> <url> <backup> -> rc ; output in $PG/out
    bash -c "log() { echo \">>> \$*\"; }; die() { echo \"FATAL: \$*\" >&2; exit 1; }; $pgfn
pregit_checkout '$1' '$2' '$3'" >"$PG/out" 2>&1
}
pg1=0; pg_run "$PG/old" "$PG/origin" "$PG/bk" || pg1=$?
pg_ok=0
[ "$pg1" -eq 0 ] && [ "$(git -C "$PG/old" rev-parse --abbrev-ref HEAD 2>/dev/null)" = main ] \
    && [ "$(cat "$PG/old/zfs-backup.sh")" = new ] && [ "$(cat "$PG/old/tui/a.sh")" = new ] \
    && [ "$(cat "$PG/old/jobs.local.conf")" = cfg ] \
    && [ "$(cat "$PG/bk/zfs-backup.sh")" = old ] && [ "$(cat "$PG/bk/snapsend.sh")" = old ] && [ "$(cat "$PG/bk/tui/a.sh")" = old ] \
    && [ ! -e "$PG/bk/jobs.local.conf" ] && pg_ok=1
mkdir -p "$PG/old2"; printf 'old\n' > "$PG/old2/zfs-backup.sh"
pg2=0; pg_run "$PG/old2" "$PG/nonexistent-origin" "$PG/bk2" || pg2=$?
if [ "$pg_ok" -eq 1 ] && [ "$pg2" -ne 0 ] && [ ! -e "$PG/old2/.git" ] && [ "$(ls -A "$PG/old2")" = zfs-backup.sh ] \
        && [ "$(cat "$PG/old2/zfs-backup.sh")" = old ] && [ ! -e "$PG/bk2" ]; then
    ok "T2: pregit_checkout moves aside exactly what the checkout collides with (a script and a directory), keeps a config, checks out main; a failed fetch leaves the old dir as it was"
else
    bad "T2: pregit_checkout" "ok=$pg_ok rc1=$pg1 rc2=$pg2 old2=$(ls -A "$PG/old2" | tr '\n' ' ')" "$(cat "$PG/out")"
fi
rm -rf "$PG"

# ============================================================================
# T4 (install test, 2026-11-05): a peer NAMED like a collector this host joined.
# peers/pve10.conf was the join manifest; --pair=pve10 --unpair deleted it and
# --leave=pve10 had nothing to read. The shipped peer_manifest_is_join tells a
# join manifest from a pairing one, and do_pair asks it before ANY branch --
# --unpair included -- that reads or writes the path.
# ============================================================================
PJ="$(mktemp -d)"
pjfn=$(sed -n '/^peer_manifest_is_join() {/,/^}$/p' "$REPO/deploy.sh")
printf '# peer pairing manifest (join side)\nPEER_JOIN_ROLE="pull"\nPEER_JOIN_ACCOUNT="zfsbackup-pve10"\n' > "$PJ/join.conf"
printf '# peer pairing manifest (initiator side)\nPEER_SAVED_ROLE=pull\nPEER_SAVED_ACCOUNT=zfsbackup-pve11\n' > "$PJ/pair.conf"
pj() { bash -c "$pjfn
peer_manifest_is_join '$1'" && echo join || echo not; }
pj_order=$(awk '/^do_pair\(\) \{/{f=1} f&&/peer_manifest_is_join "\$mpath"/&&!g{g=NR} f&&/do_unpair "\$label" "\$mpath"/{u=NR; exit} END{print (g&&u&&g<u)?"guard-first":"g=" g " u=" u}' "$REPO/deploy.sh")
if [ -n "$pjfn" ] && [ "$(pj "$PJ/join.conf")" = join ] && [ "$(pj "$PJ/pair.conf")" = not ] && [ "$(pj "$PJ/none.conf")" = not ] \
        && [ "$pj_order" = guard-first ]; then
    ok "T4: a join manifest is told from a pairing one (and a missing file is neither); do_pair refuses it before the --unpair branch"
else
    bad "T4: join manifest guard" "fn=${pjfn:+found} join=$(pj "$PJ/join.conf") pair=$(pj "$PJ/pair.conf") none=$(pj "$PJ/none.conf") order=$pj_order"
fi
rm -rf "$PJ"

# ============================================================================
# #44 (lab pve10 2026-11-26): --join creates the pair-gate state directory
# relationships/<label>; the commands --unpair printed for the other side left it
# behind. Both by-hand branches (root key, delegated push) now name it, with rmdir
# (only when empty) as --leave does; the pull branch is --leave itself.
# ============================================================================
up_fn=$(sed -n '/^do_unpair() {/,/^}$/p' "$REPO/deploy.sh")
up_rmdir=$(printf '%s\n' "$up_fn" | grep -c 'echo "  rmdir \$PAIR_GATE_STATE_DIR/\$my_label"')
up_rmrf=$(printf '%s\n' "$up_fn" | grep -c 'rm -rf \$PAIR_GATE_STATE_DIR')
if [ -n "$up_fn" ] && [ "$up_rmdir" -eq 2 ] && [ "$up_rmrf" -eq 0 ]; then
    ok "#44: --unpair names the pair-gate directory for the other side (root and push branches), rmdir, not rm -rf"
else
    bad "#44: --unpair pair-gate directory" "fn=${up_fn:+found} rmdir=$up_rmdir rmrf=$up_rmrf"
fi

echo "--------------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
