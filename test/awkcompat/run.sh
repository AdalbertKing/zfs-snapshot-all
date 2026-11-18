#!/usr/bin/env bash
# awkcompat -- the awk on this machine against what the package needs of it (U11, first
# install on Debian 10, 2026-11-18).
#
# There `awk` was mawk 1.3.3, which does not match POSIX character classes: `[[:space:]]`
# matched nothing, profile_prune_ref_ids returned an empty list, and gen-cron refused
# "[relation:X] has no 'tiers'" while deploy.sh's dependency table said "[ok] awk".
#
# Two facts, asked of the awk in PATH:
#   probe  -- deploy.sh's own awk_posix_classes_ok (cut out of deploy.sh, not a copy);
#   golden -- gen-cron.sh renders the [relation:] fixtures exactly as their .expected.
# They must AGREE: a probe that says "ok" over an awk that breaks gen-cron would let
# deploy.sh wave a broken host through again, and a probe that says "broken" over an awk
# that works would install gawk for nothing. AWKCOMPAT_EXPECT=ok|broken additionally pins
# the probe's answer: the CI job runs this in debian:buster (mawk 1.3.3 -> broken, then
# ok after gawk) and debian:bookworm (mawk 1.3.4 -> ok). Needs bash and coreutils only.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "$DIR/../.." && pwd)"
export REPO_DIR="/REPO" NOTIFY_SCRIPT="/NOTIFY" WARN_SCRIPT="/WARN" DIGEST_SCRIPT="/DIGEST" CRON_LOG="/LOG"
pass=0 fail=0
ok()  { echo "PASS $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; shift; printf '    %s\n' "$@"; fail=$((fail+1)); }

# shellcheck source=../harness.sh
. "$REPO/test/harness.sh"
# The probe as deploy.sh has it (product_fn ends the suite if the anchor is gone).
eval "$(product_fn "$REPO/deploy.sh" awk_posix_classes_ok)"

awk_is="$(readlink -f "$(command -v awk)" 2>/dev/null)"
if awk_posix_classes_ok; then probe=ok; else probe=broken; fi

golden=ok; diffs=""
for cfg in "$REPO"/test/fixtures/relation-*.conf; do
    exp="${cfg%.conf}.expected"
    [ -r "$exp" ] || continue
    got="$(bash "$REPO/gen-cron.sh" -c "$cfg" 2>&1 | grep -v '^# Source:' | tr -d '\r')"
    if [ "$got" != "$(tr -d '\r' < "$exp")" ]; then
        golden=broken; diffs="$diffs $(basename "$cfg") [$(printf '%s\n' "$got" | grep -m1 -iE 'error|fatal' )]"
    fi
done
echo "awk = $awk_is: probe=$probe golden=$golden"

if [ "$probe" = "$golden" ]; then
    ok "deploy.sh's awk probe agrees with gen-cron's [relation:] golden output ($probe)"
else
    bad "deploy.sh's awk probe agrees with gen-cron's [relation:] golden output" \
        "probe=$probe golden=$golden ($awk_is)" "golden differences:$diffs"
fi
if [ -n "${AWKCOMPAT_EXPECT:-}" ]; then
    if [ "$probe" = "$AWKCOMPAT_EXPECT" ]; then ok "probe answers $AWKCOMPAT_EXPECT for $awk_is (as expected here)"
    else bad "probe answers $AWKCOMPAT_EXPECT for $awk_is" "it answered $probe"; fi
fi
echo "awkcompat: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
