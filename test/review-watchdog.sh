#!/bin/bash
# review-watchdog.sh -- the stall watchdog of the review ledger (Workflow V6.5 S3).
#
#   ./test/review-watchdog.sh <ledger.md> <comments.tsv> <activity.tsv> <issue.md> <now ISO-8601 UTC> <outdir>
#
# Why (Reviewer, #1383 2026-12-10): eight scheduled Reviewer cycles between 00:00 and 07:00
# CET were marked "completed" in 5-27 s and wrote nothing for B04/B06; the Owner found the
# stall in the morning. A scheduler's "completed" is not project progress, so something that
# is not the stalled agent has to look at what GitHub shows.
#
# It measures PROGRESS, not mentions (Reviewer, PR #1614 review): a cycle that writes the same
# checkpoint every hour has not moved. A row that is somebody's move (Reviewer or Claude)
# STALLS when for WATCHDOG_HOURS (default 2, two hourly runs) none of these happened:
#   - a trusted mailbox note naming the REV in its first two lines whose second line is NEW for
#     that REV (a checkpoint with a new phase or next step, a verdict note). An identical line
#     repeated is no progress. The time is the note's last edit (comments.tsv column 8,
#     updated_at), else its creation, so an edited checkpoint phase counts when it is edited;
#   - a change on main to its REV or response file, or a new head commit of an open Pull
#     Request naming it: activity.tsv, one line per item, `<ISO time>\t<text naming REVs>`,
#     built by ledger-issue.yml from git and from the open Pull Requests' head commits.
# An open process order (ANSWER-NEEDED to Reviewer or Claude, no Ack yet) is watched too,
# REV row or not: a focused review of a procedure PR has no ledger row (PR #1614 itself). It
# is read from the open-orders table that ledger-issue.sh wrote into issue.md; an order open
# for WATCHDOG_HOURS stalls. The watchdog's own notes and INCOMPLETE checkpoints are skipped
# there (a checkpoint belongs to its REV row).
#
# For a stall it writes ONE note file into <outdir> (the workflow posts each as a comment).
# Its second line starts `STALL <key> <sha8>` (key = the REV, or ORDER-<comment id> with sha
# `-`), which is how the watchdog counts its own notes: the first two go to the owner of the
# move (recover the existing checkpoint, branch or Pull Request); the third tells the Owner;
# after that, nothing. The next note comes WATCHDOG_HOURS after the last one, unless progress
# comes first. It approves, merges and releases nothing. rc 0, or rc 2 on unusable input.
set -u
U="usage: $0 <ledger.md> <comments.tsv> <activity.tsv> <issue.md> <now ISO> <outdir>"
led="${1:?$U}"; ctsv="${2:?$U}"; act="${3:?$U}"; iss="${4:?$U}"; now="${5:?$U}"; out="${6:?$U}"
H="${WATCHDOG_HOURS:-2}"
[ -r "$led" ] && grep -q '^| REV | State | Owner |' "$led" \
    || { echo "review-watchdog: '$led' is not a derived ledger" >&2; exit 2; }
[ -r "$ctsv" ] && [ -r "$act" ] && [ -r "$iss" ] \
    || { echo "review-watchdog: unreadable mailbox, activity or issue file" >&2; exit 2; }
cutoff=$(date -u -d "$now - $H hours" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) \
    || { echo "review-watchdog: '$now' is not a time" >&2; exit 2; }
mkdir -p "$out" || exit 2

# <key> <sha> -> the count of earlier stall notes, and the time of the last one
stalls() { awk -F'\t' -v k="STALL $1 $2" '$4 == 1 && index($6, k) == 1 { n++; t = $2 } END { print n + 0, t }' "$ctsv"; }

# <key> <sha> <who> <last progress> <what stalled> -> one note file, or none
judge() {
    local key=$1 sha=$2 who=$3 prog=$4 what=$5 n lastst last
    read -r n lastst <<<"$(stalls "$key" "$sha")"
    last=$prog; [[ "${lastst:-}" > "$last" ]] && last=$lastst
    [ -n "$last" ] && [[ "$last" > "$cutoff" ]] && return 0
    [ "$n" -ge 3 ] && return 0
    {
        if [ "$n" -lt 2 ]; then
            echo "To: $who -- ANSWER-NEEDED"
            echo "STALL $key $sha: $what, no progress for ${H} h (last: ${prog:-unknown})."
            echo "Resume from the existing checkpoint, branch or Pull Request (WORKFLOW S4.2); do not open a second one."
            echo "Written by the hourly watchdog (test/review-watchdog.sh), note $((n + 1)) of 2 to $who; it approves, merges and releases nothing."
        else
            echo "To: Owner -- FYI"
            echo "STALL $key $sha: two watchdog notes to $who brought no progress ($what; last: ${prog:-unknown})."
            echo "It still waits on $who. Start its cycle by hand (\"check\"). Nothing was approved, merged or released."
        fi
    } > "$out/$key.md"
    echo "review-watchdog: $key $sha ($who): stall note $((n + 1)) written"
}

awk -F'|' '
    function trim(s) { gsub(/^ +| +$/, "", s); return s }
    /^\| REV-/ { o = trim($4); if (o == "Reviewer" || o == "Claude") print trim($2) "\t" o "\t" substr(trim($5), 1, 8) }
' "$led" | while IFS=$'\t' read -r rev who sha; do
    [ -n "$rev" ] || continue
    # The REV as a whole word: REV-20261210-B01 is not REV-20261210-B011. Notes in creation
    # order; a second line already seen for this REV is a repeat, not progress.
    prog=$( { awk -F'\t' -v r="$rev" '
                  $4 == 1 && (" " $5 " " $6 " ") ~ ("[^A-Za-z0-9-]" r "[^A-Za-z0-9]") && index($6, "STALL ") != 1 {
                      if ($6 in seen) next; seen[$6] = 1; print (NF >= 8 && $8 != "" ? $8 : $2) }' "$ctsv"
              awk -F'\t' -v r="$rev" '(" " $2 " ") ~ ("[^A-Za-z0-9-]" r "[^A-Za-z0-9]") { print $1 }' "$act"
            } | sort | tail -1 )
    judge "$rev" "$sha" "$who" "$prog" "its row waits on $who"
done

# Open orders, from the table ledger-issue.sh wrote: | [id](url) | **To**[ (INCOMPLETE...)] | since | says |
awk -F' \\| ' '/^\| \[[0-9]+\]\(/ {
        id = $1; sub(/^\| \[/, "", id); sub(/\].*/, "", id)
        to = $2; kind = (to ~ /INCOMPLETE/); gsub(/\*\*| \(.*/, "", to)
        if ((to == "Reviewer" || to == "Claude") && !kind && index($4, "STALL ") != 1) print id "\t" to "\t" $3
    }' "$iss" | while IFS=$'\t' read -r id who since; do
    judge "ORDER-$id" "-" "$who" "$since" "the mailbox order $id is open without an Ack"
done
exit 0
