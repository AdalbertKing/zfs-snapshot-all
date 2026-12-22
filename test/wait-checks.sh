#!/bin/bash
# wait-checks.sh -- wait until the CI of one pushed head has finished, and say whether it is green.
#
#   ./test/wait-checks.sh <full sha> [<run id>]
#
# Without a run id it waits (up to 6 min) for the `tests` run of that head to be scheduled.
# Then it polls every 30 s, up to 40 min, until the run is completed and no check run on the
# head is still pending. Moved here from a session's scratchpad (Owner 2026-12-22): a new
# session must have the same tool, not rebuild it.
#
# rc 0  the run succeeded and every check is success, skipped or neutral
# rc 1  the run or a check failed (named on the last line)
# rc 2  timeout: nothing scheduled, or not finished in 40 min (an unreadable API counts as
#       not finished, never as green)
# rc 3  usage
#
# Reads GitHub through test/gh-api.sh only; changes nothing.
set -u
cd "$(dirname "$0")/.." || exit 3
sha="${1:-}"; run="${2:-}"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "usage: $0 <full sha> [<run id>]" >&2; exit 3; }
[ -z "$run" ] || [[ "$run" =~ ^[0-9]+$ ]] || { echo "run id must be a number" >&2; exit 3; }

if [ -z "$run" ]; then
    for _ in $(seq 1 18); do
        run=$(./test/gh-api.sh GET "actions/runs?per_page=20" 2>/dev/null | python -c "
import sys,json
r=[x['id'] for x in json.load(sys.stdin)['workflow_runs'] if x['head_sha']=='$sha' and x['name']=='tests']
print(r[0] if r else '')" 2>/dev/null)
        [ -n "$run" ] && break
        sleep 20
    done
    [ -n "$run" ] || { echo "TIMEOUT: no tests run scheduled for $sha"; exit 2; }
fi

st="unread"; cr="unread"
for _ in $(seq 1 80); do
    st=$(./test/gh-api.sh GET "actions/runs/$run" 2>/dev/null | python -c "
import sys,json; d=json.load(sys.stdin); print(d['status'], d['conclusion'])" 2>/dev/null) || st=""
    # Every page of check runs (a head has carried 120). gh-api.sh takes one query parameter
    # (no `&`), so pages are GitHub's default 30. A page that cannot be read makes the whole
    # count unknown, never "all green".
    total=0; pending=0; bad=""; cr=""
    for page in 1 2 3 4 5 6 7 8 9 10; do
        pg=$(./test/gh-api.sh GET "commits/$sha/check-runs?page=$page" 2>/dev/null | python -c "
import sys,json; d=json.load(sys.stdin)['check_runs']
pend=[c['name'] for c in d if c['status']!='completed']
bad=[c['name'].replace(' ','_')+':'+str(c['conclusion']) for c in d if c['status']=='completed' and c['conclusion'] not in ('success','skipped','neutral')]
print(len(d), len(pend), ' '.join(bad))" 2>/dev/null) || pg=""
        read -r n p b <<< "$pg"
        [[ "${n:-}" =~ ^[0-9]+$ ]] && [[ "${p:-}" =~ ^[0-9]+$ ]] || { total=x; break; }
        total=$((total + n)); pending=$((pending + p)); bad="$bad${b:+ $b}"
        [ "$n" -lt 30 ] && break
        [ "$page" = 10 ] && total=x    # more than 300: not counted, so not green
    done
    bad="${bad# }"; bad="${bad:--}"; cr="total $total, pending $pending, failed: $bad"
    if [[ "$st" == completed* ]] && [[ "$total" =~ ^[0-9]+$ ]] && [ "$total" -gt 0 ] && [ "$pending" = 0 ]; then
        echo "run $run: $st; checks: $cr"
        [ "$st" = "completed success" ] && [ "$bad" = "-" ] && exit 0
        exit 1
    fi
    sleep 30
done
echo "TIMEOUT run $run: ${st:-unread}; checks: ${cr:-unread}"; exit 2
