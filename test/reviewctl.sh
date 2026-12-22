#!/bin/bash
# reviewctl.sh -- REVIEW PROTOCOL V2: derive review state from machine facts.
#
# docs/project/PROTOCOL.md is the agreed design. The short version:
#
#   review / response / closure machine headers
#                 |
#                 v
#         REVIEW_LEDGER.md          <- generated, never typed
#                 |
#                 v
#         OPEN-THREADS.md           <- generated, never typed
#
# Why this exists at all: on 2026-08-07 four reviews were spent on our own
# bookkeeping (stale status, self-contradicting ledger, rule text disagreeing
# with its own checker, two files for one REV). The cause was coordination
# state kept as hand-maintained prose with checkers bolted on to police it.
# Nothing here polices prose. State is derived; a derived table cannot drift
# from the facts it is derived from.
#
#   ./test/reviewctl.sh --derive SHA [--threads]
#                                    the ledger (routing view) of one commit, on stdout --
#                                    the authoritative state since PROTOCOL V4.4; the views
#                                    are not committed
#   ./test/reviewctl.sh --generate   write an uncommitted local copy of both views
#   ./test/reviewctl.sh --verify     refuse unless the artifacts derive cleanly
#   ./test/reviewctl.sh --migrate    one-shot: canonicalise legacy artifacts
#   ./test/reviewctl.sh design REV --design=REF / design-ruling REV --ruling=STATE --design=REF
#                                    W6 design headers (Workflow V5.3)
#
# Principle 17: this manages communication only. It never touches runtime code.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${REVIEWCTL_REPO:-$(cd "$SCRIPT_DIR/.." && pwd)}"
RDIR="$REPO/docs/internal/reviews"
LEDGER="$RDIR/REVIEW_LEDGER.md"
THREADS="$REPO/docs/project/OPEN-THREADS.md"

ERRORS=0
err() { echo "reviewctl: $*" >&2; ERRORS=$((ERRORS+1)); }

# ---- machine-header reader --------------------------------------------------
# Deliberately anchored and whole-line: a header is a fact, not a phrase that
# happens to appear. Anything malformed is left EMPTY so the caller fails
# closed rather than inheriting a half-parsed value.
#
# One process, and it stops at the first match (2026-11-28): this used to be
# `sed -n 's|...|\1|p' | head -1`, two processes for each of the ~1800 header
# reads of one verification. The pattern and the answer (the first matching line)
# are the same.
hdr() {   # <file> <field>
    sed -n "\\|^<!-- $2: *\\([^ ][^>]*[^ ]\\) *-->$|{s||\\1|p;q;}" "$1" 2>/dev/null
}

# ---- commit-bearing headers must name something the reviewer can fetch -----
#
# REV-20260807-067 F1. A header that identifies a commit is a promise that the
# reviewer can fetch, diff and pin exactly the submitted change. A SHA that
# cannot be resolved breaks the one property Protocol V2 exists to provide.
#
# The check is REACHABILITY FROM THE PUBLISHED BRANCH, not mere resolvability,
# and that distinction is the whole finding. The SHA that triggered REV-067
# (c49afd2 on REV-066) DOES resolve in the implementer's clone -- it is a real
# commit, orphaned by a rewrite, whose content was published as 39663b2. A
# `git cat-file -e` check would have passed it and the reviewer would still
# have got "No commit found" from GitHub. Only "is it on the branch the
# reviewer reads" catches that, so that is what this asks.
#
# The publication ref is origin/main when a remote-tracking branch exists, and
# HEAD otherwise (a clone with no remote can still check internal coherence).
# REVIEWCTL_PUBREF may name a prospective publication ref, notably HEAD in PR
# CI. That lets one PR carry both a response and the derived routing views even
# though its implementation commit is, correctly, not reachable from main yet.
# The override changes only the reachability vantage point; canonical
# publication still requires a post-merge read-back from main.
# GITREPO is the PROJECT repository, which is not always $REPO: REVIEWCTL_REPO
# relocates the ARTIFACT tree so the suite can build throwaway layouts, but the
# SHAs in those artifacts always name commits of the project. So resolve git
# from the relocated tree when it happens to be a checkout, and from this
# script's own location otherwise.
GITREPO=""
PUBREF="${REVIEWCTL_PUBREF:-}"
gitrepo() {
    [ -n "$GITREPO" ] && { echo "$GITREPO"; return; }
    if git -C "$REPO" rev-parse --show-toplevel >/dev/null 2>&1; then
        GITREPO="$REPO"
    else
        GITREPO="$SCRIPT_DIR"
    fi
    echo "$GITREPO"
}
pubref() {
    local ref="$PUBREF" g
    g="$(gitrepo)"
    if [ -z "$ref" ]; then
        if git -C "$g" rev-parse --verify -q origin/main >/dev/null 2>&1; then
            ref=origin/main
        else
            ref=HEAD
        fi
    fi
    git -C "$g" rev-parse --verify -q "$ref^{commit}" >/dev/null 2>&1 \
        || { echo "reviewctl: publication ref '$ref' does not resolve to a commit" >&2; return 1; }
    echo "$ref"
}
# gitrepo() is always called as $(gitrepo), in a subshell, so the GITREPO it set
# never came back and every call asked git again: 1346 times in one verification
# of 155 reviews (2026-11-28). Asked once here, in this shell, the answer is
# inherited by every later subshell.
gitrepo >/dev/null

# THE FAST PATH OF REACHABILITY (2026-11-28). One verification asked git about
# ~520 commit headers one by one: is there a repository, what is the publication
# ref, does the commit exist, is it an ancestor -- over 7000 processes, 40 s on
# Linux and 11.5 minutes on the Windows box (E130), in the graph gate, the ledger
# gate, the issue writer and four times in test/impact.
#
# reach_fast answers ONLY "yes". The ancestors of a ref are listed once
# (`git rev-list`), and a commit id found in that list exists and is reachable
# from the ref: exactly what `cat-file -e` followed by `merge-base --is-ancestor`
# establish. Anything not in the list -- a commit that does not exist, one that is
# not reachable, a tag object, a ref that does not resolve, no repository at all --
# is NOT decided here: the caller goes on to the unchanged checks below, which
# produce the same refusals with the same words as before.
declare -A REACH_SET=() REACH_LOADED=()
reach_fast() {   # <ref> <40-hex sha> -> 0 when the sha is an ancestor of the ref (or the ref itself)
    local ref="$1" sha="$2" g c tip
    [ -n "$ref" ] || return 1
    if [ -z "${REACH_LOADED[$ref]:-}" ]; then
        REACH_LOADED[$ref]=1
        g="$(gitrepo)"
        tip="$(git -C "$g" rev-parse --verify -q "$ref^{commit}" 2>/dev/null)" || return 1
        while IFS= read -r c; do REACH_SET["$ref $c"]=1; done < <(git -C "$g" rev-list "$tip" 2>/dev/null)
    fi
    [ -n "${REACH_SET["$ref $sha"]:-}" ]
}
# The publication ref as require_commit would compute it, when it can be read
# without asking git: an explicit REVIEWCTL_PUBREF, or the choice already made.
PUBREF_FAST=""
pubref_fast() {
    [ -n "$PUBREF_FAST" ] || PUBREF_FAST="$(pubref 2>/dev/null)" || PUBREF_FAST=""
    [ -n "$PUBREF_FAST" ]
}

# REV-20260809-080 F1. A commit-bearing header must be CANONICAL before any
# equality decision is made about it, and that is a separate property from
# "does git resolve it".
#
# The failure was real, not synthetic. REV-078's response carried
# `implementation: dc1c038` while the approval carried the full 40-char SHA of
# the SAME commit. require_commit passed it -- git resolves an unambiguous
# abbreviation -- and then state_of_raw() compared the two header STRINGS,
# found them different, and derived IMPLEMENTED from an approval that had
# already been granted. rc=0 throughout. OPEN-THREADS routed the thread back to
# the reviewer, who had already done the work.
#
# Rejection rather than canonicalisation, per the review's stated preference:
# these files are long-lived audit facts, not interactive git input, and an
# abbreviation that is unambiguous today can become ambiguous as the repository
# grows. Canonicalising would also silently rewrite what an artifact says.
canonical_sha() {   # <rev> <field> <value> -> 0 canonical
    local rev="$1" field="$2" sha="$3"
    case "$sha" in
        *[!0-9a-f]*)
            err "$rev: $field names '$sha', which is not a lowercase 40-character commit id -- protocol headers are durable audit facts and must be canonical"
            return 1 ;;
    esac
    if [ "${#sha}" -ne 40 ]; then
        err "$rev: $field names '$sha', an abbreviated commit id (${#sha} chars) -- write the full 40-character SHA, or state equality cannot be decided (REV-20260809-080)"
        return 1
    fi
    return 0
}

require_commit() {   # <rev> <field> <value>
    local rev="$1" field="$2" sha="$3" ref g
    # `-` is the protocol's explicit "no such commit yet", not a broken value.
    [ -z "$sha" ] && return 0
    [ "$sha" = "-" ] && return 0
    canonical_sha "$rev" "$field" "$sha" || return 1
    # A canonical id among the ancestors of the publication ref needs no more
    # questions; everything else takes the unchanged path below.
    if pubref_fast && reach_fast "$PUBREF_FAST" "$sha"; then return 0; fi
    g="$(gitrepo)"
    # No git at all means the claim cannot be checked. Unverifiable is not the
    # same as verified -- the exact confusion REV-20260806-046 removed from the
    # alert-delivery verdict -- so it fails closed and says why.
    if ! git -C "$g" rev-parse --show-toplevel >/dev/null 2>&1; then
        err "$rev: $field names $sha but there is no git repository to resolve it against; refusing to publish an unverifiable commit reference"
        return 1
    fi
    if ! ref="$(pubref)"; then
        err "$rev: cannot validate $field against the publication ref"
        return 1
    fi
    if ! git -C "$g" cat-file -e "${sha}^{commit}" 2>/dev/null; then
        err "$rev: $field names $sha, which is not a commit in this repository"
        return 1
    fi
    if ! git -C "$g" merge-base --is-ancestor "$sha" "$ref" 2>/dev/null; then
        # The hint is not decoration. This refusal has TWO causes and they need
        # opposite fixes: the sha really is orphaned, or the caller is on a
        # branch and validating against the wrong vantage point. Without the
        # second half named here, the message reads as "your delivery is not
        # published yet" and the obvious response is to remove the artifact --
        # which is what happened on 2026-09-01: a correct DELIVERIES entry was
        # reverted because the refusal, read alone, argued for reverting it.
        # impact.sh --verify runs this with REVIEWCTL_PUBREF=HEAD precisely so
        # one PR can carry a response with its derived views; a caller running
        # --generate by hand does not get that unless it says so.
        err "$rev: $field names $sha, which is a commit but is not reachable from $ref -- unpushed, or rewritten and orphaned; point at the published commit that carries the whole delivery. If you are on a branch whose commits are not on main yet, that is expected: validate against the prospective publication ref instead, REVIEWCTL_PUBREF=HEAD (which is what ./test/impact.sh --verify uses)."
        return 1
    fi
    return 0
}

# Protocol V3.8 (Reviewer, PR #1127 F2): approval and closure are two PUBLISHED
# boundaries. require_commit checks against the candidate ref, and under
# REVIEWCTL_PUBREF=HEAD (impact.sh --verify on a PR) an approval commit A and a
# closure B in the SAME unmerged PR are both reachable -- so the candidate check
# alone would let one PR approve and close. A closure's closed-by must therefore
# already be on the canonical published branch, whatever the candidate ref is.
# REVIEWCTL_CANONREF overrides it (tests); without one, a closure fails closed.
canonref() {
    local ref="${REVIEWCTL_CANONREF:-origin/main}" g
    g="$(gitrepo)"
    git -C "$g" rev-parse --verify -q "$ref^{commit}" >/dev/null 2>&1 || return 1
    echo "$ref"
}
require_published() {   # <rev> <field> <sha>
    local rev="$1" field="$2" sha="$3" ref g
    [ -z "$sha" ] || [ "$sha" = "-" ] && return 0
    # The same fast "yes" as in require_commit, against the canonical ref.
    if reach_fast "${REVIEWCTL_CANONREF:-origin/main}" "$sha"; then return 0; fi
    g="$(gitrepo)"
    if ! ref="$(canonref)"; then
        err "$rev: $field names $sha but the canonical published ref (${REVIEWCTL_CANONREF:-origin/main}) does not resolve -- cannot prove the approval was published before the closure; fetch origin/main"
        return 1
    fi
    if ! git -C "$g" merge-base --is-ancestor "$sha" "$ref" 2>/dev/null; then
        err "$rev: $field names $sha, which is not on the published $ref -- approval and closure are two published boundaries (PROTOCOL V3.8): merge the approval first, read it back, then close in a later PR. If the approval was just merged, fetch origin/main."
        return 1
    fi
    return 0
}

# ---- deliveries: direct-main work awaiting a first look --------------------
#
# REV-20260808-070 F4. Under the owner's direct-main exception the implementer
# lands first and the reviewer reviews what landed. But state here is derived
# from REV artifacts ONLY, so a delivery with no REV is invisible: on
# 2026-08-08 OPEN-THREADS.md said "nothing to do" while Stage 3 sat on main
# unreviewed, and the same had been true of Stages 2.1 and 2.2 until the
# reviewer happened to look. "He happened to look" is not a mechanism.
#
# One line per delivery, in docs/project/DELIVERIES.md:
#
#   <!-- delivered: <sha> <what it is> -->
#
# A delivery becomes reviewer-owned work until it is cleared, and clearing is
# explicit and deterministic -- never "it aged out":
#
#   * the reviewer opens a REV whose reviewed-implementation is that sha; or
#   * the reviewer records <!-- no-review-required: <sha> --> in the same file.
#
# The sha is held to the same published-branch reachability rule as an
# implementation sha, for the same reason: a reviewer who cannot fetch it
# cannot review it.
DELIVERIES="$REPO/docs/project/DELIVERIES.md"
declare -a DELIVERED=()
declare -A DELIVERED_WHAT=()
declare -A NO_REVIEW=()

collect_deliveries() {
    [ -f "$DELIVERIES" ] || return 0
    local line sha rest
    while IFS= read -r line; do
        case "$line" in
            '<!-- delivered: '*' -->')
                rest="${line#<!-- delivered: }"; rest="${rest% -->}"
                sha="${rest%% *}"
                [ -n "$sha" ] || continue
                require_commit "delivery" "delivered" "$sha" || true
                DELIVERED+=("$sha")
                DELIVERED_WHAT[$sha]="${rest#"$sha"}" ;;
            '<!-- no-review-required: '*' -->')
                sha="${line#<!-- no-review-required: }"; sha="${sha% -->}"
                # REV-20260809-080 F1, requirement 4: these two markers CLEAR a
                # delivery by matching its sha as an array key, so an
                # abbreviated one silently clears nothing and the delivery
                # stays open forever with no error. Same class as the
                # implementation/reviewed-implementation comparison, and it was
                # not even reachability-checked before.
                [ -n "$sha" ] || continue
                require_commit "delivery" "no-review-required" "$sha" || true
                NO_REVIEW[$sha]=1 ;;
            '<!-- reviewed-by: '*' -->')
                # A delivery that WAS reviewed, recorded explicitly.
                #
                # Found by using the mechanism: clearing originally depended on
                # some REV currently naming the sha in reviewed-implementation.
                # That header is a MOVING POINTER -- the reviewer advances it to
                # each new submission -- so once a thread progressed past the
                # delivered commit, the delivery reappeared as unreviewed and
                # would have done so forever. "It was reviewed" is a fact about
                # the past and has to be recorded as one.
                rest="${line#<!-- reviewed-by: }"; rest="${rest% -->}"
                sha="${rest%% *}"
                [ -n "$sha" ] || continue
                require_commit "delivery" "reviewed-by" "$sha" || true
                NO_REVIEW[$sha]=1 ;;
        esac
    done < "$DELIVERIES"
}

# A delivery is open until a REV names it, or the reviewer waives it.
delivery_open() {   # <sha>
    local rev
    [ -n "${NO_REVIEW[$1]:-}" ] && return 1
    for rev in "${REVS[@]}"; do
        [ "${R_REVIEWED[$rev]:-}" = "$1" ] && return 1
    done
    return 0
}

declare -A R_VERDICT R_REVIEWED R_FILE R_DRULE R_DSHA
declare -A P_STATUS P_IMPL P_FILE P_DESIGN
declare -A C_BY C_FILE
declare -a REVS=()

seen_rev() { local r; for r in "${REVS[@]}"; do [ "$r" = "$1" ] && return 0; done; return 1; }

collect() {
    local f rev
    for f in "$RDIR"/REV-*.md; do
        [ -f "$f" ] || continue
        # No header at all = pre-V2. Frozen by design, not broken: retrofitting
        # headers into reviewer-authored files would be the implementer editing
        # reviewer artifacts (Principle 3). Legacy history stays readable where
        # it is; the ledger describes V2 only.
        rev="$(hdr "$f" rev)"
        [ -z "$rev" ] && continue
        if [ -n "${R_FILE[$rev]:-}" ]; then
            err "duplicate review identity $rev: ${R_FILE[$rev]#$REPO/} and ${f#$REPO/}"
            continue
        fi
        R_FILE[$rev]="$f"
        R_VERDICT[$rev]="$(hdr "$f" verdict)"
        R_REVIEWED[$rev]="$(hdr "$f" reviewed-implementation)"
        require_commit "$rev" reviewed-implementation "${R_REVIEWED[$rev]}" || true
        case "${R_VERDICT[$rev]}" in
            APPROVED|CHANGES-REQUIRED) ;;
            *) err "$rev: verdict '${R_VERDICT[$rev]}' is not APPROVED or CHANGES-REQUIRED" ;;
        esac
        # W6 (Workflow V5.3): the Reviewer's ruling on a submitted design, bound
        # to that design's commit. Malformed = an error, never a ruling.
        R_DRULE[$rev]=""; R_DSHA[$rev]=""
        local dr; dr="$(hdr "$f" design-ruling)"
        # Two rulings are ambiguous, and an ambiguous ruling is no ruling.
        if [ "$(grep -c '^<!-- design-ruling: ' "$f")" -gt 1 ]; then
            err "$rev: more than one design-ruling header in ${f#$REPO/}"; dr=""
        fi
        if [ -n "$dr" ]; then
            case "${dr%% *}" in
                ACCEPTED|ACCEPTED-WITH-CHANGE|REJECTED)
                    if [ "$dr" != "${dr%% *}" ] && [ "${dr#* }" = "${dr##* }" ]; then
                        R_DRULE[$rev]="${dr%% *}"; R_DSHA[$rev]="${dr#* }"
                        require_commit "$rev" design-ruling "${R_DSHA[$rev]}" || true
                    else
                        err "$rev: design-ruling '$dr' is not '<ACCEPTED|ACCEPTED-WITH-CHANGE|REJECTED> <design sha>'"
                    fi ;;
                *) err "$rev: design-ruling '$dr' is not '<ACCEPTED|ACCEPTED-WITH-CHANGE|REJECTED> <design sha>'" ;;
            esac
        fi
        seen_rev "$rev" || REVS+=("$rev")
    done
    for f in "$RDIR"/responses/REV-*.md; do
        [ -f "$f" ] || continue
        rev="$(hdr "$f" rev)"
        [ -z "$rev" ] && continue          # pre-V2, see the note above
        [ -n "${P_FILE[$rev]:-}" ] && { err "duplicate response for $rev"; continue; }
        # PROTOCOL V3.14: a batch submission is the implementer's own request
        # for a verdict on merged work no REV covers. It has no review artifact
        # until the Reviewer writes one under the same id.
        if [ "$(hdr "$f" submission)" = batch ]; then
            case "$rev" in
                REV-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-B[0-9][0-9]) ;;
                *) err "$rev: a batch submission needs an id REV-YYYYMMDD-BNN (${f#$REPO/})" ;;
            esac
        elif [ -z "${R_FILE[$rev]:-}" ]; then
            err "orphan response: ${f#$REPO/} has no review"
        fi
        P_FILE[$rev]="$f"
        P_STATUS[$rev]="$(hdr "$f" response-status)"
        P_IMPL[$rev]="$(hdr "$f" implementation)"
        require_commit "$rev" implementation "${P_IMPL[$rev]}" || true
        P_DESIGN[$rev]="$(hdr "$f" design)"
        [ "$(grep -c '^<!-- design: ' "$f")" -le 1 ] \
            || err "$rev: more than one design header in ${f#$REPO/}"
        require_commit "$rev" design "${P_DESIGN[$rev]}" || true
        seen_rev "$rev" || REVS+=("$rev")
    done
    for f in "$RDIR"/closures/REV-*.md; do
        [ -f "$f" ] || continue
        rev="$(hdr "$f" rev)"
        [ -z "$rev" ] && continue          # pre-V2, see the note above
        [ -n "${C_FILE[$rev]:-}" ] && { err "duplicate closure for $rev"; continue; }
        [ -n "${R_FILE[$rev]:-}" ] || err "orphan closure: ${f#$REPO/} has no review"
        C_FILE[$rev]="$f"
        C_BY[$rev]="$(hdr "$f" closed-by)"
        [ -n "${C_BY[$rev]}" ] || err "$rev: closure artifact has no 'closed-by:'"
        require_commit "$rev" closed-by "${C_BY[$rev]}" && require_published "$rev" closed-by "${C_BY[$rev]}" || true
        seen_rev "$rev" || REVS+=("$rev")
    done
}

# W15 (Workflow V5.4, Owner 2026-11-28: "Niedopuszczalne jest takie kręcenie się wokół
# komina"): the Owner's acceptance of a named residual on an exact submitted SHA, written in
# docs/project/OWNER-DECISIONS.md as
#   <!-- risk-accepted: REV-YYYYMMDD-NNN <implementation sha> -->
# When the Reviewer's CHANGES-REQUIRED is on exactly that SHA, the REV is RISK-ACCEPTED: no
# one's move, release passes, the residual lives in the backlog. A new submission reviews
# normally again; an acceptance of another SHA carries nothing.
declare -A RISK=()
collect_risks() {
    local f="$REPO/docs/project/OWNER-DECISIONS.md" line rev sha
    local re='^<!-- risk-accepted: (REV-[0-9]{8}-[A-Z0-9]+) ([0-9a-f]{40}) -->$'
    [ -f "$f" ] || return 0
    while IFS= read -r line; do
        line="${line%$'\r'}"
        case "$line" in "<!-- risk-accepted: "*) ;; *) continue ;; esac
        if [[ "$line" =~ $re ]]; then
            rev="${BASH_REMATCH[1]}"; sha="${BASH_REMATCH[2]}"
            [ -n "${RISK[$rev]:-}" ] && { err "$rev: more than one risk-accepted line in OWNER-DECISIONS.md"; continue; }
            require_commit "$rev" risk-accepted "$sha" || continue
            RISK[$rev]="$sha"
        else
            err "malformed risk-accepted line in OWNER-DECISIONS.md: '$line' (want '<!-- risk-accepted: REV-... <40-hex sha> -->')"
        fi
    done < "$f"
}

# States are computed ONCE, in the current shell, before anything renders.
#
# The first version called state_of() from inside the render loop, i.e. inside
# a command substitution -- so every err() it raised incremented a counter in a
# subshell that then exited, and an invalid closure produced a ledger with
# rc=0. A generator that fails open is worse than no generator, and this one
# was written to remove exactly that class of bug.
declare -A STATE=()
derive_all() {
    local rev
    for rev in "${REVS[@]}"; do STATE[$rev]="$(state_of_raw "$rev")"; done
    # state_of_raw cannot report errors upward from a subshell, so the invalid
    # combinations are re-checked here, in this shell, where err() sticks.
    for rev in "${REVS[@]}"; do
        if [ "${STATE[$rev]}" = INVALID ]; then
            err "$rev: closure artifact without a matching APPROVED verdict for the submitted implementation"
        fi
    done
}

# ---- Principle 6: deterministic derivation, in this order -------------------
state_of_raw() {   # <rev>  -> echoes STATE
    local rev="$1" v="${R_VERDICT[$1]:-}" ri="${R_REVIEWED[$1]:-}" im="${P_IMPL[$1]:-}"
    if [ -n "${C_FILE[$rev]:-}" ]; then
        # A closure is only valid on top of an approval of the submitted SHA.
        # Without this a closure artifact would be a way to declare victory.
        if [ "$v" = APPROVED ] && [ -n "$im" ] && [ "$ri" = "$im" ]; then
            echo CLOSED; return
        fi
        echo INVALID; return
    fi
    if [ "$v" = APPROVED ]; then
        if [ -n "$im" ] && [ "$ri" = "$im" ]; then echo APPROVED; return; fi
        # Approval that names a different SHA than the one currently submitted
        # is not approval of what is on the table.
        echo IMPLEMENTED; return
    fi
    # The one backward transition the protocol allows: the reviewer looked at
    # exactly this submission and rejected it, so the next move is Claude's.
    # Without this the generated routing would send the reviewer back to the
    # SHA they already rejected, and never route the correction to anyone
    # (REV-20260807-065 F1).
    if [ -n "$im" ] && [ "$ri" = "$im" ]; then
        [ "${RISK[$rev]:-}" = "$im" ] && { echo RISK-ACCEPTED; return; }
        design_state "$rev" "$ri"; return
    fi
    # A rejection of an OLDER sha does not reopen a newer submission: Claude has
    # already advanced, and that newer sha is genuinely awaiting review.
    [ -n "$im" ] && { echo IMPLEMENTED; return; }
    echo OPEN
}

# W6 (Workflow V5.3): after a rejection the next move may be a design round
# instead of code. A design is the response's `design:` commit; it counts only
# when it DESCENDS from the rejected implementation -- a design left over from
# an earlier round, before a later implementation was rejected, is history and
# routes nothing. The ruling counts only when it names exactly that commit: a
# missing, stale (another design) or malformed ruling leaves DESIGN-REVIEW, so
# nothing but the Reviewer's ruling on the current design unlocks code. None of
# these states is APPROVED or CLOSED, so the release gate stays closed for all.
design_state() {   # <rev> <rejected-implementation>  -> echoes STATE
    local rev="$1" ri="$2" d="${P_DESIGN[$1]:-}" g
    if [ -z "$d" ] || [ "$d" = "-" ]; then echo OPEN; return; fi
    g="$(gitrepo)"
    if ! git -C "$g" merge-base --is-ancestor "$ri" "$d" 2>/dev/null || [ "$ri" = "$d" ]; then
        echo OPEN; return
    fi
    if [ "${R_DSHA[$rev]:-}" != "$d" ]; then echo DESIGN-REVIEW; return; fi
    case "${R_DRULE[$rev]:-}" in
        ACCEPTED)             echo DESIGN-ACCEPTED ;;
        ACCEPTED-WITH-CHANGE) echo DESIGN-ACCEPTED-WITH-CHANGE ;;
        REJECTED)             echo DESIGN-REJECTED ;;
        *)                    echo DESIGN-REVIEW ;;
    esac
}

owner_of() {   # <state>
    case "$1" in
        OPEN)        echo "Claude" ;;
        DESIGN-REVIEW) echo "Reviewer" ;;
        RISK-ACCEPTED) echo "-" ;;
        DESIGN-ACCEPTED|DESIGN-ACCEPTED-WITH-CHANGE|DESIGN-REJECTED) echo "Claude" ;;
        IMPLEMENTED) echo "Reviewer" ;;
        # Workflow V6 S5: an approval ends the thread. Until 2026-11-28 this row read
        # "Reviewer / write the closure artifact"; nobody wrote one after 2026-11-22 and
        # five approved packages stood as somebody's move while the release gate passed
        # them all along. A closure still derives CLOSED; nothing waits for it.
        APPROVED)    echo "-" ;;
        CLOSED)      echo "-" ;;
        *)           echo "-" ;;
    esac
}

next_of() {
    case "$1" in
        OPEN)        echo "implement and respond" ;;
        DESIGN-REVIEW) echo "rule on the submitted design (design-ruling header)" ;;
        RISK-ACCEPTED) echo "none -- the Owner accepted the named residual (OWNER-DECISIONS.md); a new submission is reviewed as usual" ;;
        DESIGN-ACCEPTED) echo "implement the accepted design and respond" ;;
        DESIGN-ACCEPTED-WITH-CHANGE) echo "implement the design with the ruled change and respond" ;;
        DESIGN-REJECTED) echo "revise the design and resubmit it" ;;
        IMPLEMENTED) echo "verify the submitted implementation" ;;
        APPROVED)    echo "none -- approved; no closure is needed (Workflow V6 S5)" ;;
        CLOSED)      echo "-" ;;
        *)           echo "INVALID -- see errors above" ;;
    esac
}

render_ledger() {
    echo "# REVIEW_LEDGER"
    echo
    echo "**GENERATED by \`./test/reviewctl.sh --derive SHA\` (a local copy: \`--generate\`). Not committed (PROTOCOL V4.4). Do not edit.**"
    echo "State is derived from the machine headers in the review, response and"
    echo "closure artifacts; editing this file by hand only makes it disagree"
    echo "with them, which is the failure REVIEW PROTOCOL V2 exists to remove."
    echo
    echo "| REV | State | Owner | Implementation | Reviewed | Response | Next |"
    echo "|---|---|---|---|---|---|---|"
    [ "${#REVS[@]}" -eq 0 ] && { echo "| _(no V2 reviews yet)_ | - | - | - | - | - | - |"; return; }
    local rev st
    while IFS= read -r rev; do
        st="${STATE[$rev]}"
        printf '| %s | %s | %s | %s | %s | %s | %s |\n' \
            "$rev" "$st" "$(owner_of "$st")" \
            "${P_IMPL[$rev]:--}" "${R_REVIEWED[$rev]:--}" \
            "$([ -n "${P_FILE[$rev]:-}" ] && echo "responses/$(basename "${P_FILE[$rev]}")" || echo "-")" \
            "$(next_of "$st")"
    done < <(printf '%s\n' "${REVS[@]}" | sort)
}

render_threads() {
    echo "# Open threads"
    echo
    echo "**GENERATED by \`./test/reviewctl.sh --derive SHA --threads\` from REVIEW_LEDGER. Not committed (PROTOCOL V4.4).**"
    echo "Do not edit. Owner decisions that are not reviews live in"
    echo "\`docs/project/OWNER-DECISIONS.md\`."
    echo
    echo "| REV | State | Whose move | Next action |"
    echo "|---|---|---|---|"
    local rev st any=0
    while IFS= read -r rev; do
        [ -n "$rev" ] || continue
        st="${STATE[$rev]}"
        # APPROVED is as finished as CLOSED for routing (Workflow V6 S5).
        [ "$st" = CLOSED ] || [ "$st" = APPROVED ] && continue
        any=1
        printf '| %s | %s | %s | %s |
' "$rev" "$st" "$(owner_of "$st")" "$(next_of "$st")"
    done < <([ "${#REVS[@]}" -gt 0 ] && printf '%s
' "${REVS[@]}" | sort)
    local sha
    for sha in "${DELIVERED[@]+"${DELIVERED[@]}"}"; do
        delivery_open "$sha" || continue
        any=1
        printf '| %s | DELIVERED | Reviewer | review it, or open a REV for it |
'                "${sha:0:8}${DELIVERED_WHAT[$sha]}"
    done
    [ "$any" -eq 1 ] || echo "| _(nothing open)_ | - | - | - |"
    echo
    echo "Closed reviews are in the ledger (\`./test/reviewctl.sh --derive SHA\`)."
}

# =============================================================================
# TRANSACTIONAL LIFECYCLE WRITERS (consensus of 2026-08-14)
#
# REV-120/121 ended with prose on canonical main saying APPROVED and CLOSED while
# the machine headers said CHANGES-REQUIRED against a superseded implementation,
# and with `closed-by` naming a person. The parser refused to derive from that --
# correctly, and far too late, because the contradiction was already published.
#
# --generate cannot prevent it: by the time it runs, someone has already
# hand-edited the facts. So the facts get a writer, and the writer is the only
# thing that has to be right.
#
# The shape is deliberately narrow:
#
#   approve REV --implementation SHA  --expected-parent SHA
#   close   REV --approval-commit SHA --expected-parent SHA
#
# Two operations, never one. A single approve+close call is what produced the
# REV-120/121 state, so the tool cannot express it: `close` requires an approval
# commit that ALREADY exists on the published branch and that provably carried the
# approval, which a combined operation could not have.
#
# Every write is a transaction. Files are snapshotted, mutated, the derived views
# are regenerated and verified by re-invoking this script's own tested paths, and
# any failure restores every byte. The index is never touched at all -- this
# stages nothing, so a refusal cannot leave a half-prepared commit either.
#
# What this does NOT do, and must not be described as doing: it does not gate
# canonical main. Nothing stops a caller from hand-editing and pushing exactly as
# before. That gate is the GitHub branch protection the Owner has yet to enable,
# and until it is measured nobody may call the invariant enforced.
# =============================================================================

TXDIR=""
TX_KEEP=0
# The backup is deleted only when it is provably no longer needed. If
# restoration could not complete, this directory is the ONLY remaining copy of
# the reviewer's facts, and removing it turns a recoverable failure into a lost
# artifact -- REV-20260829-125 F1, second half.
tx_cleanup() {
    [ -n "$TXDIR" ] || return 0
    if [ "$TX_KEEP" -eq 1 ]; then
        echo "reviewctl: the transaction backup has been KEPT at $TXDIR -- it holds the only intact copy of the paths listed above. Restore them by hand from there, then remove it." >&2
    else
        rm -rf "$TXDIR"
    fi
    TXDIR=""
}
tx_die() {   # <message...>
    tx_restore || TX_KEEP=1
    echo "reviewctl: $*" >&2
    tx_cleanup
    exit 1
}

# SNAPSHOT IS A HARD PRECONDITION, NOT A BEST EFFORT.
#
# REV-20260829-125 F1. Every step here used to run unchecked, and the writer
# mutated the live role artifact afterwards regardless. A failed snapshot left
# no file under present/ and no line under absent/, so tx_restore had no branch
# that matched and silently left the mutation standing -- then tx_cleanup
# deleted the transaction directory and the command exited nonzero. Reproduced
# by the reviewer: the command refused, and the artifact still went from
# CHANGES-REQUIRED to APPROVED with its implementation pointer advanced. A
# nonzero exit is not enough, because the next run reads the mutated fact.
#
# A file that does not exist yet is recorded as absent, so restoring means
# deleting it -- a refusal must not leave a closure artifact lying around any
# more than it may leave a half-written one.
#
# A path joins TX_FILES only AFTER its snapshot exists, so tx_restore's
# invariant holds by construction: every entry has either a present/ copy or an
# absent/ record.
declare -a TX_FILES=()
tx_guard() {   # <file...>
    local f rel
    for f in "$@"; do
        rel="${f#$REPO/}"
        if [ -f "$f" ]; then
            mkdir -p "$TXDIR/present/$(dirname "$rel")"                 || tx_die "cannot create the transaction snapshot directory for '$rel' -- refusing to change anything without a way back"
            cp -p "$f" "$TXDIR/present/$rel"                 || tx_die "cannot copy '$f' into the transaction snapshot -- refusing to change anything without a way back"
            [ -f "$TXDIR/present/$rel" ]                 || tx_die "the transaction snapshot of '$f' is not there after copying it -- refusing to change anything without a way back"
        else
            mkdir -p "$TXDIR/absent"                 || tx_die "cannot create the transaction's absent-file directory -- refusing to change anything without a way back"
            printf '%s
' "$f" >> "$TXDIR/absent/list"                 || tx_die "cannot record '$f' as absent in the transaction -- refusing to change anything without a way back"
        fi
        TX_FILES+=("$f")
    done
}
# Returns nonzero if ANY path could not be put back, and names each one. The
# caller keeps the backup on a nonzero return: a half-restored state nobody is
# told about is the exact failure this transaction exists to prevent.
tx_restore() {
    [ -n "$TXDIR" ] || return 0
    local f rel bad=0
    for f in "${TX_FILES[@]:-}"; do
        [ -n "$f" ] || continue
        rel="${f#$REPO/}"
        if [ -f "$TXDIR/present/$rel" ]; then
            if ! cp -p "$TXDIR/present/$rel" "$f"; then
                echo "reviewctl: UNRECOVERED: '$f' could not be restored from $TXDIR/present/$rel" >&2
                bad=1
            fi
        elif [ -f "$TXDIR/absent/list" ] && grep -qxF "$f" "$TXDIR/absent/list"; then
            if ! rm -f "$f"; then
                echo "reviewctl: UNRECOVERED: '$f' did not exist before this run and could not be removed again" >&2
                bad=1
            fi
        fi
    done
    return "$bad"
}

tx_sha_ok() {   # <label> <value> -- canonical AND reachable, or refuse
    local label="$1" sha="$2" g ref
    case "$sha" in
        '') tx_die "$label is required and must be a full 40-character commit id" ;;
        *[!0-9a-f]*) tx_die "$label names '$sha', which is not a lowercase 40-character commit id -- protocol headers are durable audit facts and must be canonical" ;;
    esac
    [ "${#sha}" -eq 40 ] || tx_die "$label names '$sha', an abbreviated commit id (${#sha} chars) -- write the full 40-character SHA, or state equality cannot be decided"
    g="$(gitrepo)"
    git -C "$g" rev-parse --show-toplevel >/dev/null 2>&1 \
        || tx_die "$label names $sha but there is no git repository to resolve it against; refusing to write an unverifiable commit reference"
    git -C "$g" cat-file -e "${sha}^{commit}" 2>/dev/null \
        || tx_die "$label names $sha, which is not a commit in this repository"
    ref="$(pubref)" || tx_die "cannot validate $label against the publication ref"
    git -C "$g" merge-base --is-ancestor "$sha" "$ref" 2>/dev/null \
        || tx_die "$label names $sha, which is a commit but is not reachable from $ref -- unpushed, or rewritten and orphaned"
}

# The compare-and-swap half. `--expected-parent` is the caller's statement of the
# published state it computed its request against; if the branch has moved, the
# request was computed against facts that no longer hold and it loses.
tx_expect_parent() {   # <sha>
    local sha="$1" g ref tip
    tx_sha_ok "--expected-parent" "$sha"
    g="$(gitrepo)"; ref="$(pubref)"
    tip="$(git -C "$g" rev-parse "$ref" 2>/dev/null)"
    [ "$tip" = "$sha" ] || tx_die "--expected-parent names $sha but $ref is at ${tip:-<unknown>} -- the published state moved after this request was computed; recompute it against the current head rather than publishing against a stale one"
}

tx_rev_id() {   # <rev>
    case "$1" in
        REV-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9]) ;;
        REV-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-B[0-9][0-9]) ;;   # V3.14 batch submission
        *) tx_die "'$1' is not a REV id (expected REV-YYYYMMDD-NNN, or REV-YYYYMMDD-BNN for a batch)" ;;
    esac
}

# Replace exactly one machine header in place, or refuse. Never touches prose:
# the sed is anchored to the whole header line, so nothing else in the file can
# match, and a missing header is a refusal rather than an append.
tx_set_header() {   # <file> <field> <value>
    local f="$1" field="$2" val="$3" tmp
    grep -q "^<!-- $field: .* -->$" "$f" \
        || tx_die "$f has no '$field' machine header to set -- refusing to invent one in a role artifact"
    tmp="$TXDIR/h.$$"
    sed "s|^<!-- $field: .* -->$|<!-- $field: $val -->|" "$f" > "$tmp" || tx_die "could not rewrite $field in $f"
    cat "$tmp" > "$f"
}

# Regenerate and verify through this script's own tested paths, in a child
# process so nothing here inherits half-collected state.
tx_regenerate_and_verify() {
    local out
    if ! out="$("$0" --generate 2>&1)"; then
        tx_die "the transition does not derive cleanly, so it is not published: $(printf '%s' "$out" | head -3 | tr '\n' ' ')"
    fi
    "$0" --verify >/dev/null 2>&1 \
        || tx_die "generated views do not agree with the artifacts after the write -- refusing to leave a state that --verify would reject"
}

# REV-122 F3, accepted and answered honestly rather than papered over.
#
# --expected-parent was a preflight observation: checked once at the start, so the
# branch could move while the tool worked and the result would be published on top
# of facts it never saw. Re-checking at the end closes most of that window -- but
# NOT all of it, and the remainder cannot be closed here at all.
#
# This tool writes files. It does not publish. The real compare-and-swap is the
# push: `git push` without --force is refused when the remote ref has moved, which
# is an atomic test-and-set performed by the server. So the honest design is that
# this narrows the window and the push holds the property, and the tool says so
# instead of claiming a CAS it cannot perform.
tx_reconfirm_parent() {   # <sha>
    local sha="$1" g ref tip
    g="$(gitrepo)"; ref="$(pubref)"
    tip="$(git -C "$g" rev-parse "$ref" 2>/dev/null)"
    [ "$tip" = "$sha" ] || tx_die "$ref moved from $sha to ${tip:-<unknown>} while this transition was being written -- nothing is published, and the write has been rolled back; recompute against the new head"
}

tx_begin() {
    TXDIR="$(mktemp -d)" || { echo "reviewctl: mktemp failed" >&2; exit 1; }
    TX_FILES=()
}

tx_approve() {   # <rev> <impl-sha> <expected-parent>
    local rev="$1" impl="$2" parent="$3"
    tx_rev_id "$rev"
    local rfile="$RDIR/$rev.md"
    [ -f "$rfile" ] || tx_die "$rev: no review artifact at ${rfile#$REPO/}"
    tx_sha_ok "--implementation" "$impl"
    tx_expect_parent "$parent"

    # Approval names the response's CURRENT implementation, never an older one.
    # This is the REV-120 failure in one line: the closure prose approved 46c13a6
    # while the header still pointed at the round-1 SHA.
    local pfile pimpl
    # Response filenames are canonical by Principle 4. Do not require the
    # optional legacy `response:` pointer: it is absent from the protocol's
    # minimum reviewer header, and the generator already discovers the same
    # canonical file by REV identity. Requiring it only in the writer made a
    # state that generated as IMPLEMENTED impossible to approve.
    pfile="$RDIR/responses/$rev.md"
    [ -f "$pfile" ] || tx_die "$rev: canonical response ${pfile#$REPO/} does not exist -- there is nothing to approve"
    pimpl="$(hdr "$pfile" implementation)"
    [ -n "$pimpl" ] || tx_die "$rev: the response carries no implementation header -- nothing has been submitted to approve"
    [ "$pimpl" = "$impl" ] || tx_die "$rev: --implementation is $impl but the response currently submits $pimpl -- approve what was submitted, or ask for a resubmission"

    # Idempotent replay: the same approval twice is a no-op WRITE -- but never a
    # no-op check.
    #
    # REV-122 F4: the first cut returned success here before regenerating or
    # verifying anything, so a replay over a tree whose derived views had since
    # been damaged reported "nothing to do" and left the damage in place. Replay
    # must be idempotent in its effect, not blind to the state it is replaying
    # onto. So the write is skipped and the verification is not.
    if [ "$(hdr "$rfile" verdict)" = "APPROVED" ] && [ "$(hdr "$rfile" reviewed-implementation)" = "$impl" ]; then
        tx_guard "$LEDGER" "$THREADS"
        tx_regenerate_and_verify
        tx_reconfirm_parent "$parent"
        echo "reviewctl: $rev is already APPROVED at $impl -- no write needed; derived views verified"
        return 0
    fi

    tx_guard "$rfile" "$DELIVERIES" "$LEDGER" "$THREADS"
    tx_set_header "$rfile" verdict APPROVED
    tx_set_header "$rfile" reviewed-implementation "$impl"

    # First review makes the delivery acknowledgement PERMANENT. reviewed-implementation
    # is a moving pointer, so a delivery cleared only by it reappears as unreviewed
    # the moment the thread advances -- the defect REV-20260809-080 already fixed
    # for the reader. The writer must not recreate it.
    if [ -f "$DELIVERIES" ] && grep -q "^<!-- delivered: $impl " "$DELIVERIES" \
       && ! grep -q "^<!-- reviewed-by: $impl" "$DELIVERIES"; then
        printf '<!-- reviewed-by: %s reviewed under %s -->\n' "$impl" "$rev" >> "$DELIVERIES"
    fi

    tx_regenerate_and_verify
    tx_reconfirm_parent "$parent"
    echo "reviewctl: $rev APPROVED at $impl (parent $parent)"
    echo "reviewctl: nothing is published yet -- the compare-and-swap is the push, which the server refuses if $(pubref) has moved."
    echo 'reviewctl: commit the result -- "close" will require that commit id.'
}

tx_close() {   # <rev> <approval-commit> <expected-parent>
    local rev="$1" acommit="$2" parent="$3"
    tx_rev_id "$rev"
    local rfile="$RDIR/$rev.md"
    [ -f "$rfile" ] || tx_die "$rev: no review artifact at ${rfile#$REPO/}"
    tx_sha_ok "--approval-commit" "$acommit"
    tx_expect_parent "$parent"

    [ "$(hdr "$rfile" verdict)" = "APPROVED" ] \
        || tx_die "$rev: verdict is '$(hdr "$rfile" verdict)', not APPROVED -- a closure without an approval is exactly the state that made REV-120/121 underivable"

    # The named commit must PROVABLY be the approval: at that commit the review
    # already said APPROVED for the implementation it still names. A closure that
    # merely points at some reachable commit proves nothing.
    local g shown approved_impl
    g="$(gitrepo)"
    shown="$(git -C "$g" show "$acommit:docs/internal/reviews/$rev.md" 2>/dev/null \
             | sed -n 's|^<!-- verdict: *\([^ ][^>]*[^ ]\) *-->$|\1|p' | head -1)"
    [ "$shown" = "APPROVED" ] \
        || tx_die "$rev: --approval-commit $acommit does not carry an APPROVED verdict for this review (it says '${shown:-<no header>}') -- name the commit that published the approval"

    # REV-122 F2: an APPROVED verdict at that commit is not enough. It must have
    # approved THE SAME implementation the response submits now, or the closure
    # cements an approval of something else -- which is REV-120's defect wearing a
    # closure's clothes. The response is re-read here rather than trusted from the
    # review file, because reviewed-implementation is a moving pointer and the
    # question is what is on the table now.
    approved_impl="$(git -C "$g" show "$acommit:docs/internal/reviews/$rev.md" 2>/dev/null \
                     | sed -n 's|^<!-- reviewed-implementation: *\([^ ][^>]*[^ ]\) *-->$|\1|p' | head -1)"
    local rpath rimpl
    # Same canonical-path rule as approval: `response:` is not part of the
    # minimum reviewer header and cannot be a hidden prerequisite for closing
    # a state the generator and approval writer both accept.
    rpath="docs/internal/reviews/responses/$rev.md"
    rimpl="$(hdr "$REPO/$rpath" implementation)"
    [ -n "$rimpl" ] || tx_die "$rev: the response carries no implementation header, so there is nothing a closure can be checked against"
    [ "$approved_impl" = "$rimpl" ] \
        || tx_die "$rev: --approval-commit $acommit approved implementation '${approved_impl:-<none>}', but the response submits '$rimpl' -- closing here would record approval of something that is no longer on the table; approve the current implementation first"

    local cdir="$RDIR/closures" cfile="$RDIR/closures/$rev.md"
    # Idempotent replay, on the same terms as approval (REV-135 F1). The write is
    # skipped because the closure fact is already published; the CHECKS are not,
    # because the derived views can have been damaged since -- by a partial manual
    # edit, a merge conflict, or an interrupted publication -- while the canonical
    # facts stayed valid. The early return that used to live here answered
    # "nothing to do" with exit 0 over exactly that state, so a damaged ledger or
    # routing view was blessed as a healthy publication.
    if [ -f "$cfile" ] && [ "$(hdr "$cfile" closed-by)" = "$acommit" ]; then
        tx_guard "$LEDGER" "$THREADS"
        tx_regenerate_and_verify
        tx_reconfirm_parent "$parent"
        echo "reviewctl: $rev is already closed by $acommit -- no write needed; derived views verified"
        return 0
    fi
    [ -f "$cfile" ] && tx_die "$rev: a closure already exists naming $(hdr "$cfile" closed-by) -- refusing to overwrite a published closure with a different one"

    tx_guard "$cfile" "$LEDGER" "$THREADS"
    mkdir -p "$cdir"
    {
        printf '<!-- rev: %s -->\n' "$rev"
        printf '<!-- closed-by: %s -->\n' "$acommit"
        printf '\n# Closure — %s\n\n' "$rev"
        printf 'APPROVED and CLOSED. The approval is commit `%s`; the implementation it\n' "$acommit"
        printf 'approved is `%s`.\n\n' "$(hdr "$rfile" reviewed-implementation)"
        printf 'Written by `reviewctl close`. Reviewer prose may be added below this line;\n'
        printf 'the machine headers above are the durable facts.\n'
    } > "$cfile"

    tx_regenerate_and_verify
    tx_reconfirm_parent "$parent"
    echo "reviewctl: $rev CLOSED by $acommit (parent $parent)"
    echo "reviewctl: nothing is published yet -- the compare-and-swap is the push, which the server refuses if $(pubref) has moved."
}

# ---- respond: the Implementer's range writer (PROTOCOL V4.5) -----------------
#
#   respond REV [--batch] --implementation=REF --base=REF
#
# --batch also writes '<!-- submission: batch -->' (PROTOCOL): the Implementer's own
# submission that no review artifact precedes, so the header is never typed by hand
# (WORKFLOW S5). Only under an id REV-YYYYMMDD-BNN, as the derivation requires. Without
# --batch an existing batch header is kept as it is.
#
# Writes the response's machine headers from resolved Git refs, so nobody types a
# SHA into a header (E129, twice on 2026-11-12) and a resubmission cannot narrow
# `base:` and lose its earlier range (REV-20261112-195 F4g). It writes ONLY
# responses/<REV>.md -- never the Reviewer's artifact -- and only its header lines:
#   <!-- response-status: IMPLEMENTED -->
#   <!-- implementation: <sha> -->
#   <!-- base: <sha> -->
#   <!-- submitted: <base> <implementation> -->   one per earlier range, kept
# On a resubmission the previous pair moves into a `submitted:` line by itself.
# Every doubt refuses with the file byte-identical: a ref that does not resolve, a
# base that is not an ancestor of the implementation, an implementation that does
# not descend from the previous one or from an earlier submitted one (that range
# would be dropped by the coverage gate), a previous implementation with no base
# (its range is unknown), or a malformed header. The implementation need not be on
# the published branch yet -- the response is normally written before the merge --
# so this checks existence and ancestry, not reachability; the views are not
# regenerated here (run --generate afterwards, as before).
tx_resolve() {   # <label> <ref> -> full sha on stdout, or refuse
    local g sha
    [ -n "$2" ] || tx_die "$1 is required (a commit, branch or tag)"
    g="$(gitrepo)"
    sha="$(git -C "$g" rev-parse --verify --quiet "$2^{commit}" 2>/dev/null)" \
        || tx_die "$1 '$2' does not resolve to a commit in this repository"
    printf '%s' "$sha"
}
tx_respond() {   # <rev> <impl-ref> <base-ref> [batch]
    local rev="$1" g impl base pfile pimpl pbase line eb ei tmp batch="${4:-}" hasbatch=0
    tx_rev_id "$rev"
    if [ "$batch" = batch ]; then
        case "$rev" in
            REV-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-B[0-9][0-9]) ;;
            *) tx_die "$rev: --batch needs an id REV-YYYYMMDD-BNN (PROTOCOL: a batch submission)" ;;
        esac
    fi
    impl="$(tx_resolve --implementation "$2")" || exit 1
    base="$(tx_resolve --base "$3")" || exit 1
    g="$(gitrepo)"
    git -C "$g" merge-base --is-ancestor "$base" "$impl" \
        || tx_die "$rev: --base ${base:0:12} is not an ancestor of --implementation ${impl:0:12} -- that is not a range"
    pfile="$RDIR/responses/$rev.md"
    [ -f "$pfile" ] || tx_die "$rev: no response at ${pfile#$REPO/} -- write its prose first; this tool sets headers, it does not invent artifacts"
    [ "$(hdr "$pfile" rev)" = "$rev" ] || tx_die "${pfile#$REPO/} does not carry '<!-- rev: $rev -->' -- refusing to write into the wrong artifact"
    pimpl="$(hdr "$pfile" implementation)"; pbase="$(hdr "$pfile" base)"
    for line in "$pimpl" "$pbase"; do
        case "$line" in ''|????????????????????????????????????????) ;; *) tx_die "$rev: an existing header value '$line' is not a full commit id -- fix it by hand first" ;; esac
        case "$line" in *[!0-9a-f]*) tx_die "$rev: an existing header value '$line' is not a lowercase commit id" ;; esac
    done
    # Earlier submitted ranges must stay on this line of work.
    while read -r eb ei; do
        [ -n "$ei" ] || continue
        git -C "$g" merge-base --is-ancestor "$ei" "$impl" 2>/dev/null \
            || tx_die "$rev: the earlier range 'submitted: ${eb:0:12} ${ei:0:12}' is not an ancestor of ${impl:0:12} -- this implementation would leave it off its line, and the coverage gate would drop it"
    done < <(sed -n 's/^<!-- submitted: \([0-9a-f]\{40\}\) \([0-9a-f]\{40\}\) -->$/\1 \2/p' "$pfile")
    local keep=""
    if [ -n "$pimpl" ] && [ "$pimpl" != "$impl" ]; then
        [ -n "$pbase" ] || tx_die "$rev: the response submits ${pimpl:0:12} with no base -- its range is unknown, so it cannot be kept; add its '<!-- base: -->' by hand first"
        git -C "$g" merge-base --is-ancestor "$pimpl" "$impl" 2>/dev/null \
            || tx_die "$rev: --implementation ${impl:0:12} does not descend from the submitted ${pimpl:0:12} -- the earlier range would leave this line of work"
        keep="$pbase $pimpl"
    elif [ -n "$pimpl" ] && [ "$pbase" != "$base" ] && [ -n "$pbase" ]; then
        tx_die "$rev: ${impl:0:12} is already submitted with base ${pbase:0:12}; changing only the base of the same implementation would rewrite a submitted range -- resubmit with a new implementation instead"
    fi
    [ "$(hdr "$pfile" submission)" = batch ] && hasbatch=1
    if [ "$pimpl" = "$impl" ] && [ "$pbase" = "$base" ] && [ "$(hdr "$pfile" response-status)" = IMPLEMENTED ] \
       && { [ "$batch" != batch ] || [ "$hasbatch" = 1 ]; }; then
        echo "reviewctl: $rev already submits ${impl:0:12} from ${base:0:12} -- nothing to write"
        return 0
    fi
    tx_guard "$pfile"
    tmp="$TXDIR/r.$$"
    # The header block is the run of '<!-- field: value -->' lines at the top. Drop
    # the fields this tool owns and rewrite them after 'rev:', keeping every other
    # header and all prose byte for byte.
    awk -v impl="$impl" -v base="$base" -v keep="$keep" -v batch="$batch" '
        function flush(   i, k, dup) {
            for (i = 1; i <= ns; i++) print sv[i]
            if (keep != "") { k = "<!-- submitted: " keep " -->"; dup = 0
                for (i = 1; i <= ns; i++) if (sv[i] == k) dup = 1
                if (!dup) print k }
            inhdr = 0
        }
        BEGIN { inhdr = 1 }
        inhdr && /^<!-- [a-z-]+: .* -->$/ {
            if ($0 ~ /^<!-- (response-status|implementation|base): /) next
            if ($0 ~ /^<!-- submitted: /) { sv[++ns] = $0; next }
            if (batch == "batch" && $0 ~ /^<!-- submission: /) next
            print
            if ($0 ~ /^<!-- rev: /) {
                if (batch == "batch") print "<!-- submission: batch -->"
                print "<!-- response-status: IMPLEMENTED -->"
                print "<!-- implementation: " impl " -->"
                print "<!-- base: " base " -->"
            }
            next
        }
        inhdr { flush() }
        { print }
        END { if (inhdr) flush() }
    ' "$pfile" > "$tmp" || tx_die "could not rewrite the headers of ${pfile#$REPO/}"
    grep -q "^<!-- implementation: $impl -->$" "$tmp" && grep -q "^<!-- base: $base -->$" "$tmp" \
        || tx_die "$rev: the rewritten headers did not come out as intended -- nothing written"
    [ "$batch" != batch ] || [ "$(grep -c '^<!-- submission: batch -->$' "$tmp")" = 1 ] \
        || tx_die "$rev: the batch header did not come out exactly once -- nothing written"
    cat "$tmp" > "$pfile"
    echo "reviewctl: $rev submits ${impl:0:12} from ${base:0:12}${keep:+; earlier range kept as submitted: ${keep%% *} ${keep##* }}"
    echo "reviewctl: commit the response; nothing is published yet (the views are derived, PROTOCOL V4.4)."
}

# ---- W6 design headers (Workflow V5.3) ---------------------------------------
#
#   design REV --design=REF                         (Implementer, responses/<REV>.md)
#   design-ruling REV --ruling=STATE --design=REF   (Reviewer, <REV>.md)
#
# Each writes ONE header line from a resolved commit, so nobody types a SHA:
#   <!-- design: <sha> -->
#   <!-- design-ruling: ACCEPTED|ACCEPTED-WITH-CHANGE|REJECTED <sha> -->
# The ruling refuses unless the response currently submits exactly that design.
# A PR comment or chat message is a notification, not a ruling: the routing
# changes only when this header is on main (W13/W14).
tx_put_header() {   # <file> <field> <value>: replace, or add after the rev line
    local f="$1" field="$2" val="$3" tmp="$TXDIR/p.$$"
    grep -q '^<!-- rev: ' "$f" || tx_die "${f#$REPO/} has no rev header"
    awk -v fld="$field" -v line="<!-- $field: $val -->" '
        $0 ~ "^<!-- " fld ": .* -->$" { if (!done) print line; done = 1; next }
        { print }
    ' "$f" > "$tmp" || tx_die "could not rewrite ${f#$REPO/}"
    if ! grep -qxF "<!-- $field: $val -->" "$tmp"; then
        awk -v line="<!-- $field: $val -->" '{ print } /^<!-- rev: / && !s { print line; s = 1 }' "$f" > "$tmp" \
            || tx_die "could not rewrite ${f#$REPO/}"
    fi
    [ "$(grep -c "^<!-- $field: " "$tmp")" = 1 ] && grep -qxF "<!-- $field: $val -->" "$tmp" \
        || tx_die "${f#$REPO/}: the $field header did not come out as exactly one line -- nothing written"
    cat "$tmp" > "$f"
}
if [ "${1:-}" = "design" ] || [ "${1:-}" = "design-ruling" ]; then
    tx_op="$1"; shift
    tx_rev="${1:-}"; shift || true
    [ -n "$tx_rev" ] || { echo "usage: $0 design REV --design=REF | design-ruling REV --ruling=STATE --design=REF" >&2; exit 1; }
    tx_design=""; tx_ruling=""
    tx_begin
    for a in "$@"; do
        case "$a" in
            --design=*) tx_design="${a#*=}" ;;
            --ruling=*) [ "$tx_op" = design-ruling ] || tx_die "design does not take --ruling; the ruling is the Reviewer's"
                        tx_ruling="${a#*=}" ;;
            *) tx_die "unknown option '$a'" ;;
        esac
    done
    tx_rev_id "$tx_rev"
    dsha="$(tx_resolve --design "$tx_design")" || exit 1
    pfile="$RDIR/responses/$tx_rev.md"
    [ -f "$pfile" ] || tx_die "$tx_rev: no response at ${pfile#$REPO/}"
    if [ "$tx_op" = design ]; then
        tx_put_header "$pfile" design "$dsha"
        echo "reviewctl: $tx_rev submits design ${dsha:0:12}; commit it -- routing changes once it is on main"
    else
        case "$tx_ruling" in
            ACCEPTED|ACCEPTED-WITH-CHANGE|REJECTED) ;;
            *) tx_die "--ruling must be ACCEPTED, ACCEPTED-WITH-CHANGE or REJECTED" ;;
        esac
        [ "$(hdr "$pfile" design)" = "$dsha" ] \
            || tx_die "$tx_rev: the response submits design '$(hdr "$pfile" design)', not $dsha -- rule on the current design"
        rfile="$RDIR/$tx_rev.md"
        [ -f "$rfile" ] || tx_die "$tx_rev: no review artifact at ${rfile#$REPO/}"
        tx_put_header "$rfile" design-ruling "$tx_ruling $dsha"
        echo "reviewctl: $tx_rev design ${dsha:0:12} $tx_ruling; commit it -- the ruling exists once it is on main"
    fi
    tx_cleanup
    exit 0
fi

if [ "${1:-}" = "respond" ]; then
    shift
    tx_rev="${1:-}"; shift || true
    [ -n "$tx_rev" ] || { echo "usage: $0 respond REV [--batch] --implementation=REF --base=REF" >&2; exit 1; }
    tx_impl=""; tx_base=""; tx_batch=""
    tx_begin
    for a in "$@"; do
        case "$a" in
            --implementation=*) tx_impl="${a#*=}" ;;
            --base=*)           tx_base="${a#*=}" ;;
            --batch)            tx_batch=batch ;;
            *) tx_die "unknown option '$a' (respond takes --batch, --implementation=REF and --base=REF)" ;;
        esac
    done
    tx_respond "$tx_rev" "$tx_impl" "$tx_base" "$tx_batch"
    tx_cleanup
    exit 0
fi

# ---- argument parsing for the writers ---------------------------------------
# Foreign flags are refused rather than ignored, and the two operations cannot be
# combined: `approve` does not accept --approval-commit and `close` does not
# accept --implementation, so the request that produced REV-120/121 has no
# spelling here.
if [ "${1:-}" = "approve" ] || [ "${1:-}" = "close" ]; then
    tx_op="$1"; shift
    tx_rev="${1:-}"; shift || true
    [ -n "$tx_rev" ] || { echo "usage: $0 $tx_op REV --implementation|--approval-commit SHA --expected-parent SHA" >&2; exit 1; }
    tx_impl=""; tx_acommit=""; tx_parent=""
    tx_begin
    for a in "$@"; do
        case "$a" in
            --implementation=*)   [ "$tx_op" = approve ] || tx_die "close does not take --implementation; closure names the approval commit, not the implementation"
                                  tx_impl="${a#*=}" ;;
            --approval-commit=*)  [ "$tx_op" = close ]   || tx_die "approve does not take --approval-commit; approval and closure are separate publications"
                                  tx_acommit="${a#*=}" ;;
            --expected-parent=*)  tx_parent="${a#*=}" ;;
            *) tx_die "unknown option '$a'" ;;
        esac
    done
    if [ "$tx_op" = approve ]; then tx_approve "$tx_rev" "$tx_impl" "$tx_parent"
    else                            tx_close   "$tx_rev" "$tx_acommit" "$tx_parent"; fi
    tx_cleanup
    exit 0
fi

# ---- --derive SHA: the authoritative state at one pinned commit (PROTOCOL V4.4) --------
# The views are not committed any more. Whoever needs the state -- the work pickup, the
# release gates, a read-back -- derives it here from ONE commit: that commit's own
# artifact set, run through that commit's own generator, with that commit as the
# publication vantage point. Nothing is read from the working tree, from a fresh main or
# from the caller's copy of the generator, so the three can never be mixed. The caller's
# REVIEWCTL_CANONREF (default origin/main) still decides which approvals count as
# published for a closure. Any failure prints nothing on stdout and exits nonzero.
#
#   ./test/reviewctl.sh --derive SHA            REVIEW_LEDGER.md of SHA, on stdout
#   ./test/reviewctl.sh --derive SHA --threads  OPEN-THREADS.md of SHA, on stdout
derive_at() {   # <ref> [--threads]
    local ref="$1" what="${2:-}" g gd sha d p out rc
    case "$what" in ""|--threads) ;; *) echo "reviewctl: --derive takes SHA [--threads], not '$what'" >&2; return 1 ;; esac
    g="$(gitrepo)"
    sha="$(git -C "$g" rev-parse --verify -q "$ref^{commit}" 2>/dev/null)" \
        || { echo "reviewctl: --derive: '$ref' is not a commit of $g -- nothing derived" >&2; return 1; }
    gd="$(git -C "$g" rev-parse --absolute-git-dir 2>/dev/null)" \
        || { echo "reviewctl: --derive: cannot locate the git directory of $g" >&2; return 1; }
    git -C "$g" cat-file -e "$sha:test/reviewctl.sh" 2>/dev/null \
        || { echo "reviewctl: --derive: $sha has no test/reviewctl.sh -- no generator of its own, nothing derived" >&2; return 1; }
    git -C "$g" cat-file -e "$sha:docs/internal/reviews" 2>/dev/null \
        || { echo "reviewctl: --derive: $sha has no docs/internal/reviews -- no artifact set, nothing derived" >&2; return 1; }
    d="$(mktemp -d)" || { echo "reviewctl: --derive: mktemp failed" >&2; return 1; }
    set -- docs/internal/reviews test/reviewctl.sh
    for p in docs/project/DELIVERIES.md docs/project/OWNER-DECISIONS.md; do
        git -C "$g" cat-file -e "$sha:$p" 2>/dev/null && set -- "$@" "$p"
    done
    if ! git -C "$g" archive --format=tar "$sha" "$@" | tar -x -C "$d" 2>/dev/null \
       || [ ! -f "$d/test/reviewctl.sh" ]; then
        echo "reviewctl: --derive: cannot extract the artifact set of $sha" >&2; rm -rf "$d"; return 1
    fi
    mkdir -p "$d/docs/project"
    # A view committed at an older SHA is not trusted: the generator writes it afresh.
    rm -f "$d/docs/internal/reviews/REVIEW_LEDGER.md" "$d/docs/project/OPEN-THREADS.md"
    # GIT_DIR/GIT_WORK_TREE: the extracted tree is not a checkout, and a generator of any
    # age resolves its commits through git from the artifact tree -- this points that at the
    # project's object store without giving it a working tree it could touch.
    out="$(cd "$d" && GIT_DIR="$gd" GIT_WORK_TREE="$d" REVIEWCTL_REPO="$d" REVIEWCTL_PUBREF="$sha" \
           bash "$d/test/reviewctl.sh" --generate 2>&1)"; rc=$?
    if [ "$rc" -ne 0 ] || [ ! -s "$d/docs/internal/reviews/REVIEW_LEDGER.md" ]; then
        echo "reviewctl: --derive: the generator of $sha refused its own artifacts (rc $rc) -- nothing derived:" >&2
        printf '%s\n' "$out" | head -20 >&2
        rm -rf "$d"; return 1
    fi
    if [ "$what" = --threads ]; then cat "$d/docs/project/OPEN-THREADS.md"
    else                             cat "$d/docs/internal/reviews/REVIEW_LEDGER.md"; fi
    rc=$?
    rm -rf "$d"
    [ "$rc" -eq 0 ] && echo "reviewctl: derived at $sha by its own generator" >&2
    return "$rc"
}
if [ "${1:-}" = "--derive" ]; then
    shift
    [ -n "${1:-}" ] && [ $# -le 2 ] || { echo "usage: $0 --derive SHA [--threads]" >&2; exit 1; }
    derive_at "$@"; exit $?
fi

MODE=""
case "${1:-}" in
    --generate|--verify|--migrate) MODE="${1#--}" ;;
    *) echo "usage: $0 --generate | --verify | --migrate | --derive SHA [--threads] | approve REV ... | close REV ... | respond REV ... | design REV ... | design-ruling REV ..." >&2; exit 1 ;;
esac

collect
collect_risks
collect_deliveries
derive_all
# An empty ledger is a legal starting state: V2 begins at the first REV that
# carries machine headers.
set +u

case "$MODE" in
    generate)
        [ "$ERRORS" -eq 0 ] || { echo "reviewctl: $ERRORS problem(s) -- refusing to generate from broken facts" >&2; exit 1; }
        render_ledger > "$LEDGER"
        render_threads > "$THREADS"
        echo "reviewctl: wrote ${LEDGER#$REPO/} and ${THREADS#$REPO/} (${#REVS[@]} reviews)"
        ;;
    verify)
        local_rc=0
        [ "$ERRORS" -eq 0 ] || local_rc=1
        # PROTOCOL V4.4: the views are derived, not committed, so there is no committed
        # copy to compare with. What --verify still guarantees is that the artifacts
        # derive cleanly and both views render; a local copy left by --generate is a
        # convenience and is not consulted.
        t1="$(mktemp)"; t2="$(mktemp)"
        render_ledger > "$t1" || local_rc=1
        render_threads > "$t2" || local_rc=1
        grep -q '^| REV ' "$t1" || { echo "reviewctl: the ledger did not render" >&2; local_rc=1; }
        rm -f "$t1" "$t2"
        [ "$local_rc" -eq 0 ] && echo "reviewctl: the artifacts derive cleanly (${#REVS[@]} reviews)"
        exit "$local_rc"
        ;;
    migrate)
        echo "reviewctl: --migrate is a one-shot tool; see docs/project/PROTOCOL.md" >&2
        exit 1
        ;;
esac
