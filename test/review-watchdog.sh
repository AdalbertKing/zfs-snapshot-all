#!/bin/bash
# review-watchdog.sh -- the stall watchdog of the review ledger (Workflow V6.5 S3).
#
#   ./test/review-watchdog.sh <ledger.md> <comments.tsv> <activity.tsv> <now ISO-8601 UTC> <outdir>
#
# Why (Reviewer, #1383 2026-12-10): eight scheduled Reviewer cycles between 00:00 and 07:00
# CET were marked "completed" in 5-27 s and wrote nothing for B04/B06; the Owner found the
# stall in the morning. A scheduler's "completed" is not project progress, so something that
# is not the stalled agent has to look at what GitHub shows.
#
# A row that is somebody's move (Reviewer or Claude) STALLS when nothing has named its REV for
# WATCHDOG_HOURS (default 2, two hourly runs): no trusted mailbox note naming it in its first
# two lines (a checkpoint, a verdict note, an earlier stall note), no change on main to its REV
# or response file, no open Pull Request naming it. activity.tsv holds the main changes and open PRs: one line
# per item, `<ISO time>\t<text naming REVs>`, built by ledger-issue.yml from git and the open
# Pull Requests. comments.tsv is the mailbox as ledger-issue.sh reads it.
#
# For a stalled row it writes ONE note file into <outdir> (the workflow posts each as a
# comment). Its second line starts `STALL <REV> <sha8>`, which is how the watchdog counts its
# own notes for that REV and submitted SHA: the first two go to the row's owner (recover the
# existing checkpoint, branch or Pull Request); the third tells the Owner; after that, nothing.
# A stall note names the REV, so it restarts the clock: the next one comes WATCHDOG_HOURS later.
# It approves, merges and releases nothing. rc 0 always, except unusable input (rc 2).
set -u
U="usage: $0 <ledger.md> <comments.tsv> <activity.tsv> <now ISO> <outdir>"
led="${1:?$U}"; ctsv="${2:?$U}"; act="${3:?$U}"; now="${4:?$U}"; out="${5:?$U}"
H="${WATCHDOG_HOURS:-2}"
[ -r "$led" ] && grep -q '^| REV | State | Owner |' "$led" \
    || { echo "review-watchdog: '$led' is not a derived ledger" >&2; exit 2; }
[ -r "$ctsv" ] && [ -r "$act" ] || { echo "review-watchdog: unreadable mailbox or activity file" >&2; exit 2; }
cutoff=$(date -u -d "$now - $H hours" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) \
    || { echo "review-watchdog: '$now' is not a time" >&2; exit 2; }
mkdir -p "$out" || exit 2

awk -F'|' '
    function trim(s) { gsub(/^ +| +$/, "", s); return s }
    /^\| REV-/ { o = trim($4); if (o == "Reviewer" || o == "Claude") print trim($2) "\t" o "\t" substr(trim($5), 1, 8) }
' "$led" | while IFS=$'\t' read -r rev who sha; do
    [ -n "$rev" ] || continue
    # The REV as a whole word: REV-20261210-B01 is not REV-20261210-B011.
    last=$( { awk -F'\t' -v r="$rev" '$4 == 1 && (" " $5 " " $6 " ") ~ ("[^A-Za-z0-9-]" r "[^A-Za-z0-9]") { print $2 }' "$ctsv"
              awk -F'\t' -v r="$rev" '(" " $2 " ") ~ ("[^A-Za-z0-9-]" r "[^A-Za-z0-9]") { print $1 }' "$act"
            } | sort | tail -1 )
    [ -n "$last" ] && [[ "$last" > "$cutoff" ]] && continue
    n=$(awk -F'\t' -v k="STALL $rev $sha" '$4 == 1 && index($6, k) == 1' "$ctsv" | wc -l)
    n=$((n + 0))
    [ "$n" -ge 3 ] && continue
    since=${last:-unknown}
    {
        if [ "$n" -lt 2 ]; then
            echo "To: $who -- ANSWER-NEEDED"
            echo "STALL $rev $sha: no move for ${H} h (last note, main change or open Pull Request naming it: $since)."
            echo "Resume from the existing checkpoint, branch or Pull Request (WORKFLOW S4.2); do not open a second one."
            echo "Written by the hourly watchdog (test/review-watchdog.sh), note $((n + 1)) of 2 to $who; it approves, merges and releases nothing."
        else
            echo "To: Owner -- FYI"
            echo "STALL $rev $sha: two watchdog notes to $who brought no move (last activity: $since)."
            echo "The row still waits on $who. Start its cycle by hand (\"check\"). Nothing was approved, merged or released."
        fi
    } > "$out/$rev.md"
    echo "review-watchdog: $rev $sha ($who): stall note $((n + 1)) written"
done
exit 0
