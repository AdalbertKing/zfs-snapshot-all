#!/bin/bash
# wait-verdict.sh -- wait until the Reviewer's verdict on a submitted implementation is on main.
#
#   ./test/wait-verdict.sh <REV-id> <implementation sha> [<REV-id> <implementation sha> ...]
#
# Every 5 min: fetch origin/main and read docs/internal/reviews/<REV-id>.md there. A REV is
# answered when its `reviewed-implementation` header names that sha and it has a `verdict`
# header; ends when every REV is. Moved here from a session's scratchpad (Owner 2026-12-22).
# Run it in the background: it changes nothing but the remote-tracking ref `git fetch` moves.
# A verdict sitting in an open review Pull Request is not on main yet (read the mailbox,
# WORKFLOW S3, for that).
#
# rc 0  every REV has a verdict on its sha (printed: REV=VERDICT ...)
# rc 1  timeout (10 h), with what is still waiting
# rc 3  usage
set -u
cd "$(dirname "$0")/.." || exit 3
[ $# -ge 2 ] && [ $(($# % 2)) -eq 0 ] || { echo "usage: $0 <REV-id> <sha> [<REV-id> <sha> ...]" >&2; exit 3; }
args=("$@")
for ((k = 0; k < ${#args[@]}; k += 2)); do
    [[ "${args[k]}" =~ ^REV-[0-9]{8}-[A-Z0-9]+$ ]] || { echo "not a REV id: ${args[k]}" >&2; exit 3; }
    [[ "${args[k+1]}" =~ ^[0-9a-f]{40}$ ]] || { echo "not a full sha: ${args[k+1]}" >&2; exit 3; }
done
end=$(( $(date +%s) + 36000 ))
while :; do
    git fetch -q origin main 2>/dev/null
    all=1; out=""
    for ((k = 0; k < ${#args[@]}; k += 2)); do
        rev="${args[k]}"; sha="${args[k+1]}"
        f=$(git show "origin/main:docs/internal/reviews/$rev.md" 2>/dev/null)
        v=$(sed -n 's/^<!-- verdict: \(.*\) -->$/\1/p' <<< "$f")
        r=$(sed -n 's/^<!-- reviewed-implementation: \(.*\) -->$/\1/p' <<< "$f")
        if [ "${r%%$'\n'*}" = "$sha" ] && [ -n "$v" ]; then
            out="$out $rev=${v%%$'\n'*}"
        else
            all=0; out="$out $rev=waiting"
        fi
    done
    if [ "$all" = 1 ]; then echo "verdicts:$out (main $(git rev-parse --short origin/main))"; exit 0; fi
    [ "$(date +%s)" -lt "$end" ] || { echo "timeout:$out"; exit 1; }
    sleep 300
done
