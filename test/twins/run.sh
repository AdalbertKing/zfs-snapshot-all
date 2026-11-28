#!/bin/bash
# Drift alarm for the TWINNED functions of snapsend.sh and snapget.sh.
#
# WHAT THIS IS, AND WHAT IT DELIBERATELY IS NOT
#
# snapsend.sh (push) and snapget.sh (pull) carry eight functions with the SAME
# NAME and the SAME SIGNATURE. They are not copies: measured 2026-08-04,
# process_dataset differs in 450 of ~550 lines and find_conflicting_snapshots
# in 53 of 57, because push reads locally and writes remotely while pull does
# the reverse -- the safety checks genuinely live on opposite sides.
#
# So this suite does NOT claim the twins are, or should become, identical. It
# claims something weaker and actually true: they are twins, and a fix landing
# in one is a QUESTION about the other. It pins a hash per copy and fails when
# one moves, so that question gets asked while the change is being written
# rather than after the other direction misbehaves in production.
#
# WHY A HASH ALARM AND NOT A MERGE
#
# The obvious alternative -- lift the near-identical ones into
# lib-zfs-snap.sh -- was considered and rejected 2026-08-04. Those functions
# take IDENTICAL parameter names in an IDENTICAL order (src_dataset,
# tgt_dataset, remote_user, remote_host) and differ only in which side the
# remote coordinates are attached to inside the body:
#
#     snapsend:  src = local,   tgt = remote
#     snapget:   src = remote,  tgt = local
#
# Merging them means introducing a direction parameter whose only failure mode
# is silent: getting it backwards asks the wrong host for a GUID, gets an empty
# answer, and can conclude a common base EXISTS when it does not -- fail-open,
# on the exact code path this project has already shipped three fail-open bugs
# on (-F refusing every first seed; written@ comparing "0B" to "0"; die inside
# $( )). And test/snapsend/run.sh is LOCAL MODE ONLY by design, so in the suite
# that would have to catch it, remote_user/remote_host are empty and both
# branches collapse to the same local call. The alarm buys most of the safety
# for none of that risk.
#
# WHAT COUNTS AS A CHANGE
#
# Comment-only and whitespace-only edits are normalised away: the twins carry
# deliberately different comment wording (snapsend's get_sorted_snapshots even
# says "Same reasoning as snapget.sh's copy of this function"), and tripping
# the alarm on prose would train people to bless without reading.
#
# Requires: nothing. Pure text tools, runs anywhere bash + coreutils does.
#
# Usage: ./run.sh [--bless]
#
#   --bless  rewrite the pinned baseline from the current tree. Per CLAUDE.md,
#            do NOT bless until the diff has been reviewed as an intentional
#            change -- blessing is how you record "I looked at the other twin
#            and decided", and it is worthless if it becomes reflex.
#
# A DIFFERENCE NEEDS A REASON, AND THE REASON IS CHECKED (2026-09-07, M-a of
# docs/discussions/OWNER-ENGINE-MERGE-2026-09-07.md section 8). For seventeen
# days the alarm accepted any sentence: fd26421 blessed a snapget-only change
# to process_dataset with "-e exists only on pull", and snapsend.sh:37
# documents -e. So a baseline row whose two hashes differ now carries a fourth
# column, one of:
#
#   direction:<one sentence>
#       the bodies differ because push and pull genuinely do different work
#       there. (Until 2026-11-13 the sentence had to name a file:line; the
#       number went stale on every engine edit and only its format was checked.)
#   port-by:<YYYY-MM-DD>  or  port-by:<REV-YYYYMMDD-NNN>
#       the bodies differ because one side is BEHIND, and this is the
#       deadline for the port. Section B2 turns red the day after the date,
#       or when the named review is CLOSED, so a deferred port cannot be
#       deferred silently.
#
# --bless keeps the reason column of every row that still differs, drops it
# from rows that became identical, and REFUSES to write a differing row that
# has none: add the reason to twins.sha256 by hand first, then bless.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
SNAPSEND="${SNAPSEND:-$REPO/snapsend.sh}"
SNAPGET="${SNAPGET:-$REPO/snapget.sh}"
BASELINE="${BASELINE:-$SCRIPT_DIR/twins.sha256}"

[ -r "$SNAPSEND" ] || { echo "cannot read snapsend.sh at $SNAPSEND" >&2; exit 1; }
[ -r "$SNAPGET" ]  || { echo "cannot read snapget.sh at $SNAPGET" >&2; exit 1; }

BLESS=0
for a in "$@"; do
    case "$a" in
        --bless) BLESS=1 ;;
        *) echo "unknown option $a (expected --bless)" >&2; exit 1 ;;
    esac
done

# The twinned set. Every function defined under the same name in both scripts.
# Keep this list exhaustive rather than curated: a name that exists in both and
# is NOT watched here is the one place drift gets to happen unobserved.
#
# It was NOT exhaustive until 2026-08-20. Twelve functions are defined under the
# same name in both scripts; eight were listed. The four that were missing --
# translate_long_options, opt_takes_arg, cluster_needs_next, declare_recursion --
# are byte-identical today (46/3/11/4 lines, zero diff), which is both why they
# were easy to overlook and why a later divergence in them would be hard to see.
#
# They differ IN KIND from the other eight, and that is worth stating rather
# than leaving to be rediscovered. The eight carry DIRECTION: push reads locally
# and writes remotely, pull the reverse, so their bodies legitimately disagree
# and the baseline pins each side separately. These four carry none -- they
# parse an option string and declare recursion.
#
# That does NOT make them candidates for lib-zfs-snap.sh. Merging the engines
# was considered and REJECTED on 2026-08-04 (docs/PROJECT_STATUS.md, and the
# twin-functions contract in test/deps.conf): the direction parameter a merge
# needs fails OPEN on common-base detection, and test/snapsend is LOCAL MODE
# ONLY by design, so the suite that would catch it structurally cannot. This
# suite is the alarm that decision chose INSTEAD of merging -- a gap in the
# alarm is a hole in that decision, not an argument against it.
#
# translate_long_options is the one to feel embarrassed about: its own comment
# argues that "a hand-kept list is a list that drifts, and a drift here is
# silent" -- while being a hand-kept second copy that nothing watched.
#
# And then THIS list was the hand-kept one (2026-09-03). It said "exhaustive"
# and held twelve names while the scripts shared fifteen: announce_transfer_size,
# human_bytes and validate_subtree had been added to both engines after
# 2026-08-20 and nothing here noticed -- the first of them was edited in both
# engines by hand that very day, unwatched. So the set is no longer written
# down: it is DERIVED, every function defined under the same name at column 0
# in both scripts, and section C turns a new shared name red until it is
# reviewed and blessed. The count is asserted below so that a derivation that
# finds nothing cannot pass as "nothing to watch".
twin_names() {   # <script> -> its function names, one per line
    grep -oE '^[A-Za-z_][A-Za-z0-9_]*\(\) \{' "$1" | sed 's/() {$//' | sort -u
}
TWINS="$(comm -12 <(twin_names "$SNAPSEND") <(twin_names "$SNAPGET"))"

# Space-separated form of the same list, for membership tests. $TWINS is
# newline-separated for readability and `case " $TWINS " in *" $fn "*` does not
# match across newlines -- which fails OPEN-looking (every pinned name reads as
# "not watched"), so the two forms are built here rather than at each use.
TWINS_FLAT="$(printf '%s' "$TWINS" | tr '\n' ' ')"

PASS=0; FAIL=0
ok()  { echo "PASS $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; shift; local l; for l in "$@"; do echo "     $l"; done; FAIL=$((FAIL+1)); }

# Pull one function body out of a script: from `name() {` at column 1 to the
# next `}` at column 1. Then normalise -- strip CR (the tree is LF but a
# Windows checkout is not), drop comment-only and blank lines, strip trailing
# whitespace -- so the hash tracks behaviour and not prose.
extract() {   # <file> <function> -> normalised body on stdout
    tr -d '\r' < "$1" \
    | awk -v f="$2" '
        index($0, f "() {") == 1 { p = 1 }
        p { print }
        p && /^}$/ { exit }
      ' \
    | sed -e 's/[[:space:]]*$//' \
    | grep -v -e '^[[:space:]]*#' -e '^$'
}

hash_of() {   # <file> <function> -> sha256 or the literal ABSENT
    local body
    body="$(extract "$1" "$2")"
    # An empty extraction means the function is gone or was renamed. That must
    # be loud: a silent PASS here would mean the alarm quietly stopped covering
    # something, which is worse than never having had it.
    [ -n "$body" ] || { echo "ABSENT"; return; }
    printf '%s\n' "$body" | sha256sum | cut -d' ' -f1
}

# The reasons already recorded, keyed by function. Read before --bless so a
# bless keeps them, and before section B2 so it can judge them.
declare -A REASON=()
if [ -r "$BASELINE" ]; then
    while read -r _fn _s _g _reason; do
        case "$_fn" in ''|'#'*) continue ;; esac
        [ -n "$_reason" ] && REASON[$_fn]="$_reason"
    done < "$BASELINE"
fi
_bless_missing=0

# ---- --bless: rewrite the baseline -----------------------------------------
if [ "$BLESS" -eq 1 ]; then
    {
        echo "# Pinned hashes of the snapsend.sh/snapget.sh twinned functions."
        echo "# Regenerate with: ./test/twins/run.sh --bless"
        echo "# Blessing records a REVIEWED decision about both directions."
        echo "# Format: <function> <snapsend-sha256> <snapget-sha256> [direction:<why> | port-by:<date or REV>]"
        echo "# A row whose two hashes differ MUST carry the fourth column; see the header of run.sh."
        for fn in $TWINS; do
            _hs="$(hash_of "$SNAPSEND" "$fn")"; _hg="$(hash_of "$SNAPGET" "$fn")"
            if [ "$_hs" = "$_hg" ]; then
                printf '%s %s %s\n' "$fn" "$_hs" "$_hg"
            elif [ -n "${REASON[$fn]:-}" ]; then
                printf '%s %s %s %s\n' "$fn" "$_hs" "$_hg" "${REASON[$fn]}"
            else
                echo "refusing to bless: $fn differs between the engines and carries no reason -- add 'direction:<why>' or 'port-by:<date|REV>' as the 4th column of its row in $BASELINE, then bless" >&2
                _bless_missing=1
            fi
        done
    } > "$BASELINE.new" || { echo "could not write $BASELINE.new" >&2; exit 1; }
    if [ "${_bless_missing:-0}" -eq 1 ]; then
        rm -f "$BASELINE.new"
        echo "not blessed: $BASELINE unchanged" >&2
        exit 1
    fi
    mv "$BASELINE.new" "$BASELINE" || { echo "could not replace $BASELINE" >&2; exit 1; }
    echo "blessed $BASELINE"
    exit 0
fi

[ -r "$BASELINE" ] || {
    echo "no baseline at $BASELINE -- create it with: ./test/twins/run.sh --bless" >&2
    exit 1
}

# ---- A0. the derived set is real -------------------------------------------
_n_twins=$(printf '%s\n' "$TWINS" | grep -c .)
if [ "$_n_twins" -ge 12 ]; then
    ok "A0 the twinned set is derived from both scripts ($_n_twins names, the 12 of 2026-08-20 included)"
else
    bad "A0 the twinned set is derived from both scripts" "only $_n_twins names found -- the derivation, not the engines, is what changed"
fi

# ---- A. every twin still exists in both scripts ----------------------------
for fn in $TWINS; do
    hs="$(hash_of "$SNAPSEND" "$fn")"
    hg="$(hash_of "$SNAPGET" "$fn")"
    if [ "$hs" = ABSENT ] && [ "$hg" = ABSENT ]; then
        bad "A $fn exists in both scripts" \
            "gone from BOTH -- if it was retired on purpose, drop it from TWINS and bless"
    elif [ "$hs" = ABSENT ]; then
        bad "A $fn exists in both scripts" "gone from snapsend.sh, still in snapget.sh"
    elif [ "$hg" = ABSENT ]; then
        bad "A $fn exists in both scripts" "gone from snapget.sh, still in snapsend.sh"
    else
        ok "A $fn exists in both scripts"
    fi
done

# ---- B. neither copy moved without the other being considered --------------
#
# Three outcomes, and only the first is silent:
#   both pinned  -> nothing changed, nothing to ask
#   one moved    -> THE drift case. Did the same fix belong in the twin?
#   both moved   -> probably right, still needs the bless that says so.
while read -r fn want_s want_g reason; do
    case "$fn" in ''|'#'*) continue ;; esac
    case " $TWINS_FLAT " in
        *" $fn "*) ;;
        *) bad "B $fn is still watched" \
               "pinned in $BASELINE but not in this suite's TWINS list -- one of the two is stale"
           continue ;;
    esac
    got_s="$(hash_of "$SNAPSEND" "$fn")"
    got_g="$(hash_of "$SNAPGET" "$fn")"
    moved_s=0; moved_g=0
    [ "$got_s" = "$want_s" ] || moved_s=1
    [ "$got_g" = "$want_g" ] || moved_g=1

    if [ "$moved_s" -eq 0 ] && [ "$moved_g" -eq 0 ]; then
        ok "B $fn unchanged in both directions"
    elif [ "$moved_s" -eq 1 ] && [ "$moved_g" -eq 1 ]; then
        bad "B $fn changed in BOTH directions" \
            "that is usually correct -- confirm the two edits really are the same fix," \
            "then record the decision: ./test/twins/run.sh --bless"
    elif [ "$moved_s" -eq 1 ]; then
        bad "B $fn changed in snapsend.sh ONLY" \
            "snapget.sh's copy is untouched. Does the pull direction need the same fix?" \
            "If yes, fix it there too. If no -- say why in the commit -- then: ./test/twins/run.sh --bless"
    else
        bad "B $fn changed in snapget.sh ONLY" \
            "snapsend.sh's copy is untouched. Does the push direction need the same fix?" \
            "If yes, fix it there too. If no -- say why in the commit -- then: ./test/twins/run.sh --bless"
    fi
done < "$BASELINE"

# ---- B2. a difference carries a checked reason ------------------------------
# The pinned hashes say WHETHER the two copies differ; this says WHY, and the
# why is verified as far as text allows: a direction reason must be there, a
# port-by deadline must not have passed, a port-by review must not be closed.
# What it cannot verify is that the sentence is true -- that is the reviewer's.
_today="$(date +%F)"
while read -r fn want_s want_g reason; do
    case "$fn" in ''|'#'*) continue ;; esac
    [ "$want_s" = "$want_g" ] && continue
    case "$reason" in
        direction:*)
            # A sentence, no file:line. The line reference went stale on every
            # edit of the engine and was only ever checked for its FORMAT
            # (workflow V5, 2026-11-13).
            _why="${reason#direction:}"
            if [ -n "${_why// /}" ]; then
                ok "B2 $fn differs by direction, and the row says why"
            else
                bad "B2 $fn differs by direction, and the row says why"                     "reason: '$reason'" "a direction reason is one sentence saying why the two engines differ here"
            fi ;;
        port-by:*)
            _due="${reason#port-by:}"; _due="${_due%% *}"
            case "$_due" in
                20[0-9][0-9]-[01][0-9]-[0-3][0-9])
                    if [[ "$_due" > "$_today" ]]; then
                        ok "B2 $fn is behind on one side, port due $_due"
                    else
                        bad "B2 $fn is behind on one side, port due $_due" \
                            "the deadline has passed (today $_today). Port it, or record a new date with the reason it moved"
                    fi ;;
                REV-[0-9]*-[0-9]*)
                    if [ -f "$REPO/docs/internal/reviews/closures/$_due.md" ]; then
                        bad "B2 $fn is behind on one side, port owed to $_due" \
                            "$_due is CLOSED and the copies still differ -- the port did not land under it"
                    else
                        ok "B2 $fn is behind on one side, port owed to $_due"
                    fi ;;
                *) bad "B2 $fn is behind on one side" "port-by needs a YYYY-MM-DD date or a REV id, got '$_due'" ;;
            esac ;;
        '') bad "B2 $fn differs between the engines WITHOUT a reason" \
                "the two pinned hashes differ and the row has no 4th column. Say why: direction:<why> or port-by:<date|REV>" ;;
        *)  bad "B2 $fn differs between the engines with an unreadable reason" "'$reason' -- expected direction:... or port-by:..." ;;
    esac
done < "$BASELINE"

# ---- C. the baseline covers the whole watched set --------------------------
# A twin added to TWINS but never blessed would otherwise pass section B by
# simply never being read out of the baseline file.
for fn in $TWINS; do
    if grep -q "^$fn " "$BASELINE"; then
        ok "C $fn is pinned in the baseline"
    else
        bad "C $fn is pinned in the baseline" \
            "watched by this suite but absent from $BASELINE -- bless to start tracking it"
    fi
done

# ---- D. both engines bound their ssh against a dead peer -------------------
# Not a twinned FUNCTION, but a property the twins must share for the same
# reason they exist: push and pull each build SSH_OPTS and shell out to a peer
# that can be down. Without a ConnectTimeout a bare connect blocks ~130s on the
# kernel SYN timeout (measured: ssh to a black-holed 10.x returns 255 after
# 129.6s); ServerAlive* covers one that dies mid-transfer. Both are present today
# (snapsend.sh:1830, snapget.sh:1813), but the suite that would exercise them
# needs root+zfs, so nothing in CI keeps a refactor from dropping one on ONE side
# only -- exactly the asymmetry this whole suite exists to catch. Counted, so a
# drop trips it.
for _eng in "$SNAPSEND" "$SNAPGET"; do
    _n=$(basename "$_eng")
    _ct=$(grep -c -- '-o ConnectTimeout' "$_eng")
    _sa=$(grep -c -- '-o ServerAliveInterval' "$_eng")
    if [ "$_ct" -ge 1 ] && [ "$_sa" -ge 1 ]; then
        ok "D $_n bounds its ssh against a dead peer (ConnectTimeout + ServerAlive)"
    else
        bad "D $_n bounds its ssh against a dead peer (ConnectTimeout + ServerAlive)" \
            "ConnectTimeout=$_ct ServerAlive=$_sa in $_n -- a dead peer would hang the transfer ~130s"
    fi
done


# ---------------------------------------------------------------------------
# E. ssh -n ON EVERY READ, AND ON NONE OF THE FOUR THAT CARRY THE PAYLOAD.
#
# ssh without -n reads its stdin to EOF and hands it to the remote command.
# Every read-only call in the engines was doing that, which is why a
# confirmation prompt printed after engine work could not be answered from a
# pipe: `seed` and `activate` refused "not confirmed" whatever was fed in,
# because the engine had already drained the answer. On a terminal it works,
# so it only ever showed once something was scripted (issue #9, 2026-08-23).
#
# This guards BOTH directions, and the second matters more:
#   * a NEW read-only call without -n reintroduces the defect quietly;
#   * -n added to one of the four payload calls BREAKS THE TRANSFER -- the
#     stream, the throughput probe and the quiesce script all arrive on stdin.
#     A well-meaning sweep is exactly how that would happen, so the four are
#     named here rather than left to judgement.
# ---------------------------------------------------------------------------
# Matches an INVOCATION, not the word: a real call is followed by a flag or by
# the options array. Without that, help text ("ssh -c") and diagnostics ("over
# ssh (exit 255)") are counted as calls -- the first draft of this check
# reported five such lines as defects.
# A PAYLOAD call is one the DATA flows into: something pipes into it. That is a
# property of the line, so it is read off the line.
#
# This was a hardcoded list of line numbers for about an hour, until wiring live
# progress shifted every one of them and the check reported four healthy calls
# as defects. Same brittleness this suite diagnosed in test/localbackup this
# morning -- pinning a property to WHERE it lives instead of WHAT it is --
# committed again, by me, the same day. Line numbers are never the property.
ssh_receives_stdin() {   # <line> -> 0 when something pipes INTO this ssh
    case "${1%%ssh *}" in
        *"|"*) return 0 ;;
        *)     return 1 ;;
    esac
}
for f in "$SNAPSEND" "$SNAPGET" "$REPO/delsnaps.sh" "$REPO/lib-zfs-snap.sh"; do
    [ -r "$f" ] || continue
    name=$(basename "$f")
    missing=""; wrong=""; has_payload=no
    while IFS=: read -r ln rest; do
        [ -n "$ln" ] || continue
        case "$rest" in \#*|" "*\#*) continue ;; esac
        is_payload=no
        ssh_receives_stdin "$rest" && { is_payload=yes; has_payload=yes; }
        case "$rest" in
            *"ssh -n "*) [ "$is_payload" = yes ] && wrong="$wrong $ln" ;;
            *)           [ "$is_payload" = no  ] && missing="$missing $ln" ;;
        esac
    done <<EOF
$(grep -nE '(^|[^a-z_-])ssh (-[a-zA-Z]|"\$)' "$f" | grep -vE '\.ssh|ssh-keygen' | sed 's/:[[:space:]]*/:/')
EOF
    if [ -n "$missing" ]; then
        FAIL=$((FAIL+1)); echo "FAIL E $name: read-only ssh without -n at line(s):$missing"
        echo "     ssh without -n drains the operator's stdin, so any prompt after it is unanswerable from a pipe."
    else
        PASS=$((PASS+1)); echo "PASS E $name: every read-only ssh passes -n"
    fi
    if [ "$has_payload" = yes ] || [ -n "$wrong" ]; then
        if [ -n "$wrong" ]; then
            FAIL=$((FAIL+1)); echo "FAIL E $name: -n added to a PAYLOAD ssh at line(s):$wrong -- this breaks the transfer"
            echo "     those calls receive the send stream / probe data / quiesce script ON STDIN."
        else
            PASS=$((PASS+1)); echo "PASS E $name: the payload-carrying ssh calls still have no -n"
        fi
    fi
done


# ---------------------------------------------------------------------------
# F. LIVE TRANSFER PROGRESS -- the properties, not the plumbing.
#
# Three things must hold, and the middle one is the reason this is tested at
# all rather than eyeballed:
#
#   1. the progress lines zfs send -v -P really emits are recognised;
#   2. they are STRIPPED from the stderr a failure is diagnosed from -- the
#      alerting path takes `tail -n 8` of that stream, and a mail reading
#      "14:21:23 1842248" instead of the reason is worse than no progress;
#   3. real diagnostics SURVIVE the stripping. A filter that ate the error too
#      would pass test 2 and destroy alerting.
#
# The fixture is a verbatim capture from zfs-2.1.11, not a line typed for the
# test -- see feedback_assert_real_tool_output_not_fixtures: today alone, four
# defects survived because an assertion was pinned to a shape the tool had
# stopped emitting.
# ---------------------------------------------------------------------------
pg_tmp="$(mktemp -d)"
trap 'rm -rf "$pg_tmp"' EXIT
printf 'full\thdd/lab9src/deep@automated_hourly_2026-08-23_12-01-01\t8448112\n' >  "$pg_tmp/err"
printf 'size\t8448112\n'                                                       >> "$pg_tmp/err"
printf '14:21:23\t1842248\thdd/lab9src/deep@automated_hourly_2026-08-23_12-01-01\n' >> "$pg_tmp/err"
printf 'warning: cannot send: Invalid argument\n'                              >> "$pg_tmp/err"
printf '14:21:24\t2236400\thdd/lab9src/deep@automated_hourly_2026-08-23_12-01-01\n' >> "$pg_tmp/err"

( set +u; VERBOSE=0; ZFS_PROGRESS_DIR="$pg_tmp/prog"; export ZFS_PROGRESS_DIR
  . "$REPO/lib-zfs-snap.sh" 2>/dev/null
  cp "$pg_tmp/err" "$pg_tmp/stripped"
  progress_strip "$pg_tmp/stripped"
  pid=$(progress_watch "$pg_tmp/err" "hdd/x@s" "tank/dst" peer pull); sleep 3
  progress_done "$pid" "hdd/x@s" "tank/dst" ok
  cp "$(progress_path "tank/dst")" "$pg_tmp/record" 2>/dev/null
) >/dev/null 2>&1

if [ "$(wc -l < "$pg_tmp/stripped")" -eq 1 ] && grep -q 'Invalid argument' "$pg_tmp/stripped"; then
    PASS=$((PASS+1)); echo "PASS F progress lines are stripped from the stderr a failure is diagnosed from"
else
    FAIL=$((FAIL+1)); echo "FAIL F progress lines are stripped from the stderr a failure is diagnosed from"
    echo "     zostalo: $(cat "$pg_tmp/stripped" | tr '\n' '|')"
fi

# L2 (lab pve10 2026-11-25): `zfs send -v` lands its byte count in bursts; the rate was the
# delta between two 2-second ticks, so between bursts a running copy read 0 B/s (and its final
# record 0). The rate is the average since the start. Discriminator: one burst of 6 MB, read at
# ~9 s (at least two ticks after the burst) -- before the fix 0, after it 6 MB / elapsed.
printf 'size\t60000000\n14:21:23\t6000000\thdd/x@s\n' > "$pg_tmp/rerr"
( set +u; VERBOSE=0; ZFS_PROGRESS_DIR="$pg_tmp/rprog"; export ZFS_PROGRESS_DIR
  . "$REPO/lib-zfs-snap.sh" 2>/dev/null
  pid=$(progress_watch "$pg_tmp/rerr" "hdd/x@s" "tank/rdst" local pull); sleep 9
  cp "$(progress_path "tank/rdst")" "$pg_tmp/rrecord" 2>/dev/null
  progress_done "$pid" "hdd/x@s" "tank/rdst" ok
) >/dev/null 2>&1
_rate=$(sed -n 's/.*"rate_bps":\([0-9-]*\).*/\1/p' "$pg_tmp/rrecord" 2>/dev/null)
if [ -n "$_rate" ] && [ "$_rate" -gt 0 ] && [ "$_rate" -le 6000000 ]; then
    PASS=$((PASS+1)); echo "PASS L2 progress rate is the average since the start, not 0 between zfs send's byte bursts (rate_bps=$_rate)"
else
    FAIL=$((FAIL+1)); echo "FAIL L2 progress rate between byte bursts"
    echo "     record: $(cat "$pg_tmp/rrecord" 2>/dev/null)"
fi

# Test-side readers of the in-flight record (the product reads read_inflight_state only).
read_inflight_snap() { case "$(read_inflight_state "$1" "${2:-}")" in ok*|legacy*) read_inflight_state "$1" "${2:-}" | cut -f2 ;; esac; }
read_inflight_guid() { case "$(read_inflight_state "$1" "${2:-}")" in ok*) read_inflight_state "$1" "${2:-}" | cut -f3 ;; esac; }

# L9 (lab pve10 2026-11-25): a failed transfer keeps its hold while a resume token exists; when
# the token then disappears (target destroyed, `zfs receive -A`), the next run recorded its own
# snapshot over the old record and the old hold stayed for good. Discriminator: a record naming
# @old, then a new hold on @new -- @old must be released and the record cleared; a record
# naming the SAME snapshot must not be released.
mkdir -p "$pg_tmp/l9lock"
( set +u; VERBOSE=0; LOCKDIR="$pg_tmp/l9lock"
  . "$REPO/lib-zfs-snap.sh" 2>/dev/null
  zfs() { echo "zfs $*" >> "$pg_tmp/l9calls"; }
  # Legacy records (name only). Round 3 (ruling 3): an equal NAME is not proof of the same
  # snapshot, so a legacy record is released by the legacy rule even when the name matches.
  printf '%s\n' "hdd/src@old" > "$(inflight_snap_file "tank/dst" "hdd/src")"
  release_stale_inflight "tank/dst" "hdd/src" "hdd/src@new" "" ""
  read_inflight_snap "tank/dst" "hdd/src" > "$pg_tmp/l9left"
  printf '%s\n' "hdd/src@new" > "$(inflight_snap_file "tank/dst" "hdd/src")"
  release_stale_inflight "tank/dst" "hdd/src" "hdd/src@new" "" ""
  read_inflight_snap "tank/dst" "hdd/src" > "$pg_tmp/l9same"
) >/dev/null 2>&1
_l9_order=1
for _e in snapget.sh snapsend.sh; do
    grep -B1 '^    acquire_inflight "\$tgt_dataset" "\$src_dataset" "\$snapshot" "\$sent_guid"' "$REPO/$_e" | grep -q 'release_stale_inflight "\$tgt_dataset" "\$src_dataset" "\$snapshot"' || _l9_order=0
done
if [ "$(cat "$pg_tmp/l9calls" 2>/dev/null | tr '\n' '|')" = "zfs release zfssnapall_inflight hdd/src@old|zfs release zfssnapall_inflight hdd/src@new|" ] \
   && [ ! -s "$pg_tmp/l9left" ] && [ ! -s "$pg_tmp/l9same" ] && [ $_l9_order -eq 1 ]; then
    PASS=$((PASS+1)); echo "PASS L9 a hold left by a failed transfer whose resume state is gone is released before the next hold (a legacy record even under the same name)"
else
    FAIL=$((FAIL+1)); echo "FAIL L9 stale in-flight hold"
    echo "     calls: $(cat "$pg_tmp/l9calls" 2>/dev/null | tr '\n' '|') left: $(cat "$pg_tmp/l9left" 2>/dev/null) same: $(cat "$pg_tmp/l9same" 2>/dev/null) order: $_l9_order"
fi

# REV-20261125-B01 F1: the record is the only reference to the stale hold, so it may be dropped
# only when the hold is KNOWN to be gone. Before: `release_snapshot ... || true`, then the record
# was cleared whatever zfs/ssh said. Each case: record @old, new snapshot @new, stubs below.
#   relfail+held     release rc 1, `zfs holds` still lists the tag      -> rc 1, record kept
#   relfail+notag    release rc 1, `zfs holds` reads, no such tag        -> rc 0, record cleared
#   relfail+gone     release rc 1, holds fails, zfs says no such dataset  -> rc 0, cleared
#   relfail+unknown  release rc 1, holds fails, zfs list: permission     -> rc 1, kept
#   ssh255           remote, every ssh rc 255                            -> rc 1, kept
#   sshok            remote, release rc 0                                -> rc 0, cleared
# And both engines fail the member when it returns 1 (`|| return 1`), before the new hold.
f1_case() {   # <name> <REL_RC> <HOLDS> <LIST> <remote: ""|255|0>
    local d="$pg_tmp/f1-$1"; mkdir -p "$d"
    ( set +u; VERBOSE=0; LOCKDIR="$d"
      . "$REPO/lib-zfs-snap.sh" 2>/dev/null
      F1_REL=$2 F1_HOLDS=$3 F1_LIST=$4
      zfs() {
          case "$1" in
              release) return "$F1_REL" ;;
              holds)   case "$F1_HOLDS" in held) printf 'hdd/src@old\tzfssnapall_inflight\tWed Nov 25 18:00 2026\n'; return 0 ;;
                                           notag) printf 'hdd/src@old\tother_tag\tWed Nov 25 18:00 2026\n'; return 0 ;;
                                           *) echo "cannot open 'hdd/src@old': permission denied" >&2; return 1 ;; esac ;;
              # REV-20261128-B01 F2: a legacy record whose name is gone is cleared only when no
              # snapshot of the dataset carries the tag -- the scan reads userrefs (none here).
              list)    case "$*" in *userrefs*) return 0 ;; esac
                       case "$F1_LIST" in gone) echo "cannot open 'hdd/src@old': dataset does not exist" >&2; return 1 ;;
                                          *) echo "cannot open 'hdd/src@old': permission denied" >&2; return 1 ;; esac ;;
          esac
      }
      ssh() { echo "ssh $*" >> "$d/ssh"; return "$F1_SSH"; }
      F1_SSH=${5:-0}
      printf '%s\n' "hdd/src@old" > "$(inflight_snap_file "tank/dst" "hdd/src")"
      if [ -n "$5" ]; then release_stale_inflight "tank/dst" "hdd/src" "hdd/src@new" bkp peer
      else release_stale_inflight "tank/dst" "hdd/src" "hdd/src@new" "" ""; fi
      echo "rc=$?" > "$d/rc"
      read_inflight_snap "tank/dst" "hdd/src" > "$d/left"
    ) >/dev/null 2>&1
    printf '%s %s\n' "$(cat "$d/rc" 2>/dev/null)" "$(cat "$d/left" 2>/dev/null || true)"
}
_f1=""
_f1="$_f1|$(f1_case relfail-held    1 held  x    "")"
_f1="$_f1|$(f1_case relfail-notag   1 notag x    "")"
_f1="$_f1|$(f1_case relfail-gone    1 fail  gone "")"
_f1="$_f1|$(f1_case relfail-unknown 1 fail  perm "")"
_f1="$_f1|$(f1_case ssh255          1 fail  perm 255)"
_f1="$_f1|$(f1_case sshok           0 fail  perm 0)"
_f1_want="|rc=1 hdd/src@old|rc=0 |rc=0 |rc=1 hdd/src@old|rc=1 hdd/src@old|rc=0 "
_f1_wire=1
for _e in snapget.sh snapsend.sh; do
    grep -B1 '^    acquire_inflight "\$tgt_dataset" "\$src_dataset" "\$snapshot" "\$sent_guid"' "$REPO/$_e" | grep -qE 'release_stale_inflight "\$tgt_dataset" "\$src_dataset" "\$snapshot" .* \|\| return 1$' || _f1_wire=0
done
if [ "$_f1" = "$_f1_want" ] && [ $_f1_wire -eq 1 ]; then
    PASS=$((PASS+1)); echo "PASS F1 (REV-20261125-B01) stale hold record dropped only when the hold is known gone; release failure local/ssh keeps it and fails the member"
else
    FAIL=$((FAIL+1)); echo "FAIL F1 (REV-20261125-B01) stale hold release fails open"
    echo "     got:  $_f1"; echo "     want: $_f1_want  wiring: $_f1_wire"
fi

# REV-20261128-B01 (rounds 2 and 3 of #61). The sent snapshot is found by its exact GUID,
# never by the old name a rename may have given to ANOTHER snapshot; the in-flight record (the
# only reference to its hold) is written before the hold and dropped only when the hold is
# proved gone BY ITS GUID; a bookmark member is destroyed only while the other one is verified.
# One STATEFUL zfs stub, driven by files in <dir>:
#   rows       `zfs list name,guid` of hdd/src: "short TAB guid" (rows.fail: rc 1)
#   trows      the same for the target tank/dst (absent: empty list)
#   held       short names carrying the tag (holds.fail: `zfs holds` rc 1)
#   relrc      `zfs release` status, state unchanged when nonzero
#   rename_on_release  "OLD NEW": the first release renames OLD->NEW and fails (a rename
#              between the lookup and the release)
#   holdrc     `zfs hold` status (hold_applies: the hold lands anyway)
#   swap_on_hold  "OLD NEW G": just before the hold lands, OLD is renamed NEW and a new
#              snapshot with GUID G takes the name OLD (the hold then lands on it)
#   bm/<name>  bookmarks of hdd/src: content = GUID; bmlist.rc = state read status (255);
#              bmfail.<name> = making it fails; bmguid = the GUID a new bookmark gets;
#              bmdestroyfail = destroying fails
#   pvesr      the source is pvesr's
# Every call lands in <dir>/calls.
g1_lib() {   # <dir> -- sourced lib with the stub, in the caller's subshell
    VERBOSE=0; LOCKDIR="$1"; G1D="$1"; mkdir -p "$1/bm"; touch "$1/held" "$1/calls"
    . "$REPO/lib-zfs-snap.sh" 2>/dev/null
    is_pvesr_managed() { [ -f "$G1D/pvesr" ]; }
    _g1_guid() { awk -F'\t' -v n="$1" '$1 == n { print $2 }' "$G1D/rows"; }
    zfs() {
        echo "zfs $*" >> "$G1D/calls"
        local last="${!#}" s
        case "$1 $*" in
            "list "*name,guid*)
                case "$last" in
                    tank/dst) [ -f "$G1D/trows" ] && sed 's#^#tank/dst@#' "$G1D/trows"; return 0 ;;
                esac
                [ -f "$G1D/rows.fail" ] && return 1
                sed 's#^#hdd/src@#' "$G1D/rows"; return 0 ;;
            "list "*userrefs*) sed 's#^\(.*\)$#hdd/src@\1\t1#' "$G1D/held"; return 0 ;;
            "list "*bookmark*)
                [ -f "$G1D/bmlist.rc" ] && return "$(cat "$G1D/bmlist.rc")"
                s="${last#*#}"
                [ -f "$G1D/bm/$s" ] && { cat "$G1D/bm/$s"; return 0; }
                echo "cannot open '$last': no such pool or dataset" >&2; return 1 ;;
            "list "*)    return 0 ;;
            "release "*)
                s="${last#*@}"
                if [ -f "$G1D/rename_on_release" ]; then
                    read -r _o _n < "$G1D/rename_on_release"; rm -f "$G1D/rename_on_release"
                    sed -i "s#^${_o}\t#${_n}\t#" "$G1D/rows"; sed -i "s#^${_o}\$#${_n}#" "$G1D/held"
                    return 1
                fi
                _rc=$(cat "$G1D/relrc" 2>/dev/null || echo 0); [ "$_rc" -eq 0 ] || return "$_rc"
                grep -vx "$s" "$G1D/held" > "$G1D/held.t"; mv "$G1D/held.t" "$G1D/held"; return 0 ;;
            "hold "*)
                s="${last#*@}"
                if [ -f "$G1D/swap_on_hold" ]; then
                    read -r _o _n _g < "$G1D/swap_on_hold"; rm -f "$G1D/swap_on_hold"
                    sed -i "s#^${_o}\t#${_n}\t#" "$G1D/rows"; printf '%s\t%s\n' "$_o" "$_g" >> "$G1D/rows"
                fi
                _rc=$(cat "$G1D/holdrc" 2>/dev/null || echo 0)
                if [ "$_rc" -eq 0 ] || [ -f "$G1D/hold_applies" ]; then
                    grep -qx "$s" "$G1D/held" || echo "$s" >> "$G1D/held"
                fi
                return "$_rc" ;;
            "holds "*)
                [ -f "$G1D/holds.fail" ] && return 1
                s="${last#*@}"
                grep -qx "$s" "$G1D/held" && printf '%s\tzfssnapall_inflight\tSat Nov 28 12:00 2026\n' "$last"
                return 0 ;;
            "get "*)
                case "$last" in
                    *#*) [ -f "$G1D/bm/${last#*#}" ] || return 1; cat "$G1D/bm/${last#*#}"; return 0 ;;
                    *@*) _g1_guid "${last#*@}"; return 0 ;;
                esac; return 0 ;;
            "bookmark "*)
                s="${last#*#}"
                [ -f "$G1D/bmfail.$s" ] && return 1
                if [ -f "$G1D/bmguid" ]; then cat "$G1D/bmguid" > "$G1D/bm/$s"
                else _g1_guid "${2#*@}" > "$G1D/bm/$s"; fi
                return 0 ;;
            "destroy "*)
                case "$last" in *#*) [ -f "$G1D/bmdestroyfail" ] && return 1; rm -f "$G1D/bm/${last#*#}" ;; esac
                return 0 ;;
            *) return 0 ;;
        esac
    }
}
GA=9007199254740992; GB=9007199254740993; GX=18446744073709551557
B01T=$( ( set +u; . "$REPO/lib-zfs-snap.sh" 2>/dev/null; bookmark_target_tag tank/dst "" ) )
b01_ok() { PASS=$((PASS+1)); echo "PASS $1"; }
b01_no() { FAIL=$((FAIL+1)); echo "FAIL $1"; shift; for _l in "$@"; do echo "     $_l"; done; }
# A -- exact GUID text: GA and GB are one apart above 2^53 (equal as awk doubles).
d="$pg_tmp/g1a"; mkdir -p "$d"
printf 'a\t%s\nb\t%s\n' "$GA" "$GB" > "$d/rows"
( g1_lib "$d"
  r1=$(snap_name_by_guid hdd/src "$GB"); e1=$?
  r2=$(snap_name_by_guid hdd/src 9007199254740994); e2=$?
  printf 'a\t%s\nb\t%s\n' "$GB" "$GB" > "$d/rows"; r3=$(snap_name_by_guid hdd/src "$GB"); e3=$?
  touch "$d/rows.fail"; r4=$(snap_name_by_guid hdd/src "$GB"); e4=$?
  echo "$r1:$e1 $r2:$e2 $r3:$e3 $r4:$e4" > "$d/out"
) >/dev/null 2>&1
if [ "$(cat "$d/out" 2>/dev/null)" = "b:0 :1 :2 :2" ]; then
    b01_ok "B01r2 snap_name_by_guid: exact text GUID above 2^53, none = 1, two = 2, unreadable = 2"
else
    b01_no "B01r2 snap_name_by_guid exact GUID" "got: $(cat "$d/out" 2>/dev/null) want: b:0 :1 :2 :2"
fi
# B -- reused name: @B now belongs to GX, the held snapshot (GB) is @recv-1. The hold is
# released on @recv-1 and never on @B; the record is cleared.
d="$pg_tmp/g1b"; mkdir -p "$d"
printf 'B\t%s\nrecv-1\t%s\n' "$GX" "$GB" > "$d/rows"; printf 'recv-1\nB\n' > "$d/held"
( g1_lib "$d"
  write_inflight_record tank/dst hdd/src hdd/src@B "$GB"
  release_inflight tank/dst hdd/src; echo "rc=$?" > "$d/rc"
  read_inflight_state tank/dst hdd/src > "$d/left"
) >/dev/null 2>&1
if [ "$(cat "$d/rc")" = "rc=0" ] && [ "$(cat "$d/left")" = none ] && [ "$(cat "$d/held")" = B ] \
   && grep -qx 'zfs release zfssnapall_inflight hdd/src@recv-1' "$d/calls" \
   && ! grep -q 'release .*hdd/src@B$' "$d/calls"; then
    b01_ok "B01r2 a reused name: the hold is released on the snapshot carrying the GUID, never on the name's new owner"
else
    b01_no "B01r2 reused name" "rc: $(cat "$d/rc") left: $(cat "$d/left") held: $(tr '\n' ' ' < "$d/held") calls: $(tr '\n' '|' < "$d/calls")"
fi
# C -- lookup failure, and release denied: rc 1, no release by name, record (with GUID) kept.
d="$pg_tmp/g1c"; mkdir -p "$d"; printf 'B\t%s\n' "$GB" > "$d/rows"
( g1_lib "$d"
  write_inflight_record tank/dst hdd/src hdd/src@B "$GB"; touch "$d/rows.fail"
  release_inflight tank/dst hdd/src; echo "rc=$?" > "$d/rc"
  echo "$(read_inflight_snap tank/dst hdd/src) $(read_inflight_guid tank/dst hdd/src)" > "$d/left"
) >/dev/null 2>&1
d2="$pg_tmp/g1c2"; mkdir -p "$d2"; printf 'recv-1\t%s\n' "$GB" > "$d2/rows"; echo 1 > "$d2/relrc"; echo recv-1 > "$d2/held"
( g1_lib "$d2"
  write_inflight_record tank/dst hdd/src hdd/src@B "$GB"
  release_inflight tank/dst hdd/src; echo "rc=$?" > "$d2/rc"
  echo "$(read_inflight_snap tank/dst hdd/src) $(read_inflight_guid tank/dst hdd/src)" > "$d2/left"
) >/dev/null 2>&1
if [ "$(cat "$d/rc")" = "rc=1" ] && [ "$(cat "$d/left")" = "hdd/src@B $GB" ] && ! grep -q '^zfs release' "$d/calls" \
   && [ "$(cat "$d2/rc")" = "rc=1" ] && [ "$(cat "$d2/left")" = "hdd/src@B $GB" ]; then
    b01_ok "B01r2 GUID lookup unreadable / release denied on the renamed snapshot: rc 1, nothing released by name, record with its GUID kept"
else
    b01_no "B01r2 fail-open cleanup" "lookup: $(cat "$d/rc") $(cat "$d/left") | denied: $(cat "$d2/rc") $(cat "$d2/left")"
fi
# D -- legacy record (name only), name gone, the tag still on another snapshot: kept.
d="$pg_tmp/g1d"; mkdir -p "$d"
( g1_lib "$d"
  zfs() {
      echo "zfs $*" >> "$G1D/calls"
      case "$*" in
          release*) return 1 ;;
          "holds -H hdd/src@old") echo "cannot open 'hdd/src@old': dataset does not exist" >&2; return 1 ;;
          *userrefs*) printf 'hdd/src@recv-9\t1\n' ;;
          "holds -H 'hdd/src@recv-9' "|"holds -H hdd/src@recv-9") printf 'hdd/src@recv-9\tzfssnapall_inflight\tx\n' ;;
          "list -H -o name -- hdd/src@old") echo "cannot open 'hdd/src@old': dataset does not exist" >&2; return 1 ;;
      esac
  }
  printf '%s\n' hdd/src@old > "$(inflight_snap_file tank/dst hdd/src)"
  release_stale_inflight tank/dst hdd/src hdd/src@new "" "" "$GB"; echo "rc=$?" > "$d/rc"
  read_inflight_snap tank/dst hdd/src > "$d/left"
) >/dev/null 2>&1
if [ "$(cat "$d/rc")" = "rc=1" ] && [ "$(cat "$d/left")" = "hdd/src@old" ]; then
    b01_ok "B01r2 a legacy record whose name is gone is kept while another snapshot still carries the tag"
else
    b01_no "B01r2 legacy record, renamed held snapshot" "rc: $(cat "$d/rc") left: $(cat "$d/left") calls: $(tr '\n' '|' < "$d/calls")"
fi
# E -- bookmark, final member exists with another GUID: the spare is made from @recv-1 (GB)
# first, the old final destroyed only then, the final made, the spare destroyed. F -- no
# snapshot carries the GUID -> nothing made or destroyed, rc 1. G -- the new bookmark reports
# another GUID -> the old final untouched, rc 1.
bm_case() {   # <dir> <rows> [bmguid] -> "rc=<n>" and the zfs bookmark/destroy calls
    local d="$1"; mkdir -p "$d/bm"; printf "$2" > "$d/rows"; [ -n "${3:-}" ] && echo "$3" > "$d/bmguid"
    echo "$GA" > "$d/bm/tgt-$B01T"
    ( g1_lib "$d"
      record_send_bookmark hdd/src B tank/dst "" "" "" "$GB"; echo "rc=$?" > "$d/rc"
    ) >/dev/null 2>&1
    printf '%s %s %s\n' "$(cat "$d/rc")" "$(grep -E '^zfs (bookmark|destroy)' "$d/calls" | sed 's/tgt-[0-9a-f]*/T/g' | tr '\n' '|')" "$(cat "$d/bm/tgt-$B01T" 2>/dev/null)"
}
_e=$(bm_case "$pg_tmp/g1e" "B\t$GX\nrecv-1\t$GB\n")
_f=$(bm_case "$pg_tmp/g1f" "B\t$GX\n")
_g=$(bm_case "$pg_tmp/g1g" "B\t$GX\nrecv-1\t$GB\n" "$GX")
_ew="rc=0 zfs bookmark hdd/src@recv-1 hdd/src#T-new|zfs destroy hdd/src#T|zfs bookmark hdd/src@recv-1 hdd/src#T|zfs destroy hdd/src#T-new| $GB"
_fw="rc=1  $GA"
_gw="rc=1 zfs bookmark hdd/src@recv-1 hdd/src#T-new| $GA"
if [ "$_e" = "$_ew" ] && [ "$_f" = "$_fw" ] && [ "$_g" = "$_gw" ]; then
    b01_ok "B01r2 send bookmark: by exact GUID, old one destroyed only after the new one carries it; no GUID or a wrong GUID keeps the old one"
else
    b01_no "B01r2 send bookmark" "E got: $_e" "  want: $_ew" "F got: $_f" "  want: $_fw" "G got: $_g" "  want: $_gw"
fi
# I -- after a RESUMED transfer the record's GUID is bookmarked before the hold goes, but only
# when the target carries that GUID (the stream landed). Both engines call it, and the resume
# branch's release_inflight follows only when the anchor is made or `unanchored` allows it.
ri_case() {   # <dir> <target rows>
    local d="$1"; mkdir -p "$d"; printf "recv-1\t$GB\n" > "$d/rows"; printf "$2" > "$d/trows"
    ( g1_lib "$d"
      write_inflight_record tank/dst hdd/src hdd/src@B "$GB"
      bookmark_resumed hdd/src tank/dst "" "" "" ""; echo "rc=$?" > "$d/rc"
    ) >/dev/null 2>&1
    printf '%s %s\n' "$(cat "$d/rc")" "$(grep -cE '^zfs bookmark' "$d/calls")"
}
_ri1=$(ri_case "$pg_tmp/g1i1" "B\t$GB\n"); _ri2=$(ri_case "$pg_tmp/g1i2" "B\t$GX\n")
_riw=1
for _e2 in snapget.sh snapsend.sh; do
    grep -A4 '^ *if ! bookmark_resumed "\$src_dataset" "\$tgt_dataset"' "$REPO/$_e2" \
        | grep -A2 'unanchored "\$tgt_dataset" "\$src_dataset" .* || return 1' \
        | grep -q 'release_inflight "\$tgt_dataset" "\$src_dataset" .* || return 1' || _riw=0
done
if [ "$_ri1" = "rc=0 1" ] && [ "$_ri2" = "rc=1 0" ] && [ $_riw -eq 1 ]; then
    b01_ok "B01r2 a resumed transfer bookmarks the recorded GUID before its hold goes, only when the target carries it"
else
    b01_no "B01r2 bookmark after a resume" "landed: $_ri1 (want rc=0 1)  absent: $_ri2 (want rc=1 0)  wiring: $_riw"
fi
# H -- wiring, both engines: no cleanup by name; no release_inflight whose status is dropped;
# the success path releases only after record_send_bookmark; acquisition through acquire_inflight.
_hw=1
for _e2 in snapget.sh snapsend.sh; do
    grep -qE '^[^#]*(release_snapshot|clear_inflight_snap|hold_snapshot|record_inflight_snap) ' "$REPO/$_e2" && _hw=0
    [ "$(grep -E '^ *release_inflight "' "$REPO/$_e2" | grep -cv '||')" -eq 0 ] || _hw=0
    _b=$(grep -n 'record_send_bookmark "\$src_dataset" "\$latest_snap"' "$REPO/$_e2" | tail -1 | cut -d: -f1)
    _r=$(grep -n 'release_inflight "\$tgt_dataset" "\$src_dataset"' "$REPO/$_e2" | tail -1 | cut -d: -f1)
    [ -n "$_b" ] && [ -n "$_r" ] && [ "$_r" -gt "$_b" ] || _hw=0
    grep -q 'acquire_inflight "\$tgt_dataset" "\$src_dataset" "\$snapshot" "\$sent_guid"' "$REPO/$_e2" || _hw=0
done
if [ $_hw -eq 1 ]; then
    b01_ok "B01r2 both engines: cleanup only through release_inflight (status never dropped), hold released after the bookmark, acquisition by acquire_inflight"
else
    b01_no "B01r2 engine wiring of the hold lifecycle"
fi

# ---- REV-20261128-B01 round 3 (accepted W6 design, 2026-11-28) ----
# R1/R2 -- rename between the lookup and the release (design 4): the outcome is read by GUID.
r12_case() {   # <dir> <relrc> -> "rc=<n> <state> <held>"
    local d="$1"; mkdir -p "$d"; printf 'B\t%s\n' "$GB" > "$d/rows"; echo B > "$d/held"
    echo "B recv-9" > "$d/rename_on_release"; [ "$2" = 0 ] || { echo "$2" > "$d/relrc"; }
    ( g1_lib "$d"
      write_inflight_record tank/dst hdd/src hdd/src@B "$GB"
      [ "$2" = 0 ] || echo "$2" > "$d/relrc"
      release_inflight tank/dst hdd/src; echo "rc=$?" > "$d/rc"
      read_inflight_state tank/dst hdd/src | cut -f1 > "$d/st"
    ) >/dev/null 2>&1
    printf '%s %s %s\n' "$(cat "$d/rc")" "$(cat "$d/st")" "$(tr '\n' ',' < "$d/held")"
}
_r1=$(r12_case "$pg_tmp/r3r1" 0); _r2=$(r12_case "$pg_tmp/r3r2" 1)
if [ "$_r1" = "rc=0 none " ] && [ "$_r2" = "rc=1 ok recv-9," ]; then
    b01_ok "B01r3 renamed between lookup and release: released by GUID on the retry; a release that keeps failing keeps the record"
else
    b01_no "B01r3 rename between lookup and release" "R1 got: $_r1 (want rc=0 none )" "R2 got: $_r2 (want rc=1 ok recv-9,)"
fi
# R3 -- the record cannot be written: no hold is placed, the member fails (design 2).
d="$pg_tmp/r3r3"; mkdir -p "$d"; printf 'B\t%s\n' "$GB" > "$d/rows"; touch "$d/nodir"
( g1_lib "$d"; LOCKDIR="$d/nodir/x"
  acquire_inflight tank/dst hdd/src hdd/src@B "$GB"; echo "rc=$?" > "$d/rc"
) >/dev/null 2>&1
if [ "$(cat "$d/rc")" = "rc=1" ] && ! grep -q '^zfs hold ' "$d/calls"; then
    b01_ok "B01r3 the in-flight record cannot be written: no hold, member fails"
else
    b01_no "B01r3 record before hold" "rc: $(cat "$d/rc") calls: $(tr '\n' '|' < "$d/calls")"
fi
# R4 -- hold refused and proved absent -> best-effort (rc 0, no record); refused but applied
# (ssh 255 after the remote placed it) -> rc 0, record KEPT (ruling 1).
r4_case() {   # <dir> <holdrc> [applies]
    local d="$1"; mkdir -p "$d"; printf 'B\t%s\n' "$GB" > "$d/rows"; echo "$2" > "$d/holdrc"; [ -n "${3:-}" ] && touch "$d/hold_applies"
    ( g1_lib "$d"
      acquire_inflight tank/dst hdd/src hdd/src@B "$GB"; echo "rc=$?" > "$d/rc"
      read_inflight_state tank/dst hdd/src | cut -f1 > "$d/st"
    ) >/dev/null 2>&1
    printf '%s %s %s\n' "$(cat "$d/rc")" "$(cat "$d/st")" "$(tr '\n' ',' < "$d/held")"
}
_r4=$(r4_case "$pg_tmp/r3r4" 1); _r4b=$(r4_case "$pg_tmp/r3r4b" 255 y)
if [ "$_r4" = "rc=0 none " ] && [ "$_r4b" = "rc=0 ok B," ]; then
    b01_ok "B01r3 a refused hold is resolved by GUID: absent -> no record; applied despite the error -> record kept"
else
    b01_no "B01r3 refused hold" "absent: $_r4 (want rc=0 none )" "applied: $_r4b (want rc=0 ok B,)"
fi
# R5 -- the held name carries another GUID by then: that hold released, record gone, rc 1.
d="$pg_tmp/r3r5"; mkdir -p "$d"; printf 'B\t%s\n' "$GX" > "$d/rows"
( g1_lib "$d"
  acquire_inflight tank/dst hdd/src hdd/src@B "$GB"; echo "rc=$?" > "$d/rc"
  read_inflight_state tank/dst hdd/src | cut -f1 > "$d/st"
) >/dev/null 2>&1
if [ "$(cat "$d/rc")" = "rc=1" ] && [ "$(cat "$d/st")" = none ] && [ ! -s "$d/held" ]; then
    b01_ok "B01r3 identity around the hold: a held name that no longer carries the GUID is released and the member fails"
else
    b01_no "B01r3 identity around the hold" "rc: $(cat "$d/rc") st: $(cat "$d/st") held: $(tr '\n' ',' < "$d/held")"
fi
# ---- REV-20261128-B01 round 4: the name changes owner between the lookup and the hold ----
# The Reviewer's counterexample: G at B is chosen, G is renamed to B2 and H takes the name B,
# the hold lands on H. The record must stay PENDING, the member fail, H's hold untouched --
# on the attempt AND on every re-entry (stale check, release) -- and nothing is released.
r4n_case() {   # <dir> <holdrc> [relrc]: hold lands on H; then a later run re-enters
    local d="$1"; mkdir -p "$d"; printf 'B\t%s\n' "$GB" > "$d/rows"
    echo "B B2 $GX" > "$d/swap_on_hold"; echo "$2" > "$d/holdrc"; touch "$d/hold_applies"
    [ -n "${3:-}" ] && echo "$3" > "$d/relrc"
    ( g1_lib "$d"
      acquire_inflight tank/dst hdd/src hdd/src@B "$GB"; echo "a=$?" > "$d/rc"
      read_inflight_state tank/dst hdd/src | cut -f1 > "$d/st1"
      release_stale_inflight tank/dst hdd/src hdd/src@C "" "" "$GA"; echo "s=$?" >> "$d/rc"
      release_inflight tank/dst hdd/src; echo "r=$?" >> "$d/rc"
      read_inflight_state tank/dst hdd/src | cut -f1 > "$d/st2"
    ) >/dev/null 2>&1
    printf '%s %s %s %s rel=%s\n' "$(tr '\n' ' ' < "$d/rc")" "$(cat "$d/st1")" "$(cat "$d/st2")" \
        "$(tr '\n' ',' < "$d/held")" "$(grep -c '^zfs release ' "$d/calls")"
}
_n1=$(r4n_case "$pg_tmp/r4n1" 255)
_n1w="a=1 s=1 r=1  pending pending B, rel=0"
if [ "$_n1" = "$_n1w" ]; then
    b01_ok "B01r4 reused name + hold applied then ssh 255: pending kept, member fails, the other snapshot's hold untouched on re-entry"
else
    b01_no "B01r4 reused name + ssh 255" "got:  $_n1" "want: $_n1w"
fi
_n2=$(r4n_case "$pg_tmp/r4n2" 0 1)
_n2w="a=1 s=1 r=1  pending pending B, rel=0"
if [ "$_n2" = "$_n2w" ]; then
    b01_ok "B01r4 successful wrong-name hold, cleanup would fail, then retry: pending kept, no automatic release, member fails"
else
    b01_no "B01r4 wrong-name hold + retry" "got:  $_n2" "want: $_n2w"
fi
# The name already carries the shared tag (another job's hold): not recorded as ours.
d="$pg_tmp/r4n3"; mkdir -p "$d"; printf 'B\t%s\n' "$GB" > "$d/rows"; echo B > "$d/held"
( g1_lib "$d"
  acquire_inflight tank/dst hdd/src hdd/src@B "$GB"; echo "rc=$?" > "$d/rc"
  read_inflight_state tank/dst hdd/src | cut -f1 > "$d/st"
) >/dev/null 2>&1
if [ "$(cat "$d/rc")" = "rc=0" ] && [ "$(cat "$d/st")" = none ] && ! grep -q '^zfs hold ' "$d/calls"; then
    b01_ok "B01r4 a name already held under the shared tag is not recorded as this run's hold"
else
    b01_no "B01r4 already held by another job" "rc: $(cat "$d/rc") st: $(cat "$d/st") calls: $(tr '\n' '|' < "$d/calls")"
fi
# The pending record survives its own reader: line 3 "pending" only; anything else is bad.
d="$pg_tmp/r4n4"; mkdir -p "$d"
( g1_lib "$d"
  write_inflight_record tank/dst hdd/src hdd/src@B "$GB" pending; echo "w=$?" > "$d/rc"
  read_inflight_state tank/dst hdd/src > "$d/st"
  printf 'hdd/src@B\nguid %s\npending\nx\n' "$GB" > "$(inflight_snap_file tank/dst hdd/src)"
  read_inflight_state tank/dst hdd/src >> "$d/st"
  printf 'hdd/src@B\n\npending\n' > "$(inflight_snap_file tank/dst hdd/src)"
  read_inflight_state tank/dst hdd/src >> "$d/st"
) >/dev/null 2>&1
if [ "$(cat "$d/rc")" = "w=0" ] && [ "$(tr '\n' '|' < "$d/st")" = "$(printf 'pending\thdd/src@B\t%s|bad|bad|' "$GB")" ]; then
    b01_ok "B01r4 the pending record is written, read back, and only its exact form is accepted"
else
    b01_no "B01r4 pending record form" "rc: $(cat "$d/rc") st: $(tr '\n' '|' < "$d/st")"
fi

# R6 -- malformed record: read as bad, kept, release and the stale check fail (design 3).
d="$pg_tmp/r3r6"; mkdir -p "$d"; printf 'B\t%s\n' "$GB" > "$d/rows"
( g1_lib "$d"
  printf 'hdd/src@B\nguid 12x\n' > "$(inflight_snap_file tank/dst hdd/src)"
  s1=$(read_inflight_state tank/dst hdd/src)
  release_inflight tank/dst hdd/src; e1=$?
  release_stale_inflight tank/dst hdd/src hdd/src@C "" "" "$GA"; e2=$?
  [ -s "$(inflight_snap_file tank/dst hdd/src)" ] && k=kept || k=gone
  echo "$s1 $e1 $e2 $k" > "$d/out"
) >/dev/null 2>&1
if [ "$(cat "$d/out")" = "bad 1 1 kept" ]; then
    b01_ok "B01r3 a malformed in-flight record is 'bad': kept, release and the stale check fail"
else
    b01_no "B01r3 malformed record" "got: $(cat "$d/out") want: bad 1 1 kept"
fi
# R7 -- stale record identity (design 6, ruling 3): (a) record GUID, new GUID unknown -> rc 1,
# nothing released; (b) same GUID -> rc 0, nothing released; (c) a legacy record under the SAME
# name is still released by the legacy rule.
d="$pg_tmp/r3r7"; mkdir -p "$d"; printf 'B\t%s\n' "$GB" > "$d/rows"; echo B > "$d/held"
( g1_lib "$d"
  write_inflight_record tank/dst hdd/src hdd/src@B "$GB"
  release_stale_inflight tank/dst hdd/src hdd/src@B "" "" ""; a=$?
  release_stale_inflight tank/dst hdd/src hdd/src@B "" "" "$GB"; b=$?
  n_ab=$(grep -c '^zfs release' "$d/calls")
  printf '%s\n' hdd/src@B > "$(inflight_snap_file tank/dst hdd/src)"
  release_stale_inflight tank/dst hdd/src hdd/src@B "" "" "$GB"; c=$?
  echo "$a $b $n_ab $c $(read_inflight_state tank/dst hdd/src) $(grep -c '^zfs release zfssnapall_inflight hdd/src@B$' "$d/calls")" > "$d/out"
) >/dev/null 2>&1
if [ "$(cat "$d/out")" = "1 0 0 0 none 1" ]; then
    b01_ok "B01r3 stale record: unknown new GUID fails, the same GUID is kept, a legacy record is released even under the same name"
else
    b01_no "B01r3 stale record identity" "got: $(cat "$d/out") want: 1 0 0 0 none 1"
fi
# R8 -- only the spare is verified and making the final fails: the spare survives (design 8).
d="$pg_tmp/r3r8"; mkdir -p "$d/bm"; printf 'B\t%s\n' "$GB" > "$d/rows"
echo "$GA" > "$d/bm/tgt-$B01T-new"; touch "$d/bmfail.tgt-$B01T"
( g1_lib "$d"; record_send_bookmark hdd/src B tank/dst "" "" "" "$GB"; echo "rc=$?" > "$d/rc" ) >/dev/null 2>&1
if [ "$(cat "$d/rc")" = "rc=1" ] && [ "$(cat "$d/bm/tgt-$B01T-new" 2>/dev/null)" = "$GA" ] && ! grep -q '^zfs destroy' "$d/calls"; then
    b01_ok "B01r3 only the spare bookmark is verified and the final cannot be made: the spare survives with its GUID"
else
    b01_no "B01r3 sole verified spare" "rc: $(cat "$d/rc") spare: $(cat "$d/bm/tgt-$B01T-new" 2>/dev/null) calls: $(tr '\n' '|' < "$d/calls")"
fi
# R9/R10 -- bookmark state unreadable (ssh 255) or the GUID lookup fails: nothing destroyed.
d="$pg_tmp/r3r9"; mkdir -p "$d/bm"; printf 'B\t%s\n' "$GB" > "$d/rows"; echo 255 > "$d/bmlist.rc"; echo "$GA" > "$d/bm/tgt-$B01T"
( g1_lib "$d"; record_send_bookmark hdd/src B tank/dst "" "" "" "$GB"; echo "rc=$?" > "$d/rc" ) >/dev/null 2>&1
d2="$pg_tmp/r3r10"; mkdir -p "$d2/bm"; printf 'B\t%s\n' "$GB" > "$d2/rows"; touch "$d2/rows.fail"; echo "$GA" > "$d2/bm/tgt-$B01T"
( g1_lib "$d2"; record_send_bookmark hdd/src B tank/dst "" "" "" "$GB"; echo "rc=$?" > "$d2/rc" ) >/dev/null 2>&1
if [ "$(cat "$d/rc")" = "rc=1" ] && ! grep -qE '^zfs (destroy|bookmark)' "$d/calls" \
   && [ "$(cat "$d2/rc")" = "rc=1" ] && ! grep -qE '^zfs (destroy|bookmark)' "$d2/calls"; then
    b01_ok "B01r3 bookmark state unreadable (255) or GUID lookup failed: rc 1, nothing destroyed or made"
else
    b01_no "B01r3 unknown is not absent" "255: $(cat "$d/rc") $(tr '\n' '|' < "$d/calls")" "lookup: $(cat "$d2/rc") $(tr '\n' '|' < "$d2/calls")"
fi
# R11 -- unanchored (design 9): a record -> fail; no record on a pvesr source -> fail; else rc 0.
d="$pg_tmp/r3r11"; mkdir -p "$d"; printf 'B\t%s\n' "$GB" > "$d/rows"
( g1_lib "$d"
  write_inflight_record tank/dst hdd/src hdd/src@B "$GB"; unanchored tank/dst hdd/src; a=$?
  clear_inflight_snap tank/dst hdd/src; touch "$d/pvesr"; unanchored tank/dst hdd/src; b=$?
  rm -f "$d/pvesr"; unanchored tank/dst hdd/src; c=$?
  echo "$a $b $c" > "$d/out"
) >/dev/null 2>&1
if [ "$(cat "$d/out")" = "1 1 0" ]; then
    b01_ok "B01r3 unanchored: a held point or a pvesr source fails the member; nothing held elsewhere is a warning"
else
    b01_no "B01r3 unanchored" "got: $(cat "$d/out") want: 1 1 0"
fi
# R12 -- the next run anchors an earlier run's point before releasing it (design 9).
r12a_case() {   # <dir> <target rows> [fail] -> "rc=<n> <bookmark calls> <final guid>"
    local d="$1"; mkdir -p "$d/bm"; printf 'B\t%s\n' "$GB" > "$d/rows"; printf "$2" > "$d/trows"
    [ -n "${3:-}" ] && touch "$d/bmfail.tgt-$B01T" "$d/bmfail.tgt-$B01T-new"
    ( g1_lib "$d"
      write_inflight_record tank/dst hdd/src hdd/src@B "$GB"
      anchor_stale_inflight hdd/src tank/dst "" "" "" ""; echo "rc=$?" > "$d/rc"
    ) >/dev/null 2>&1
    printf '%s %s %s\n' "$(cat "$d/rc")" "$(grep -c '^zfs bookmark' "$d/calls")" "$(cat "$d/bm/tgt-$B01T" 2>/dev/null)"
}
_r12a=$(r12a_case "$pg_tmp/r3r12a" "B\t$GB\n"); _r12b=$(r12a_case "$pg_tmp/r3r12b" "B\t$GB\n" fail)
_r12c=$(r12a_case "$pg_tmp/r3r12c" "C\t$GX\n")
if [ "$_r12a" = "rc=0 1 $GB" ] && [ "$_r12b" = "rc=1 1 " ] && [ "$_r12c" = "rc=0 0 " ]; then
    b01_ok "B01r3 an earlier run's point is anchored before its hold goes; no anchor -> hold kept; target moved on -> nothing to anchor"
else
    b01_no "B01r3 anchor before the stale release" "a: $_r12a (want rc=0 1 $GB)" "b: $_r12b (want rc=1 1 )" "c: $_r12c (want rc=0 0 )"
fi
# R13 -- wiring, both engines (design 2, 6, 7, 9).
_r13=1
for _e2 in snapget.sh snapsend.sh; do
    grep -B2 '^    acquire_inflight "\$tgt_dataset" "\$src_dataset" "\$snapshot" "\$sent_guid" .* || return 1$' "$REPO/$_e2" > "$pg_tmp/r13w"
    grep -qE '^    anchor_stale_inflight "\$src_dataset" "\$tgt_dataset" .* \|\| return 1$' "$pg_tmp/r13w" || _r13=0
    grep -qE '^    release_stale_inflight "\$tgt_dataset" "\$src_dataset" "\$snapshot" .* \|\| return 1$' "$pg_tmp/r13w" || _r13=0
    [ "$(grep -c '^[^#]*unanchored "\$tgt_dataset" "\$src_dataset"' "$REPO/$_e2")" -ge 2 ] || _r13=0
done
if [ $_r13 -eq 1 ]; then
    b01_ok "B01r3 both engines: anchor, stale release and acquisition in order, each failing the member; unanchored on the resume and success paths"
else
    b01_no "B01r3 engine wiring (round 3)"
fi

# #4/#16 (kancelaria 2026-11-25): "dopisane 0B" for a 43-minute passive replica copy -- the
# engines never recorded what a run carried. progress_done adds each transfer's bytes from
# zfs send -v -P (a finished stream is at least its "size"; a failed one counts its last
# progress line), and emit_stats writes "bytes" and the cron job's name. Discriminators: a
# fast full stream with no progress line (31524592 B, the shape measured on pve10), a failed
# stream (last progress 5000000), the record fields, and no "bytes" when nothing was measured.
printf 'full\thdd/x@1\t31524592\nsize\t31524592\n' > "$pg_tmp/b4ok"
printf 'size\t60000000\n14:21:23\t5000000\thdd/x@2\n' > "$pg_tmp/b4fail"
( set +u; VERBOSE=0; ZFS_PROGRESS_DIR="$pg_tmp/b4prog"; STATS_LOG="$pg_tmp/b4stats"; PAIR_LABEL=rel1
  . "$REPO/lib-zfs-snap.sh" 2>/dev/null
  STATS_BYTES=""
  progress_done "" "hdd/x@1" "tank/b4" ok "$pg_tmp/b4ok"
  progress_done "" "hdd/x@2" "tank/b4" failed "$pg_tmp/b4fail"
  ZFS_JOB_LABEL="pve10 daily backup (x)" emit_stats "hdd/x" "tank/b4" success 7 no "$STATS_BYTES"
  STATS_BYTES=""
  emit_stats "hdd/y" "tank/b4y" success 1 no "$STATS_BYTES"
) >/dev/null 2>&1
_b4a=$(sed -n 1p "$pg_tmp/b4stats" 2>/dev/null); _b4b=$(sed -n 2p "$pg_tmp/b4stats" 2>/dev/null)
if printf '%s' "$_b4a" | grep -q '"resumed":false,"bytes":36524592,"job":"pve10 daily backup (x)"}$' \
   && [ -n "$_b4b" ] && ! printf '%s' "$_b4b" | grep -q '"bytes"\|"job"' \
   && printf '%s' "$_b4a" | python3 -c 'import json,sys; json.loads(sys.stdin.read())' 2>/dev/null; then
    PASS=$((PASS+1)); echo "PASS #4 a run's transferred bytes and its cron job are in the stats record; nothing measured -> no bytes field"
else
    FAIL=$((FAIL+1)); echo "FAIL #4 bytes per run in the stats record"
    echo "     measured: $_b4a | unmeasured: $_b4b"
fi
# Every transfer in both engines hands its stderr file to progress_done, and both engines
# pass STATS_BYTES to their success/failed record.
_b4w=1
for _e in snapsend.sh snapget.sh; do
    [ "$(grep -c 'progress_done "\$_pg_pid" "\$_pg_snap" "\$_pg_tgt" .* "\$_pg_err"$' "$REPO/$_e")" -eq "$(grep -c 'progress_done "\$_pg_pid"' "$REPO/$_e")" ] || _b4w=0
    [ "$(grep -c 'emit_stats "\$dataset" .* "\$STATS_RESUMED" "\$STATS_BYTES"$' "$REPO/$_e")" -eq 2 ] || _b4w=0
done
if [ $_b4w -eq 1 ]; then
    PASS=$((PASS+1)); echo "PASS #4 both engines measure every transfer and record it"
else
    FAIL=$((FAIL+1)); echo "FAIL #4 an engine transfer or record without bytes"
fi

# ZFS's two-line diagnostic (OpenZFS 2.1.11 libzfs_sendrecv.c dump_filesystem:
# "WARNING: could not send %s@%s:\nincremental source (%s@%s) does not exist\n"). The
# second line starts with "incremental" and was stripped as progress -- pve1's log of
# 2026-11-14 kept "could not send ...:" with nothing after it. Negative control: before
# the fix only the first line survives.
printf 'WARNING: could not send hdd/data/vm-102-disk-0@automated_hourly_2026-11-14_19-44-01:\n' > "$pg_tmp/w2"
printf 'incremental source (hdd/data/vm-102-disk-0@automated_hourly_2026-11-14_18-44-01) does not exist\n' >> "$pg_tmp/w2"
printf 'incremental\thdd/a@x\thdd/a@y\t123\n' >> "$pg_tmp/w2"
( set +u; VERBOSE=0; . "$REPO/lib-zfs-snap.sh" 2>/dev/null; progress_strip "$pg_tmp/w2" ) >/dev/null 2>&1
if [ "$(wc -l < "$pg_tmp/w2")" -eq 2 ] && grep -q '^incremental source (.*) does not exist$' "$pg_tmp/w2"; then
    PASS=$((PASS+1)); echo "PASS F ZFS's 'incremental source ... does not exist' line survives; the tab-separated progress line does not"
else
    FAIL=$((FAIL+1)); echo "FAIL F ZFS's two-line 'could not send' diagnostic"
    echo "     zostalo: $(tr '\n' '|' < "$pg_tmp/w2")"
fi
# pvesr_recv_running: pvesr's receive is `zfs recv -F -x encryption -- <dataset>`.
pv_out=$( ( set +u; VERBOSE=0; . "$REPO/lib-zfs-snap.sh" 2>/dev/null
    ps() { printf '%s\n' "$PS_OUT"; [ -z "${PS_FAIL:-}" ]; }
    PS_OUT='/usr/sbin/zfs recv -F -x encryption -- hdd/data/vm-102-disk-0'; pvesr_recv_running hdd/data/vm-102-disk-0; printf '%s ' $?
    PS_OUT='zfs recv -F -x encryption -- hdd/data/vm-102-disk-1'; pvesr_recv_running hdd/data/vm-102-disk-0; printf '%s ' $?
    PS_OUT='zfs send -I hdd/data/vm-102-disk-0@a hdd/data/vm-102-disk-0'; pvesr_recv_running hdd/data/vm-102-disk-0; printf '%s ' $?
    PS_OUT='zfs recv -s -F hdd/data'; pvesr_recv_running hdd/data/vm-102-disk-0; printf '%s ' $?
    PS_OUT='zfs recv -F hdd/data/vm-102-disk-0'; pvesr_recv_running hdd/data; printf '%s ' $?
    PS_OUT='zfs recv -F -d hdd'; pvesr_recv_running hdd/data/vm-102-disk-0; printf '%s ' $?
    PS_FAIL=1; pvesr_recv_running hdd/data/vm-102-disk-0; printf '%s' $? ) 2>/dev/null )
if [ "$pv_out" = "0 1 1 0 1 1 2" ]; then
    PASS=$((PASS+1)); echo "PASS F pvesr_recv_running: into the dataset or a parent 0; another, a send, a child 1; ps refused 2"
else
    FAIL=$((FAIL+1)); echo "FAIL F pvesr_recv_running" ; echo "     got: '$pv_out' (want '0 1 1 0 1 1 2' -- the 6th: a recv -d names only a parent)"
fi
# REV-20261115-198 F1: the real pvesr_retry_wait under a receive that never ends.
# PVESR_WAIT_MAX=30 (0 and 007 as well); every step must end the wait at exactly 30 s slept -- "0"/"00"/
# "000" fall back to 10, "08"/"09" are decimal and the last nap is cut at the bound.
# A probe that cannot look (rc 2) waits PVESR_RETRY_DELAY once (default 60; "08" = 8).
# Negative control (9ee2c264): "00" spins (SPIN), "08"/"09" die in $(( )) (empty).
pw_case() {   # <step> [probe rc] [retry delay] [max, default 30] -> seconds slept, or SPIN
    ( set +u; VERBOSE=0; . "$REPO/lib-zfs-snap.sh" 2>/dev/null
      n=0; slept=0
      pvesr_recv_running() { n=$((n+1)); [ "$n" -lt 1000 ] || { printf 'SPIN'; exit 0; }; return "$PW_RC"; }
      sleep() { slept=$((slept + $1)); }
      log() { :; }
      PVESR_WAIT_MAX="${4:-30}"; PVESR_WAIT_STEP="$1"; PW_RC="${2:-0}"; PVESR_RETRY_DELAY="${3:-}"
      pvesr_retry_wait hdd/data/vm-102-disk-0
      printf '%s' "$slept" ) 2>/dev/null
}
pw_out="$(pw_case 0) $(pw_case 00) $(pw_case 000) $(pw_case 08) $(pw_case 09) $(pw_case 10) $(pw_case 10 2) $(pw_case 10 2 08) $(pw_case 10 0 '' 0) $(pw_case 10 0 '' 007)"
if [ "$pw_out" = "30 30 30 30 30 30 60 8 0 7" ]; then
    PASS=$((PASS+1)); echo "PASS F pvesr_retry_wait: every step (0 00 000 08 09 10) ends at the 30 s bound; a blind probe waits the decimal delay once"
else
    FAIL=$((FAIL+1)); echo "FAIL F pvesr_retry_wait bound (REV-20261115-198 F1)"; echo "     got: '$pw_out' (want '30 30 30 30 30 30 60 8 0 7')"
fi
# pvesr_secs: anything but 0..86400 in decimal digits is the default (9 here).
ps_out=$( ( set +u; VERBOSE=0; . "$REPO/lib-zfs-snap.sh" 2>/dev/null
    for v in abc -1 +5 1e3 100000 86400 86401 007 0 ''; do printf '%s ' "$(pvesr_secs "$v" 9)"; done ) 2>/dev/null )
if [ "$ps_out" = "9 9 9 9 9 86400 9 7 0 9 " ]; then
    PASS=$((PASS+1)); echo "PASS F pvesr_secs: decimal 0..86400 kept (007 = 7); abc -1 +5 1e3 100000 86401 and empty give the default"
else
    FAIL=$((FAIL+1)); echo "FAIL F pvesr_secs"; echo "     got: '$ps_out' (want '9 9 9 9 9 86400 9 7 0 9 ')"
fi

if grep -q 'Invalid argument' "$pg_tmp/stripped"; then
    PASS=$((PASS+1)); echo "PASS F the real diagnostic SURVIVES the stripping"
else
    FAIL=$((FAIL+1)); echo "FAIL F the real diagnostic SURVIVES the stripping -- alerting would lose the reason"
fi

if [ -s "$pg_tmp/record" ] \
   && grep -q '"total_bytes":8448112' "$pg_tmp/record" \
   && grep -q '"done_bytes":2236400' "$pg_tmp/record"; then
    PASS=$((PASS+1)); echo "PASS F the record carries the total and the latest cumulative position"
else
    FAIL=$((FAIL+1)); echo "FAIL F the record carries the total and the latest cumulative position"
    echo "     rekord: $(cat "$pg_tmp/record" 2>/dev/null)"
fi

# One "state" key, not two. The first version of progress_done appended beside
# the running marker instead of replacing it, which is not a record -- it is a
# coin toss for whichever parser reads it.
if [ "$(grep -o '"state"' "$pg_tmp/record" 2>/dev/null | wc -l)" -eq 1 ] \
   && grep -q '"state":"ok"' "$pg_tmp/record" 2>/dev/null; then
    PASS=$((PASS+1)); echo "PASS F a finished record has exactly one state, and it is the final one"
else
    FAIL=$((FAIL+1)); echo "FAIL F a finished record has exactly one state, and it is the final one"
fi

# Both engines must splice -v -P into the REAL send command, and the push
# direction must never put -n on the ssh that RECEIVES the stream.
for eng in "$SNAPSEND" "$SNAPGET"; do
    n=$(basename "$eng")
    if grep -q 'zfs send -v -P ${send_cmd#zfs send }' "$eng"; then
        PASS=$((PASS+1)); echo "PASS F $n splices -v -P into the real send command"
    else
        FAIL=$((FAIL+1)); echo "FAIL F $n splices -v -P into the real send command"
    fi
done

# A SUCCESSFUL TRANSFER MUST NOT REPORT FAILURE.
#
# `[ $rc -ne 0 ] && return 1` as the LAST statement of a branch returns 1 when
# the test is false, and that becomes the function's exit status: every
# successful transfer reported "Transfer failed", with no reason, because there
# was none. Found by running a real push against the pre-change code as a
# control -- the same transfer succeeded there. CI was 30/30 at the time.
#
# The shape, not the spelling: no progress bookkeeping may end a branch with a
# bare test, in either engine.
for eng in "$SNAPSEND" "$SNAPGET"; do
    n=$(basename "$eng")
    if grep -qE '^\s*\[ \$_pg_rc -ne 0 \] &&' "$eng"; then
        FAIL=$((FAIL+1)); echo "FAIL F $n ends a branch with a bare test -- a successful transfer would report failure"
    else
        PASS=$((PASS+1)); echo "PASS F $n does not let progress bookkeeping decide the transfer's exit status"
    fi
done

# THE PROGRESS RECORD IS KEYED BY THE JOB'S TARGET -- STABLE ACROSS SNAPSHOTS
# AND RESUME.
#
# Two generations of this key failed, each caught by a discriminator: the
# mangled-name key collided (pool/a_b@s vs pool/a/b@s), and the
# (target, dataset) key was fed the SNAPSHOT by the engines, so one configured
# job produced a fresh record per run and a resume did not share identity with
# the run it resumed -- the reviewer's discriminator on #130, confirmed by
# measurement (three different hashes for one job) before being accepted.
#
# The contract now: same target = same record, whatever the snapshot or resume
# token; different target = different record. Source and snapshot are data
# INSIDE the record, never the key.
( set +u; VERBOSE=0; ZFS_PROGRESS_DIR="$pg_tmp/keys"; export ZFS_PROGRESS_DIR
  . "$REPO/lib-zfs-snap.sh" 2>/dev/null
  {
    printf '%s
' "$(progress_path 'tank/dst')"
    printf '%s
' "$(progress_path 'tank/dst')"
    printf '%s
' "$(progress_path 'tank/dstB')"
  } > "$pg_tmp/keys.txt"
) >/dev/null 2>&1
k1=$(sed -n 1p "$pg_tmp/keys.txt"); k2=$(sed -n 2p "$pg_tmp/keys.txt"); k3=$(sed -n 3p "$pg_tmp/keys.txt")
if [ -n "$k1" ] && [ "$k1" = "$k2" ]; then
    PASS=$((PASS+1)); echo "PASS F one job keeps ONE record across successive snapshots and resume (key = target)"
else
    FAIL=$((FAIL+1)); echo "FAIL F one job keeps ONE record across successive snapshots and resume (key = target)"
fi
if [ -n "$k1" ] && [ "$k1" != "$k3" ]; then
    PASS=$((PASS+1)); echo "PASS F the same source to two different targets gets two records"
else
    FAIL=$((FAIL+1)); echo "FAIL F the same source to two different targets gets two records"
fi
# The human identity must survive INSIDE the record.
( set +u; VERBOSE=0; ZFS_PROGRESS_DIR="$pg_tmp/keys"; export ZFS_PROGRESS_DIR
  . "$REPO/lib-zfs-snap.sh" 2>/dev/null
  printf 'size	10
' > "$pg_tmp/kerr"
  pid=$(progress_watch "$pg_tmp/kerr" "pool/src@s" "tank/dstA" peer pull); sleep 3
  progress_done "$pid" "pool/src@s" "tank/dstA" ok
  progress_mark_verified "tank/dstA" verified
  cp "$(progress_path 'tank/dstA')" "$pg_tmp/krec" 2>/dev/null
) >/dev/null 2>&1
if grep -q '"dataset":"pool/src@s"' "$pg_tmp/krec" 2>/dev/null    && grep -q '"target":"tank/dstA"' "$pg_tmp/krec" 2>/dev/null; then
    PASS=$((PASS+1)); echo "PASS F the hashed record still names its dataset and target inside"
else
    FAIL=$((FAIL+1)); echo "FAIL F the hashed record still names its dataset and target inside"
fi
# END-STATE: after the landed-GUID check the record says so. "ok" alone means
# only "the pipeline exited 0" -- an earlier freeze entry overclaimed this, and
# the distinct verified state is the correction.
if grep -q '"state":"verified"' "$pg_tmp/krec" 2>/dev/null; then
    PASS=$((PASS+1)); echo "PASS F a landed-GUID verification upgrades ok -> verified"
else
    FAIL=$((FAIL+1)); echo "FAIL F a landed-GUID verification upgrades ok -> verified"
    echo "     rekord: $(cat "$pg_tmp/krec" 2>/dev/null | cut -c1-160)"
fi
# LIVE AGGREGATE: a finished record must not inflate the relation's now-state.
( set +u; VERBOSE=0; ZFS_PROGRESS_DIR="$pg_tmp/agg"; export ZFS_PROGRESS_DIR
  mkdir -p "$pg_tmp/agg"
  printf '{"label":"x","state":"ok","total_bytes":100,"done_bytes":100,"updated_epoch":1}
' > "$pg_tmp/agg/a.json"
  printf '{"label":"x","state":"running","total_bytes":100,"done_bytes":25,"updated_epoch":%s}
' "$(date +%s)" > "$pg_tmp/agg/b.json"
  . "$REPO/zfs-backup.sh" 2>/dev/null
  cmd_progress --json > "$pg_tmp/agg.json" 2>/dev/null
) >/dev/null 2>&1
if grep -q '"total_bytes":100,"done_bytes":25' "$pg_tmp/agg.json" 2>/dev/null; then
    PASS=$((PASS+1)); echo "PASS F a finished record does not inflate the live relation aggregate (100/25, not 200/125)"
else
    FAIL=$((FAIL+1)); echo "FAIL F a finished record does not inflate the live relation aggregate (100/25, not 200/125)"
    echo "     agregat: $(grep -o "relations.*" "$pg_tmp/agg.json" 2>/dev/null | cut -c1-160)"
fi

# R5-8 (pve10 2026-09-25): a record with a SECOND end glued on -- what
# progress_done writes when a transfer finishes before its watcher replaced
# the previous run's finished record -- must not make the whole document
# invalid. The reader keeps the first complete object.
( set +u; VERBOSE=0; ZFS_PROGRESS_DIR="$pg_tmp/glued"; export ZFS_PROGRESS_DIR
  mkdir -p "$pg_tmp/glued"
  printf '{"label":"x","dataset":"a@s1","state":"verified","finished_epoch":1790364665},"state":"verified","finished_epoch":1790368264}\n' > "$pg_tmp/glued/a.json"
  printf '{"label":"x","dataset":"b@s1","state":"ok","finished_epoch":1790364665}\n' > "$pg_tmp/glued/b.json"
  . "$REPO/zfs-backup.sh" 2>/dev/null
  cmd_progress --json > "$pg_tmp/glued.json" 2>/dev/null
) >/dev/null 2>&1
_pgv=""
for _py in python3 python; do "$_py" -c 'import sys' >/dev/null 2>&1 && { _pgv=$("$_py" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(len(d["jobs"]), d["jobs"][0].get("finished_epoch"))' "$pg_tmp/glued.json" 2>&1); break; }; done
if [ "$_pgv" = "2 1790364665" ]; then
    PASS=$((PASS+1)); echo "PASS F a record with a glued-on second end still yields valid JSON (first object kept)"
else
    FAIL=$((FAIL+1)); echo "FAIL F a record with a glued-on second end still yields valid JSON (first object kept)"
    echo "     python: $_pgv :: $(cut -c1-200 "$pg_tmp/glued.json" 2>/dev/null)"
fi

# R5-8, the WRITER half (lib-zfs-snap.sh unfrozen by the owner 2026-10-06):
# progress_done on a target whose record is already FINISHED -- the second
# transfer of one run, ended before its watcher wrote -- must REPLACE the end,
# and a record an older build already glued must come out whole. Executed
# against the shipped function; the reader fix above only tolerated the damage.
( set +u; VERBOSE=0; ZFS_PROGRESS_DIR="$pg_tmp/rewrite"; export ZFS_PROGRESS_DIR
  mkdir -p "$pg_tmp/rewrite"
  . "$REPO/lib-zfs-snap.sh" 2>/dev/null
  f="$(progress_path 'tank/twice')"
  printf '{"dataset":"a@s1","pid":1,"state":"verified","finished_epoch":1790364665}\n' > "$f"
  progress_done "" "a@s2" "tank/twice" ok
  cp "$f" "$pg_tmp/twice.json"
  g="$(progress_path 'tank/glued')"
  printf '{"dataset":"b@s1","pid":1,"state":"verified","finished_epoch":1790364665},"state":"verified","finished_epoch":1790368264}\n' > "$g"
  progress_done "" "b@s2" "tank/glued" failed
  cp "$g" "$pg_tmp/healed.json"
) >/dev/null 2>&1
_pgw=""
for _py in python3 python; do "$_py" -c 'import sys' >/dev/null 2>&1 && { _pgw=$("$_py" -c '
import json,sys
out=[]
for f in sys.argv[1:]:
    t=open(f).read()
    d=json.loads(t)
    out.append("%s:%d" % (d["state"], t.count("\"state\"")))
print(" ".join(out))' "$pg_tmp/twice.json" "$pg_tmp/healed.json" 2>&1); break; }; done
if [ "$_pgw" = "ok:1 failed:1" ]; then
    PASS=$((PASS+1)); echo "PASS F progress_done REPLACES a finished end instead of gluing a second one, and heals a record an older build glued (one object, one state key, the new state)"
else
    FAIL=$((FAIL+1)); echo "FAIL F progress_done REPLACES a finished end instead of gluing a second one, and heals a record an older build glued (one object, one state key, the new state)"
    echo "     python: $_pgw :: $(cat "$pg_tmp/twice.json" "$pg_tmp/healed.json" 2>/dev/null | cut -c1-200)"
fi

# THE RECORD IS A DATA LAYER FOR MACHINES, NOT A STATUS LINE (owner direction,
# 2026-08-23): a future GUI/monitor must read per-job and per-relation state
# without scraping text. So the identity fields are pinned as a contract:
# relation label, mode+base derived from the REAL send command, job identity,
# and wire bytes that are -1 (unknown), never 0, when not measurable.
( set +u; VERBOSE=0; ZFS_PROGRESS_DIR="$pg_tmp/idkeys"; export ZFS_PROGRESS_DIR
  . "$REPO/lib-zfs-snap.sh" 2>/dev/null
  PAIR_LABEL=lab-rel
  progress_classify "zfs send -v -P -R -i hdd/a@prev hdd/a@now"; printf '%s %s\n' "$PG_MODE" "$PG_BASE" >  "$pg_tmp/cls"
  progress_classify "zfs send -t 1-abc-token";                   printf '%s %s\n' "$PG_MODE" "$PG_BASE" >> "$pg_tmp/cls"
  progress_classify "zfs send hdd/a@now";                        printf '%s %s\n' "$PG_MODE" "$PG_BASE" >> "$pg_tmp/cls"
  printf 'size\t100\n14:00:01\t40\tx\n' > "$pg_tmp/iderr"
  pid=$(progress_watch "$pg_tmp/iderr" "hdd/a@now" "tank/dst" peer pull incremental "hdd/a@prev"); sleep 3
  progress_done "$pid" "hdd/a@now" "tank/dst" ok
  cp "$(progress_path 'tank/dst')" "$pg_tmp/idrec" 2>/dev/null
) >/dev/null 2>&1
if [ "$(cat "$pg_tmp/cls" 2>/dev/null)" = "incremental hdd/a@prev
resume 1-abc-token
full " ]; then
    PASS=$((PASS+1)); echo "PASS F progress_classify reads mode and base off the real send command"
else
    FAIL=$((FAIL+1)); echo "FAIL F progress_classify reads mode and base off the real send command"
    echo "     dostal: $(tr '\n' '|' < "$pg_tmp/cls" 2>/dev/null)"
fi
if grep -q '"label":"lab-rel"' "$pg_tmp/idrec" 2>/dev/null \
   && grep -q '"mode":"incremental","base":"hdd/a@prev"' "$pg_tmp/idrec" \
   && grep -q '"job":"[0-9a-f]' "$pg_tmp/idrec" \
   && grep -q '"wire_bytes":-1' "$pg_tmp/idrec"; then
    PASS=$((PASS+1)); echo "PASS F the record carries relation, mode, base, job identity, and honest wire=-1"
else
    FAIL=$((FAIL+1)); echo "FAIL F the record carries relation, mode, base, job identity, and honest wire=-1"
    echo "     rekord: $(cat "$pg_tmp/idrec" 2>/dev/null | cut -c1-200)"
fi

# #31 (pve0 2026-11-25): `zfs send -I` carries many snapshots and -v -P counts each from
# zero -- done_bytes fell 54.2G -> 13.7G inside one run. A finished snapshot counts with
# its header size (its last tick 70 of 100 here), the running one with its own count:
# 100 + 30 = 130 of 300. On the old parser: 30.
( set +u; VERBOSE=0; ZFS_PROGRESS_DIR="$pg_tmp/multi"; export ZFS_PROGRESS_DIR
  . "$REPO/lib-zfs-snap.sh" 2>/dev/null
  printf 'incremental\ts1\thdd/a@s2\t100\nincremental\ts2\thdd/a@s3\t200\nsize\t300\n14:00:01\t40\thdd/a@s2\n14:00:02\t70\thdd/a@s2\n14:00:03\t30\thdd/a@s3\n' > "$pg_tmp/merr"
  pid=$(progress_watch "$pg_tmp/merr" "hdd/a@s3" "tank/mdst" peer pull incremental "hdd/a@s1"); sleep 3
  cp "$(progress_path 'tank/mdst')" "$pg_tmp/mrec" 2>/dev/null
  progress_done "$pid" "hdd/a@s3" "tank/mdst" ok
) >/dev/null 2>&1
if grep -q '"total_bytes":300,"done_bytes":130' "$pg_tmp/mrec" 2>/dev/null; then
    PASS=$((PASS+1)); echo "PASS F -I progress sums the snapshots of the stream (130 of 300, not the running one's 30)"
else
    FAIL=$((FAIL+1)); echo "FAIL F -I progress sums the snapshots of the stream (130 of 300, not the running one's 30)"
    echo "     rekord: $(cut -c1-300 "$pg_tmp/mrec" 2>/dev/null)"
fi

# #28 (pve0 2026-11-25): mawk 1.3.x clamps awk's %d at 2147483647. A replica past 2 GiB
# reported wire_bytes 2147483647 for days, and first_copy_bytes read every dataset over
# 2 GiB as 2 GiB (the size gate never refused). Both byte sums print with %.0f now.
# Run under mawk when the host has it -- that is where %d clamps; gawk does not.
mkdir -p "$pg_tmp/mawkbin"
if command -v mawk >/dev/null 2>&1; then ln -sf "$(command -v mawk)" "$pg_tmp/mawkbin/awk"; _mk="mawk"; else _mk="$(awk -W version 2>&1 | head -1 | cut -c1-20) (no mawk here)"; fi
printf '#!/bin/sh\nprintf "3221225472\\n1073741824\\n"\n' > "$pg_tmp/mawkbin/zfs"; chmod +x "$pg_tmp/mawkbin/zfs"
( set +u; VERBOSE=0; ZFS_PROGRESS_DIR="$pg_tmp/wire3g"; export ZFS_PROGRESS_DIR; PATH="$pg_tmp/mawkbin:$PATH"
  . "$REPO/lib-zfs-snap.sh" 2>/dev/null
  printf 'size\t100\n14:00:01\t40\tx\n' > "$pg_tmp/w3err"
  printf 'summary: 3.0 GiB total, 10.0 MiB/s average\n' > "$pg_tmp/w3wire"
  pid=$(progress_watch "$pg_tmp/w3err" "hdd/a@now" "tank/w3" peer pull full "" "$pg_tmp/w3wire"); sleep 3
  progress_done "$pid" "hdd/a@now" "tank/w3" ok
  cp "$(progress_path 'tank/w3')" "$pg_tmp/w3rec" 2>/dev/null
  . "$REPO/lib-backup-common.sh" 2>/dev/null
  first_copy_bytes 0 hdd/a > "$pg_tmp/w3fc" 2>/dev/null
) >/dev/null 2>&1
if grep -q '"wire_bytes":3221225472' "$pg_tmp/w3rec" 2>/dev/null && [ "$(cat "$pg_tmp/w3fc" 2>/dev/null)" = 4294967296 ]; then
    PASS=$((PASS+1)); echo "PASS F byte sums past 2 GiB are not clamped (wire 3 GiB, first copy 4 GiB) under $_mk"
else
    FAIL=$((FAIL+1)); echo "FAIL F byte sums past 2 GiB are not clamped (wire 3 GiB, first copy 4 GiB) under $_mk"
    echo "     rekord: $(cut -c1-200 "$pg_tmp/w3rec" 2>/dev/null) first_copy_bytes: $(cat "$pg_tmp/w3fc" 2>/dev/null)"
fi

# ---- G. the one copy OUTSIDE the engines: json_escape in delsnaps.sh ---------
# delsnaps.sh is standalone (no `source`, its header says so) and carries three
# names lib-zfs-snap.sh also defines. Measured 2026-09-03: destroy_one and
# emit_stats are HOMONYMS, not copies -- different signatures, different jobs
# (delsnaps reports deleted/kept counts and destroys through run_zfs with a
# remote; the lib reports a transfer's resumed flag and destroys locally) --
# and delsnaps.sh's own comment above emit_stats says so. json_escape is the
# one true copy, "kept as a separate copy here". Pinned identical, normalised
# like the engine twins, so the day one side learns a new escape the other is
# named. Both files are frozen; this measures, it does not merge.
DELSNAPS="${DELSNAPS:-$REPO/delsnaps.sh}"
LIBZFS="${LIBZFS:-$REPO/lib-zfs-snap.sh}"
LIBCOMMON="${LIBCOMMON:-$REPO/lib-backup-common.sh}"
# THREE copies since 2026-09-07, not two. lib-backup-common.sh gained one when
# zfs-backup.sh grew its `--json` readers (status first, the rest of the GUI
# data layer behind it): that program cannot source lib-zfs-snap.sh -- 3000
# lines of transfer engine with its own state -- and the alternative was every
# reader inlining its own escaping, which is how a front end ends up with a
# dataset name that parses on one verb and breaks the parser on the next.
# Compared pairwise against the lib, so a failure names WHICH copy drifted.
_je_l="$(hash_of "$LIBZFS" json_escape)"
for _je_pair in "delsnaps.sh:$DELSNAPS" "lib-backup-common.sh:$LIBCOMMON"; do
    _je_name="${_je_pair%%:*}"; _je_file="${_je_pair#*:}"
    _je_o="$(hash_of "$_je_file" json_escape)"
    if [ "$_je_o" = ABSENT ] || [ "$_je_l" = ABSENT ]; then
        bad "G json_escape is defined in both $_je_name and lib-zfs-snap.sh" "$_je_name=$_je_o lib=$_je_l"
    elif [ "$_je_o" = "$_je_l" ]; then
        ok "G json_escape in $_je_name is the lib's, byte for byte after normalisation"
    else
        bad "G json_escape in $_je_name is the lib's, byte for byte after normalisation" \
            "the copies differ -- a new escape landed on one side only (lib-zfs-snap.sh is frozen, and neither of the others can source it)"
    fi
done
for _hn in destroy_one emit_stats; do
    if [ "$(hash_of "$DELSNAPS" "$_hn")" != "$(hash_of "$LIBZFS" "$_hn")" ]; then
        ok "G $_hn is a homonym, not a copy -- the two bodies differ, as their signatures say they must"
    else
        bad "G $_hn is a homonym, not a copy" "the two bodies became identical: either a copy crept in or one side lost its job -- read both"
    fi
done

# ---- M. snapget -M: a sync relationship is a MIRROR (owner 2026-10-06) ------
# The shipped mirror_target, extracted, against stub listings and a stub zfs
# that records destroys. What it must delete is narrow on purpose: snapshots
# the source no longer has AND that are older than the common base -- never the
# base, never anything newer, never a Proxmox-reserved family -- and NOTHING
# when the source cannot be read, answers empty, or the base is not on the
# target by name. Push has no -M (sync is pull-only), so this is snapget's alone.
SG="${SNAPGET:-$REPO/snapget.sh}"
MT="$(mktemp -d)"
{ sed -n '/^mirror_target() {/,/^}/p' "$SG"; sed -n '/^grep_q() {/p' "$(dirname "$SG")/lib-zfs-snap.sh"; } > "$MT/fn.sh"   # + the shipped grep_q it calls (U149)
if grep -q '^mirror_target() {' "$MT/fn.sh"; then
    ok "M mirror_target is extracted from the shipped snapget.sh"
else
    bad "M mirror_target is extracted from the shipped snapget.sh" "missing in $SG"
fi
mt_names() { local e; for e in $1; do printf '%s\n' "${e%%:*}"; done; }
mt_guids() {
    local e
    for e in $1; do
        case "$e" in
            *:*) printf '%s\t%s\n' "${e%%:*}" "${e#*:}" ;;
            *)   printf '%s\t%s\n' "$e" "$(printf '%s' "$e" | cksum | cut -d' ' -f1)" ;;
        esac
    done
}
mt_run() {   # <src list|FAIL> <tgt list> <base|NONE> [stuck name] -> "rc|destroyed..."
    ( set +u
      log() { :; }
      MT_SRC="$1" MT_TGT="$2" MT_BASE="$3" MT_STUCK="${4:-}"
      get_sorted_snapshots() {
          if [ -n "${2:-}" ]; then
              [ "$MT_SRC" = FAIL ] && return 1
              mt_names "$MT_SRC"
          else
              mt_names "$MT_TGT"
          fi
      }
      # REV-20261112-196: an entry is "name" or "name:guid"; a bare name gets a GUID made
      # from its name, so equal names are the same snapshot unless a test says otherwise.
      # MT_GSRC/MT_GTGT=FAIL: that GUID list cannot be read. MT_TGL: the target's GUID
      # list, when it must differ from its name list; MT_SGL the same for the source
      # (EMPTY: an empty answer with rc 0).
      get_snapshot_guids() {
          if [ -n "${2:-}" ]; then
              [ "${MT_GSRC:-}" = FAIL ] && return 1
              [ "${MT_SGL:-}" = EMPTY ] && return 0
              mt_guids "${MT_SGL:-$MT_SRC}"
          else
              [ "${MT_GTGT:-}" = FAIL ] && return 1; mt_guids "${MT_TGL:-$MT_TGT}"
          fi
      }
      find_common_snapshot() { [ "$MT_BASE" = NONE ] && { echo -n null; return 0; }; echo -n "$MT_BASE"; }
      # REV-20261017-150: mirror_target asks this first. 't/x' names no guest,
      # so the shipped function would answer "not live" too.
      guest_disk_is_live() { return 1; }
      zfs() {
          [ "$1" = destroy ] || return 0
          [ -n "$MT_STUCK" ] && [ "$2" = "t/x@$MT_STUCK" ] && return 1
          echo "$2" >> "$MT/destroyed"
      }
      : > "$MT/destroyed"
      . "$MT/fn.sh"
      mirror_target "s/x" "t/x" u h; r=$?
      printf '%s|%s' "$r" "$(tr '\n' ' ' < "$MT/destroyed")" )
}
got=$(mt_run "a b d e" "a b c d e" e)
[ "$got" = "0|t/x@c " ] && ok "M a snapshot gone from the source and older than the base is destroyed, the rest stays" \
                         || bad "M a snapshot gone from the source and older than the base is destroyed, the rest stays" "got=$got"
got=$(mt_run "a b e" "a b e x" e)
[ "$got" = "0|" ] && ok "M a target-only snapshot NEWER than the base is divergence -- never mirrored away" \
                  || bad "M a target-only snapshot NEWER than the base is divergence -- never mirrored away" "got=$got"
got=$(mt_run "" "a b c" c)
[ "$got" = "1|" ] && ok "M an EMPTY source list deletes nothing and fails the run" \
                  || bad "M an EMPTY source list deletes nothing and fails the run" "got=$got"
got=$(mt_run FAIL "a b c" c)
[ "$got" = "1|" ] && ok "M an unreadable source list deletes nothing and fails the run" \
                  || bad "M an unreadable source list deletes nothing and fails the run" "got=$got"
got=$(mt_run "b c" "a b c" NONE)
[ "$got" = "1|" ] && ok "M no common base deletes nothing" \
                  || bad "M no common base deletes nothing" "got=$got"
got=$(mt_run "x c" "a b c2" c)
[ "$got" = "1|" ] && ok "M a base not on the target by name (GUID match) deletes nothing -- order not provable" \
                  || bad "M a base not on the target by name (GUID match) deletes nothing -- order not provable" "got=$got"
got=$(mt_run "e" "vzdump-1 __replicate_x old e" e)
[ "$got" = "0|t/x@old " ] && ok "M Proxmox-reserved families are left alone, an ordinary gone snapshot is not" \
                          || bad "M Proxmox-reserved families are left alone, an ordinary gone snapshot is not" "got=$got"
got=$(mt_run "e" "a b e" e b)
[ "$got" = "1|t/x@a " ] && ok "M a snapshot that will not die is reported (run fails) while the others still go" \
                        || bad "M a snapshot that will not die is reported (run fails) while the others still go" "got=$got"
# REV-20261112-196: presence on the source is decided by GUID, the identity the transfer
# uses. Live on pve9 (2026-11-12) a snapshot renamed on the source lost its only copy here.
got=$(mt_run "a b2:111 e" "a b:111 c e" e)
[ "$got" = "0|t/x@c " ] && ok "M R196: a snapshot RENAMED on the source (same GUID) stays; a really gone one is still destroyed" \
                        || bad "M R196: a snapshot renamed on the source stays" "got=$got"
got=$(mt_run "a b:111 e" "a bb:111 e" e)
[ "$got" = "0|" ] && ok "M R196: a snapshot renamed on the TARGET (same GUID as the source's) stays" \
                  || bad "M R196: a snapshot renamed on the target stays" "got=$got"
got=$(mt_run "a b:111 e" "a b:222 e" e)
[ "$got" = "0|t/x@b " ] && ok "M R196: the same NAME with another GUID is not on the source -- destroyed like any gone snapshot" \
                        || bad "M R196: same name, other GUID" "got=$got"
got=$(MT_GSRC=FAIL mt_run "a e" "a c e" e)
[ "$got" = "1|" ] && ok "M R196: the source's GUID list cannot be read -- NOTHING deleted, rc 1" \
                  || bad "M R196: unreadable source GUIDs" "got=$got"
got=$(MT_GTGT=FAIL mt_run "a e" "a c e" e)
[ "$got" = "1|" ] && ok "M R196: the target's GUID list cannot be read -- NOTHING deleted, rc 1" \
                  || bad "M R196: unreadable target GUIDs" "got=$got"
got=$(mt_run "a b:x1 e" "a c e" e)
[ "$got" = "1|" ] && ok "M R196: a source snapshot listed with a non-numeric GUID -- NOTHING deleted, rc 1" \
                  || bad "M R196: a non-numeric source GUID" "got=$got"
got=$(MT_TGL="a e" mt_run "a e" "a c d e" e)
[ "$got" = "1|" ] && ok "M R196: a target snapshot missing from the target's GUID list -- NOTHING deleted (not even the others), rc 1" \
                  || bad "M R196: a target snapshot without a GUID" "got=$got"
# REV-20261112-196 round 2: a GUID list is evidence only when it is complete. An empty or
# partial answer with rc 0 after a non-empty name list destroyed target@a and target@b
# (Reviewer's stub reproduction on 3babadf0).
got=$(MT_SGL=EMPTY mt_run "a b e" "a b e" e)
[ "$got" = "1|" ] && ok "M R196 r2: an EMPTY source GUID list (rc 0) after a non-empty name list -- NOTHING deleted, rc 1" \
                  || bad "M R196 r2: empty source GUID list" "got=$got"
got=$(MT_SGL="e" mt_run "a b e" "a b e" e)
[ "$got" = "1|" ] && ok "M R196 r2: a PARTIAL source GUID list (only the base) -- NOTHING deleted, rc 1" \
                  || bad "M R196 r2: partial source GUID list" "got=$got"
got=$(MT_SGL="a b e f" mt_run "a b e" "a b e" e)
[ "$got" = "1|" ] && ok "M R196 r2: a source GUID list naming a snapshot the name list does not (changed while read) -- NOTHING deleted, rc 1" \
                  || bad "M R196 r2: source GUID list with an extra name" "got=$got"
got=$(MT_TGL="a c d e x" mt_run "a e" "a c d e" e)
[ "$got" = "1|" ] && ok "M R196 r2: a target GUID list naming a snapshot its name list does not -- NOTHING deleted, rc 1" \
                  || bad "M R196 r2: target GUID list with an extra name" "got=$got"
got=$(MT_SGL="a b:999 e" mt_run "a b e" "a b c e" e)
[ "$got" = "0|t/x@b t/x@c " ] && ok "M R196 r2: control -- a COMPLETE source GUID list still decides: other GUID and gone snapshots go" \
                              || bad "M R196 r2: complete list control" "got=$got"
# THE SUMMARY IS VISIBLE WHEN THE MIRROR DID SOMETHING (2026-10-06): the first
# live run removed 163 snapshots on pve10 and cron.log, which carries level 0
# only, said nothing. Level 0 when anything was removed or stuck, level 1 for
# a run that changed nothing.
mt_lvl() {   # <src> <tgt> <base> [stuck] -> the level of the summary line
    ( set +u
      log() { case "$2" in "Mirror (-M) on "*) echo "$1" >> "$MT/lvl" ;; esac; }
      MT_SRC="$1" MT_TGT="$2" MT_BASE="$3" MT_STUCK="${4:-}"
      get_sorted_snapshots() { if [ -n "${2:-}" ]; then mt_names "$MT_SRC"; else mt_names "$MT_TGT"; fi; }
      get_snapshot_guids() { if [ -n "${2:-}" ]; then mt_guids "$MT_SRC"; else mt_guids "$MT_TGT"; fi; }
      find_common_snapshot() { echo -n "$MT_BASE"; }
      guest_disk_is_live() { return 1; }
      zfs() { [ -n "$MT_STUCK" ] && [ "$2" = "t/x@$MT_STUCK" ] && return 1; return 0; }
      : > "$MT/lvl"; . "$MT/fn.sh"; mirror_target "s/x" "t/x" u h >/dev/null 2>&1
      tr '\n' ' ' < "$MT/lvl" )
}
got="$(mt_lvl "a b d e" "a b c d e" e)|$(mt_lvl "a b e" "a b e" e)|$(mt_lvl "e" "a e" e a)"
[ "$got" = "0 |1 |0 " ] && ok "M the summary is level 0 when snapshots were removed or stuck, level 1 when the mirror changed nothing" \
                        || bad "M the summary is level 0 when snapshots were removed or stuck, level 1 when the mirror changed nothing" "got=$got"
rm -rf "$MT"
# The real script refuses -M with -r, before it touches anything.
out=$(bash "$SG" -M -r "u@h:s/x" 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q -- '-M (mirror) is per dataset and is not available with -r'; then
    ok "M the real snapget refuses -M together with -r (one atomic stream cannot be mirrored per dataset)"
else
    bad "M the real snapget refuses -M together with -r (one atomic stream cannot be mirrored per dataset)" "rc=$rc out=$out"
fi

echo
echo "twins: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
