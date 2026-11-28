#!/bin/bash
# The suites CI can run, derived from test/deps.conf -- never a second list.
#
# tests.yml used to carry the names inline, under a comment promising they were
# "exactly the suites whose deps.conf entry says `needs = nothing`". They were
# not: seven were listed, twenty-nine qualify, and nothing checked the promise.
# The twenty-two that fell out of CI did not stop being run -- they moved onto
# the implementer's machine, serially, on the slowest platform available, where
# one suite costs 13-25 minutes against seconds on a CI runner. That is the cost
# of a hand-maintained duplicate of a field that already exists.
#
# So the list is COMPUTED here and consumed by both the workflow and
# impact.sh --verify. A suite joins CI by declaring `needs = nothing`, which is
# the same act as telling the graph what it needs. There is no second place to
# update and therefore nothing that can drift.
#
# Usage:
#   ./test/ci-suites.sh                        one name per line
#   ./test/ci-suites.sh --json                 JSON array, for a GitHub Actions matrix
#   ./test/ci-suites.sh --impacted=<range>     only those the change obliges (Workflow V6 S6)
#
# --impacted (owner 2026-11-28: "redukcja niepotrzebnie uruchamianych testow i suit"): a
# dispatched matrix ran every suite here whatever the diff was -- 51 jobs for a two-file
# change, each billed as at least a minute on the private repository. With a range
# (`origin/main...HEAD`) the list is this list cut down to what `impact.sh --suites` names.
# It fails SAFE, never narrow: the graph or CI plumbing or a hub library changed, impact.sh
# failed, or it answered __ALL__ (a file the graph does not know) -> the whole list. The
# reason goes to stderr. An empty answer (`[]` with --json) means the change obliges no
# suite that CI can run.
set -u
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 2

json=0; range=""
for a in "$@"; do
    case "$a" in
        --json)        json=1 ;;
        --impacted=?*) range="${a#--impacted=}" ;;
        *) echo "usage: $0 [--json] [--impacted=<range>]" >&2; exit 2 ;;
    esac
done

names=$(awk '
    /^\[suite:/ {
        name = $0
        sub(/^\[suite:/, "", name)
        sub(/\].*$/,    "", name)
        next
    }
    # Only the bare "nothing". A suite needing git, root, ZFS or a second host
    # states so in this field, and must not be swept into a bash-only gate.
    /^needs[ \t]*=[ \t]*nothing[ \t]*$/ { if (name != "") print name; name = "" }
' test/deps.conf | sort -u)

[ -n "$names" ] || { echo "ci-suites: no suite declares 'needs = nothing' -- deps.conf parse failed" >&2; exit 1; }

# The hub rule: these files reach every suite in ways the graph does not spell out, so a
# change to one runs everything. (The pull_request gate in tests.yml carries the same list
# plus test/deps.conf; it does not run while the repository is private.)
HUB='^(test/impact\.sh|test/ci-suites\.sh|\.github/workflows/tests\.yml|lib-zfs-snap\.sh|lib-cron\.sh|lib-scope\.sh)$'
# A CHANGE TO THE GRAPH ITSELF (test/deps.conf) used to run everything too: one new
# `suites =` line started all 51 suites (2026-11-28). What a graph edit can do is hide a
# suite: drop a file's mapping in the same change that edits the file. So the selection is
# made twice, with the graph of the range's merge base and with the new one, and the UNION
# runs. A removed mapping still selects its suite (old graph), an added one selects the new
# suite (new graph). Only files that existed at the base are put to the old graph; a new
# file is the new graph's business. Any doubt -- no merge base, the old graph unreadable,
# either answer __ALL__ -- is still everything.
old_graph_hit() {   # <range> <changed files, one per line> -> the suites the base's graph selects for them
    local a b base conf f files=() out
    case "$1" in *...*) a="${1%%...*}"; b="${1#*...}" ;; *) return 1 ;; esac
    base=$(git merge-base "$a" "${b:-HEAD}" 2>/dev/null) || return 1
    conf=$(mktemp) || return 1
    git show "$base:test/deps.conf" > "$conf" 2>/dev/null || { rm -f "$conf"; return 1; }
    while IFS= read -r f; do
        [ -n "$f" ] && git cat-file -e "$base:$f" 2>/dev/null && files+=("$f")
    done <<< "$2"
    if [ "${#files[@]}" -eq 0 ]; then rm -f "$conf"; return 0; fi
    out=$(IMPACT_CONF="$conf" "${IMPACT:-./test/impact.sh}" --suites -f "${files[@]}" 2>/dev/null); rc=$?
    rm -f "$conf"
    [ "$rc" -eq 0 ] || return 1
    printf '%s\n' "$out"
}
if [ -n "$range" ]; then
    why=""
    if ! changed=$(git diff --name-only "$range" 2>/dev/null); then why="git cannot diff '$range'"
    elif printf '%s\n' "$changed" | grep -qE "$HUB"; then why="the CI plumbing or a hub library changed"
    elif ! hit=$("${IMPACT:-./test/impact.sh}" --suites "$range" 2>/dev/null); then why="impact.sh failed on '$range'"
    elif printf '%s\n' "$hit" | grep -qx '__ALL__'; then why="a changed file is not in the graph"
    elif printf '%s\n' "$changed" | grep -qx 'test/deps.conf'; then
        if ! old=$(old_graph_hit "$range" "$changed"); then why="the graph changed and its old version cannot be asked"
        elif printf '%s\n' "$old" | grep -qx '__ALL__'; then why="the graph changed and its old version does not know a changed file"
        else hit=$(printf '%s\n%s\n' "$hit" "$old" | sort -u)
        fi
    fi
    if [ -n "$why" ]; then
        echo "ci-suites: $why -> every CI suite" >&2
    else
        names=$(for n in $names; do printf '%s\n' "$hit" | grep -qx -- "$n" && echo "$n"; done)
    fi
fi

if [ "$json" -eq 1 ]; then
    printf '['
    sep=""
    for n in $names; do printf '%s"%s"' "$sep" "$n"; sep=","; done
    printf ']\n'
elif [ -n "$names" ]; then
    printf '%s\n' $names
fi
