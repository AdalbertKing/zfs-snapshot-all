#!/bin/bash
# review-merge.sh -- merge a Pull Request that changes only reviewer-owned review files.
#
#   GH_TOKEN=... ./test/review-merge.sh <owner/repo> <pr number> <pr head sha>
#
# Run by the CI job `review-merge` (.github/workflows/tests.yml) after every gate of the
# Pull Request is green. Workflow V6 S3: a verdict reaches main without waiting for
# anybody. Both agents work through one GitHub account and neither wakes the other; the
# verdict of #1362 was written at 01:18 and reached main at 11:03, when the implementer's
# next session merged it.
#
# WHAT THIS IS NOT. The path list filters WHAT is merged; it does not prove WHO wrote it.
# Both agents push with the same account, so nothing here authenticates the Reviewer. It
# replaces a merge the implementer performed by hand on green. The release gates still
# judge the ledger; this script approves nothing.
#
# FAIL CLOSED (Reviewer, PR #1387):
#   - a file list that is empty or cannot be read, or one path outside the reviewer-owned
#     set: nothing is merged, rc 0 (the Pull Request is somebody else's to merge);
#   - the gates ran on the merge into the base of THEIR moment. Main may have moved, so
#     the head is merged, in a scratch worktree, into the main fetched NOW, and the ledger
#     of that exact tree must derive. If it does not merge or does not derive: PENDING,
#     nothing merged, rc 0;
#   - only that head is merged (--match-head-commit). A refused merge: PENDING, rc 0;
#   - read back: the merge commit must sit on the main that was tested. If main moved
#     in between, rc 1 and the two commits are named, so the run is red and somebody looks.
# PENDING leaves the Pull Request open with the reason printed; the implementer's next
# cycle merges it (S3). After a merge, the one serialized writer of issue #1383 is
# dispatched (.github/workflows/ledger-issue.yml): a merge made with the workflow token
# starts no push workflow of its own.
set -euo pipefail
repo="${1:?usage: $0 <owner/repo> <pr> <head sha>}"; pr="${2:?usage: $0 <owner/repo> <pr> <head sha>}"; head="${3:?usage: $0 <owner/repo> <pr> <head sha>}"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
sum="${GITHUB_STEP_SUMMARY:-/dev/null}"
OWNED='^docs/internal/reviews/(closures/)?REV-[0-9]{8}-[A-Za-z0-9-]+\.md$'

wt=""
cleanup() { [ -z "$wt" ] || { git worktree remove --force "$wt" >/dev/null 2>&1 || true; rm -rf "$wt" "$wt.err"; git worktree prune >/dev/null 2>&1 || true; }; }
trap cleanup EXIT

main() {
    local changed tested trial out
    if ! changed=$(gh api "repos/$repo/pulls/$pr/files" --paginate --jq '.[].filename'); then
        echo "review-merge: cannot read the file list of #$pr -> nothing merged"; return 0
    fi
    if [ -z "$changed" ] || printf '%s\n' "$changed" | grep -qvE "$OWNED"; then
        echo "review-merge: #$pr is not a reviewer-only Pull Request -> its author merges it"; return 0
    fi
    pending() { echo "::warning title=verdict NOT merged::$1"; echo "PENDING-MERGE: #$pr -- $1" | tee -a "$sum"; }

    git fetch -q origin main
    tested=$(git rev-parse origin/main)
    wt=$(mktemp -d)
    git worktree add -q --detach "$wt" "$tested"
    if ! git -C "$wt" -c user.name=ci -c user.email=ci@example.invalid merge -q --no-ff -m "trial merge of #$pr" "$head" >/dev/null 2>&1; then
        pending "the head does not merge into main ${tested:0:12}"; return 0
    fi
    trial=$(git -C "$wt" rev-parse HEAD)
    if ! ./test/reviewctl.sh --derive "$trial" >/dev/null 2>"$wt.err"; then
        pending "the ledger of the merged tree does not derive on main ${tested:0:12}: $(head -n 3 "$wt.err" | tr '\n' ' ')"; return 0
    fi
    if ! out=$(gh pr merge "$pr" --repo "$repo" --merge --match-head-commit "$head" 2>&1); then
        pending "$out"; return 0
    fi
    git fetch -q origin main
    if [ "$(git rev-parse origin/main^1)" != "$tested" ]; then
        echo "::error title=merged onto a main that moved::#$pr was tested on ${tested:0:12}; main is now $(git rev-parse --short=12 origin/main), first parent $(git rev-parse --short=12 origin/main^1). Check the ledger of main."
        gh workflow run ledger-issue.yml --repo "$repo" --ref main || true
        return 1
    fi
    echo "review-merge: merged #$pr onto main ${tested:0:12}" | tee -a "$sum"
    gh workflow run ledger-issue.yml --repo "$repo" --ref main
}
main
