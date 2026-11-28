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
#   - A file list that is empty or cannot be read, or one path outside the reviewer-owned
#     set: nothing lands, rc 0 (the Pull Request is somebody else's to merge).
#   - HEAD is not that test merge of this head: PENDING.
#   - main is no longer the commit the gates ran on: PENDING. Nothing is re-tested here
#     and nothing is merged onto a base the gates did not see.
#   - Otherwise a merge commit is made from EXACTLY that tree and those two parents, and
#     PUSHED to main. An ordinary push only fast-forwards, so the server itself refuses it
#     when main moved after the check above: the compare-and-swap is the push. There is
#     no window in which an untested tree can land. (The first version called the merge
#     API, which pins the head but not the base, and only DETECTED a moved base after the
#     merge.) A refused push -- main moved, or a branch rule that does not accept the
#     workflow token -- is PENDING.
# PENDING is rc 0 with the reason printed: the Pull Request stays open and the
# implementer's next cycle merges it in the ordinary way, on green (S3). Where main never
# accepts this push, automatic landing is simply off and that ordinary merge is the rule.
# GitHub marks the Pull Request merged when its head is reachable from main. After
# landing, the one serialized writer of issue #1383 is dispatched
# (.github/workflows/ledger-issue.yml): a push made with the workflow token starts no
# workflow of its own, and the tree it carries has already passed every gate.
set -euo pipefail
repo="${1:?usage: $0 <owner/repo> <pr> <head sha>}"; pr="${2:?usage: $0 <owner/repo> <pr> <head sha>}"; head="${3:?usage: $0 <owner/repo> <pr> <head sha>}"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
sum="${GITHUB_STEP_SUMMARY:-/dev/null}"
OWNED='^docs/internal/reviews/(closures/)?REV-[0-9]{8}-[A-Za-z0-9-]+\.md$'

main() {
    local changed gated now land out
    if ! changed=$(gh api "repos/$repo/pulls/$pr/files" --paginate --jq '.[].filename'); then
        echo "review-merge: cannot read the file list of #$pr -> nothing merged"; return 0
    fi
    if [ -z "$changed" ] || printf '%s\n' "$changed" | grep -qvE "$OWNED"; then
        echo "review-merge: #$pr is not a reviewer-only Pull Request -> its author merges it"; return 0
    fi
    pending() { echo "::warning title=verdict NOT merged::$1"; echo "PENDING-MERGE: #$pr -- $1" | tee -a "$sum"; }

    if [ "$(git rev-parse -q --verify 'HEAD^2' 2>/dev/null || true)" != "$head" ]; then
        pending "this checkout is not the tested merge of ${head:0:12}"; return 0
    fi
    gated=$(git rev-parse 'HEAD^1')
    git fetch -q origin main
    now=$(git rev-parse origin/main)
    if [ "$now" != "$gated" ]; then
        pending "main moved since the gates ran (they ran on ${gated:0:12}, main is ${now:0:12}); merge it on green in the ordinary way"; return 0
    fi
    land=$(git -c user.name="review-merge" -c user.email="review-merge@users.noreply.github.com" \
               commit-tree 'HEAD^{tree}' -p "$gated" -p "$head" \
               -m "Merge pull request #$pr (review-merge: reviewer-only, gates green on this tree)")
    if ! out=$(git push -q origin "$land:refs/heads/main" 2>&1); then
        pending "the push onto main ${gated:0:12} was refused: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"; return 0
    fi
    echo "review-merge: #$pr landed on main ${gated:0:12} as ${land:0:12}, the tree the gates ran on" | tee -a "$sum"
    gh workflow run ledger-issue.yml --repo "$repo" --ref main
}
main
