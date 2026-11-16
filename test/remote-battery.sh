#!/bin/bash
# remote-battery.sh -- run, on the test host, every suite a change obliges.
#
#   ./test/remote-battery.sh <ref> [base]        (base defaults to origin/main)
#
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
# Request body.
set -u
cd "$(dirname "$0")/.." || exit 2
ref="${1:?usage: $0 <ref> [base]}"; base="${2:-origin/main}"

list=$(./test/remote-suite.sh list "$ref" "$base") || { echo "remote-battery: cannot list the suites" >&2; exit 2; }
suites=$(printf '%s\n' "$list" | tr -d '\r' | grep -E '^[a-z0-9_]+$' || true)
if printf '%s\n' "$list" | tr -d '\r' | grep -qx '__ALL__'; then
    suites=$(echo gencron; for d in test/*/; do d=${d%/}; [ -x "$d/run.sh" ] && basename "$d"; done)
fi
[ -n "$suites" ] || { echo "remote-battery: no suite is impacted by $base...$ref"; exit 0; }

rc=0; ran=0; manual=""; t0=$(date +%s)
for s in $suites; do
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
echo "remote-battery: $ran suite(s) run at $ref, $(( $(date +%s) - t0 ))s, rc=$rc${manual:+; NOT run (manual):$manual}"
exit $rc
