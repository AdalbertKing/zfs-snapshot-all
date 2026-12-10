#!/bin/bash
# PreToolUse hook (Bash): no Pull Request is merged by hand unless its head is green.
# Workflow V6.5 S9 (Reviewer, #1383 2026-12-10). The release PR #1611 was merged with the
# check "review coverage since the published release" red: the wait script printed
# bad=[...] and the merge call ran anyway. "Merge on green" was a written rule; this hook
# refuses the call in seconds.
#
# A command that names `pulls/<n>/merge` is allowed only when the Pull Request's head has
# the coverage check and every check run on it is completed with success, skipped or
# neutral. Fails closed: an API read that fails, more check runs than one page holds, or
# no coverage check yet (CI not scheduled) refuses. Exit 2 = refused, the message goes back
# to the session. MERGE_GUARD_API (default test/gh-api.sh) is a stand-in for the suite.
in=$(cat)
cmd=$(printf '%s' "$in" | python -c 'import sys,json; print(json.load(sys.stdin).get("tool_input",{}).get("command",""))' 2>/dev/null) || cmd=$in
pr=$(printf '%s' "$cmd" | grep -oE 'pulls/[0-9]+/merge' | head -1 | grep -oE '[0-9]+')
[ -n "$pr" ] || exit 0
api="${MERGE_GUARD_API:-${CLAUDE_PROJECT_DIR:-.}/test/gh-api.sh}"
COV="review coverage since the published release"
refuse() {
    echo "REFUSED (.claude/hooks/merge-on-green.sh, WORKFLOW S9): Pull Request #$pr: $1. Merge only a head whose every check is green, the coverage check included; a red check is diagnosed, never merged over." >&2
    exit 2
}
sha=$(bash "$api" GET "pulls/$pr" 2>/dev/null | python -c 'import sys,json; print(json.load(sys.stdin)["head"]["sha"])' 2>/dev/null)
[ -n "$sha" ] || refuse "its head could not be read"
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
else: print("GREEN")' "$COV" 2>/dev/null)
[ -n "$verdict" ] || refuse "its check runs could not be read"
[ "$verdict" = GREEN ] || refuse "head ${sha:0:8}: $verdict"
exit 0
