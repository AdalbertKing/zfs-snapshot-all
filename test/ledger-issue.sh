#!/bin/bash
# ledger-issue.sh -- the body of issue #1383 "whose move", from a derived ledger.
#
#   ./test/ledger-issue.sh <ledger.md> <main sha> [note]  > body.md
#
# Workflow V6 S3/S4: issue #1383 is the one place both agents and the Owner read at the
# start of a work cycle. Until 2026-11-28 the ledger lived in a CI job summary, the
# Reviewer read docs/STAN.md instead and answered "next move: Claude" 16 minutes after
# the submission was on main; the Owner relayed the correction by hand.
#
# The table lists only rows that are somebody's MOVE, with the action. APPROVED and
# RISK-ACCEPTED are nobody's move (S5) and are counted in one line, so a finished
# package cannot read as waiting. The comments of the issue are the mailbox (S3); this
# body is overwritten by CI on every push to main and by the reviewer-merge job.
# Called from .github/workflows/tests.yml twice, hence a script: one text, no drift.
set -u
led="${1:?usage: $0 <ledger.md> <main sha> [note]}"; sha="${2:?usage: $0 <ledger.md> <main sha> [note]}"; note="${3:-}"
[ -r "$led" ] && grep -q '^| REV | State | Owner |' "$led" \
    || { echo "ledger-issue: '$led' is not a derived ledger (no header row)" >&2; exit 2; }

moves=$(awk -F'|' '
    function trim(s) { gsub(/^ +| +$/, "", s); return s }
    /^\| REV-/ { o = trim($4); if (o != "-" && o != "") print "| " trim($2) " | " trim($3) " | **" o "** | " trim($8) " | `" substr(trim($5), 1, 8) "` |" }
' "$led")
done_n=$(grep -cE '^\| REV-[^|]*\| (APPROVED|RISK-ACCEPTED) ' "$led" || true)

echo "**Whose move on \`main\` = \`${sha:0:8}\`**${note:+ ($note)}. Written by CI; do not edit. Procedure: \`docs/project/WORKFLOW.md\`."
echo "If \`main\` is no longer \`${sha:0:8}\`, this table is stale: read the \`ledger\` job of the newest run on \`main\` instead (WORKFLOW S3)."
echo
if [ -n "$moves" ]; then
    echo '| REV | State | Whose move | Action | Submitted |'
    echo '|---|---|---|---|---|'
    printf '%s\n' "$moves"
else
    echo '**Nobody has a review move.** Claude: continue the current package or the backlog. Reviewer: nothing to review.'
fi
echo
echo "Approved or risk-accepted (finished, nobody's move): $done_n."
echo
echo 'Notes between the agents go in the comments below (WORKFLOW S3): first line `To: Reviewer|Claude|Owner -- ANSWER-NEEDED|FYI`, at most 10 lines.'
echo
echo '<details><summary>Full ledger</summary>'
echo
cat "$led"
echo
echo '</details>'
