#!/bin/bash
# remote-battery.sh -- run, on the test host, the suites a change obliges that CI cannot run.
#
#   ./test/remote-battery.sh [--all] <ref> [base]        (base defaults to origin/main)
#
# WHAT RUNS HERE (Workflow V6 S6; owner 2026-11-28, "Testy na lab?"): only the impacted
# suites CI cannot run -- root, real ZFS, a git checkout (today snapsend, scenarios,
# delsnaps, reviewctl). An impacted suite that `test/ci-suites.sh` lists is printed as
# `CI <suite>` and left to the dispatched matrix, which runs them in parallel in minutes;
# this loop ran them serially (37 suites: 1754 s on 2026-11-27) and the matrix then ran
# them again. `--all` runs every impacted suite here, for when the matrix cannot be
# dispatched. Without a readable `test/ci-suites.sh` it also runs everything: not knowing
# what CI covers must not shrink what is tested. The same holds when this checkout's
# test/deps.conf or test/ci-suites.sh differ from the ref's, or the ref does not resolve
# here: the CI list must be the candidate's own list, the one the dispatch uses (Reviewer,
# PR #1387), or it is not used.
#
# The history of this script, kept for the reason behind it:
# Owner, 2026-11-15: the dev repository goes private, and GitHub Actions minutes on a
# private repository are counted (a full run had 55 jobs, measured 2026-11-15, each
# billed as at least a minute). CI there keeps only the gates (syntax, graph, ledger,
# release); the suite battery runs on pve9 instead. This is that battery:
# `remote-suite.sh list` lists the suites (`test/impact.sh --suites base...ref`,
# computed on the test host), and each runs through `remote-suite.sh`, so every
# constraint of that script holds here too. One line per suite (a failing one adds up
# to five failing cases); the full logs stay in the test host's remote-suite cache.
# `gencron` runs test/run.sh, as in CI. rc 0 only when every impacted suite ran here
# and passed; rc 3 when all that ran passed but a manual suite (`remote`) is still owed
# by hand (REV-20261116-199: a suite nobody ran must not read as passed); rc 1 when a
# suite failed; rc 2 when the selection itself failed. Put the summary in the Pull
# Request body. The rc speaks for the lab part only: the `CI` lines are green when the
# dispatched run for the same code is.
set -u
cd "$(dirname "$0")/.." || exit 2
all=0; [ "${1:-}" = --all ] && { all=1; shift; }
ref="${1:?usage: $0 [--all] <ref> [base]}"; base="${2:-origin/main}"

list=$(./test/remote-suite.sh list "$ref" "$base") || { echo "remote-battery: cannot list the suites" >&2; exit 2; }
suites=$(printf '%s\n' "$list" | tr -d '\r' | grep -E '^[a-z0-9_]+$' || true)
# __ALL__ (an unknown file, or a change to the graph itself) comes from `list`, which the test
# host computes on freshly fetched refs, with the candidate's suite names as `all:<suite>`
# lines. Nothing here reads this checkout's refs or runners for it (Reviewer, PR #1391 B2):
# a stale or missing local ref cannot shrink the run. __ALL__ without names fails closed.
if printf '%s\n' "$list" | tr -d '\r' | grep -qx '__ALL__'; then
    suites=$(printf '%s\n' "$list" | tr -d '\r' | sed -n 's/^all:\([a-z0-9_]\{1,\}\)$/\1/p')
    [ -n "$suites" ] || { echo "remote-battery: the selection is __ALL__ but names no suite" >&2; exit 2; }
    echo "remote-battery: every suite of $ref (the test host's selection is __ALL__)" >&2
fi
[ -n "$suites" ] || { echo "remote-battery: no suite is impacted by $base...$ref"; exit 0; }

ci=""
if [ "$all" -eq 0 ]; then
    if git rev-parse -q --verify "$ref^{commit}" >/dev/null 2>&1 \
       && git diff --quiet "$ref" -- test/deps.conf test/ci-suites.sh 2>/dev/null; then
        ci=$(./test/ci-suites.sh 2>/dev/null | tr -d '\r') || ci=""
        [ -n "$ci" ] || echo "remote-battery: test/ci-suites.sh gave no list -- running every impacted suite here" >&2
    else
        echo "remote-battery: this checkout's suite graph is not provably $ref's -- running every impacted suite here" >&2
    fi
fi

rc=0; ran=0; manual=""; left=""; t0=$(date +%s)
for s in $suites; do
    if [ -n "$ci" ] && printf '%s\n' "$ci" | grep -qx -- "$s"; then echo "CI   $s  left to the dispatched CI matrix"; left="$left $s"; continue; fi
    # `remote` needs a SECOND host (test/deps.conf: --peer user@host); it is a manual
    # obligation, run by hand and recorded in the PR, never an unattended FAIL.
    if [ "$s" = remote ]; then echo "MANUAL $s  needs a second host (--peer), run by hand"; manual="$manual $s"; continue; fi
    ran=$((ran + 1))
    out=$(./test/remote-suite.sh "$s" "$ref" 2>&1); r=$?
    tot=$(printf '%s\n' "$out" | grep -E '^PASS=|passed, [0-9]+ failed' | tail -n 1)
    if [ "$r" -eq 0 ]; then echo "PASS $s  $tot"
    else rc=1; echo "FAIL $s  $tot"; printf '%s\n' "$out" | grep -E '^FAIL ' | head -n 5 | sed 's/^/    /'; fi
done
[ "$rc" -eq 0 ] && [ -n "$manual" ] && rc=3
echo "remote-battery: $ran suite(s) run at $ref against $base, $(( $(date +%s) - t0 ))s, rc=$rc${manual:+; NOT run (manual):$manual}${left:+; left to the CI matrix: $(echo $left | wc -w)}"
exit $rc
