#!/bin/bash
# release/coverage-preflight.sh -- the review-coverage gate, run on a candidate before it can
# reach a release (Workflow V6.4, Reviewer and Owner, #1383 2026-12-06).
#
#   coverage-preflight.sh <dev-repo> <candidate-rev>
#
# Why: 1.0.44 was refused by release/coverage-gate.sh only at publication (2026-12-06). 20
# audit-package commits lay in no submitted range, and a batch (REV-20261206-B01) had to be
# reviewed before the release could go. The same gate, run on every Pull Request, names such a
# file while its package is still open.
#
# What it compares: the PUBLISHED release (the RELEASE-OF of the release repository's main)
# against the candidate, with the ledger DERIVED AT THE CANDIDATE. On a Pull Request the
# candidate holds the new response, so its range counts. This is submission coverage, not the
# approval gate: release/review-gate.sh and publish.sh still judge the verdicts at release.
#
# Fails closed: a RELEASE-OF that cannot be read, is not a full commit id or is not in this
# repository's history, a ledger that does not derive, or the gate's own rc 2 is rc 2 here.
# rc 0 covered; rc 1 a shipped file in a state no submitted range reaches (the gate names it).
#
# COVERAGE_RELEASE_URL (default the release repository's raw RELEASE-OF) and COVERAGE_LEDGER
# (a ledger file instead of --derive) are stand-ins for the release suite only.
set -u
dev="${1:?usage: $0 <dev-repo> <candidate-rev>}"; cand="${2:?usage: $0 <dev-repo> <candidate-rev>}"
URL="${COVERAGE_RELEASE_URL:-https://raw.githubusercontent.com/AdalbertKing/zfsbackup/main/RELEASE-OF}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "coverage-preflight: $* -- fail closed (rc 2)" >&2; exit 2; }

# curl's own rc decides, read before any pipe: a transfer cut after the first line has already
# printed a plausible id, and `curl | head` returns head's rc (Reviewer, #1383 2026-12-06).
raw="$(curl -fsSL --max-time 30 "$URL" 2>/dev/null)" || fail "cannot read the published RELEASE-OF from $URL"
pub="$(printf '%s\n' "$raw" | head -n 1 | tr -d '\r')"
[[ "$pub" =~ ^[0-9a-f]{40}$ ]] || fail "the published RELEASE-OF '$pub' is not a full commit id"
git -C "$dev" cat-file -e "$pub^{commit}" 2>/dev/null \
    || fail "the published RELEASE-OF ${pub:0:12} is not in the history of $dev (fetch it first)"
rev="$(git -C "$dev" rev-parse -q --verify "$cand^{commit}")" || fail "'$cand' is not a commit of $dev"

led="$(mktemp)"; trap 'rm -f "$led"' EXIT
if [ -n "${COVERAGE_LEDGER:-}" ]; then
    cp -- "$COVERAGE_LEDGER" "$led" || fail "cannot read COVERAGE_LEDGER '$COVERAGE_LEDGER'"
else
    bash "$dev/test/reviewctl.sh" --derive "$rev" > "$led" || fail "the ledger of ${rev:0:12} does not derive"
fi
echo "coverage-preflight: published ${pub:0:12} -> candidate ${rev:0:12}"
rc=0; bash "$here/coverage-gate.sh" "$dev" "$pub" "$rev" < "$led" || rc=$?
case "$rc" in
    0) exit 0 ;;
    1) echo "coverage-preflight: submit the named change (a response with 'implementation:' and '<!-- base: -->', or a batch) in this package" >&2; exit 1 ;;
    *) fail "the coverage gate could not run (rc $rc)" ;;
esac
