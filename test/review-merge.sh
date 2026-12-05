#!/bin/bash
# review-merge.sh -- land a Pull Request that changes only reviewer-owned review files.
#
#   GH_TOKEN=... ./test/review-merge.sh <owner/repo> <pr number> <pr head sha>
#
# Run by the CI job `review-merge` (.github/workflows/tests.yml) after every gate of the
# Pull Request is green, in the checkout those gates ran in. Workflow V6 S3: a verdict
# reaches main without waiting for anybody. Both agents work through one GitHub account
# and neither wakes the other; the verdict of #1362 was written at 01:18 and reached main
# at 11:03, when the implementer's next session merged it.
#
# WHAT THIS IS NOT. The path list filters WHAT is merged; it does not prove WHO wrote it.
# Both agents push with the same account, so nothing here authenticates the Reviewer. It
# replaces a merge the implementer performed by hand on green. The release gates still
# judge the ledger; this script approves nothing.
#
# WHAT LANDS IS WHAT WAS TESTED, OR NOTHING (Reviewer, PR #1387, twice).
# The gates ran on GitHub's test merge of the head into one particular main. That commit
# is this checkout's HEAD: its first parent is the main the gates ran on, its second the
# Pull Request head, its tree the tree every gate saw.
#   - HEAD is not that test merge of this head: nothing lands.
#   - WHAT is reviewer-only is read from that same commit: the paths that differ between
#     its first parent and itself, with rename detection OFF, so a file moved from outside
#     into the review directory shows its old path. The first versions asked the API for
#     the Pull Request's file list, which is LIVE: a branch replaced by a reviewer-only
#     one while the job ran passed that list, and the older tree, runtime files and all,
#     would have been pushed (Reviewer's reproduction, PR #1387). The list and the tree
#     that lands now come from one object. An empty list, a list that cannot be read, or
#     one path outside the reviewer-owned set: nothing lands, rc 0 (the Pull Request is
#     somebody else's to merge).
#   - The Pull Request's head is no longer the head that was tested: PENDING, so a verdict
#     its author has since replaced does not land.
#   - main is no longer the commit the gates ran on: PENDING. Nothing is re-tested here
#     and nothing is merged onto a base the gates did not see.
#   - Otherwise a merge commit is made from EXACTLY that tree and those two parents, and
#     PUSHED to main. An ordinary push only fast-forwards, so the server itself refuses it
#     when main moved after the check above: the compare-and-swap is the push. There is
#     no window in which an untested tree can land. (The first version called the merge
#     API, which pins the head but not the base, and only DETECTED a moved base after the
#     merge.) A refused push -- main moved, or a branch rule that does not accept the
#     workflow token -- is PENDING.
# PENDING leaves the Pull Request open for the implementer's ordinary merge on green (S3).
# V6.1 (Reviewer's proposal, Owner 2026-11-29): a PENDING that needs that merge -- main
# moved, or the push refused -- is rc 1 (a red job, not a green one with a warning) and one
# mailbox note `To: Claude` in issue #1383 with the exact reason, once per Pull Request and
# head (a marker line in the note). #1400 showed why: its push was refused by branch
# protection, the job ended green, and the verdict waited 24 minutes unseen. A head its
# author has since replaced is rc 0 and no note: the run of the new head decides.
# GitHub marks the Pull Request merged when its head is reachable from main. After
# landing, the one serialized writer of issue #1383 is dispatched
# (.github/workflows/ledger-issue.yml): a push made with the workflow token starts no
# workflow of its own, and the tree it carries has already passed every gate.
#
# THE JOB ALWAYS RUNS for a same-repository Pull Request that is not a draft (Owner order, #1383 2026-12-05, comment 7445246398). It used to run
# only when every gate was green, so a reviewer-only Pull Request with a red gate -- a SHA
# typo in a REV header made `ledger` and `graph` fail on #1517's verdict, run 47565116139
# -- was skipped in silence: nothing in #1383 said a verdict was stuck, and the owner had
# to carry it by hand. Now the workflow passes every gate's result in GATES
# ("job=result ..."), and for a reviewer-only Pull Request whose head is still the tested
# one, a gate that is not green is rc 1, nothing lands, and one note `To: Reviewer` in
# #1383 names the red gates (a malformed REV or header is the Reviewer's to fix). A
# Pull Request that is not reviewer-only, or whose head moved on, gets no note. `suites`
# may be skipped only when `discover` succeeded (an empty selection). After a merge,
# a failed dispatch of the issue writer is a note `To: Claude`. No GATES at all: nothing
# lands (the wiring is broken, not the verdict).
#
#   ./test/review-merge.sh --owned-only <from> <to>
# rc 0 when <from>..<to> changes at least one path and every path is reviewer-owned (the
# same allowlist, rename detection off). tests.yml `discover` uses it to choose the
# impacted suites for a reviewer-only Pull Request (owner order, same comment).
set -euo pipefail
OWNED='^docs/internal/reviews/(closures/)?REV-[0-9]{8}-[A-Za-z0-9-]+\.md$'
owned_only() {   # <from> <to> -> rc 0 iff the range changes >=1 path and all are reviewer-owned
    local p n=0
    while IFS= read -r -d '' p; do
        n=$((n + 1)); [[ "$p" =~ $OWNED ]] || return 1
    done < <(git diff --no-renames --name-only -z "$1" "$2" || printf 'cannot-diff\0')
    [ "$n" -gt 0 ]
}
if [ "${1:-}" = --owned-only ]; then
    owned_only "${2:?usage: $0 --owned-only <from> <to>}" "${3:?usage: $0 --owned-only <from> <to>}"; exit
fi
repo="${1:?usage: $0 <owner/repo> <pr> <head sha>}"; pr="${2:?usage: $0 <owner/repo> <pr> <head sha>}"; head="${3:?usage: $0 <owner/repo> <pr> <head sha>}"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
sum="${GITHUB_STEP_SUMMARY:-/dev/null}"
tmpfiles=""; trap '[ -z "$tmpfiles" ] || rm -f "$tmpfiles"' EXIT

gates_red() {   # GATES="job=result ..." -> the gates that are not green; nothing = all green
    local w j r disc="" out=""
    [ -n "${GATES:-}" ] || { printf 'no gate results were passed (GATES is empty)'; return; }
    for w in $GATES; do [ "${w%%=*}" = discover ] && disc=${w#*=}; done
    for w in $GATES; do
        j=${w%%=*}; r=${w#*=}
        [[ "$w" =~ ^[a-z][a-z-]*=[a-z_]*$ ]] || { out="$out $(printf '%q' "$w")(unreadable)"; continue; }
        case "$r" in
            success) ;;
            skipped) { [ "$j" = suites ] && [ "$disc" = success ]; } || out="$out $j=$r" ;;
            *) out="$out $j=${r:-none}" ;;
        esac
    done
    printf '%s' "${out# }"
}

main() {
    local gated now land out live p n=0 list red
    if [ "$(git rev-parse -q --verify 'HEAD^2' 2>/dev/null || true)" != "$head" ]; then
        echo "review-merge: this checkout is not the tested merge of ${head:0:12} -> nothing lands"; return 0
    fi
    # The allowlist is read from the commit that would land, never from the API.
    list=$(mktemp); tmpfiles="$list"
    if ! git diff --no-renames --name-only -z 'HEAD^1' HEAD > "$list"; then
        echo "review-merge: cannot list what #$pr changes -> nothing lands"; return 0
    fi
    while IFS= read -r -d '' p; do
        n=$((n + 1))
        if ! [[ "$p" =~ $OWNED ]]; then
            echo "review-merge: #$pr is not a reviewer-only Pull Request ($(printf '%q' "$p")) -> its author merges it"; return 0
        fi
    done < "$list"
    if [ "$n" -eq 0 ]; then
        echo "review-merge: #$pr changes nothing -> nothing lands"; return 0
    fi
    pending() { echo "::warning title=verdict NOT merged::$1"; echo "PENDING-MERGE: #$pr -- $1" | tee -a "$sum"; }
    note() {   # <to> <kind> <text>: one mailbox note per Pull Request, head and kind
        local to="$1" kind="$2" mark="<!-- review-merge-$2 #$pr $head -->" bodies
        # The mailbox is read whole first (Reviewer, #1401): `| grep -q` under pipefail
        # made a long mailbox look like one without the note. An unreadable mailbox gets the
        # note: a duplicate is better than silence.
        if ! bodies=$(gh api "repos/$repo/issues/$MAILBOX/comments" --paginate --jq '.[].body' 2>/dev/null); then
            echo "review-merge: the mailbox could not be read; the note is posted anyway"; bodies=""
        fi
        if [[ "$bodies" == *"$mark"* ]]; then
            echo "review-merge: the mailbox already has the note for #$pr at ${head:0:12}"
        elif ! gh api -X POST "repos/$repo/issues/$MAILBOX/comments" -f body="To: $to -- ANSWER-NEEDED
$3
$mark" >/dev/null; then
            echo "::warning title=mailbox note NOT posted::#$pr -- read this job's log"
        # A comment posted with the workflow token starts no workflow, so issue_comment
        # never brings it into the issue body (Reviewer, #1383 2026-12-05): dispatch the one
        # serialized writer. reason=note tells it apart from the dispatch after a merge.
        elif ! gh workflow run ledger-issue.yml --repo "$repo" --ref main -f reason=note >/dev/null; then
            echo "::warning title=issue writer NOT dispatched::the note is in #$MAILBOX; the body shows it at the next push or comment"
        fi
    }
    stuck() {   # a PENDING that needs the implementer's merge: say it in the mailbox, rc 1
        pending "$1"
        note Claude pending "review-merge could not land #$pr (head ${head:0:12}): $1
Merge it on green in the ordinary way (WORKFLOW S3, S4 step 1)."
        return 1
    }

    # A head that cannot be read is not a replaced head (Reviewer, #1401): stuck, not green.
    if ! live=$(git ls-remote origin "refs/pull/$pr/head" 2>/dev/null) || [ -z "$live" ]; then
        stuck "the Pull Request head could not be read (git ls-remote failed or answered nothing)"; return
    fi
    live=${live%%[[:space:]]*}
    if [ "$live" != "$head" ]; then
        pending "the Pull Request head is no longer the tested ${head:0:12} (now ${live:0:12}); the run of the new head decides"; return 0
    fi
    # Only now, for the tested head of a reviewer-only Pull Request: are the gates green?
    if [ -z "${GATES:-}" ]; then   # the wiring, not the verdict: no note to the Reviewer
        echo "::error title=review-merge has no gate results::GATES is empty -- tests.yml must pass them"
        pending "no gate results were passed (GATES is empty)"; return 1
    fi
    red=$(gates_red)
    if [ -n "$red" ]; then
        pending "gates not green: $red"
        note Reviewer red "review-merge did not land #$pr (head ${head:0:12}): gates not green: $red.
A reviewer-only Pull Request lands only on green. Check the REV file and its header
(./test/reviewctl.sh --verify) and push a corrected head; its green run lands it.${RUN_URL:+
Run: $RUN_URL}"
        return 1
    fi
    gated=$(git rev-parse 'HEAD^1')
    git fetch -q origin main
    now=$(git rev-parse origin/main)
    if [ "$now" != "$gated" ]; then
        stuck "main moved since the gates ran (they ran on ${gated:0:12}, main is ${now:0:12}); merge it on green in the ordinary way"; return
    fi
    land=$(git -c user.name="review-merge" -c user.email="review-merge@users.noreply.github.com" \
               commit-tree 'HEAD^{tree}' -p "$gated" -p "$head" \
               -m "Merge pull request #$pr (review-merge: reviewer-only, gates green on this tree)")
    if ! out=$(git push -q origin "$land:refs/heads/main" 2>&1); then
        stuck "the push onto main ${gated:0:12} was refused: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"; return
    fi
    echo "review-merge: #$pr landed on main ${gated:0:12} as ${land:0:12}, the tree the gates ran on" | tee -a "$sum"
    if ! gh workflow run ledger-issue.yml --repo "$repo" --ref main; then
        echo "::error title=ledger issue NOT refreshed::#$pr landed, but issue #$MAILBOX still shows the state before it (the dispatch of ledger-issue.yml failed); the next push onto main refreshes it"
        note Claude refresh "review-merge landed #$pr (head ${head:0:12}) on main as ${land:0:12}, but the dispatch
of ledger-issue.yml failed: issue #$MAILBOX still shows whose move it was before.
Dispatch ledger-issue.yml on main (or push to main) so the issue is current."
        return 1
    fi
}
MAILBOX="${REVIEW_MERGE_MAILBOX:-1383}"
main
