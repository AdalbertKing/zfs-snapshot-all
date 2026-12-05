#!/bin/bash
# ledger-issue.sh -- the body of issue #1383 "whose move", from a derived ledger.
#
#   ./test/ledger-issue.sh <ledger.md> <main sha> [note] [comments.tsv <comment count>]  > body.md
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
#
# OPEN PROCESS ORDERS (owner order, #1383 2026-12-05, comment 7446029395). Two orders to
# Claude sat on the second page of the mailbox (comments 53 and 55 of 55) while the
# pickup read the first page only. With [comments.tsv count], the body also lists every
# `ANSWER-NEEDED` note since $ORDERS_SINCE that no later note acknowledges. A later
# comment acknowledges it by linking both the order (`issuecomment-<id>`) and the
# implementing Pull Request (`/pull/<n>`). Only notes by the owner's account (OWNER,
# MEMBER, COLLABORATOR) or the workflow bot count; the
# mailbox is public. comments.tsv is one comment per line, from the paginated read in
# ledger-issue.yml: id, created_at, html_url, trusted (1/0), first line, second line,
# issuecomment ids it links (comma-separated), links a Pull Request (1/0). A file whose
# line count is not the issue's comment count is an incomplete read, and the body says so
# instead of showing an empty list.
set -u
U="usage: $0 <ledger.md> <main sha> [note] [comments.tsv <comment count>]"
led="${1:?$U}"; sha="${2:?$U}"; note="${3:-}"; ctsv="${4:-}"; ccount="${5:-}"
ORDERS_SINCE="${ORDERS_SINCE:-2026-12-05T00:00:00Z}"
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
if [ -n "$ctsv" ]; then
    got=$(awk 'END { print NR }' "$ctsv" 2>/dev/null); got=${got:-0}
    if ! [ -r "$ctsv" ] || ! [[ "$ccount" =~ ^[0-9]+$ ]] || [ "$got" != "$ccount" ]; then
        echo "**Mailbox read INCOMPLETE** ($got of ${ccount:-?} comments): open process orders are UNKNOWN. Read every page: \`./test/gh-api.sh GET --all issues/1383/comments\`."
    else
        orders=$(awk -F'\t' -v since="$ORDERS_SINCE" '
            function cell(s) { gsub(/\|/, "/", s); return length(s) > 110 ? substr(s, 1, 107) "..." : s }
            { id[NR] = $1; at[NR] = $2; url[NR] = $3; ok[NR] = $4; l1[NR] = $5; l2[NR] = $6; refs[NR] = "," $7 ","; pr[NR] = $8 }
            END {
                for (i = 1; i <= NR; i++) {
                    if (ok[i] != 1 || at[i] < since || l1[i] !~ /^To: (Claude|Reviewer|Owner) -- ANSWER-NEEDED/) continue
                    acked = 0
                    for (j = i + 1; j <= NR; j++) if (ok[j] == 1 && pr[j] == 1 && index(refs[j], "," id[i] ",")) { acked = 1; break }
                    if (acked) continue
                    to = l1[i]; sub(/^To: /, "", to); sub(/ --.*/, "", to)
                    printf "| [%s](%s) | **%s** | %s | %s |\n", id[i], url[i], to, substr(at[i], 1, 16), cell(l2[i])
                }
            }' "$ctsv")
        if [ -n "$orders" ]; then
            echo "**Open process orders** (ANSWER-NEEDED since ${ORDERS_SINCE%%T*}; acknowledged by one later note that links the order and its Pull Request):"
            echo
            echo '| Order | To | Since (UTC) | Says |'
            echo '|---|---|---|---|'
            printf '%s\n' "$orders"
        else
            echo "No open process orders (ANSWER-NEEDED since ${ORDERS_SINCE%%T*}, every one acknowledged; $got comments read)."
        fi
    fi
fi
echo
echo 'Notes between the agents go in the comments below (WORKFLOW S3): first line `To: Reviewer|Claude|Owner -- ANSWER-NEEDED|FYI`, at most 10 lines.'
echo
echo '<details><summary>Full ledger</summary>'
echo
cat "$led"
echo
echo '</details>'
