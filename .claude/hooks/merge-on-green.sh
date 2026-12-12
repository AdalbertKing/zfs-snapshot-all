#!/bin/bash
# PreToolUse hook (Bash): no Pull Request is merged by hand unless its head is green.
# Workflow V6.5 S9 (Reviewer, #1383 2026-12-10). The release PR #1611 was merged with the
# check "review coverage since the published release" red: the wait script printed
# bad=[...] and the merge call ran anyway. "Merge on green" was a written rule; this hook
# refuses the call in seconds.
#
# SCOPE: local. It guards the merge calls of a Claude session in this repository and nothing
# else -- not the web UI, not another tool, not the review-merge job. `main`'s ruleset requires
# some checks (GET rules/branches/main), but not the coverage check, by the Owner's decision
# (2026-12-10): review-merge pushes its own merge commit, which carries no checks (#1400).
#
# A command that names `pulls/<n>/merge` passes only when ALL of these hold (Reviewer, PR
# #1614 reviews, rounds 1 and 2):
#   - it is exactly the canonical call, nothing before or after it but an optional
#     `timeout <seconds>`: `test/gh-api.sh PUT pulls/<n>/merge <payload file>` -- no second
#     command, no pipe, redirection, quote, variable or substitution. So the payload checked is
#     the one gh-api.sh sends (its third argument), and one call merges one Pull Request;
#   - that payload carries "sha", and that sha is the head that was checked: GitHub then
#     refuses the merge itself if the head moved after the check;
#   - the coverage check on that head is completed with SUCCESS (skipped or neutral is not
#     coverage), and every other check run is completed with success, skipped or neutral.
# Every page of check runs is read (`?page=N`, GitHub's 30 a page; gh-api.sh takes no '&'):
# a push plus a dispatched matrix gives over 100 (#1659, 120). Fails closed: a page that
# cannot be read or parsed, pages that disagree on total_count, a repeated run id, a run of
# another head, fewer runs than total_count, more than 20 pages, or no coverage check yet
# (CI not scheduled) refuses. Exit 2 = refused, the message goes back to the
# session. MERGE_GUARD_API (default test/gh-api.sh) is a stand-in for the suite.
in=$(cat)
cmd=$(printf '%s' "$in" | python -c 'import sys,json; print(json.load(sys.stdin).get("tool_input",{}).get("command",""))' 2>/dev/null) || cmd=$in
printf '%s' "$cmd" | grep -qE 'pulls/[0-9]+/merge' || exit 0
api="${MERGE_GUARD_API:-${CLAUDE_PROJECT_DIR:-.}/test/gh-api.sh}"
COV="review coverage since the published release"
pr=$(printf '%s' "$cmd" | grep -oE 'pulls/[0-9]+/merge' | head -1 | grep -oE '[0-9]+')
refuse() {
    echo "REFUSED (.claude/hooks/merge-on-green.sh, WORKFLOW S9): Pull Request #$pr: $1. Merge one Pull Request per call, with a payload file carrying the checked head's \"sha\", only when the coverage check succeeded and every other check is green; a red check is diagnosed, never merged over." >&2
    exit 2
}
# The canonical call: [timeout N] [./]test/gh-api.sh PUT pulls/<n>/merge <payload>, one line.
CANON='^(timeout [0-9]+ )?(\./)?test/gh-api\.sh PUT pulls/[0-9]+/merge [A-Za-z0-9_./:~-]+$'
[ "$(printf '%s\n' "$cmd" | wc -l)" -eq 1 ] && printf '%s' "$cmd" | grep -qE "$CANON" \
    || refuse "not the canonical call alone ([timeout N] ./test/gh-api.sh PUT pulls/<n>/merge <payload file>, nothing else in the command)"
payload=${cmd##* }
sha=$(bash "$api" GET "pulls/$pr" 2>/dev/null | python -c 'import sys,json; print(json.load(sys.stdin)["head"]["sha"])' 2>/dev/null)
[ -n "$sha" ] || refuse "its head could not be read"
want=$(python -c 'import sys,json; print(json.load(open(sys.argv[1])).get("sha",""))' "$payload" 2>/dev/null)
[ -n "$want" ] || refuse "the payload '$payload' has no \"sha\": the merge would not be bound to the checked head"
[ "$want" = "$sha" ] || refuse "the payload sha ${want:0:8} is not the head ${sha:0:8}"
pages=$(mktemp -d) || refuse "no temporary directory for the check runs"
trap 'rm -rf "$pages"' EXIT
n=0; have=0
while :; do
    n=$((n + 1))
    [ "$n" -le 20 ] || refuse "more than 20 pages of check runs"
    bash "$api" GET "commits/$sha/check-runs?page=$n" > "$pages/$n.json" 2>/dev/null \
        || refuse "check runs page $n could not be read"
    tc=$(python -c 'import sys,json; d=json.load(open(sys.argv[1], encoding="utf-8")); print(d["total_count"], len(d["check_runs"]))' \
        "$pages/$n.json" 2>/dev/null) || refuse "check runs page $n is not a check-runs answer"
    total=${tc% *}; have=$((have + ${tc#* }))
    [ "${tc#* }" -gt 0 ] && [ "$have" -lt "$total" ] || break
done
verdict=$(python -c '
import sys, json, glob, os
sha, cov_name, d = sys.argv[1], sys.argv[2], sys.argv[3]
docs = [json.load(open(os.path.join(d, "%d.json" % i), encoding="utf-8")) for i in range(1, len(glob.glob(os.path.join(d, "*.json"))) + 1)]
r = [x for p in docs for x in p["check_runs"]]
totals = set(p["total_count"] for p in docs)
ids = [x.get("id") for x in r]
if len(totals) != 1: print("the pages disagree on total_count: %s" % sorted(totals)); sys.exit()
if None in ids or len(set(ids)) != len(ids): print("a check run is missing its id or is listed twice"); sys.exit()
if len(r) != totals.pop(): print("read %d check runs, GitHub counts %d" % (len(r), docs[0]["total_count"])); sys.exit()
if any(x.get("head_sha") != sha for x in r): print("a check run of another head"); sys.exit()
cov = [x for x in r if x["name"] == cov_name]
pend = [x["name"] for x in r if x["status"] != "completed"]
bad = [x["name"] + ":" + str(x["conclusion"]) for x in r if x["status"] == "completed" and x["conclusion"] not in ("success", "skipped", "neutral")]
if bad: print("red: " + ", ".join(bad))
elif pend: print("still running: " + ", ".join(pend[:5]))
elif not cov: print("no coverage check on the head yet")
elif any(x["conclusion"] != "success" for x in cov): print("the coverage check did not succeed: " + ", ".join(str(x["conclusion"]) for x in cov))
else: print("GREEN")' "$sha" "$COV" "$pages" 2>/dev/null)
[ -n "$verdict" ] || refuse "its check runs could not be read"
[ "$verdict" = GREEN ] || refuse "head ${sha:0:8}: $verdict"
exit 0
