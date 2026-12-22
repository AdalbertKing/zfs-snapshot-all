#!/bin/bash
# Tests for reviewctl.sh -- the REVIEW PROTOCOL V2 state machine.
#
# Every case builds a throwaway repo of artifacts and asks reviewctl what state
# it derives. No git, no network, no real reviews touched.
#
# This is the minimum acceptance matrix from docs/project/PROTOCOL.md. It is
# written out case by case rather than looped, because the whole point of V2 is
# that state is DERIVED -- and a derivation nobody pins is just another opinion.
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
# Negative control: CTL must point at a copy living INSIDE this repository,
# e.g. test/.oldctl.sh. reviewctl resolves the git repo from its own
# SCRIPT_DIR when REVIEWCTL_REPO points at a non-git artifact tree, so a copy
# in /tmp cannot resolve any commit and EVERY case fails -- 15 of them, most
# unrelated to whatever is being controlled for. That looks like a devastating
# regression and means nothing.
#
#   git show <base>:test/reviewctl.sh > test/.oldctl.sh && chmod +x test/.oldctl.sh
#   CTL="$PWD/test/.oldctl.sh" ./test/reviewctl/run.sh ; rm -f test/.oldctl.sh
CTL="${CTL:-$REPO/test/reviewctl.sh}"

PASS=0; FAIL=0
ok()  { echo "PASS $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; [ -n "${2:-}" ] && printf '  %s\n' "$2"; FAIL=$((FAIL+1)); }

TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT

# world <name> -> fresh artifact tree, exported as W
world() {
    W="$TMPD/$1"; rm -rf "$W"
    mkdir -p "$W/docs/internal/reviews/responses" "$W/docs/internal/reviews/closures" "$W/docs/project"
}
review()  { printf '<!-- rev: %s -->\n<!-- verdict: %s -->\n<!-- reviewed-implementation: %s -->\n\n# t\n' "$1" "$2" "$3" > "$W/docs/internal/reviews/$1.md"; }
respond() { printf '<!-- rev: %s -->\n<!-- response-status: %s -->\n<!-- implementation: %s -->\n\n# t\n' "$1" "$2" "$3" > "$W/docs/internal/reviews/responses/$1.md"; }
closure() { printf '<!-- rev: %s -->\n<!-- closed-by: %s -->\n' "$1" "$2" > "$W/docs/internal/reviews/closures/$1.md"; }

# state <rev> -> the state reviewctl derives, or FAILED if it refused
state() {
    REVIEWCTL_REPO="$W" "$CTL" --generate >/dev/null 2>&1 || { echo FAILED; return; }
    awk -F'|' -v r=" $1 " '$2==r {gsub(/^ +| +$/,"",$3); print $3}' "$W/docs/internal/reviews/REVIEW_LEDGER.md"
}
expect() { local got; got="$(state "$2")"; [ "$got" = "$3" ] && ok "$1" || bad "$1" "want=$3 got=$got"; }

R=REV-20260808-001

# The state machine only ever compares these for EQUALITY, so what they are
# does not matter to the transitions -- but since REV-20260807-067 reviewctl
# also demands that a commit-bearing header names a commit REACHABLE FROM THE
# PUBLISHED BRANCH, so they have to be real. Three published commits, resolved
# once. Structural cases keep testing structure; the commit check gets its own
# cases below.
sha1="$(git -C "$REPO" rev-parse origin/main~2)"
sha2="$(git -C "$REPO" rev-parse origin/main~1)"
sha3="$(git -C "$REPO" rev-parse origin/main~3)"
deadbeef="$(git -C "$REPO" rev-parse origin/main)"
[ -n "$sha1" ] && [ -n "$sha2" ] && [ -n "$deadbeef" ] || { echo "cannot resolve published commits"; exit 1; }

# ---- the happy path, one transition at a time ------------------------------
world a; review $R CHANGES-REQUIRED -
expect "canonical review, no response -> OPEN" $R OPEN

world b; review $R CHANGES-REQUIRED -;            respond $R IMPLEMENTED $sha1
expect "response submits sha1, unreviewed -> IMPLEMENTED" $R IMPLEMENTED

# The label on this case was right and its expectation was wrong: it pinned the
# bug instead of the contract, and the reviewer caught it, not me
# (REV-20260807-065). Rejection of the SUBMITTED sha is the one backward
# transition the protocol has.
world c; review $R CHANGES-REQUIRED $sha1;         respond $R IMPLEMENTED $sha1
expect "reviewer rejects the submitted sha -> OPEN" $R OPEN
# State alone is not the contract -- routing is. A rejected submission whose
# owner still reads Reviewer sends the reviewer back to the sha they rejected.
row="$(awk -F'|' -v r=" $R " '$2==r {print}' "$W/docs/internal/reviews/REVIEW_LEDGER.md")"
case "$row" in *"| Claude |"*) ok "rejection routes back to Claude" ;;
  *) bad "rejection routes back to Claude" "$row" ;; esac
case "$row" in *"implement and respond"*) ok "rejection asks for an implementation, not a review" ;;
  *) bad "rejection asks for an implementation, not a review" "$row" ;; esac

world c2; review $R CHANGES-REQUIRED $sha1;        respond $R IMPLEMENTED $sha2
expect "after rejection, advancing to sha2 -> IMPLEMENTED again" $R IMPLEMENTED

world d; review $R CHANGES-REQUIRED $sha1;         respond $R IMPLEMENTED $sha2
expect "response advances to sha2 -> IMPLEMENTED" $R IMPLEMENTED

world e; review $R APPROVED $sha2;                 respond $R IMPLEMENTED $sha2
expect "reviewer approves the submitted sha -> APPROVED" $R APPROVED
# Workflow V6 S5: an approval ends the thread. The row used to read "Reviewer / write
# the closure artifact": on 2026-11-28 five approved packages stood as the Reviewer's move
# for a step nobody took, and the implementer's release trigger waited on them.
row="$(awk -F'|' -v r=" $R " '$2==r {print}' "$W/docs/internal/reviews/REVIEW_LEDGER.md")"
case "$row" in *"| APPROVED | - |"*) ok "an approval is nobody's move" ;;
  *) bad "an approval is nobody's move" "$row" ;; esac
case "$row" in *"closure artifact"*) bad "an approval asks nobody for a closure" "$row" ;;
  *) ok "an approval asks nobody for a closure" ;; esac
case "$(cat "$W/docs/project/OPEN-THREADS.md")" in *"$R"*) bad "an approved review is not an open thread" "$(cat "$W/docs/project/OPEN-THREADS.md")" ;;
  *) ok "an approved review is not an open thread" ;; esac

world f; review $R APPROVED $sha2; respond $R IMPLEMENTED $sha2; closure $R $deadbeef
expect "closure on top of a matching approval -> CLOSED" $R CLOSED

# ---- the cases that must NOT be accepted -----------------------------------
# Approval that names a different commit than the one on the table is not
# approval of what is on the table. This is the one that would otherwise let a
# stale verdict close current work.
world g; review $R APPROVED $sha1;                 respond $R IMPLEMENTED $sha2
expect "approval for sha1 while sha2 is submitted -> not APPROVED" $R IMPLEMENTED

world h; review $R CHANGES-REQUIRED -; respond $R IMPLEMENTED $sha1; closure $R $deadbeef
expect "closure without an approval -> refused" $R FAILED

world i; review $R CHANGES-REQUIRED -
cp "$W/docs/internal/reviews/$R.md" "$W/docs/internal/reviews/$R-EXTRA.md"
expect "two files claiming one REV identity -> refused" $R FAILED

world j; respond $R IMPLEMENTED $sha1
expect "orphan response with no review -> refused" $R FAILED

# V3.14 batch submission: the same response WITH 'submission: batch' and no review is a
# request for a verdict -> IMPLEMENTED (Reviewer's move); the Reviewer's REV under the same
# id then routes it like any REV. Control: world j above (no header) is still refused.
B=REV-20261111-B01
bsubmit() { printf '<!-- rev: %s -->\n<!-- submission: batch -->\n<!-- response-status: IMPLEMENTED -->\n<!-- implementation: %s -->\n\n# t\n' "$1" "$2" > "$W/docs/internal/reviews/responses/$1.md"; }
world jb; bsubmit $B $sha1
expect "batch submission without a review -> IMPLEMENTED (Reviewer)" $B IMPLEMENTED
world jc; bsubmit $B $sha1; review $B CHANGES-REQUIRED $sha1
expect "batch rejected on the submitted sha -> OPEN (Claude)" $B OPEN
world jd; bsubmit $B $sha1; review $B APPROVED $sha1
expect "batch approved on the submitted sha -> APPROVED" $B APPROVED
world je; bsubmit REV-20261111-001 $sha1
expect "batch submission under a plain REV id -> refused" REV-20261111-001 FAILED

world k; review $R CHANGES-REQUIRED -; closure $R $deadbeef
out="$(REVIEWCTL_REPO="$W" "$CTL" --generate 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && ok "orphan-ish closure without approval refuses" || bad "orphan-ish closure without approval refuses" "$out"

world l; printf '<!-- rev: %s -->\n<!-- verdict: MAYBE -->\n' "$R" > "$W/docs/internal/reviews/$R.md"
expect "malformed verdict -> refused, not guessed" $R FAILED

world m; review $R CHANGES-REQUIRED -; respond $R IMPLEMENTED $sha1; closure $R ""
out="$(REVIEWCTL_REPO="$W" "$CTL" --generate 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && ok "closure with no closed-by refuses" || bad "closure with no closed-by refuses" "$out"

# ---- generated views must match the facts ----------------------------------
world n; review $R APPROVED $sha2; respond $R IMPLEMENTED $sha2
REVIEWCTL_REPO="$W" "$CTL" --generate >/dev/null 2>&1
REVIEWCTL_REPO="$W" "$CTL" --verify >/dev/null 2>&1
[ $? -eq 0 ] && ok "freshly generated ledger verifies" || bad "freshly generated ledger verifies"

# PROTOCOL V4.4: the views are derived, not committed. A local copy is a convenience that
# nothing reads as state, so a hand-edited copy is irrelevant to --verify; broken FACTS are not.
echo 'tampered' >> "$W/docs/internal/reviews/REVIEW_LEDGER.md"
echo 'tampered' >> "$W/docs/project/OPEN-THREADS.md"
REVIEWCTL_REPO="$W" "$CTL" --verify >/dev/null 2>&1
[ $? -eq 0 ] && ok "V4.4: a hand-edited local copy of the views is not state -- --verify judges the artifacts" \
    || bad "V4.4: --verify must not read the local copy"
respond $R IMPLEMENTED 0000000000000000000000000000000000000000
REVIEWCTL_REPO="$W" "$CTL" --verify >/dev/null 2>&1
[ $? -ne 0 ] && ok "V4.4: an artifact naming an unknown commit fails --verify (fail closed)" \
    || bad "V4.4: a broken artifact must fail --verify"

# ---- legacy files are frozen, not broken -----------------------------------
# A pre-V2 review has no machine header. It must be skipped in silence: it is
# reviewer-authored, and the implementer retrofitting headers into it would be
# editing reviewer artifacts (Principle 3).
world o; review $R CHANGES-REQUIRED -
printf '# an old review with no machine header\n' > "$W/docs/internal/reviews/REV-20260101-999-DESCRIPTIVE-NAME.md"
expect "a pre-V2 file without headers is ignored, not an error" $R OPEN

# ---- commit-bearing headers must name a fetchable commit (REV-067 F1) ------
#
# The protocol's core promise is that the reviewer can fetch, diff and pin
# exactly the submitted change. REV-066 was routed to the reviewer carrying
# `implementation: c49afd2...`, and GitHub answered "No commit found".
#
# The diagnosis matters more than the symptom: that SHA was NOT fabricated and
# NOT a typo. It is a real commit in the implementer's clone, orphaned by a
# rewrite, whose content was published as a DIFFERENT SHA. So resolvability is
# not the property -- a `git cat-file -e` check passes it and the reviewer
# still cannot fetch it. Reachability from the published branch is the
# property, and it is what these cases pin.
ORPHAN="$(git -C "$REPO" commit-tree "$(git -C "$REPO" rev-parse origin/main^{tree})" -p "$(git -C "$REPO" rev-parse origin/main)" -m 'orphan for test' 2>/dev/null)"
NOSUCH=0123456789abcdef0123456789abcdef01234567

world p1; review $R CHANGES-REQUIRED -; respond $R IMPLEMENTED $sha1
expect "a published commit is accepted" $R IMPLEMENTED

world p2; review $R CHANGES-REQUIRED -; respond $R IMPLEMENTED $NOSUCH
expect "a well-formed but nonexistent SHA is refused" $R FAILED

world p3; review $R CHANGES-REQUIRED -; respond $R IMPLEMENTED not-a-sha-at-all
expect "a non-commit value is refused" $R FAILED

if [ -n "$ORPHAN" ]; then
    world p4; review $R CHANGES-REQUIRED -; respond $R IMPLEMENTED "$ORPHAN"
    expect "a REAL commit that is not on the published branch is refused" $R FAILED
    # The message has to name the REV, the field and the SHA, or the reviewer
    # cannot act on it (REV-067 required outcome 4).
    msg="$(REVIEWCTL_REPO="$W" "$CTL" --generate 2>&1)"
    case "$msg" in
      *"$R"*implementation*"$ORPHAN"*) ok "the refusal names the REV, the field and the SHA" ;;
      *) bad "the refusal names the REV, the field and the SHA" "$msg" ;;
    esac

    # The same commit is valid while checking a PR candidate that contains it.
    # Without this prospective boundary, the implementation PR cannot carry
    # its generated ledger update: origin/main rejects the SHA until after the
    # merge, guaranteeing a stale handoff or a second repair PR.
    REVIEWCTL_REPO="$W" REVIEWCTL_PUBREF="$ORPHAN" "$CTL" --generate >/dev/null 2>&1
    candidate_state="$(awk -F'|' -v r=" $R " '$2==r {gsub(/^ +| +$/,"",$3); print $3}' "$W/docs/internal/reviews/REVIEW_LEDGER.md")"
    [ "$candidate_state" = IMPLEMENTED ] \
        && ok "the same commit is accepted from a candidate ref that contains it" \
        || bad "the same commit is accepted from a candidate ref that contains it" "got=$candidate_state"
else
    bad "a REAL commit that is not on the published branch is refused" "could not build an orphan commit"
fi

world p4b; review $R CHANGES-REQUIRED -; respond $R IMPLEMENTED "$sha1"
msg="$(REVIEWCTL_REPO="$W" REVIEWCTL_PUBREF=not-a-real-ref "$CTL" --generate 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && case "$msg" in *"not-a-real-ref"*) true;; *) false;; esac; then
    ok "an invalid candidate publication ref fails closed and is named"
else
    bad "an invalid candidate publication ref fails closed and is named" "$msg"
fi

# The reviewer's own header is held to the same standard -- a review that pins
# a head nobody can fetch is the same failure pointing the other way.
world p5; review $R CHANGES-REQUIRED $NOSUCH; respond $R IMPLEMENTED $sha1
expect "an unfetchable reviewed-implementation is refused too" $R FAILED

# And the closure artifact, which is the one that declares a thread finished.
world p6; review $R APPROVED $sha2; respond $R IMPLEMENTED $sha2; closure $R $NOSUCH
expect "an unfetchable closed-by is refused" $R FAILED

# Protocol V3 (Reviewer decision 2026-11-07, P8 rejected): approval and closure stay
# two PUBLISHED boundaries. A closure whose closed-by is a real commit that exists
# only in a local clone -- e.g. an approval and a closure written in one unmerged PR --
# must not close the thread. p6 pins a nonexistent SHA; this pins the real-but-
# unpublished one, which `git cat-file -e` would pass.
if [ -n "$ORPHAN" ]; then
    world p6b; review $R APPROVED $sha2; respond $R IMPLEMENTED $sha2; closure $R "$ORPHAN"
    expect "a real but unpublished closed-by is refused (two published boundaries)" $R FAILED
    msg="$(REVIEWCTL_REPO="$W" "$CTL" --generate 2>&1)"
    case "$msg" in
      *"$R"*closed-by*"$ORPHAN"*) ok "the refusal names the REV, closed-by and the SHA" ;;
      *) bad "the refusal names the REV, closed-by and the SHA" "$msg" ;;
    esac

    # Reviewer, PR #1127 F2: p6b only proves the default ref. impact.sh --verify checks a
    # PR with REVIEWCTL_PUBREF=HEAD, where an approval commit A and a closure B in the SAME
    # unmerged PR are both reachable. Simulate that candidate: PUBREF = $ORPHAN (a commit
    # on top of main, standing for A), closed-by = A. Must refuse: A is not published.
    pubstate() {   # <pubref> -> state, or FAILED
        REVIEWCTL_REPO="$W" REVIEWCTL_PUBREF="$1" "$CTL" --generate >"$TMPD/pub.out" 2>&1 || { echo FAILED; return; }
        awk -F'|' -v r=" $R " '$2==r {gsub(/^ +| +$/,"",$3); print $3}' "$W/docs/internal/reviews/REVIEW_LEDGER.md"
    }
    world p6c; review $R APPROVED $sha2; respond $R IMPLEMENTED $sha2; closure $R "$ORPHAN"
    got="$(pubstate "$ORPHAN")"
    if [ "$got" = FAILED ] && grep -q 'two published boundaries' "$TMPD/pub.out"; then
        ok "approval + closure in one unmerged PR (candidate ref) is refused: closed-by not published"
    else
        bad "approval + closure in one unmerged PR (candidate ref) is refused: closed-by not published" "got=$got $(cat "$TMPD/pub.out")"
    fi
    # Positive control: an approval already published on main, closed by a later PR
    # validated from that PR's candidate ref, closes.
    world p6d; review $R APPROVED $sha2; respond $R IMPLEMENTED $sha2; closure $R "$deadbeef"
    got="$(pubstate "$ORPHAN")"
    [ "$got" = CLOSED ] \
        && ok "a published approval closed from a later PR's candidate ref -> CLOSED" \
        || bad "a published approval closed from a later PR's candidate ref -> CLOSED" "got=$got $(cat "$TMPD/pub.out")"
else
    bad "p6b-p6d: closure publication cases" "could not build an orphan commit"
fi

# `-` is the protocol's explicit "no commit yet". It must stay legal, or the
# very first review of any thread becomes unrepresentable.
world p7; review $R CHANGES-REQUIRED -
expect "the literal - is not treated as a broken SHA" $R OPEN


# ---- deliveries: direct-main work awaiting a first look (REV-070 F4) --------
#
# The failure is demonstrated, not hypothetical: OPEN-THREADS.md said "nothing
# to do" while Stage 3 sat on main unreviewed, because routing derives from REV
# artifacts only. A delivery with no REV had no way to exist.
deliver() { printf '<!-- delivered: %s %s -->
' "$1" "${2:-a delivery}" >> "$W/docs/project/DELIVERIES.md"; }
threads_rows() { REVIEWCTL_REPO="$W" "$CTL" --generate >/dev/null 2>&1; grep -c '^| ' "$W/docs/project/OPEN-THREADS.md"; }
threads_txt()  { REVIEWCTL_REPO="$W" "$CTL" --generate >/dev/null 2>&1; cat "$W/docs/project/OPEN-THREADS.md"; }

world d1; deliver "$sha1" "stage three"
case "$(threads_txt)" in
    *"${sha1:0:8}"*DELIVERED*Reviewer*) ok "a delivery with no REV becomes reviewer-owned work" ;;
    *) bad "a delivery with no REV becomes reviewer-owned work" "$(threads_txt)" ;;
esac

# Cleared by the reviewer opening a REV for exactly that sha -- and cleared
# WITHOUT leaving the same work listed twice.
world d2; deliver "$sha1" "stage three"; review $R CHANGES-REQUIRED $sha1
txt="$(threads_txt)"
case "$txt" in *DELIVERED*) bad "opening a REV for the delivery clears the delivery row" "$txt" ;;
  *) ok "opening a REV for the delivery clears the delivery row" ;; esac
case "$txt" in *"$R"*) ok "...and the REV row replaces it, so the work is listed once" ;;
  *) bad "...and the REV row replaces it, so the work is listed once" "$txt" ;; esac

# ...or by the reviewer explicitly waiving it. Deterministic, never "it aged out".
world d3; deliver "$sha1" "a docs-only change"
printf '<!-- no-review-required: %s -->
' "$sha1" >> "$W/docs/project/DELIVERIES.md"
case "$(threads_txt)" in *DELIVERED*) bad "an explicit waiver clears the delivery" "$(threads_txt)" ;;
  *) ok "an explicit waiver clears the delivery" ;; esac

# A REV for a DIFFERENT sha does not clear this delivery.
world d4; deliver "$sha1" "stage three"; review $R CHANGES-REQUIRED $sha2
case "$(threads_txt)" in *DELIVERED*) ok "a REV for another sha leaves the delivery open" ;;
  *) bad "a REV for another sha leaves the delivery open" "$(threads_txt)" ;; esac

# Same reachability rule as an implementation sha: a reviewer who cannot fetch
# it cannot review it.
world d5; deliver "$NOSUCH" "unfetchable"
REVIEWCTL_REPO="$W" "$CTL" --generate >/dev/null 2>&1
[ $? -ne 0 ] && ok "an unreachable delivery sha is refused" || bad "an unreachable delivery sha is refused"


# The moving-pointer flaw, found by USING the mechanism (2026-08-08).
# reviewed-implementation is advanced by the reviewer to each new submission, so
# a delivery cleared by "some REV currently names this sha" reappears the moment
# that thread progresses -- and would do so forever. "It was reviewed" is a fact
# about the past and must be recorded as one.
world d6; deliver "$sha1" "stage three"; review $R CHANGES-REQUIRED $sha2
printf '<!-- reviewed-by: %s %s -->
' "$sha1" "$R" >> "$W/docs/project/DELIVERIES.md"
case "$(threads_txt)" in *DELIVERED*) bad "reviewed-by clears a delivery whose REV has moved on" "$(threads_txt)" ;;
  *) ok "reviewed-by clears a delivery whose REV has moved on" ;; esac

# Without the marker the same world still shows the row: the flaw is real, and
# this pins that the marker is what closes it rather than something incidental.
world d7; deliver "$sha1" "stage three"; review $R CHANGES-REQUIRED $sha2
case "$(threads_txt)" in *DELIVERED*) ok "...and without it the delivery is still open" ;;
  *) bad "...and without it the delivery is still open" "$(threads_txt)" ;; esac

# REV-20260811-099 / REV-20260811-100 F1: the full resurface lifecycle, walked
# STATE BY STATE rather than asserted only in its final shape. The historical
# failure is temporal, so a fixture that starts already-retired stays green even
# if the transition or its bookkeeping breaks. Each step generates and asserts
# before the next.
world d8; deliver "$sha1" "phase slice"
# 1. a direct-main delivery starts as reviewer-owned DELIVERED work.
case "$(threads_txt)" in *"${sha1:0:8}"*DELIVERED*) ok "099L step1: a fresh direct-main delivery starts open/DELIVERED" ;;
  *) bad "099L step1: a fresh direct-main delivery starts open/DELIVERED" "$(threads_txt)" ;; esac
# 2. a REV opened AT the delivery sha replaces the DELIVERED row with the REV row.
review $R CHANGES-REQUIRED $sha1
txt="$(threads_txt)"
case "$txt" in *DELIVERED*) bad "099L step2: opening the REV at the delivery sha clears the DELIVERED row" "$txt" ;;
  *) ok "099L step2: opening the REV at the delivery sha clears the DELIVERED row" ;; esac
case "$txt" in *"$R"*) ok "099L step2: ...and the REV row stands in its place" ;;
  *) bad "099L step2: ...and the REV row stands in its place" "$txt" ;; esac
# 3. a follow-up ADVANCES the SAME review's pointer to a later cumulative sha.
#    Without a durable fact the original delivery resurfaces HERE -- the exact
#    historical failure this mechanism exists to remove.
review $R APPROVED $sha2; respond $R IMPLEMENTED $sha2
case "$(threads_txt)" in *"${sha1:0:8}"*DELIVERED*) ok "099L step3: advancing the pointer resurfaces the original delivery until it is retired" ;;
  *) bad "099L step3: advancing the pointer resurfaces the original delivery until it is retired" "$(threads_txt)" ;; esac
# 4. record the durable reviewed-by fact for the ORIGINAL delivery sha.
printf '<!-- reviewed-by: %s %s -->\n' "$sha1" "$R" >> "$W/docs/project/DELIVERIES.md"
# 5. close at the cumulative sha; the original delivery AND the closed REV are gone.
closure $R $sha2
txt="$(threads_txt)"
case "$txt" in *"${sha1:0:8}"*) bad "099L step5: after the advance + closure the retired delivery stays absent" "$txt" ;;
  *) ok "099L step5: after the advance + closure the retired delivery stays absent" ;; esac
case "$txt" in *"$R"*) bad "099L step5: the closed REV is not open either" "$txt" ;;
  *) ok "099L step5: the closed REV is not open either" ;; esac

# Negative control: in that same closed world, a GENUINELY unreviewed delivery
# (a third sha no REV or reviewed-by names) must still show as open -- so the
# retirement is the reviewed-by fact, not "closing a REV silences all deliveries".
deliver "$sha3" "an actually unreviewed delivery"
case "$(threads_txt)" in *"${sha3:0:8}"*DELIVERED*) ok "099L control: a genuinely unreviewed delivery still shows as open" ;;
  *) bad "099L control: a genuinely unreviewed delivery still shows as open" "$(threads_txt)" ;; esac

# ---- commit ids must be CANONICAL, not merely resolvable (REV-080 F1) -------
#
# Resolvability and canonical form are different properties, and the gap
# between them cost a real thread. REV-078's response carried
# `implementation: dc1c038` while the approval carried the full 40-char SHA of
# THE SAME COMMIT. require_commit passed it -- git resolves an unambiguous
# abbreviation -- and then state_of_raw() compared the two header STRINGS,
# found them unequal, and derived IMPLEMENTED from an approval already granted.
# rc=0 throughout, so routing sent the thread back to the reviewer who had
# already done the work.
#
# The discriminating case is therefore NOT "a bad sha is refused". It is "a
# sha that IS the same commit, written short, does not silently mean a
# different one". Everything else here is the same class in the other
# commit-bearing fields, which requirement 4 says must not be left behind.
short1="${sha1:0:7}"
# Prove the premise rather than assume it: if this abbreviation did not resolve
# to sha1, the case below would pass for the wrong reason -- refused as
# unresolvable rather than as non-canonical.
[ "$(git -C "$REPO" rev-parse "$short1" 2>/dev/null)" = "$sha1" ] \
    && ok "premise: the abbreviation resolves to the same commit" \
    || bad "premise: the abbreviation resolves to the same commit" "short=$short1"

world q1; review $R APPROVED $sha1; respond $R IMPLEMENTED $sha1
expect "canonical full SHAs on both sides still reach APPROVED" $R APPROVED

world q2; review $R APPROVED $sha1; respond $R IMPLEMENTED "$short1"
expect "an abbreviated implementation of the SAME commit is refused, not silently IMPLEMENTED" $R FAILED

msg="$(REVIEWCTL_REPO="$W" "$CTL" --generate 2>&1)"
case "$msg" in
  *"$R"*implementation*"$short1"*) ok "the refusal names the REV, the field and the abbreviated value" ;;
  *) bad "the refusal names the REV, the field and the abbreviated value" "$msg" ;;
esac

world q3; review $R APPROVED "$short1"; respond $R IMPLEMENTED $sha1
expect "an abbreviated reviewed-implementation is refused too" $R FAILED

world q4; review $R APPROVED $sha1; respond $R IMPLEMENTED $sha1; closure $R "$short1"
expect "an abbreviated closed-by is refused" $R FAILED

# Not just length: a 40-character value that is not lowercase hex is not an
# object id either, and uppercase would compare unequal to git's own output.
world q5; review $R CHANGES-REQUIRED -; respond $R IMPLEMENTED "$(printf '%s' "$sha1" | tr 'a-f' 'A-F')"
expect "an uppercase 40-char value is refused" $R FAILED

# `-` keeps working in the field the protocol defines it for. Without this the
# canonical-form rule would make the first submission of any thread illegal.
world q6; review $R CHANGES-REQUIRED -; respond $R ACCEPTED -
expect "the literal - stays legal in implementation" $R OPEN

# Requirement 4: the same rule in delivery bookkeeping. These two markers CLEAR
# a delivery by matching its sha as a key, so an abbreviated one clears nothing
# and the delivery stays open forever -- and before this change they were not
# even reachability-checked.
world q7; deliver "$short1" "abbreviated delivery"
REVIEWCTL_REPO="$W" "$CTL" --generate >/dev/null 2>&1 \
    && bad "an abbreviated delivered sha is refused" \
    || ok "an abbreviated delivered sha is refused"

world q8; deliver "$sha1" "stage three"
printf '<!-- no-review-required: %s -->\n' "$short1" >> "$W/docs/project/DELIVERIES.md"
REVIEWCTL_REPO="$W" "$CTL" --generate >/dev/null 2>&1 \
    && bad "an abbreviated no-review-required is refused rather than silently clearing nothing" \
    || ok "an abbreviated no-review-required is refused rather than silently clearing nothing"

world q9; deliver "$sha1" "stage three"
printf '<!-- reviewed-by: %s %s -->\n' "$short1" "$R" >> "$W/docs/project/DELIVERIES.md"
REVIEWCTL_REPO="$W" "$CTL" --generate >/dev/null 2>&1 \
    && bad "an abbreviated reviewed-by is refused" \
    || ok "an abbreviated reviewed-by is refused"


# ==============================================================================
# TRANSACTIONAL WRITERS -- `approve` and `close` (consensus of 2026-08-14).
#
# Every case here is a shape that actually happened, or one the reviewer named as
# a required negative control. The REV-120/121 publication put prose saying
# APPROVED/CLOSED on canonical main while the headers said CHANGES-REQUIRED
# against a superseded implementation, and wrote a person's name where a commit id
# belongs. The writer has to make each of those unspellable.
# ==============================================================================

TIP="$(git -C "$REPO" rev-parse origin/main)"
OLD="$(git -C "$REPO" rev-parse origin/main~3)"

# a world holding one submitted-but-unreviewed REV
txworld() {   # <name>
    world "$1"
    # Use exactly the minimum reviewer header promised by PROTOCOL.md. The
    # transactional writer must derive the canonical response path from REV;
    # an optional legacy `response:` pointer cannot be a hidden precondition.
    printf '<!-- rev: %s -->\n<!-- verdict: CHANGES-REQUIRED -->\n<!-- reviewed-implementation: %s -->\n\n# t\n' \
        "$R" "$OLD" > "$W/docs/internal/reviews/$R.md"
    respond "$R" IMPLEMENTED "$sha1"
}
tx()      { REVIEWCTL_REPO="$W" "$CTL" "$@" >"$TMPD/out" 2>&1; }
revfile() { cat "$W/docs/internal/reviews/$R.md"; }

# A refusal is asserted by its REASON, never by a non-zero exit alone. Without
# this every case below also passes against a build that has no writer at all --
# it refuses the unknown subcommand and looks like a working guard. The negative
# control across an older reviewctl is what exposed that, so the fix is here
# rather than a note admitting it.
refuses() {   # <name> <expected phrase> <args...>
    local name="$1" phrase="$2"; shift 2
    if tx "$@"; then
        bad "$name" "it succeeded"
    elif grep -qF -- "$phrase" "$TMPD/out"; then
        ok "$name"
    else
        bad "$name" "refused for the wrong reason: $(head -1 "$TMPD/out")"
    fi
}

# T1. The happy path has to exist, or every refusal below proves nothing.
txworld t1
if tx approve "$R" --implementation="$sha1" --expected-parent="$TIP" \
   && grep -q '^<!-- verdict: APPROVED -->$' "$W/docs/internal/reviews/$R.md" \
   && grep -q "^<!-- reviewed-implementation: $sha1 -->$" "$W/docs/internal/reviews/$R.md"; then
    ok "approve sets the verdict and the reviewed implementation together"
else
    bad "approve sets the verdict and the reviewed implementation together" "$(cat "$TMPD/out")"
fi

# T2. Replay is idempotent: the same approval twice is a no-op success.
if tx approve "$R" --implementation="$sha1" --expected-parent="$TIP" && grep -q 'already APPROVED' "$TMPD/out"; then
    ok "replaying the same approval is an idempotent no-op"
else
    bad "replaying the same approval is an idempotent no-op" "$(cat "$TMPD/out")"
fi

# T3. THE REV-120/121 SHAPE: approval must name what the response actually submits.
txworld t3
before="$(revfile)"
if tx approve "$R" --implementation="$OLD" --expected-parent="$TIP"; then
    bad "approving a superseded implementation refuses" "it succeeded"
elif [ "$(revfile)" = "$before" ] && grep -q "but the response currently submits" "$TMPD/out"; then
    ok "approving a superseded implementation refuses, and the artifact is byte-identical"
else
    bad "approving a superseded implementation refuses" "the artifact was modified"
fi

# T4. A combined approve+close request has no spelling at all.
txworld t4
refuses "approve refuses --approval-commit, so the two cannot be one request" \
        "approve does not take --approval-commit" \
        approve "$R" --approval-commit="$sha1" --expected-parent="$TIP"
refuses "close refuses --implementation, so the two cannot be one request" \
        "close does not take --implementation" \
        close "$R" --implementation="$sha1" --expected-parent="$TIP"

# T5. closed-by naming a person cannot be produced: the writer only ever writes a
#     validated SHA, and a name is refused at the boundary.
txworld t5
if tx close "$R" --approval-commit="ChatGPT reviewer" --expected-parent="$TIP"; then
    bad "a human name as the approval commit refuses" ""
else
    grep -q 'not a lowercase 40-character commit id' "$TMPD/out" \
        && ok "a human name as the approval commit refuses, by the canonical-SHA rule" \
        || bad "a human name as the approval commit refuses, by the canonical-SHA rule" "$(cat "$TMPD/out")"
fi

# T6. Abbreviated, uppercase and non-existent commit ids all refuse.
refuses "an abbreviated approval commit refuses" "abbreviated commit id" \
        close "$R" --approval-commit="$short1" --expected-parent="$TIP"
refuses "an uppercase approval commit refuses" "not a lowercase 40-character commit id" \
        close "$R" --approval-commit="$(printf '%s' "$sha1" | tr 'a-f' 'A-F')" --expected-parent="$TIP"
refuses "an approval commit that is not a commit refuses" "is not a commit in this repository" \
        close "$R" --approval-commit="0123456789012345678901234567890123456789" --expected-parent="$TIP"

# T7. Closure requires an approval that PROVABLY happened: the named commit must
#     itself carry the APPROVED verdict for this review. A merely reachable commit
#     proves nothing, and that is what left the REV-120 closure underivable.
txworld t7
tx approve "$R" --implementation="$sha1" --expected-parent="$TIP"
if tx close "$R" --approval-commit="$TIP" --expected-parent="$TIP"; then
    bad "closure refuses a commit that did not carry the approval" "it succeeded"
else
    grep -q 'does not carry an APPROVED verdict' "$TMPD/out" \
        && ok "closure refuses a commit that did not carry the approval" \
        || bad "closure refuses a commit that did not carry the approval" "$(cat "$TMPD/out")"
fi
[ -f "$W/docs/internal/reviews/closures/$R.md" ] \
    && bad "that refusal leaves no closure artifact behind" "" \
    || ok "that refusal leaves no closure artifact behind"

# T8. Closing an unapproved review refuses.
txworld t8
refuses "closing a review whose verdict is not APPROVED refuses" "not APPROVED" \
        close "$R" --approval-commit="$sha1" --expected-parent="$TIP"

# T9. THE COMPARE-AND-SWAP: a stale expected parent loses and changes nothing.
txworld t9
before="$(revfile)"
if tx approve "$R" --implementation="$sha1" --expected-parent="$OLD"; then
    bad "a stale expected parent loses the CAS" "it succeeded"
elif [ "$(revfile)" = "$before" ] && grep -q "the published state moved" "$TMPD/out"; then
    ok "a stale expected parent loses the CAS and leaves the artifact untouched"
else
    bad "a stale expected parent loses the CAS" "the artifact was modified"
fi

# T10. Malformed canonical facts -- the response the review names is not there.
txworld t10
rm -f "$W/docs/internal/reviews/responses/$R.md"
before="$(revfile)"
if tx approve "$R" --implementation="$sha1" --expected-parent="$TIP"; then
    bad "an approval with no response artifact refuses" "it succeeded"
elif [ "$(revfile)" = "$before" ] && grep -q "there is nothing to approve" "$TMPD/out"; then
    ok "an approval with no response artifact refuses and mutates nothing"
else
    bad "an approval with no response artifact refuses" "the artifact was modified"
fi

# T11. First review makes the delivery acknowledgement PERMANENT, and advancing
#      reviewed-implementation later does not resurrect it. That header is a
#      moving pointer, so a delivery cleared only by it reappears as unreviewed
#      the moment the thread moves on.
txworld t11
deliver "$sha1" "the submitted delivery"
tx approve "$R" --implementation="$sha1" --expected-parent="$TIP"
grep -q "^<!-- reviewed-by: $sha1" "$W/docs/project/DELIVERIES.md" \
    && ok "first approval writes a permanent reviewed-by for the delivery" \
    || bad "first approval writes a permanent reviewed-by for the delivery" "$(cat "$W/docs/project/DELIVERIES.md")"
respond "$R" IMPLEMENTED "$TIP"
tx approve "$R" --implementation="$TIP" --expected-parent="$TIP"
REVIEWCTL_REPO="$W" "$CTL" --generate >/dev/null 2>&1
grep -q "$sha1" "$W/docs/project/OPEN-THREADS.md" \
    && bad "advancing the thread does not resurrect the earlier delivery" "it is open again" \
    || ok "advancing the thread does not resurrect the earlier delivery"

# T12. Nothing is ever staged. A refusal cannot leave a half-prepared commit
#      because the writer never touches the index -- asserted against the REAL
#      repository index, which is the one a caller would be about to commit.
idx_before="$(git -C "$REPO" diff --cached --name-only | sort)"
txworld t12
tx approve "$R" --implementation="$OLD" --expected-parent="$TIP"
idx_after="$(git -C "$REPO" diff --cached --name-only | sort)"
[ "$idx_before" = "$idx_after" ] \
    && ok "a refused write leaves the git index exactly as it found it" \
    || bad "a refused write leaves the git index exactly as it found it" "the index changed"


# ---- REV-122 F2 and F4 -------------------------------------------------------

# T13. F2: an APPROVED verdict at the named commit is not enough -- it must have
#      approved the implementation the response submits NOW. Otherwise the closure
#      cements approval of something since superseded, which is REV-120's defect
#      wearing a closure's clothes.
#
#      Uses a REAL approval from this repository's history: 211d378 carries
#      `verdict: APPROVED` for REV-20260814-120 against implementation 46c13a6.
#      The world's response is then pointed at a DIFFERENT implementation, so the
#      only thing under test is the implementation comparison.
R120=REV-20260814-120
APPROVAL=211d378628886c0683f817af31454f442dc3ada7
APPROVED_IMPL=46c13a6c132f8ff7428876e6806ee2fd5709a583
world t13
# Deliberately use the protocol's minimum reviewer header. Closure must derive
# the canonical response path exactly as approval and the state generator do.
printf '<!-- rev: %s -->\n<!-- verdict: APPROVED -->\n<!-- reviewed-implementation: %s -->\n\n# t\n' \
    "$R120" "$APPROVED_IMPL" > "$W/docs/internal/reviews/$R120.md"
respond "$R120" IMPLEMENTED "$TIP"
if tx close "$R120" --approval-commit="$APPROVAL" --expected-parent="$TIP"; then
    bad "closure refuses when the approval covered a superseded implementation" "it succeeded"
else
    grep -q 'no longer on the table' "$TMPD/out" \
        && ok "closure refuses when the approval covered a superseded implementation" \
        || bad "closure refuses when the approval covered a superseded implementation" "$(head -1 "$TMPD/out")"
fi

# T13b. CONTROL: the same approval closes cleanly when the response still submits
#       exactly what was approved. Without this, a close that refused everything
#       would pass T13.
respond "$R120" IMPLEMENTED "$APPROVED_IMPL"
tx close "$R120" --approval-commit="$APPROVAL" --expected-parent="$TIP" \
    && ok "the same approval closes cleanly when the implementation still matches (control)" \
    || bad "the same approval closes cleanly when the implementation still matches (control)" "$(cat "$TMPD/out")"

# T14. F4: replaying an approval must still VERIFY, not return early. The first cut
#      answered "nothing to do" over a tree whose derived views had been damaged.
txworld t14
tx approve "$R" --implementation="$sha1" --expected-parent="$TIP"
echo 'tampered' >> "$W/docs/project/OPEN-THREADS.md"
if tx approve "$R" --implementation="$sha1" --expected-parent="$TIP"; then
    grep -q 'derived views verified' "$TMPD/out" \
        && ok "an idempotent replay repairs and verifies rather than returning early" \
        || bad "an idempotent replay repairs and verifies rather than returning early" "$(cat "$TMPD/out")"
else
    bad "an idempotent replay repairs and verifies rather than returning early" "$(cat "$TMPD/out")"
fi
REVIEWCTL_REPO="$W" "$CTL" --verify >/dev/null 2>&1 \
    && ok "...and the tampered view is no longer accepted afterwards" \
    || bad "...and the tampered view is no longer accepted afterwards" ""

# ---- REV-20260907-135 F1 -----------------------------------------------------

# T14b. The SAME property for CLOSURE. tx_close kept the early return that F4
#       removed from tx_approve: it answered "nothing to do" with exit 0 without
#       guarding, regenerating, verifying or reconfirming anything. The reviewer
#       reproduced it on the real published closure of REV-20260904-134 -- valid
#       canonical facts, a damaged ledger, rc=0, and `TAMPERED` still the last
#       line afterwards.
#
#       Built as the mirror of T14 rather than as a new shape: a real approval
#       commit from this repository's history closes cleanly, BOTH derived views
#       are then damaged, and the same close is replayed.
world t14b
printf '<!-- rev: %s -->\n<!-- verdict: APPROVED -->\n<!-- reviewed-implementation: %s -->\n\n# t\n' \
    "$R120" "$APPROVED_IMPL" > "$W/docs/internal/reviews/$R120.md"
respond "$R120" IMPLEMENTED "$APPROVED_IMPL"
tx close "$R120" --approval-commit="$APPROVAL" --expected-parent="$TIP" \
    && ok "the closure replay control starts from a closure that really happened (control)" \
    || bad "the closure replay control starts from a closure that really happened (control)" "$(cat "$TMPD/out")"
printf 'TAMPERED\n' >> "$W/docs/internal/reviews/REVIEW_LEDGER.md"
printf 'tampered\n'  >> "$W/docs/project/OPEN-THREADS.md"
if tx close "$R120" --approval-commit="$APPROVAL" --expected-parent="$TIP"; then
    if grep -q 'derived views verified' "$TMPD/out" \
       && ! grep -q 'TAMPERED' "$W/docs/internal/reviews/REVIEW_LEDGER.md" \
       && ! grep -q 'tampered' "$W/docs/project/OPEN-THREADS.md"; then
        ok "an idempotent CLOSURE replay repairs and verifies rather than returning early"
    else
        bad "an idempotent CLOSURE replay repairs and verifies rather than returning early" \
            "rc=0 but the damage survived: $(tail -1 "$W/docs/internal/reviews/REVIEW_LEDGER.md")"
    fi
else
    bad "an idempotent CLOSURE replay repairs and verifies rather than returning early" "$(cat "$TMPD/out")"
fi
REVIEWCTL_REPO="$W" "$CTL" --verify >/dev/null 2>&1 \
    && ok "...and --verify accepts both views after the closure replay" \
    || bad "...and --verify accepts both views after the closure replay" ""

# T14c. The replay repairs, it does not bless: if the canonical facts cannot be
#       derived at all, the replay must refuse rather than report success. Without
#       this, "regenerate and verify" could be satisfied by a regeneration that
#       silently produced nothing.
world t14c
printf '<!-- rev: %s -->\n<!-- verdict: APPROVED -->\n<!-- reviewed-implementation: %s -->\n\n# t\n' \
    "$R120" "$APPROVED_IMPL" > "$W/docs/internal/reviews/$R120.md"
respond "$R120" IMPLEMENTED "$APPROVED_IMPL"
tx close "$R120" --approval-commit="$APPROVAL" --expected-parent="$TIP" >/dev/null 2>&1
respond REV-20260808-999 IMPLEMENTED "$sha1"        # orphan response: no review artifact
if tx close "$R120" --approval-commit="$APPROVAL" --expected-parent="$TIP"; then
    bad "a closure replay over underivable facts refuses instead of reporting success" "it succeeded"
else
    ok "a closure replay over underivable facts refuses instead of reporting success"
fi

# ==============================================================================
# REV-20260829-125 F1 -- THE ROLLBACK SNAPSHOT MUST PROVE ITSELF
#
# Every case above assumes the transaction's backup exists. tx_guard used to
# run its mkdir/cp/append unchecked, and the writer mutated the live role
# artifact afterwards regardless. A failed snapshot left no file under present/
# and no line under absent/, so tx_restore had no branch that matched, silently
# left the mutation standing, and tx_cleanup then deleted the transaction
# directory. The command exited nonzero -- and the reviewer's artifact had still
# gone from CHANGES-REQUIRED to APPROVED with its implementation pointer moved.
#
# A nonzero exit is not the property. The property is that a refusal leaves the
# role artifact byte-identical, and the next run reads the fact the reviewer
# actually wrote.
#
# Driven by a PATH stub over `cp`, which is how the reviewer reproduced it: the
# real transaction, the real writer, the real generator, and one system call
# made to fail. Each world also carries an ORPHAN RESPONSE so that the generator
# AFTER the mutation refuses -- that is what makes the transaction roll back at
# all, and without it neither control would reach the code it is aiming at.
# ==============================================================================
CPBIN="$TMPD/cpstub"; mkdir -p "$CPBIN"
# Fails a cp whose DESTINATION is inside the transaction snapshot: the backup
# cannot be taken. Everything else is passed to the real cp.
cat > "$CPBIN/cp" <<'CPEOF'
#!/bin/sh
for a in "$@"; do d="$a"; done
case "$d" in *"/present/"*) exit 1 ;; esac
exec /bin/cp "$@"
CPEOF
# Fails a cp whose SOURCE is inside the snapshot: the backup was taken, but
# putting it back is what fails.
cat > "$CPBIN/cp-restore-fails" <<'CPEOF'
#!/bin/sh
for a in "$@"; do case "$a" in *"/present/"*) src=1 ;; esac; break; done
case "${1:-}" in -p) s="${2:-}" ;; *) s="${1:-}" ;; esac
case "$s" in *"/present/"*) exit 1 ;; esac
exec /bin/cp "$@"
CPEOF
# Fails only the DELIVERIES snapshot -- see X3 for why that surface and not the
# ledger.
cat > "$CPBIN/cp-deliveries-fails" <<'CPEOF'
#!/bin/sh
for a in "$@"; do d="$a"; done
case "$d" in *"/present/"*DELIVERIES*) exit 1 ;; esac
exec /bin/cp "$@"
CPEOF
chmod +x "$CPBIN/cp" "$CPBIN/cp-restore-fails" "$CPBIN/cp-deliveries-fails"

orphan() { printf '<!-- rev: REV-20260808-999 -->\n<!-- response-status: IMPLEMENTED -->\n<!-- implementation: - -->\n\n# t\n' > "$W/docs/internal/reviews/responses/REV-20260808-999.md"; }

# ---- X1. the snapshot cannot be taken --------------------------------------
#
# FIVE SURFACES, EACH ABLE TO FAIL ON ITS OWN. The first cut of this case ended
# with an unconditional `ok` after a compound that always evaluated true -- a
# line that recorded a PASS whatever happened, which is worse than no assertion
# at all because it counts. Caught by the reviewer, and it is R6 in this
# project's own error log: a green result is evidence only if you know what it
# should have printed.
#
# The working tree and index are taken from the REAL repository rather than the
# throwaway world, which is not a git checkout. reviewctl's every git call today
# is read-only (rev-parse, cat-file -e, merge-base), so these two are a tripwire
# for a future writer that starts staging, not a restatement of what the others
# already say.
digest() { [ -f "$1" ] && sha256sum -- "$1" | awk '{print $1}' || echo "(absent)"; }
txworld x1; orphan
X1_REV_B="$(digest "$W/docs/internal/reviews/$R.md")"
X1_LED_B="$(digest "$W/docs/internal/reviews/REVIEW_LEDGER.md")"
X1_THR_B="$(digest "$W/docs/project/OPEN-THREADS.md")"
X1_TREE_B="$(git -C "$REPO" status --porcelain | sha256sum | awk '{print $1}')"
X1_IDX_B="$(git -C "$REPO" diff --cached --stat | sha256sum | awk '{print $1}')"

PATH="$CPBIN:$PATH" REVIEWCTL_REPO="$W" "$CTL" approve "$R" \
     --implementation="$sha1" --expected-parent="$TIP" >"$TMPD/out" 2>&1
X1_RC=$?

[ "$X1_RC" -ne 0 ] && ok "X1: a transaction that cannot snapshot refuses" \
                   || bad "X1: a transaction that cannot snapshot refuses" "rc=0"
[ "$(digest "$W/docs/internal/reviews/$R.md")" = "$X1_REV_B" ] \
    && ok "X1: THE ROLE ARTIFACT IS BYTE-IDENTICAL AFTER THE REFUSAL" \
    || bad "X1: THE ROLE ARTIFACT IS BYTE-IDENTICAL AFTER THE REFUSAL" "$(revfile | head -3)"
grep -q '^<!-- verdict: CHANGES-REQUIRED -->$' "$W/docs/internal/reviews/$R.md" \
    && ok "X1: ...still CHANGES-REQUIRED, not APPROVED" \
    || bad "X1: ...still CHANGES-REQUIRED, not APPROVED" "$(revfile | head -3)"
grep -qF -- "refusing to change anything without a way back" "$TMPD/out" \
    && ok "X1: ...and says the snapshot is why" \
    || bad "X1: ...and says the snapshot is why" "$(head -2 "$TMPD/out")"
[ "$(digest "$W/docs/internal/reviews/REVIEW_LEDGER.md")" = "$X1_LED_B" ] \
    && ok "X1: THE LEDGER IS BYTE-IDENTICAL" \
    || bad "X1: THE LEDGER IS BYTE-IDENTICAL" "was $X1_LED_B now $(digest "$W/docs/internal/reviews/REVIEW_LEDGER.md")"
[ "$(digest "$W/docs/project/OPEN-THREADS.md")" = "$X1_THR_B" ] \
    && ok "X1: THE ROUTING VIEW IS BYTE-IDENTICAL" \
    || bad "X1: THE ROUTING VIEW IS BYTE-IDENTICAL" "was $X1_THR_B now $(digest "$W/docs/project/OPEN-THREADS.md")"
[ "$(git -C "$REPO" status --porcelain | sha256sum | awk '{print $1}')" = "$X1_TREE_B" ] \
    && ok "X1: the real working tree is unchanged" \
    || bad "X1: the real working tree is unchanged"
[ "$(git -C "$REPO" diff --cached --stat | sha256sum | awk '{print $1}')" = "$X1_IDX_B" ] \
    && ok "X1: the real index is unchanged" \
    || bad "X1: the real index is unchanged"

# ---- X3. A SURFACE THE WRITER REALLY MUTATES --------------------------------
#
# X1's stub fails whichever guarded file is copied first, so it cannot say which
# surface the stop protected. This one fails the snapshot of DELIVERIES.md --
# a file `approve` genuinely writes, stamping a permanent reviewed-by line -- and
# then proves that same file came through byte-identical.
#
# That pairing is what discriminates. tx_restore can only put back what tx_guard
# managed to copy, so on canonical main the surface whose snapshot failed was
# exactly the one left mutated with no way home. An earlier cut of this case
# aimed at the LEDGER instead and did NOT discriminate, because the ledger is
# written only by --generate, which refuses in this world and therefore never
# moves it on either build. Recorded rather than quietly replaced: a control
# that cannot fail is the thing this whole review round is about.
txworld x3; orphan
printf '<!-- delivered: %s reviewed-by: - -->\n' "$sha1" > "$W/docs/project/DELIVERIES.md"
X3_REV_B="$(digest "$W/docs/internal/reviews/$R.md")"
X3_DEL_B="$(digest "$W/docs/project/DELIVERIES.md")"
cp "$CPBIN/cp-deliveries-fails" "$CPBIN/cp"
PATH="$CPBIN:$PATH" REVIEWCTL_REPO="$W" "$CTL" approve "$R" \
     --implementation="$sha1" --expected-parent="$TIP" >"$TMPD/out3" 2>&1
X3_RC=$?
rm -f "$CPBIN/cp"
[ "$X3_RC" -ne 0 ] && ok "X3: a failed DELIVERIES snapshot stops the transaction" \
                   || bad "X3: a failed DELIVERIES snapshot stops the transaction" "rc=0"
[ "$(digest "$W/docs/project/DELIVERIES.md")" = "$X3_DEL_B" ] \
    && ok "X3: AND THE DELIVERY RECORD IS BYTE-IDENTICAL -- the surface whose snapshot failed" \
    || bad "X3: AND THE DELIVERY RECORD IS BYTE-IDENTICAL -- the surface whose snapshot failed" "$(cat "$W/docs/project/DELIVERIES.md" 2>/dev/null)"
[ "$(digest "$W/docs/internal/reviews/$R.md")" = "$X3_REV_B" ] \
    && ok "X3: ...and so is the role artifact" \
    || bad "X3: ...and so is the role artifact" "$(revfile | head -3)"

# ---- X2. the snapshot was taken, but restoring it fails ---------------------
#
# The other side of the same boundary. tx_restore ignored its own cp failures
# and tx_cleanup deleted the only backup unconditionally, so a half-restored
# tree was reported as a plain refusal and the copy that could have fixed it was
# already gone.
txworld x2; orphan
cp "$CPBIN/cp-restore-fails" "$CPBIN/cp"
X2_BEFORE="$(revfile)"
PATH="$CPBIN:$PATH" REVIEWCTL_REPO="$W" "$CTL" approve "$R" \
     --implementation="$sha1" --expected-parent="$TIP" >"$TMPD/out2" 2>&1
X2_RC=$?
[ "$X2_RC" -ne 0 ] && ok "X2: a transaction whose rollback fails still refuses" \
                   || bad "X2: a transaction whose rollback fails still refuses" "rc=0"
grep -qF "UNRECOVERED:" "$TMPD/out2" \
    && ok "X2: IT NAMES THE PATH IT COULD NOT PUT BACK" \
    || bad "X2: IT NAMES THE PATH IT COULD NOT PUT BACK" "$(cat "$TMPD/out2")"
grep -qF "has been KEPT at" "$TMPD/out2" \
    && ok "X2: ...and says the backup was kept" \
    || bad "X2: ...and says the backup was kept" "$(cat "$TMPD/out2")"
X2_TX="$(sed -n 's/.*has been KEPT at \([^ ]*\).*/\1/p' "$TMPD/out2" | head -1)"
if [ -n "$X2_TX" ] && [ -d "$X2_TX" ]; then
    ok "X2: THE BACKUP DIRECTORY ACTUALLY SURVIVES, AT THE PATH IT NAMED"
else
    bad "X2: THE BACKUP DIRECTORY ACTUALLY SURVIVES, AT THE PATH IT NAMED" "path='$X2_TX'"
fi
rm -rf "$X2_TX" 2>/dev/null || :
rm -f "$CPBIN/cp" "$CPBIN/cp-restore-fails"

# ==============================================================================
# respond -- the Implementer's range writer (PROTOCOL V4.5, 2026-11-12).
# The negative-case matrix (V4.3), one case each: a ref that does not resolve
# (read fails), a missing response (empty), a legacy response with no base
# (partial evidence), a foreign line of history, a wrong artifact, a malformed
# header, a rewrite of a submitted range, and replay. A change between two reads
# and a concurrent run are n/a: the file is read once and written through the same
# snapshot/restore transaction as approve/close; publication is the push.
# ==============================================================================
P0="$(git -C "$REPO" rev-parse origin/main~6)"
P1="$(git -C "$REPO" rev-parse origin/main~3)"
P2="$(git -C "$REPO" rev-parse origin/main~1)"
P3="$(git -C "$REPO" rev-parse origin/main)"
RS=REV-20990101-501
rsworld() {   # <name>: a response with prose and only its rev header
    world "$1"
    printf '<!-- rev: %s -->\n\n# Response\n\nprose that must survive\n' "$RS" > "$W/docs/internal/reviews/responses/$RS.md"
    printf '<!-- rev: %s -->\n<!-- verdict: CHANGES-REQUIRED -->\n<!-- reviewed-implementation: %s -->\n\n# t\n' \
        "$RS" "$P0" > "$W/docs/internal/reviews/$RS.md"
}
rsf()  { cat "$W/docs/internal/reviews/responses/$RS.md"; }
rsrefuses() {   # <name> <phrase> <args...>: refuses for that reason AND leaves the response byte-identical
    local name="$1" phrase="$2" before; shift 2
    before="$(rsf 2>/dev/null)"
    if tx respond "$RS" "$@"; then bad "$name" "it succeeded"
    elif ! grep -qF -- "$phrase" "$TMPD/out"; then bad "$name" "refused for the wrong reason: $(head -1 "$TMPD/out")"
    elif [ "$(rsf 2>/dev/null)" != "$before" ]; then bad "$name" "the response was modified"
    else ok "$name"; fi
}

# RS1. First submission, from short refs: full SHAs, IMPLEMENTED, prose untouched.
rsworld rs1
revbefore="$(cat "$W/docs/internal/reviews/$RS.md")"
if tx respond "$RS" --implementation=origin/main~3 --base=origin/main~6 \
   && [ "$(rsf | sed -n 2,4p)" = "$(printf '<!-- response-status: IMPLEMENTED -->\n<!-- implementation: %s -->\n<!-- base: %s -->' "$P1" "$P0")" ] \
   && rsf | grep -q '^prose that must survive$' \
   && [ "$(cat "$W/docs/internal/reviews/$RS.md")" = "$revbefore" ]; then
    ok "respond RS1: writes status, full implementation and base from refs; prose and the Reviewer's file untouched"
else
    bad "respond RS1: first submission" "$(cat "$TMPD/out"; rsf)"
fi
# RS2. Replay is a no-op.
before="$(rsf)"
if tx respond "$RS" --implementation="$P1" --base="$P0" && grep -q 'nothing to write' "$TMPD/out" && [ "$(rsf)" = "$before" ]; then
    ok "respond RS2: the same submission twice writes nothing"
else
    bad "respond RS2: replay" "$(cat "$TMPD/out")"
fi
# RS3. Resubmission keeps the previous pair; a third keeps both, in order; replay adds no duplicate.
tx respond "$RS" --implementation="$P2" --base="$P1"
tx respond "$RS" --implementation="$P3" --base="$P2"
tx respond "$RS" --implementation="$P3" --base="$P2"
if [ "$(rsf | grep -c '^<!-- submitted: ')" -eq 2 ] \
   && [ "$(rsf | grep '^<!-- submitted: ' | head -1)" = "<!-- submitted: $P0 $P1 -->" ] \
   && [ "$(rsf | grep '^<!-- submitted: ' | tail -1)" = "<!-- submitted: $P1 $P2 -->" ] \
   && rsf | grep -q "^<!-- implementation: $P3 -->$" && rsf | grep -q "^<!-- base: $P2 -->$"; then
    ok "respond RS3: each resubmission keeps the previous range as 'submitted:', once, in order"
else
    bad "respond RS3: resubmission chain" "$(rsf | head -8)"
fi
# RS4-RS11: every doubt refuses, byte-identical.
rsworld rs4
rsrefuses "respond RS4: a ref that does not resolve refuses (read fails)" "does not resolve to a commit" \
    --implementation=no-such-ref-v45 --base="$P0"
rsrefuses "respond RS5: a base that is not an ancestor of the implementation refuses" "is not an ancestor of --implementation" \
    --implementation="$P0" --base="$P3"
tx respond "$RS" --implementation="$P2" --base="$P1"
rsrefuses "respond RS6: an implementation that does not descend from the submitted one refuses (foreign line)" "does not descend from the submitted" \
    --implementation="$P1" --base="$P0"
rsrefuses "respond RS7: changing only the base of a submitted implementation refuses" "changing only the base" \
    --implementation="$P2" --base="$P0"
rsworld rs8
printf '<!-- rev: %s -->\n<!-- response-status: IMPLEMENTED -->\n<!-- implementation: %s -->\n\n# legacy\n' "$RS" "$P1" \
    > "$W/docs/internal/reviews/responses/$RS.md"
rsrefuses "respond RS8: a legacy response with no base cannot be resubmitted (its range is unknown)" "with no base" \
    --implementation="$P3" --base="$P2"
if tx respond "$RS" --implementation="$P1" --base="$P0" && rsf | grep -q "^<!-- base: $P0 -->$" && ! rsf | grep -q '^<!-- submitted: '; then
    ok "respond RS8: ...the same implementation gets its base, with no invented earlier range"
else
    bad "respond RS8: legacy base added" "$(cat "$TMPD/out")"
fi
rsworld rs9
printf '<!-- rev: %s -->\n<!-- implementation: %s -->\n<!-- base: %s -->\n<!-- submitted: %s %s -->\n\n# t\n' \
    "$RS" "$P2" "$P1" "$P0" "$P3" > "$W/docs/internal/reviews/responses/$RS.md"
rsrefuses "respond RS9: an earlier 'submitted:' range off the new implementation's line refuses" "is not an ancestor of" \
    --implementation="$P2" --base="$P1"
rsworld rs10
rm -f "$W/docs/internal/reviews/responses/$RS.md"
if tx respond "$RS" --implementation="$P1" --base="$P0"; then bad "respond RS10: a missing response refuses" "it succeeded"
elif grep -q 'no response at' "$TMPD/out" && [ ! -e "$W/docs/internal/reviews/responses/$RS.md" ]; then
    ok "respond RS10: a missing response refuses and nothing is created (empty)"
else bad "respond RS10: a missing response" "$(cat "$TMPD/out")"; fi
rsworld rs11
printf '<!-- rev: REV-20990101-502 -->\n\n# other\n' > "$W/docs/internal/reviews/responses/$RS.md"
rsrefuses "respond RS11: a response carrying another REV's id refuses (wrong artifact)" "does not carry" \
    --implementation="$P1" --base="$P0"
rsworld rs12
printf '<!-- rev: %s -->\n<!-- implementation: %s -->\n\n# t\n' "$RS" "${P1:0:12}" > "$W/docs/internal/reviews/responses/$RS.md"
rsrefuses "respond RS12: an abbreviated existing implementation header refuses" "is not a full commit id" \
    --implementation="$P3" --base="$P2"
# RS13. The previous range is already written by hand as 'submitted:': the resubmission keeps it once.
rsworld rs13
printf '<!-- rev: %s -->\n<!-- implementation: %s -->\n<!-- base: %s -->\n<!-- submitted: %s %s -->\n\n# t\n' \
    "$RS" "$P1" "$P0" "$P0" "$P1" > "$W/docs/internal/reviews/responses/$RS.md"
if tx respond "$RS" --implementation="$P2" --base="$P1" \
   && [ "$(rsf | grep -c '^<!-- submitted: ')" -eq 1 ] \
   && rsf | grep -q "^<!-- submitted: $P0 $P1 -->$" && rsf | grep -q "^<!-- implementation: $P2 -->$"; then
    ok "respond RS13: a previous range already present as 'submitted:' is kept once (duplicate line)"
else
    bad "respond RS13: duplicate submitted line" "$(rsf | head -8; cat "$TMPD/out")"
fi
# RS14-RS17: --batch writes '<!-- submission: batch -->' (PROTOCOL), so no header is typed by hand
# (WORKFLOW S5). A batch has no review artifact yet: the derived state must accept it.
RB=REV-20990101-B51
rbf() { cat "$W/docs/internal/reviews/responses/$RB.md"; }
rbworld() { world "$1"; printf '<!-- rev: %s -->\n\n# Response\n\nprose that must survive\n' "$RB" > "$W/docs/internal/reviews/responses/$RB.md"; }
rbworld rs14
if tx respond "$RB" --batch --implementation="$P1" --base="$P0" \
   && [ "$(rbf | sed -n 1,5p)" = "$(printf '<!-- rev: %s -->\n<!-- submission: batch -->\n<!-- response-status: IMPLEMENTED -->\n<!-- implementation: %s -->\n<!-- base: %s -->' "$RB" "$P1" "$P0")" ] \
   && rbf | grep -q '^prose that must survive$' \
   && [ "$(state "$RB")" = IMPLEMENTED ]; then
    ok "respond RS14: --batch writes the batch header; the derived state accepts the batch (IMPLEMENTED)"
else
    bad "respond RS14: --batch" "$(cat "$TMPD/out"; rbf | head -6; state "$RB")"
fi
before="$(rbf)"
if tx respond "$RB" --batch --implementation="$P1" --base="$P0" && grep -q 'nothing to write' "$TMPD/out" && [ "$(rbf)" = "$before" ]; then
    ok "respond RS15: the same batch submission twice writes nothing"
else
    bad "respond RS15: batch replay" "$(cat "$TMPD/out")"
fi
tx respond "$RB" --implementation="$P2" --base="$P1"
if [ "$(rbf | grep -c '^<!-- submission: batch -->$')" -eq 1 ] && rbf | grep -q "^<!-- implementation: $P2 -->$"; then
    ok "respond RS16: a resubmission without --batch keeps the batch header, once (old responses unchanged)"
else
    bad "respond RS16: batch header kept" "$(rbf | head -7)"
fi
rsworld rs17
rsrefuses "respond RS17: --batch under a plain REV id refuses, the response untouched" "needs an id REV-YYYYMMDD-BNN" \
    --batch --implementation="$P1" --base="$P0"

# ==============================================================================
# --derive SHA -- the state at one pinned commit (PROTOCOL V4.4, 2026-11-12).
# A throw-away git repository, so the pinned commits, the generator they carry and
# a dirty working tree can all be set up exactly. The caller's generator is $CTL;
# a commit's own generator is whatever that commit carries.
# ==============================================================================
DG="$TMPD/dg"; DX=REV-20990101-601
git init -q -b main "$DG"
dgc() { git -C "$DG" add -A && git -C "$DG" -c user.name=t -c user.email=t@t commit -qm "$1" && git -C "$DG" rev-parse HEAD; }
mkdir -p "$DG/test" "$DG/docs/internal/reviews/responses" "$DG/docs/internal/reviews/closures" "$DG/docs/project"
cp "$CTL" "$DG/test/reviewctl.sh"
C0="$(dgc c0)"
printf '<!-- rev: %s -->\n<!-- verdict: CHANGES-REQUIRED -->\n<!-- reviewed-implementation: - -->\n\n# t\n' "$DX" \
    > "$DG/docs/internal/reviews/$DX.md"
C1="$(dgc c1)"
printf '<!-- rev: %s -->\n<!-- response-status: IMPLEMENTED -->\n<!-- implementation: %s -->\n\n# t\n' "$DX" "$C1" \
    > "$DG/docs/internal/reviews/responses/$DX.md"
C2="$(dgc c2)"
dg()    { REVIEWCTL_REPO="$DG" "$CTL" --derive "$@" > "$TMPD/dout" 2>"$TMPD/derr"; }
dgst()  { awk -F'|' -v r=" $DX " '$2==r {gsub(/^ +| +$/,"",$3); print $3}' "$TMPD/dout"; }
dgrefuses() {   # <name> <phrase> <args...>: nonzero, the reason, and NOTHING on stdout
    local name="$1" phrase="$2"; shift 2
    if dg "$@"; then bad "$name" "it succeeded: $(head -3 "$TMPD/dout")"
    elif [ -s "$TMPD/dout" ]; then bad "$name" "refused but printed a ledger anyway"
    elif ! grep -qF -- "$phrase" "$TMPD/derr"; then bad "$name" "wrong reason: $(head -2 "$TMPD/derr")"
    else ok "$name"; fi
}

# DV1. Each pinned commit gives its own state.
dg "$C1"; s1="$(dgst)"; dg "$C2"; s2="$(dgst)"; cp "$TMPD/dout" "$TMPD/dv1"
[ "$s1" = OPEN ] && [ "$s2" = IMPLEMENTED ] && grep -q "derived at $C2 by its own generator" "$TMPD/derr" \
    && ok "derive DV1: the state is the pinned commit's (c1 OPEN, c2 IMPLEMENTED)" \
    || bad "derive DV1: per-commit state" "c1=$s1 c2=$s2 $(cat "$TMPD/derr")"
# DV2. A dirty working tree is never mixed in.
printf 'garbage\n' > "$DG/docs/internal/reviews/responses/$DX.md"; rm -f "$DG/docs/internal/reviews/$DX.md"
dg "$C2"
grep -q "^| $DX | IMPLEMENTED |" "$TMPD/dv1" && cmp -s "$TMPD/dout" "$TMPD/dv1" && ok "derive DV2: uncommitted changes in the working tree do not reach the derived state" \
    || bad "derive DV2: dirty working tree leaked" "$(diff "$TMPD/dv1" "$TMPD/dout" | head -4)"
git -C "$DG" checkout -q -- . 2>/dev/null || git -C "$DG" restore -q . 2>/dev/null
# DV3. The commit's OWN generator renders it, not the caller's.
sed -i 's|echo "# REVIEW_LEDGER"$|echo "# REVIEW_LEDGER (generator of C3)"|' "$DG/test/reviewctl.sh"
C3="$(dgc c3)"
dg "$C3"; m3=$?; grep -q '^# REVIEW_LEDGER (generator of C3)$' "$TMPD/dout"; h3=$?
dg "$C2"; grep -q 'generator of C3' "$TMPD/dout"; h2=$?
[ "$m3" -eq 0 ] && [ "$h3" -eq 0 ] && [ "$h2" -ne 0 ] \
    && ok "derive DV3: each commit is rendered by its own generator (c3's marker at c3 only)" \
    || bad "derive DV3: own generator" "rc=$m3 c3-marker=$h3 c2-marker=$h2"
# DV4. A ref that is not a commit (read fails).
dgrefuses "derive DV4: a ref that is not a commit refuses, nothing on stdout" "is not a commit" deadbeefdeadbeef
# DV5. A commit with no generator of its own (empty): never fall back to the caller's.
git -C "$DG" rm -q test/reviewctl.sh; C4="$(dgc c4)"
dgrefuses "derive DV5: a commit without its own generator refuses (no fallback to the caller's)" "no test/reviewctl.sh" "$C4"
# DV6. The commit's generator refuses its own artifacts (partial/foreign): fail closed. The
#      response names a commit on a side branch -- reachable from the caller's view of the
#      repository, but not from the pinned commit, which is the vantage point.
git -C "$DG" branch -q side "$C0"
git -C "$DG" -c user.name=t -c user.email=t@t commit -q --allow-empty -m s; git -C "$DG" switch -q side 2>/dev/null
CS="$(git -C "$DG" -c user.name=t -c user.email=t@t commit -q --allow-empty -m side && git -C "$DG" rev-parse HEAD)"
git -C "$DG" switch -q main
git -C "$DG" reset -q --hard "$C3"
printf '<!-- rev: %s -->\n<!-- response-status: IMPLEMENTED -->\n<!-- implementation: %s -->\n\n# t\n' "$DX" "$CS" \
    > "$DG/docs/internal/reviews/responses/$DX.md"
C5="$(dgc c5)"
dgrefuses "derive DV6: artifacts the commit's own generator rejects (a SHA off its line) refuse, nothing on stdout" "refused its own artifacts" "$C5"
# DV7. A view committed at the pinned commit is not trusted: it is derived afresh.
git -C "$DG" reset -q --hard "$C2"
printf '| REV | State |\n|---|---|\n| %s | CLOSED |\n' "$DX" > "$DG/docs/internal/reviews/REVIEW_LEDGER.md"
C6="$(dgc c6)"
dg "$C6"; [ "$(dgst)" = IMPLEMENTED ] && ! grep -q '| CLOSED |' "$TMPD/dout" \
    && ok "derive DV7: a ledger committed at the commit is ignored; the state is derived (IMPLEMENTED, not its CLOSED)" \
    || bad "derive DV7: committed view trusted" "$(cat "$TMPD/dout" | tail -3)"
# DV8. Concurrent derivations share nothing.
( REVIEWCTL_REPO="$DG" "$CTL" --derive "$C2" > "$TMPD/dc1" 2>/dev/null ) &
( REVIEWCTL_REPO="$DG" "$CTL" --derive "$C2" > "$TMPD/dc2" 2>/dev/null ) &
wait
grep -q "^| $DX | IMPLEMENTED |" "$TMPD/dv1" && cmp -s "$TMPD/dc1" "$TMPD/dv1" && cmp -s "$TMPD/dc2" "$TMPD/dv1" \
    && ok "derive DV8: two concurrent derivations give the same ledger" \
    || bad "derive DV8: concurrent derivations differ" "$(diff "$TMPD/dv1" "$TMPD/dc1" | head -3)"
# DV9. The routing view, and argument hygiene.
dg "$C2" --threads; grep -q '^# Open threads' "$TMPD/dout" && grep -q "$DX" "$TMPD/dout" \
    && ok "derive DV9: --threads gives the commit's routing view" \
    || bad "derive DV9: --threads" "$(head -3 "$TMPD/dout")"
dgrefuses "derive DV10: an unknown option refuses" "not '--bogus'" "$C2" --bogus

# ---- W6 design substate (Workflow V5.3; REV-20261128-B01 process follow-up) ---
# Incident: the #1365 design was accepted in a PR comment while the canonical REV
# on main still named the rejected implementation. The routing now follows two
# headers: the response's `design:` and the REV's `design-ruling:`, bound to it.
# D_RI = the rejected implementation; D_D1/D_D2 = designs that descend from it
# (first-parent of main); D_OLD = a commit older than D_RI.
D_OLD="$(git -C "$REPO" rev-parse origin/main~4)"
D_RI="$(git -C "$REPO" rev-parse origin/main~3)"
D_D1="$(git -C "$REPO" rev-parse origin/main~2)"
D_D2="$(git -C "$REPO" rev-parse origin/main~1)"
DR=REV-20990201-601
dworld() {   # <name> <design|-> <ruling line|-> : a rejection of D_RI, plus W6 headers
    world "$1"
    { printf '<!-- rev: %s -->\n<!-- verdict: CHANGES-REQUIRED -->\n<!-- reviewed-implementation: %s -->\n' "$DR" "$D_RI"
      [ "$3" = - ] || printf '<!-- design-ruling: %s -->\n' "$3"
      printf '\n# t\n'; } > "$W/docs/internal/reviews/$DR.md"
    { printf '<!-- rev: %s -->\n<!-- response-status: IMPLEMENTED -->\n<!-- implementation: %s -->\n' "$DR" "$D_RI"
      [ "$2" = - ] || printf '<!-- design: %s -->\n' "$2"
      printf '\n# t\n'; } > "$W/docs/internal/reviews/responses/$DR.md"
}
downer() { awk -F'|' -v r=" $DR " '$2==r {gsub(/^ +| +$/,"",$4); print $4}' "$W/docs/internal/reviews/REVIEW_LEDGER.md" 2>/dev/null; }
dexpect() {   # <name> <state> <owner>
    local got; got="$(state "$DR")"
    if [ "$got" = "$2" ] && [ "$(downer)" = "$3" ]; then ok "$1"; else bad "$1" "want=$2/$3 got=$got/$(downer)"; fi
}
dgate() {   # <name>: the release gate refuses this world's ledger
    if "$REPO/release/review-gate.sh" < "$W/docs/internal/reviews/REVIEW_LEDGER.md" >/dev/null 2>&1; then
        bad "$1" "review-gate passed"; else ok "$1"; fi
}

dworld w6a - -;                          dexpect "W6a: rejection, no design -> OPEN, Claude" OPEN Claude
dworld w6b "$D_D1" -;                    dexpect "W6b: design submitted, no ruling -> DESIGN-REVIEW, Reviewer" DESIGN-REVIEW Reviewer
dgate "W6b: release gate closed on DESIGN-REVIEW"
dworld w6c "$D_D1" "ACCEPTED $D_D1";     dexpect "W6c: ruling ACCEPTED on that design -> DESIGN-ACCEPTED, Claude" DESIGN-ACCEPTED Claude
dgate "W6c: release gate closed on DESIGN-ACCEPTED"
dworld w6d "$D_D1" "ACCEPTED-WITH-CHANGE $D_D1"
dexpect "W6d: ACCEPTED-WITH-CHANGE, verdict still CHANGES-REQUIRED -> Claude" DESIGN-ACCEPTED-WITH-CHANGE Claude
dgate "W6d: release gate closed on DESIGN-ACCEPTED-WITH-CHANGE"
dworld w6e "$D_D1" "REJECTED $D_D1";     dexpect "W6e: ruling REJECTED -> DESIGN-REJECTED, Claude" DESIGN-REJECTED Claude
dgate "W6e: release gate closed on DESIGN-REJECTED"
dworld w6f "$D_D2" "ACCEPTED $D_D1";     dexpect "W6f: a changed design voids the old ruling -> DESIGN-REVIEW" DESIGN-REVIEW Reviewer
# The incident itself: acceptance only in a PR comment = no header on main.
dworld w6g "$D_D1" -
printf '\nW6 design ruling -- ACCEPTED (posted as a PR comment)\n' >> "$W/docs/internal/reviews/$DR.md"
dexpect "W6g: a ruling in prose / a comment routes nothing -> DESIGN-REVIEW" DESIGN-REVIEW Reviewer
dgate "W6g: release gate closed on a prose-only ruling"
dworld w6r "$D_D1" "ACCEPTED $D_D1"
printf '<!-- design-ruling: REJECTED %s -->\n' "$D_D1" >> "$W/docs/internal/reviews/$DR.md"
dexpect "W6r: two design-ruling headers (ambiguous) refuse the derivation" FAILED ""
dworld w6s "$D_D1" -
printf '<!-- design: %s -->\n' "$D_D2" >> "$W/docs/internal/reviews/responses/$DR.md"
dexpect "W6s: two design headers (ambiguous) refuse the derivation" FAILED ""
dworld w6h "$D_OLD" "ACCEPTED $D_OLD";   dexpect "W6h: a design older than the rejected implementation is history -> OPEN" OPEN Claude
dworld w6i "$D_D1" "ACCEPTED";           dexpect "W6i: a malformed ruling (no sha) refuses the derivation" FAILED ""
dworld w6j "$D_D1" "MAYBE $D_D1";        dexpect "W6j: an unknown ruling word refuses the derivation" FAILED ""
# A new implementation after the design leaves W6: the submission waits for review.
dworld w6k "$D_D1" "ACCEPTED $D_D1"
sed -i "s|^<!-- implementation: .* -->$|<!-- implementation: $D_D2 -->|" "$W/docs/internal/reviews/responses/$DR.md"
dexpect "W6k: implementation submitted after the accepted design -> IMPLEMENTED, Reviewer" IMPLEMENTED Reviewer
# Writers: the design header from a ref; the ruling refuses a design not submitted.
dworld w6l - -
R_SAVE="$R"; R="$DR"
if tx design "$DR" --design=origin/main~2 && grep -qx "<!-- design: $D_D1 -->" "$W/docs/internal/reviews/responses/$DR.md"; then
    ok "W6l: design writes the resolved design header"; else bad "W6l: design writer" "$(head -2 "$TMPD/out")"; fi
dexpect "W6l: ...and the ledger routes it to the Reviewer" DESIGN-REVIEW Reviewer
refuses "W6m: design-ruling refuses a design the response does not submit" "rule on the current design" \
    design-ruling "$DR" --ruling=ACCEPTED --design=origin/main~1
refuses "W6n: design-ruling refuses an unknown ruling" "--ruling must be" \
    design-ruling "$DR" --ruling=MAYBE --design=origin/main~2
refuses "W6o: design does not take --ruling" "the ruling is the Reviewer's" \
    design "$DR" --ruling=ACCEPTED --design=origin/main~2
if tx design-ruling "$DR" --ruling=ACCEPTED-WITH-CHANGE --design=origin/main~2 \
   && [ "$(grep -c '^<!-- design-ruling: ' "$W/docs/internal/reviews/$DR.md")" = 1 ]; then
    ok "W6p: design-ruling writes one header"; else bad "W6p: design-ruling writer" "$(head -2 "$TMPD/out")"; fi
dexpect "W6p: ...and the ledger routes back to Claude" DESIGN-ACCEPTED-WITH-CHANGE Claude
tx design "$DR" --design=origin/main~1 >/dev/null
dexpect "W6q: resubmitting a design replaces the header and voids the ruling" DESIGN-REVIEW Reviewer
[ "$(grep -c '^<!-- design: ' "$W/docs/internal/reviews/responses/$DR.md")" = 1 ] \
    && ok "W6q: ...one design header, not two" || bad "W6q: design header count"
R="$R_SAVE"

# ---- W15 RISK-ACCEPTED (Workflow V5.4; REV-20261128-B01, four rounds in one class) -------
# The Owner's acceptance of a named residual on the exact SHA the Reviewer rejected ends the
# routing loop: no one's move, the release gate passes, a new submission reviews normally.
raworld() {   # <name> <risk line|->
    dworld "$1" - -
    [ "$2" = - ] || printf '# Owner decisions\n\n%s\n' "$2" > "$W/docs/project/OWNER-DECISIONS.md"
}
gatepass() {
    if "$REPO/release/review-gate.sh" < "$W/docs/internal/reviews/REVIEW_LEDGER.md" > "$TMPD/gate" 2>&1 \
       && grep -q "risk-accepted: $DR" "$TMPD/gate"; then ok "$1"; else bad "$1" "$(head -2 "$TMPD/gate")"; fi
}
raworld ra1 "<!-- risk-accepted: $DR $D_RI -->"
dexpect "RA1: risk accepted on the rejected SHA -> RISK-ACCEPTED, no one's move" RISK-ACCEPTED "-"
gatepass "RA1: the release gate passes it and names it"
raworld ra2 "<!-- risk-accepted: $DR $D_D1 -->"
dexpect "RA2: an acceptance of another SHA carries nothing -> OPEN, Claude" OPEN Claude
raworld ra3 "<!-- risk-accepted: $DR $D_RI -->"
sed -i "s|^<!-- implementation: .* -->$|<!-- implementation: $D_D2 -->|" "$W/docs/internal/reviews/responses/$DR.md"
dexpect "RA3: a new submission after the acceptance is reviewed as usual -> IMPLEMENTED" IMPLEMENTED Reviewer
raworld ra4 "<!-- risk-accepted: $DR deadbeef -->"
dexpect "RA4: a malformed acceptance refuses the derivation" FAILED ""
raworld ra5 "<!-- risk-accepted: $DR $D_RI -->"
printf '%s\n' "<!-- risk-accepted: $DR $D_RI -->" >> "$W/docs/project/OWNER-DECISIONS.md"
dexpect "RA5: two acceptances of one REV refuse the derivation" FAILED ""
raworld ra6 -
dexpect "RA6: no OWNER-DECISIONS.md at all -> unchanged OPEN" OPEN Claude

# ---- the cost of one verification does not grow with the number of reviews -----------
# 2026-11-28: one verification of 155 reviews started over 7000 processes, 3700 of them
# git (40 s on Linux, 11.5 minutes on the Windows box, E130), because the repository, the
# publication ref and each commit's reachability were asked again for every header. With
# the ancestors listed once, git is asked a fixed number of times. Counted here through a
# git on PATH that logs each call; the old code needed five or more calls per commit header.
GC="$TMPD/gitcount"; mkdir -p "$GC/bin"; REALGIT_C="$(command -v git)"
printf '#!/bin/bash\necho x >> "%s/calls"\nexec "%s" "$@"\n' "$GC" "$REALGIT_C" > "$GC/bin/git"; chmod +x "$GC/bin/git"
gitcalls() {   # <number of reviews> -> git calls of one --generate over that many approved reviews
    local n="$1" i r
    world gc
    for i in $(seq 1 "$n"); do
        r="REV-20260808-$(printf '%03d' "$i")"
        review "$r" APPROVED "$sha2"; respond "$r" IMPLEMENTED "$sha2"
    done
    : > "$GC/calls"
    PATH="$GC/bin:$PATH" REVIEWCTL_REPO="$W" "$CTL" --generate >/dev/null 2>&1 || { echo FAILED; return; }
    wc -l < "$GC/calls" | tr -d ' '
}
G3="$(gitcalls 3)"; G30="$(gitcalls 30)"
case "$G3:$G30" in *FAILED*) bad "git calls: the counted runs derive" "3 reviews: $G3, 30 reviews: $G30" ;; *)
    [ "$G30" -le $((G3 + 4)) ] && ok "git calls: thirty reviews ask git no more than three do" \
        || bad "git calls: thirty reviews ask git no more than three do" "3 reviews: $G3 calls, 30 reviews: $G30 calls"
    [ "$G30" -le 20 ] && ok "git calls: ...and that is a handful, not hundreds" \
        || bad "git calls: ...and that is a handful, not hundreds" "30 reviews: $G30 calls" ;;
esac
# The fast path says only "yes": a commit outside the publication ref is still refused,
# by the unchanged check and with its own words.
world gcx; review $R APPROVED $sha2; respond $R IMPLEMENTED $sha2
REVIEWCTL_PUBREF="$sha1" REVIEWCTL_REPO="$W" "$CTL" --generate > "$TMPD/out" 2>&1 \
    && bad "git calls: a commit outside the publication ref is still refused" "$(cat "$TMPD/out")" \
    || { grep -q "implementation names $sha2, which is a commit but is not reachable from $sha1" "$TMPD/out" \
            && ok "git calls: a commit outside the publication ref is still refused" \
            || bad "git calls: a commit outside the publication ref is still refused" "$(cat "$TMPD/out")"; }

# ---- test/ledger-issue.sh: the "whose move" issue (Workflow V6 S3) --------------------
# The Reviewer answered "next move: Claude" 16 minutes after a submission was on main,
# because the ledger sat in a CI job summary. The issue body must show every row that is
# somebody's move with its action, and must not show a finished row as waiting.
LI="$(dirname "$CTL")/ledger-issue.sh"
world li; review $R CHANGES-REQUIRED $sha1; respond $R IMPLEMENTED $sha1
R2=REV-20260808-002; review $R2 APPROVED $sha2; respond $R2 IMPLEMENTED $sha2
R3=REV-20260808-003; review $R3 CHANGES-REQUIRED $sha1; respond $R3 IMPLEMENTED $sha2
REVIEWCTL_REPO="$W" "$CTL" --generate >/dev/null 2>&1
body="$("$LI" "$W/docs/internal/reviews/REVIEW_LEDGER.md" "$sha2" "a note" 2>&1)"
case "$body" in *"| $R | OPEN | **Claude** | implement and respond | \`${sha1:0:8}\` |"*) ok "issue: a rejection is Claude's move, with the action and the submitted SHA" ;;
  *) bad "issue: a rejection is Claude's move, with the action and the submitted SHA" "$body" ;; esac
case "$body" in *"| $R3 | IMPLEMENTED | **Reviewer** | verify the submitted implementation | \`${sha2:0:8}\` |"*) ok "issue: a submission is the Reviewer's move" ;;
  *) bad "issue: a submission is the Reviewer's move" "$body" ;; esac
case "$(printf '%s\n' "$body" | sed '/<details>/,$d')" in *"$R2"*) bad "issue: an approved row is not in the move table" "$body" ;;
  *) ok "issue: an approved row is not in the move table" ;; esac
case "$body" in *"If \`main\` is no longer \`${sha2:0:8}\`, this table is stale"*) ok "issue: says when it is stale and where to read instead" ;;
  *) bad "issue: says when it is stale and where to read instead" "$body" ;; esac
case "$body" in *"(finished, nobody's move): 1."*) ok "issue: finished rows are counted in one line" ;;
  *) bad "issue: finished rows are counted in one line" "$body" ;; esac
case "$body" in *"= \`${sha2:0:8}\`** (a note)"*"<details><summary>Full ledger</summary>"*"| $R2 | APPROVED | - |"*) ok "issue: names the main SHA and keeps the full ledger folded" ;;
  *) bad "issue: names the main SHA and keeps the full ledger folded" "$body" ;; esac
world li2; review $R APPROVED $sha2; respond $R IMPLEMENTED $sha2
REVIEWCTL_REPO="$W" "$CTL" --generate >/dev/null 2>&1
case "$("$LI" "$W/docs/internal/reviews/REVIEW_LEDGER.md" "$sha2")" in *"**Nobody has a review move.**"*) ok "issue: no open row says so in words" ;;
  *) bad "issue: no open row says so in words" "" ;; esac
echo "not a ledger" > "$TMPD/x.md"
"$LI" "$TMPD/x.md" "$sha2" >/dev/null 2>&1; [ $? -eq 2 ] && ok "issue: an input that is not a ledger is rc 2, no body" || bad "issue: an input that is not a ledger is rc 2, no body" ""
# Open process orders (owner, #1383 2026-12-05): two orders sat on page 2 of a 55-comment
# mailbox. A 35-comment mailbox, the order at comment 33: past any first page of 30.
LED="$W/docs/internal/reviews/REVIEW_LEDGER.md"; MB="$TMPD/mbox.tsv"; T=$'\t'
mbox() {   # [extra lines...] -> 35 comments: 32 FYIs, the order (id 9033), 2 FYIs, then extra
    : > "$MB"
    for i in $(seq 1 35); do
        if [ "$i" -eq 33 ]; then
            printf '9033%s2026-12-05T20:57:24Z%shttps://x/issues/1383#issuecomment-9033%s1%sTo: Claude -- ANSWER-NEEDED%sOwner: patch the | protocol hole%s%s0\n' "$T" "$T" "$T" "$T" "$T" "$T" "$T" >> "$MB"
        else
            printf '%s%s2026-12-05T%02d:00:00Z%shttps://x/c%s%s1%sTo: Reviewer -- FYI%sa note%s%s0\n' "$((9000 + i))" "$T" "$((i % 20))" "$T" "$i" "$T" "$T" "$T" "$T" "$T" >> "$MB"
        fi
    done
    for l in "$@"; do printf '%s\n' "$l" >> "$MB"; done
}
mbox; body="$("$LI" "$LED" "$sha2" "" "$MB" 35)"
case "$body" in *"**Open process orders**"*"| [9033](https://x/issues/1383#issuecomment-9033) | **Claude** | 2026-12-05T20:57 | Owner: patch the / protocol hole |"*) ok "issue V6.3: an order at comment 33 of 35 is in the body, with its link" ;;
  *) bad "issue V6.3: an order at comment 33 of 35 is in the body, with its link" "$body" ;; esac
# The acknowledgement is an explicit `Ack ` line with the order's exact link and a Pull
# Request link of the same repository (Reviewer, #1383 2026-12-05); column 7 holds a
# comment's Ack lines, as the workflow's read selects them.
export ACK_REPO=o/r
OL=https://github.com/o/r/issues/1383#issuecomment-9033 PL=https://github.com/o/r/pull/77
ackcase() {   # <label> <want: acked|open> <ack column>
    mbox "9100${T}2026-12-05T22:00:00Z${T}https://x/c100${T}1${T}To: Reviewer -- FYI${T}x${T}$3"
    local b; b="$("$LI" "$LED" "$sha2" "" "$MB" 36)"
    case "$2:$b" in acked:*"No open process orders"*"36 comments read"*|open:*"[9033]"*) ok "issue V6.3: $1" ;;
        *) bad "issue V6.3: $1" "$b" ;; esac
}
ackcase "an Ack line with the order link and a Pull Request link acknowledges it" acked "Ack $OL -> $PL (merged)"
ackcase "a comment with no Ack line does not, whatever it mentions" open ""
ackcase "an Ack line without a Pull Request link does not" open "Ack $OL, working on it"
ackcase "an Ack line with another repository's Pull Request does not" open "Ack $OL -> https://github.com/x/y/pull/77"
ackcase "an Ack line for another order whose id starts the same does not" open "Ack ${OL}5 -> $PL"
ackcase "an Ack line for an order of another repository does not" open "Ack https://github.com/x/y/issues/1383#issuecomment-9033 -> $PL"
mbox "9100${T}2026-12-05T22:00:00Z${T}https://x/c100${T}0${T}To: Owner -- FYI${T}x${T}Ack $OL -> $PL"
case "$("$LI" "$LED" "$sha2" "" "$MB" 36)" in *"[9033]"*) ok "issue V6.3: an Ack from an untrusted author does not acknowledge" ;;
  *) bad "issue V6.3: an Ack from an untrusted author does not acknowledge" "" ;; esac
mbox "9100${T}2026-12-05T22:00:00Z${T}https://x/c100${T}0${T}To: Claude -- ANSWER-NEEDED${T}a stranger's order${T}${T}0"
case "$("$LI" "$LED" "$sha2" "" "$MB" 36)" in *"stranger"*) bad "issue V6.3: an order from an untrusted author is not listed" "" ;;
  *) ok "issue V6.3: an order from an untrusted author is not listed" ;; esac
mbox
case "$("$LI" "$LED" "$sha2" "" "$MB" 36)" in *"**Mailbox read INCOMPLETE** (35 of 36 comments)"*) ok "issue V6.3: a read with fewer comments than the issue has says INCOMPLETE" ;;
  *) bad "issue V6.3: a read with fewer comments than the issue has says INCOMPLETE" "$("$LI" "$LED" "$sha2" "" "$MB" 36)" ;; esac
case "$(ORDERS_SINCE=2026-12-06T00:00:00Z "$LI" "$LED" "$sha2" "" "$MB" 35)" in *"No open process orders"*) ok "issue V6.3: an order older than ORDERS_SINCE is not listed" ;;
  *) bad "issue V6.3: an order older than ORDERS_SINCE is not listed" "" ;; esac
case "$("$LI" "$LED" "$sha2" "" "$MB" 35)" in *"<details><summary>Full ledger</summary>"*) ok "issue V6.3: the orders section keeps the folded ledger after it" ;;
  *) bad "issue V6.3: the orders section keeps the folded ledger after it" "" ;; esac
# V6.4 (Reviewer and Owner, #1383 2026-12-06): a cycle that stops before its move is done
# leaves an INCOMPLETE checkpoint to itself. It is listed like an order, marked "resume
# first", until the usual Ack line names it with the Pull Request that finished the move.
IL=https://github.com/o/r/issues/1383#issuecomment-9100
inc="9100${T}2026-12-06T10:00:00Z${T}${IL}${T}1${T}To: Reviewer -- INCOMPLETE${T}call budget: REV-20990101-001 @abc, next: write the verdict${T}"
mbox "$inc"
case "$("$LI" "$LED" "$sha2" "" "$MB" 36)" in *"| [9100](${IL}) | **Reviewer** (INCOMPLETE: resume first) | 2026-12-06T10:00 | call budget: REV-20990101-001 @abc, next: write the verdict |"*) ok "issue V6.4: an INCOMPLETE checkpoint is listed, marked resume first" ;;
  *) bad "issue V6.4: an INCOMPLETE checkpoint is listed, marked resume first" "$("$LI" "$LED" "$sha2" "" "$MB" 36)" ;; esac
mbox "$inc" "9101${T}2026-12-06T10:40:00Z${T}https://x/c101${T}1${T}To: Claude -- FYI${T}verdict PR${T}Ack $IL $PL"
case "$("$LI" "$LED" "$sha2" "" "$MB" 37)" in *"[9100]"*) bad "issue V6.4: the Ack with the finishing Pull Request clears the checkpoint" "" ;;
  *) ok "issue V6.4: the Ack with the finishing Pull Request clears the checkpoint" ;; esac
mbox "$inc" "9101${T}2026-12-06T10:40:00Z${T}https://x/c101${T}1${T}To: Claude -- FYI${T}resumed, still working${T}"
case "$("$LI" "$LED" "$sha2" "" "$MB" 37)" in *"[9100]"*) ok "issue V6.4: a later note without the Ack line leaves the checkpoint listed" ;;
  *) bad "issue V6.4: a later note without the Ack line leaves the checkpoint listed" "" ;; esac


# ---- test/review-watchdog.sh: the stall watchdog (Workflow V6.5 S3) ----
# Reviewer, #1383 2026-12-10: eight scheduled cycles in one night were "completed" and wrote
# nothing. PR #1614 review: measure PROGRESS, not mentions (an identical checkpoint every hour
# is no progress), take an edited note's edit time, and watch open orders with no ledger row.
WD="$(dirname "$CTL")/review-watchdog.sh"; WDD="$(mktemp -d)"; WNOW=2099-12-01T12:00:00Z
WR=REV-20991201-B01; WS=abcdef12
printf '%s\n' '| REV | State | Owner | Implementation | Base | Verdict | Action |' '|---|---|---|---|---|---|---|' \
    "| $WR | IMPLEMENTED | Reviewer | ${WS}34567890 | x | - | verify |" \
    '| REV-20991201-B02 | APPROVED | - | 1111111122222222 | x | APPROVED | - |' > "$WDD/led.md"
: > "$WDD/iss.md"
wdc() { local i=0 l; : > "$WDD/c.tsv"; for l in "$@"; do i=$((i + 1)); printf '%s\t%s\thttps://x/c%s\t%s\n' "$i" "${l%%"$T"*}" "$i" "${l#*"$T"}" >> "$WDD/c.tsv"; done; }   # <at><TAB><rest>: the url goes third
wcase() {   # <label> <want: none|text> <activity line or ""> ; mailbox from the last wdc, orders from iss.md
    rm -rf "$WDD/out"; printf '%s' "$3" > "$WDD/a.tsv"; [ -z "$3" ] || echo >> "$WDD/a.tsv"
    "$WD" "$WDD/led.md" "$WDD/c.tsv" "$WDD/a.tsv" "$WDD/iss.md" "$WNOW" "$WDD/out" >/dev/null 2>&1
    local got; got=$(cat "$WDD"/out/*.md 2>/dev/null)
    case "$2:$got" in none:) ok "watchdog V6.5: $1" ;; none:*) bad "watchdog V6.5: $1" "$got" ;;
        *) case "$got" in *"$2"*) ok "watchdog V6.5: $1" ;; *) bad "watchdog V6.5: $1" "$got" ;; esac ;; esac
}
wdc
wcase "a submission untouched for 4 h -> note 1 of 2 to the row's owner" "To: Reviewer -- ANSWER-NEEDED
STALL $WR $WS: its row waits on Reviewer, no progress for 2 h" "2099-12-01T08:00:00Z${T}$WR"
[ "$(ls "$WDD/out")" = "$WR.md" ] && ok "watchdog V6.5: ...one file, for the stalled row only, none for the approved one" \
    || bad "watchdog V6.5: ...one file, for the stalled row only, none for the approved one" "$(ls "$WDD/out")"
wcase "a main change to its files 1 h ago -> no note" none "2099-12-01T11:00:00Z${T}$WR"
wcase "a new head commit of an open Pull Request naming it, 1 h ago -> no note" none "2099-12-01T11:00:00Z${T}Review B01 $WR verdict"
wdc "2099-12-01T11:30:00Z${T}1${T}To: Reviewer -- INCOMPLETE${T}$WR $WS review: next write the verdict${T}"
wcase "a trusted checkpoint naming it 30 min ago -> no note" none "2099-12-01T08:00:00Z${T}$WR"
wdc "2099-12-01T11:30:00Z${T}0${T}To: Reviewer -- INCOMPLETE${T}$WR $WS review${T}"
wcase "the same checkpoint from an untrusted author does not count" "note 1 of 2" "2099-12-01T08:00:00Z${T}$WR"
wdc "2099-12-01T11:30:00Z${T}1${T}To: Claude -- FYI${T}REV-20991201-B011 approved${T}"
wcase "a note naming another REV that starts the same does not count" "note 1 of 2" "2099-12-01T08:00:00Z${T}$WR"
CP="To: Reviewer -- INCOMPLETE${T}$WR $WS review: next read snapsend.sh"
wdc "2099-12-01T08:30:00Z${T}1${T}$CP${T}" "2099-12-01T09:30:00Z${T}1${T}$CP${T}" "2099-12-01T10:30:00Z${T}1${T}$CP${T}" "2099-12-01T11:30:00Z${T}1${T}$CP${T}"
wcase "the SAME checkpoint written every hour for 3.5 h is no progress -> stall" "note 1 of 2" "2099-12-01T08:00:00Z${T}$WR"
wdc "2099-12-01T08:30:00Z${T}1${T}$CP${T}" "2099-12-01T11:30:00Z${T}1${T}To: Reviewer -- INCOMPLETE${T}$WR $WS verdict: next open the verdict PR${T}"
wcase "a checkpoint with a NEW phase 30 min ago is progress -> no note" none "2099-12-01T08:00:00Z${T}$WR"
wdc "2099-12-01T08:30:00Z${T}1${T}To: Reviewer -- INCOMPLETE${T}$WR $WS verdict: next open the PR${T}${T}2099-12-01T11:40:00Z"
wcase "a checkpoint EDITED 20 min ago counts at its edit time -> no note" none "2099-12-01T08:00:00Z${T}$WR"
wdc "2099-12-01T09:00:00Z${T}1${T}To: Reviewer -- ANSWER-NEEDED${T}STALL $WR $WS: no move${T}"
wcase "one stall note 3 h ago -> note 2 of 2" "note 2 of 2 to Reviewer" "2099-12-01T08:00:00Z${T}$WR"
wdc "2099-12-01T10:30:00Z${T}1${T}To: Reviewer -- ANSWER-NEEDED${T}STALL $WR $WS: no move${T}"
wcase "the last stall note 1.5 h ago -> no second note yet" none "2099-12-01T08:00:00Z${T}$WR"
wdc "2099-12-01T08:00:00Z${T}1${T}To: Reviewer -- ANSWER-NEEDED${T}STALL $WR $WS: no move${T}" \
    "2099-12-01T09:00:00Z${T}1${T}To: Reviewer -- ANSWER-NEEDED${T}STALL $WR $WS: no move${T}"
wcase "two stall notes without progress -> the third tells the Owner" "To: Owner -- FYI
STALL $WR $WS: two watchdog notes to Reviewer brought no progress" "2099-12-01T07:00:00Z${T}$WR"
wdc "2099-12-01T08:00:00Z${T}1${T}To: Reviewer -- ANSWER-NEEDED${T}STALL $WR $WS: a${T}" \
    "2099-12-01T09:00:00Z${T}1${T}To: Reviewer -- ANSWER-NEEDED${T}STALL $WR $WS: b${T}" \
    "2099-12-01T09:30:00Z${T}1${T}To: Owner -- FYI${T}STALL $WR $WS: c${T}"
wcase "after three notes for the same REV and SHA -> silence" none "2099-12-01T07:00:00Z${T}$WR"
wdc "2099-12-01T08:00:00Z${T}1${T}To: Reviewer -- ANSWER-NEEDED${T}STALL $WR 99999999: old SHA${T}"
wcase "a stall note for an older submitted SHA does not count toward this one" "note 1 of 2" "2099-12-01T07:00:00Z${T}$WR"
# Open orders with no ledger row (the focused review of a procedure PR, PR #1614 itself).
wdc
printf '%s\n' '| Order | To | Since (UTC) | Says |' '|---|---|---|---|' \
    '| [7578](https://x/c7578) | **Reviewer** | 2099-12-01T07:02 | Workflow V6.5: PR #1614, focused check |' > "$WDD/iss.md"
wcase "an order open 5 h without an Ack, no REV row -> a STALL note for the order" "STALL ORDER-7578 -: the mailbox order 7578 is open without an Ack" "2099-12-01T11:00:00Z${T}$WR"
printf '%s\n' '| [7578](https://x/c7578) | **Reviewer** | 2099-12-01T10:30 | focused check |' > "$WDD/iss.md"
wcase "an order open 1.5 h -> no note" none "2099-12-01T11:00:00Z${T}$WR"
printf '%s\n' '| [7579](https://x/c7579) | **Reviewer** | 2099-12-01T07:00 | STALL REV-1 x: no progress |' \
    '| [7580](https://x/c7580) | **Reviewer** (INCOMPLETE: resume first) | 2099-12-01T07:00 | REV-1 x review |' \
    '| [7581](https://x/c7581) | **Owner** | 2099-12-01T07:00 | a question |' > "$WDD/iss.md"
wcase "the watchdog's own notes, checkpoints and Owner questions are not watched as orders" none "2099-12-01T11:00:00Z${T}$WR"
: > "$WDD/iss.md"
"$WD" "$WDD/led.md" "$WDD/c.tsv" "$WDD/a.tsv" "$WDD/iss.md" "not a time" "$WDD/out" >/dev/null 2>&1
[ "$?" = 2 ] && ok "watchdog V6.5: an unusable time is rc 2, no note" || bad "watchdog V6.5: an unusable time is rc 2, no note" ""
rm -rf "$WDD"
# ---- test/review-merge.sh: a verdict reaches main without waiting (Workflow V6 S3) ----
# Over a stand-in `gh` and a scratch origin. The controls the Reviewer asked for on PR
# #1387: only reviewer-owned files land, and what lands is the tree the gates ran on, on
# the main they ran on, or nothing.
#  - A base that moved must leave main WITHOUT the merge: the first version merged through
#    the API and only reported a moved base afterwards.
#  - What is reviewer-only is read from the tested merge itself: the second version asked
#    the API, whose list is live, while pushing the older tested tree.
RM="$(dirname "$CTL")/review-merge.sh"
RV=REV-20260101-001
RMGREEN="shellcheck-syntax=success graph=success ledger=success release=success awk-from-zero=success discover=success suites=success privileged-reminder=success"
RMRED="shellcheck-syntax=success graph=failure ledger=failure release=success awk-from-zero=success discover=success suites=success privileged-reminder=success"
REALGIT="$(command -v git)"
rmfix() {   # [commands run in the reviewer's branch before its commit] -> origin + work clone on the test merge
    RMO="$TMPD/rm-origin.git"; RMW="$TMPD/rm-work"; RMB="$TMPD/rm-bin"; RML="$TMPD/rm.log"
    rm -rf "$RMO" "$RMW" "$RMB" "$TMPD/rm.raced"; : > "$RML"
    git init -q --bare "$RMO"; git -C "$RMO" symbolic-ref HEAD refs/heads/main
    git init -q "$RMW"; git -C "$RMW" symbolic-ref HEAD refs/heads/main
    git -C "$RMW" config user.email t@example.invalid; git -C "$RMW" config user.name t
    mkdir -p "$RMW/test" "$RMW/docs/internal/reviews/responses" "$RMW/docs/internal/reviews/closures"
    cp "$RM" "$RMW/test/review-merge.sh"; echo old > "$RMW/runtime.sh"
    echo r > "$RMW/docs/internal/reviews/responses/$RV.md"
    git -C "$RMW" add -A; git -C "$RMW" commit -qm base
    git -C "$RMW" remote add origin "$RMO"; git -C "$RMW" push -q origin main; git -C "$RMW" fetch -q origin
    RMMAIN="$(git -C "$RMW" rev-parse HEAD)"
    git -C "$RMW" checkout -q -b review/v1
    echo v > "$RMW/docs/internal/reviews/$RV.md"
    [ -z "${1:-}" ] || ( cd "$RMW" && eval "$1" )
    git -C "$RMW" add -A; git -C "$RMW" commit -q --allow-empty -m verdict; RMHEAD="$(git -C "$RMW" rev-parse HEAD)"
    git -C "$RMW" push -q origin review/v1 "review/v1:refs/pull/7/head"
    # What actions/checkout gives the job: GitHub's test merge of the head into main.
    git -C "$RMW" checkout -q --detach main; git -C "$RMW" merge -q --no-ff -m "Merge $RMHEAD into $RMMAIN" review/v1
    RMTEST="$(git -C "$RMW" rev-parse HEAD)"
    mkdir -p "$RMB"
    # V6.1: RM_COMMENTS = the mailbox bodies `gh api ... --jq` returns (the dedup read);
    # RM_DISPATCH_FAILS = the dispatch of the issue writer fails.
    cat > "$RMB/gh" <<'GH'
#!/bin/bash
echo "gh $*" >> "$RM_LOG"
case "$*" in
    *--jq*) [ -n "${RM_COMMENTS:-}" ] && cat "$RM_COMMENTS" ;;
    "workflow run"*) [ -n "${RM_DISPATCH_FAILS:-}" ] && exit 1 ;;
esac
exit 0
GH
    # A git that lets main move in the last possible moment: just before the push.
    cat > "$RMB/git" <<GIT
#!/bin/bash
if [ -n "\${RM_RACE:-}" ] && [ "\${1:-}" = push ] && [ ! -e "\$RM_RACE" ]; then
    : > "\$RM_RACE"; c="\$(mktemp -d)"
    "$REALGIT" clone -q "\$RM_ORIGIN" "\$c/c" 2>/dev/null && ( cd "\$c/c" && "$REALGIT" config user.email g@example.invalid \\
        && "$REALGIT" config user.name g && echo x > moved.sh && "$REALGIT" add moved.sh \\
        && "$REALGIT" commit -qm "main moved" && "$REALGIT" push -q origin main )
    rm -rf "\$c"
fi
[ -n "\${RM_LSREMOTE_FAILS:-}" ] && [ "\${1:-}" = ls-remote ] && exit 128
exec "$REALGIT" "\$@"
GIT
    chmod +x "$RMB/gh" "$RMB/git"
}
movemain() {   # main gets a commit of its own, after the gates ran
    local c; c="$(mktemp -d)"; git clone -q "$RMO" "$c/c" 2>/dev/null
    ( cd "$c/c" && git config user.email g@example.invalid && git config user.name g && echo x > moved.sh \
        && git add moved.sh && git commit -qm "main moved" && git push -q origin main ); rm -rf "$c"
}
rmrun() {   # [VAR=value ...] [-- head]
    local envs=() h="$RMHEAD"
    while [ $# -gt 0 ]; do case "$1" in --) h="$2"; shift 2 ;; *) envs+=("$1"); shift ;; esac; done
    RMOUT="$(cd "$RMW" && env PATH="$RMB:$PATH" RM_LOG="$RML" RM_ORIGIN="$RMO" GATES="$RMGREEN" "${envs[@]}" ./test/review-merge.sh o/r 7 "$h" 2>&1)"; RMRC=$?
}
omain() { git -C "$RMO" rev-parse -q --verify "main${1:-}" 2>/dev/null; }

rmfix; rmrun
if [ "$RMRC" -eq 0 ] && [ "$(omain ^1)" = "$RMMAIN" ] && [ "$(omain ^2)" = "$RMHEAD" ] \
   && [ "$(omain '^{tree}')" = "$(git -C "$RMW" rev-parse "$RMTEST^{tree}")" ]; then
    ok "review-merge: a reviewer-only Pull Request lands: that head, on the tested main, the tested tree"
else bad "review-merge: a reviewer-only Pull Request lands: that head, on the tested main, the tested tree" "rc=$RMRC $RMOUT"; fi
grep -q 'workflow run ledger-issue.yml' "$RML" && ! grep -qE 'gh (pr|api) ' "$RML" \
    && ok "review-merge: ...by a push, with no merge or file-list call to the API, and the issue writer is dispatched" \
    || bad "review-merge: ...by a push, with no merge or file-list call to the API, and the issue writer is dispatched" "$(cat "$RML")"
[ -z "$(git -C "$RMW" status --porcelain)" ] && [ "$(git -C "$RMW" rev-parse HEAD)" = "$RMTEST" ] \
    && ok "review-merge: ...and the checkout it ran in is left as it was" \
    || bad "review-merge: ...and the checkout it ran in is left as it was" "$(git -C "$RMW" status --porcelain)"

rmfix 'echo c > docs/internal/reviews/closures/REV-20260730-003-ZFS-BACKUP-UX.md'; rmrun
[ "$(omain ^2)" = "$RMHEAD" ] && ok "review-merge: a closure and a long REV name are reviewer-owned too" \
    || bad "review-merge: a closure and a long REV name are reviewer-owned too" "$RMOUT"

nomerge() {   # <label> <expected text> [the commit main must still be] [rc, default 0]
    local want="${3:-$RMMAIN}" wrc="${4:-0}"
    if [ "$RMRC" -eq "$wrc" ] && [ "$(omain)" = "$want" ] && ! grep -qx 'gh workflow run ledger-issue.yml --repo o/r --ref main' "$RML" && printf '%s' "$RMOUT" | grep -q -- "$2"; then ok "$1"
    else bad "$1" "rc=$RMRC main=$(omain) want=$want :: $RMOUT"; fi
}
rmfix 'echo new > runtime.sh'; rmrun
nomerge "review-merge: one path outside the review files -> nothing lands" "not a reviewer-only Pull Request (runtime.sh)"
rmfix "echo r2 > docs/internal/reviews/responses/$RV.md"; rmrun
nomerge "review-merge: a response file is the implementer's -> nothing lands" "not a reviewer-only Pull Request"
rmfix "rm docs/internal/reviews/$RV.md"; rmrun
nomerge "review-merge: a Pull Request that changes nothing -> nothing lands" "changes nothing"
# A file moved from outside into the review directory: with rename detection the list would
# show only its new, reviewer-owned name.
rmfix "rm docs/internal/reviews/$RV.md; git mv runtime.sh docs/internal/reviews/$RV.md"; rmrun
nomerge "review-merge: a runtime file renamed into the review directory -> nothing lands" "not a reviewer-only Pull Request (runtime.sh)"
[ "$(git -C "$RMO" show main:runtime.sh 2>/dev/null)" = old ] && ok "review-merge: ...and main still has the runtime file" \
    || bad "review-merge: ...and main still has the runtime file" "$(git -C "$RMO" ls-tree -r --name-only main)"
# THE STALE LIST (Reviewer's reproduction): the gates ran on a head that changes a runtime
# file; then the branch is replaced by a reviewer-only one. A live file list says "reviewer
# only", and the tested tree, with the runtime change, would be pushed. The list is read
# from the tested merge, so nothing lands.
rmfix 'echo new > runtime.sh'
git -C "$RMW" checkout -q -B review/v1 "$RMMAIN"; echo v2 > "$RMW/docs/internal/reviews/$RV.md"
git -C "$RMW" add -A; git -C "$RMW" commit -qm "verdict only"
git -C "$RMW" push -q -f origin review/v1 "+review/v1:refs/pull/7/head"; git -C "$RMW" checkout -q --detach "$RMTEST"; rmrun
nomerge "review-merge: the branch became reviewer-only after the gates ran -> the older tested tree does not land" "not a reviewer-only Pull Request (runtime.sh)"
[ "$(git -C "$RMO" show main:runtime.sh 2>/dev/null)" = old ] && ok "review-merge: ...and the runtime file on main is untouched" \
    || bad "review-merge: ...and the runtime file on main is untouched" "$(git -C "$RMO" show main:runtime.sh 2>&1)"
# A verdict its author has since replaced does not land either.
rmfix
git -C "$RMW" checkout -q review/v1; echo v2 > "$RMW/docs/internal/reviews/$RV.md"; git -C "$RMW" commit -qam "verdict, second thoughts"
git -C "$RMW" push -q origin review/v1 "review/v1:refs/pull/7/head"; git -C "$RMW" checkout -q --detach "$RMTEST"; rmrun
nomerge "review-merge: the Pull Request head moved on since the gates ran -> PENDING" "PENDING-MERGE: #7 -- the Pull Request head is no longer the tested"
# The checkout must be the test merge of exactly this head, or there is no tested tree.
rmfix; rmrun -- "$RMMAIN"
nomerge "review-merge: a head that is not the one tested -> nothing lands" "this checkout is not the tested merge"
rmfix; git -C "$RMW" checkout -q --detach main; rmrun
nomerge "review-merge: a checkout that is not the test merge -> nothing lands" "this checkout is not the tested merge"
# Main moved after the gates ran: nothing is re-tested here, so nothing lands.
rmfix; movemain; RMMOVED="$(omain)"; rmrun
nomerge "review-merge: main moved since the gates ran -> PENDING, no merge on the new main, rc 1" "PENDING-MERGE: #7 -- main moved since the gates ran" "$RMMOVED" 1
# V6.1: that PENDING reaches the mailbox, once per Pull Request and head.
tr '\n' ' ' < "$RML" | grep -q "gh api -X POST repos/o/r/issues/1383/comments -f body=To: Claude -- ANSWER-NEEDED.*main moved since the gates ran.*review-merge-pending #7 $RMHEAD" \
    && ok "review-merge V6.1: a verdict that cannot land leaves one mailbox note with the reason" \
    || bad "review-merge V6.1: a verdict that cannot land leaves one mailbox note with the reason" "$(cat "$RML")"
printf '%s\n' "<!-- review-merge-pending #7 $RMHEAD -->" > "$TMPD/rm.comments"; : > "$RML"
rmrun RM_COMMENTS="$TMPD/rm.comments"
if [ "$RMRC" -eq 1 ] && ! grep -q -- "-X POST" "$RML" && printf '%s' "$RMOUT" | grep -q 'already has the note'; then
    ok "review-merge V6.1: the same Pull Request and head are not noted twice"
else bad "review-merge V6.1: the same Pull Request and head are not noted twice" "rc=$RMRC :: $(cat "$RML") :: $RMOUT"; fi
# ...and in the last moment, between the check and the push: the push is the
# compare-and-swap, the server refuses it, and main carries no untested merge.
rmfix; rmrun RM_RACE="$TMPD/rm.raced"
if [ "$RMRC" -eq 1 ] && [ -e "$TMPD/rm.raced" ] && [ "$(omain ^1)" = "$RMMAIN" ] && [ -z "$(omain ^2)" ] \
   && ! git -C "$RMO" merge-base --is-ancestor "$RMHEAD" main && printf '%s' "$RMOUT" | grep -q 'PENDING-MERGE: #7 -- the push onto main .* was refused'; then
    ok "review-merge: main moves just before the push -> refused by the server, no untested merge on main"
else bad "review-merge: main moves just before the push -> refused by the server, no untested merge on main" "rc=$RMRC raced=$([ -e "$TMPD/rm.raced" ] && echo y) :: $RMOUT"; fi
grep -qx 'gh workflow run ledger-issue.yml --repo o/r --ref main' "$RML" && bad "review-merge: ...and nothing is dispatched for a merge that did not happen" "$(cat "$RML")" \
    || ok "review-merge: ...and nothing is dispatched for a merge that did not happen"
# A main that does not accept this push at all (a branch rule): automatic landing is off.
rmfix; printf '#!/bin/sh\necho "protected branch hook declined" >&2\nexit 1\n' > "$RMO/hooks/pre-receive"; chmod +x "$RMO/hooks/pre-receive"; rmrun
nomerge "review-merge: a main that refuses the push -> PENDING with the server's reason, rc 1 (V6.1: no green job)" "PENDING-MERGE: #7 -- the push onto main .* was refused: .*protected branch hook declined" "$RMMAIN" 1
tr '\n' ' ' < "$RML" | grep -q -- "-X POST repos/o/r/issues/1383/comments .*protected branch hook declined" \
    && ok "review-merge V6.1: ...and the refusal is in the mailbox with the server's reason" \
    || bad "review-merge V6.1: ...and the refusal is in the mailbox with the server's reason" "$(cat "$RML")"
# V6.1: the paths that need nobody leave the mailbox alone.
rmfix; rmrun
grep -q -- "-X POST" "$RML" && bad "review-merge V6.1: a verdict that lands posts no note" "$(cat "$RML")" \
    || ok "review-merge V6.1: a verdict that lands posts no note"
rmfix "echo new > runtime.sh"; rmrun
grep -q -- "-X POST" "$RML" && bad "review-merge V6.1: a Pull Request that is not reviewer-only posts no note" "$(cat "$RML")" \
    || ok "review-merge V6.1: a Pull Request that is not reviewer-only posts no note"
rmfix
git -C "$RMW" checkout -q review/v1; echo v3 > "$RMW/docs/internal/reviews/$RV.md"; git -C "$RMW" commit -qam "verdict, replaced"
git -C "$RMW" push -q origin review/v1 "review/v1:refs/pull/7/head"; git -C "$RMW" checkout -q --detach "$RMTEST"; rmrun
if [ "$RMRC" -eq 0 ] && ! grep -q -- "-X POST" "$RML"; then ok "review-merge V6.1: a head its author replaced: rc 0, no note (the new head's run decides)"
else bad "review-merge V6.1: a head its author replaced: rc 0, no note (the new head's run decides)" "rc=$RMRC :: $(cat "$RML")"; fi
# Reviewer, #1401: a head that cannot be read is stuck (red, noted), never "replaced" (green).
rmfix; rmrun RM_LSREMOTE_FAILS=1
if [ "$RMRC" -eq 1 ] && [ "$(omain)" = "$RMMAIN" ] && tr '\n' ' ' < "$RML" | grep -q -- "-X POST .*head could not be read"; then
    ok "review-merge V6.1: the Pull Request head cannot be read -> rc 1 and a note, nothing lands"
else bad "review-merge V6.1: the Pull Request head cannot be read -> rc 1 and a note, nothing lands" "rc=$RMRC :: $(cat "$RML") :: $RMOUT"; fi
# ...and a long mailbox that holds the note (pipefail + grep -q falsely said it did not).
rmfix; movemain
{ printf '%s\n' "<!-- review-merge-pending #7 $RMHEAD -->"; yes 'other mailbox comment' | head -n 100000; } > "$TMPD/rm.comments"
rmrun RM_COMMENTS="$TMPD/rm.comments"
if [ "$RMRC" -eq 1 ] && ! grep -q -- "-X POST" "$RML"; then ok "review-merge V6.1: a long mailbox that already has the note gets no second one"
else bad "review-merge V6.1: a long mailbox that already has the note gets no second one" "rc=$RMRC :: $(grep -c -- '-X POST' "$RML") posts"; fi
# The stale ledger: the verdict landed, but the issue writer could not be dispatched.
rmfix; rmrun RM_DISPATCH_FAILS=1
if [ "$RMRC" -eq 1 ] && [ "$(omain ^2)" = "$RMHEAD" ] && printf '%s' "$RMOUT" | grep -q 'ledger issue NOT refreshed'; then
    ok "review-merge V6.1: landed but the issue writer not dispatched: rc 1, said (the ledger issue is stale)"
else bad "review-merge V6.1: landed but the issue writer not dispatched: rc 1, said (the ledger issue is stale)" "rc=$RMRC main^2=$(omain ^2) :: $RMOUT"; fi

# V6.3, the job always runs (owner, #1383 2026-12-05): run 47565116139 failed `graph` and
# `ledger` on a verdict's SHA typo, review-merge was skipped, and nobody was told.
rmfix; rmrun GATES="$RMRED"
if [ "$RMRC" -eq 1 ] && [ "$(omain)" = "$RMMAIN" ] && ! grep -qx 'gh workflow run ledger-issue.yml --repo o/r --ref main' "$RML" \
   && [ "$(grep -c -- '-X POST' "$RML")" -eq 1 ] \
   && tr '\n' ' ' < "$RML" | grep -q "body=To: Reviewer -- ANSWER-NEEDED.*gates not green: graph=failure ledger=failure.*reviewctl.sh --verify.*review-merge-red #7 $RMHEAD"; then
    ok "review-merge V6.3: a reviewer-only head with red gates -> rc 1, nothing lands, one note To: Reviewer naming them"
else bad "review-merge V6.3: a reviewer-only head with red gates -> rc 1, nothing lands, one note To: Reviewer naming them" "rc=$RMRC main=$(omain) :: $(cat "$RML") :: $RMOUT"; fi
# A note posted with the workflow token starts no issue_comment run: the writer is
# dispatched for it, marked reason=note (Reviewer, #1383 2026-12-05).
[ "$(grep -c -- 'workflow run ledger-issue.yml --repo o/r --ref main -f reason=note' "$RML")" -eq 1 ] \
    && ok "review-merge V6.3: ...and the issue writer is dispatched once for the note" \
    || bad "review-merge V6.3: ...and the issue writer is dispatched once for the note" "$(cat "$RML")"
printf '%s\n' "<!-- review-merge-red #7 $RMHEAD -->" > "$TMPD/rm.comments"; : > "$RML"
rmrun GATES="$RMRED" RM_COMMENTS="$TMPD/rm.comments"
if [ "$RMRC" -eq 1 ] && ! grep -q -- "-X POST" "$RML" && ! grep -q 'reason=note' "$RML"; then ok "review-merge V6.3: ...the same head red again gets no second note"
else bad "review-merge V6.3: ...the same head red again gets no second note" "rc=$RMRC :: $(cat "$RML")"; fi
rmfix; rmrun GATES="$RMGREEN"
if [ "$RMRC" -eq 0 ] && [ "$(omain ^2)" = "$RMHEAD" ] && grep -q 'workflow run ledger-issue.yml' "$RML" && ! grep -q -- "-X POST" "$RML"; then
    ok "review-merge V6.3: the corrected head, green -> it lands, the issue writer is dispatched, no note"
else bad "review-merge V6.3: the corrected head, green -> it lands, the issue writer is dispatched, no note" "rc=$RMRC :: $(cat "$RML") :: $RMOUT"; fi
rmfix "echo new > runtime.sh"; rmrun GATES="$RMRED"
if [ "$RMRC" -eq 0 ] && [ "$(omain)" = "$RMMAIN" ] && ! grep -q -- "-X POST" "$RML"; then ok "review-merge V6.3: a red Pull Request that is not reviewer-only is untouched: rc 0, no note"
else bad "review-merge V6.3: a red Pull Request that is not reviewer-only is untouched: rc 0, no note" "rc=$RMRC :: $(cat "$RML")"; fi
rmfix
git -C "$RMW" checkout -q review/v1; echo v4 > "$RMW/docs/internal/reviews/$RV.md"; git -C "$RMW" commit -qam "verdict, corrected"
git -C "$RMW" push -q origin review/v1 "review/v1:refs/pull/7/head"; git -C "$RMW" checkout -q --detach "$RMTEST"; rmrun GATES="$RMRED"
if [ "$RMRC" -eq 0 ] && ! grep -q -- "-X POST" "$RML"; then ok "review-merge V6.3: red gates on a head already replaced -> rc 0, no misleading note"
else bad "review-merge V6.3: red gates on a head already replaced -> rc 0, no misleading note" "rc=$RMRC :: $(cat "$RML")"; fi
rmfix; rmrun GATES="${RMGREEN/suites=success/suites=skipped}"
[ "$RMRC" -eq 0 ] && [ "$(omain ^2)" = "$RMHEAD" ] && ok "review-merge V6.3: an empty selection (suites skipped, discover green) still lands" \
    || bad "review-merge V6.3: an empty selection (suites skipped, discover green) still lands" "rc=$RMRC :: $RMOUT"
rmfix; G="${RMGREEN/suites=success/suites=skipped}"; rmrun GATES="${G/discover=success/discover=failure}"
nomerge "review-merge V6.3: suites skipped because discover failed -> red, nothing lands" "gates not green: discover=failure suites=skipped" "$RMMAIN" 1
rmfix; rmrun GATES="${RMGREEN/release=success/release=cancelled}"
nomerge "review-merge V6.3: a cancelled gate -> red, nothing lands" "gates not green: release=cancelled" "$RMMAIN" 1
rmfix; rmrun GATES=
nomerge "review-merge V6.3: no gate results at all -> nothing lands" "no gate results were passed" "$RMMAIN" 1
grep -q -- "-X POST" "$RML" && bad "review-merge V6.3: ...and no note: the wiring is broken, not the verdict" "$(cat "$RML")"     || ok "review-merge V6.3: ...and no note: the wiring is broken, not the verdict"
rmfix; rmrun RM_DISPATCH_FAILS=1
tr '\n' ' ' < "$RML" | grep -q "body=To: Claude -- ANSWER-NEEDED.*dispatch of ledger-issue.yml failed.*review-merge-refresh #7 $RMHEAD" \
    && ok "review-merge V6.3: landed but the issue writer not dispatched -> one note To: Claude" \
    || bad "review-merge V6.3: landed but the issue writer not dispatched -> one note To: Claude" "$(cat "$RML")"
# discover's question: is a range reviewer-only? (the same allowlist, rename detection off)
rmfix; ( cd "$RMW" && ./test/review-merge.sh --owned-only 'HEAD^1' HEAD ) && ok "review-merge V6.3: --owned-only: a verdict-only range is reviewer-only" \
    || bad "review-merge V6.3: --owned-only: a verdict-only range is reviewer-only" ""
rmfix "echo new > runtime.sh"; ( cd "$RMW" && ./test/review-merge.sh --owned-only 'HEAD^1' HEAD ) && bad "review-merge V6.3: --owned-only: a runtime file is not" "" \
    || ok "review-merge V6.3: --owned-only: a runtime file is not"
rmfix "echo r2 > docs/internal/reviews/responses/$RV.md"; ( cd "$RMW" && ./test/review-merge.sh --owned-only 'HEAD^1' HEAD ) && bad "review-merge V6.3: --owned-only: a response file is not" "" \
    || ok "review-merge V6.3: --owned-only: a response file is not"
( cd "$RMW" && ./test/review-merge.sh --owned-only nosuch HEAD ) 2>/dev/null && bad "review-merge V6.3: --owned-only: a range git cannot diff is not" "" \
    || ok "review-merge V6.3: --owned-only: a range git cannot diff is not"

echo "--------------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
