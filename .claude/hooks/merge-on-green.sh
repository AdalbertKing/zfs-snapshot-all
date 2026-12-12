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
# Fails closed: an API read that fails, more check runs than one page holds, or no coverage
# check yet (CI not scheduled) refuses. Exit 2 = refused, the message goes back to the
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
verdict=$(bash "$api" GET "commits/$sha/check-runs?per_page=100" 2>/dev/null | python -c '
import sys, json
d = json.load(sys.stdin); r = d.get("check_runs", [])
if d.get("total_count", 0) != len(r): print("more check runs than one page holds"); sys.exit()
cov = [x for x in r if x["name"] == sys.argv[1]]
pend = [x["name"] for x in r if x["status"] != "completed"]
bad = [x["name"] + ":" + str(x["conclusion"]) for x in r if x["status"] == "completed" and x["conclusion"] not in ("success", "skipped", "neutral")]
if bad: print("red: " + ", ".join(bad))
elif pend: print("still running: " + ", ".join(pend[:5]))
elif not cov: print("no coverage check on the head yet")
elif any(x["conclusion"] != "success" for x in cov): print("the coverage check did not succeed: " + ", ".join(str(x["conclusion"]) for x in cov))
else: print("GREEN")' "$COV" 2>/dev/null)
[ -n "$verdict" ] || refuse "its check runs could not be read"
[ "$verdict" = GREEN ] || refuse "head ${sha:0:8}: $verdict"
exit 0
