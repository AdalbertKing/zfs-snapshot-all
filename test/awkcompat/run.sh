#!/usr/bin/env bash
# awkcompat -- the awk on this machine against what the package needs of it (U11, first
# install on Debian 10, 2026-11-18).
#
# There `awk` was mawk 1.3.3, which does not match POSIX character classes: `[[:space:]]`
# matched nothing, profile_prune_ref_ids returned an empty list, and gen-cron refused
# "[relation:X] has no 'tiers'" while deploy.sh's dependency table said "[ok] awk".
#
# Two facts, asked of the awk in PATH:
#   probe   -- deploy.sh's own awk_posix_classes_ok;
#   package -- zfs-backup.sh's own profile_prune_ref_ids, the function that returned
#              nothing on that host, reads the template ids out of a prune fragment.
# Both are lifted from this checkout (product_fn), not copied. They must AGREE: a probe
# that says "ok" over an awk that breaks the package would let deploy.sh wave a broken
# host through again; one that says "broken" over an awk that works would install gawk
# for nothing. (gen-cron's golden fixtures are NOT a discriminator: they passed under
# mawk 1.3.3 in CI, 2026-11-18 -- they never reach use_template.)
# AWKCOMPAT_EXPECT=ok|broken additionally pins the probe's answer: the CI job runs this in
# debian:buster (mawk 1.3.3 -> broken, then ok after gawk) and debian:bookworm (mawk
# 1.3.4 -> ok). Needs bash and coreutils only.
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "$DIR/../.." && pwd)"
pass=0 fail=0
ok()  { echo "PASS $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; shift; printf '    %s\n' "$@"; fail=$((fail+1)); }

# shellcheck source=../harness.sh
. "$REPO/test/harness.sh"
# product_fn ends the suite if either anchor is gone.
eval "$(product_fn "$REPO/deploy.sh" awk_posix_classes_ok)"
eval "$(product_fn "$REPO/zfs-backup.sh" profile_prune_ref_ids)"
# profile_emit renders a profile into the fragment; here the fragment is given as is.
profile_emit() { printf '%s\n' "$1"; }

awk_is="$(readlink -f "$(command -v awk)" 2>/dev/null)"
if awk_posix_classes_ok; then probe=ok; else probe=broken; fi

frag="$(printf '[prune:x]\n\tuse_template = profile__full__hourly, profile__full__daily\n\trecursive = yes\n')"
ids="$(profile_prune_ref_ids "$frag" | paste -sd, -)"
if [ "$ids" = "profile__full__hourly,profile__full__daily" ]; then package=ok; else package=broken; fi
echo "awk = $awk_is: probe=$probe package=$package (template ids: [$ids])"

if [ "$probe" = "$package" ]; then
    ok "deploy.sh's awk probe agrees with profile_prune_ref_ids ($probe)"
else
    bad "deploy.sh's awk probe agrees with profile_prune_ref_ids" \
        "probe=$probe package=$package ($awk_is), ids=[$ids]"
fi
if [ -n "${AWKCOMPAT_EXPECT:-}" ]; then
    if [ "$probe" = "$AWKCOMPAT_EXPECT" ]; then ok "probe answers $AWKCOMPAT_EXPECT for $awk_is (as expected here)"
    else bad "probe answers $AWKCOMPAT_EXPECT for $awk_is" "it answered $probe"; fi
fi
echo "awkcompat: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
