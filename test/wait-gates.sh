#!/bin/bash
# wait-gates.sh -- wait only for the CI GATES of one pushed head, not for its suites.
#
#   ./test/wait-gates.sh <full sha>
#
# Rule R21: the lab battery starts once the gates of its own head are green. wait-checks.sh waits
# for the whole run; measured 2026-12-23: the gates were done 36 s after the start, the run after
# 8 min, and the battery stood idle in between (owner, "Tak, przyspiesz"). This answers only
# whether the battery may start. Whether a head may be MERGED is wait-checks.sh, as before.
#
# rc 0  every gate below succeeded
# rc 1  a gate failed, was cancelled or was skipped (named)
# rc 2  timeout, 10 min: a gate not listed yet, still running, or an unreadable API
# rc 3  usage
#
# Reads GitHub through test/gh-api.sh only; changes nothing.
set -u
cd "$(dirname "$0")/.." || exit 3
sha="${1:-}"
{ [ $# -eq 1 ] && [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; } || { echo "usage: $0 <full sha>" >&2; exit 3; }
# The gate jobs of .github/workflows/tests.yml by name, and `evalfree`, a suite R21 names as a gate.
# test/impact/run.sh compares this list with the workflow.
GATES="bash -n on every tracked shell script
dependency graph matches the tree
review ledger (whose move)
review coverage since the published release
release package builds (manifest, scrub)
awk from zero (Debian 10 mawk 1.3.3, Debian 12)
evalfree"

last="nothing read"
for _ in $(seq 1 "${WAIT_GATES_TRIES:-60}"); do
    # Every page (30 a page); a page that cannot be read makes this look "not finished".
    all=""; read_ok=0
    for page in 1 2 3 4 5 6 7 8 9 10; do
        # The transfer's own rc first: a failed call is not read, whatever it printed.
        raw=$(./test/gh-api.sh GET "commits/$sha/check-runs?page=$page" 2>/dev/null) || break
        pg=$(python -c "
import sys,json
d=json.load(sys.stdin)['check_runs']
print('n', len(d))
for c in d: print(c['status'] + ':' + str(c['conclusion']) + '|' + c['name'])" 2>/dev/null <<< "$raw" | tr -d '\r') || pg=""
        n=$(sed -n '1s/^n //p' <<< "$pg")
        [[ "$n" =~ ^[0-9]+$ ]] || break
        all="$all$(sed 1d <<< "$pg")"$'\n'
        [ "$n" -lt 30 ] && { read_ok=1; break; }
    done
    if [ "$read_ok" = 1 ]; then
        green=0; want=0; bad=""
        while IFS= read -r g; do
            want=$((want + 1))
            # A gate listed twice (a push and a dispatch) has to succeed in each of its runs.
            states=$(awk -v g="$g" 'substr($0, index($0, "|") + 1) == g { print substr($0, 1, index($0, "|") - 1) }' <<< "$all")
            [ -n "$states" ] || continue
            if grep '^completed:' <<< "$states" | grep -qv '^completed:success$'; then bad="$bad; $g"
            elif ! grep -qv '^completed:success$' <<< "$states"; then green=$((green + 1)); fi
        done <<< "$GATES"
        [ -z "$bad" ] || { echo "gates of $sha: FAILED:${bad#;}"; exit 1; }
        [ "$green" -eq "$want" ] && { echo "gates of $sha: $green of $want green (the suites are not in this answer)"; exit 0; }
        last="$green of $want green"
    else last="checks not read"; fi
    sleep "${WAIT_GATES_POLL:-10}"
done
echo "TIMEOUT gates of $sha: $last"; exit 2
