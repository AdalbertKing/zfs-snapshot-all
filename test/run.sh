#!/bin/bash
# Regression tests for gen-cron.sh -- no dependencies beyond bash + coreutils,
# so it runs the same on the Debian hosts and a Git-Bash dev box.
#
#   test/run.sh              run all tests
#   test/run.sh --bless      regenerate every fixtures/*.expected from current
#                            gen-cron output (use ONLY after reviewing a diff you
#                            intend to accept; never bless blindly)
#
# Golden tests: fixtures/<name>.conf is generated and compared (ignoring the
# machine-specific "# Source:" line) against fixtures/<name>.expected.
# Negative tests: negative/<name>.conf must exit non-zero AND print the substring
# in negative/<name>.err.
set -u
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Overridable so a new case can be run against an OLDER gen-cron.sh as a
# negative control -- the only way to show a test actually pins the change
# rather than passing for unrelated reasons. `git stash` is not a substitute:
# it reverts the tests along with the code, so everything "passes" by not
# running (learned the hard way, REV-052).
GEN="${GEN:-$DIR/../gen-cron.sh}"

# Fixed, machine-independent paths so expected output is deterministic.
export REPO_DIR="/REPO" NOTIFY_SCRIPT="/NOTIFY" WARN_SCRIPT="/WARN" DIGEST_SCRIPT="/DIGEST" CRON_LOG="/LOG"
export QUIESCE_PVE_DIR=/nonexistent-pve   # #R3: the agent check reads no real guest config

gen() { bash "$GEN" -c "$1" 2>&1; }
# Drop the machine-specific "# Source:" line and any stray CR, so the golden
# comparison is line-ending-insensitive (a CRLF checkout can't cause a false FAIL).
strip_source() { grep -v '^# Source:' | tr -d '\r'; }

pass=0 fail=0
BLESS=0
[ "${1:-}" = "--bless" ] && BLESS=1

# ---- golden ----
for cfg in "$DIR"/fixtures/*.conf; do
    [ -e "$cfg" ] || continue
    name="$(basename "$cfg" .conf)"
    exp="$DIR/fixtures/$name.expected"
    got="$(gen "$cfg" | strip_source)"
    if [ "$BLESS" -eq 1 ]; then
        printf '%s\n' "$got" > "$exp"
        echo "blessed golden/$name"
        continue
    fi
    if [ ! -f "$exp" ]; then
        echo "FAIL golden/$name (no .expected -- run with --bless after review)"; fail=$((fail+1)); continue
    fi
    want="$(strip_source < "$exp")"
    if [ "$got" = "$want" ]; then
        echo "PASS golden/$name"; pass=$((pass+1))
    else
        echo "FAIL golden/$name"; diff <(printf '%s\n' "$want") <(printf '%s\n' "$got"); fail=$((fail+1))
    fi
done

[ "$BLESS" -eq 1 ] && exit 0

# X27 (owner 2026-10-14): a relationship written as ONE [relation:] block renders the SAME
# crontab as the old [template:] + use_template form -- pinned pair by pair, so a --bless
# that drifted one of them apart is caught here and not waved through.
for old in "$DIR"/fixtures/relation-*-old.expected; do
    [ -e "$old" ] || continue
    new="${old%-old.expected}.expected"
    if cmp -s "$old" "$new"; then
        echo "PASS relation-equivalence/$(basename "$new" .expected)"; pass=$((pass+1))
    else
        echo "FAIL relation-equivalence/$(basename "$new" .expected): the [relation:] form renders a different crontab"; diff "$old" "$new"; fail=$((fail+1))
    fi
done

# ---- negative ----
for cfg in "$DIR"/negative/*.conf; do
    [ -e "$cfg" ] || continue
    name="$(basename "$cfg" .conf)"
    errf="$DIR/negative/$name.err"
    sub="$(cat "$errf" 2>/dev/null | tr -d '\r')"
    out="$(gen "$cfg")"; rc=$?
    if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qF "$sub"; then
        echo "PASS negative/$name"; pass=$((pass+1))
    else
        echo "FAIL negative/$name (rc=$rc, want error containing: '$sub')"; printf '  %s\n' "$out"; fail=$((fail+1))
    fi
done

# ---- [defaults] path settings ----
# These need the five environment variables UNSET, and this harness exports all
# of them at the top so golden output stays machine-independent. That export is
# exactly why the config-field path could never be exercised by an ordinary
# fixture: the environment always won, so a fixture would have passed whether or
# not the feature worked at all. Run explicitly with `env -u` instead.
check() {
    local what="$1" out="$2" want="$3"
    if printf '%s' "$out" | grep -qF -- "$want"; then
        echo "PASS paths/$what"; pass=$((pass+1))
    else
        echo "FAIL paths/$what (no '$want' in output)"; printf '  %s\n' "$out" | head -3; fail=$((fail+1))
    fi
}
pathcfg="$(mktemp)"
cat > "$pathcfg" <<'EOF'
[defaults]
	host_label    = t
	repo_dir      = /home/zfsbackup/zfs-snapshot-all
	notify_script = /home/zfsbackup/notify-fail.sh
	cron_log      = /home/zfsbackup/cron.log
[template:hourly]
	send_schedule = 0 * * * *
	prefix        = a_
[dataset:tank/x]
	use_template = hourly
EOF
noenv_out="$(env -u REPO_DIR -u NOTIFY_SCRIPT -u WARN_SCRIPT -u DIGEST_SCRIPT -u CRON_LOG \
    bash "$GEN" -c "$pathcfg" 2>&1)"
check "repo_dir from config"      "$noenv_out" "/home/zfsbackup/zfs-snapshot-all/snapsend.sh"
check "notify_script from config" "$noenv_out" "/home/zfsbackup/notify-fail.sh"
check "cron_log from config"      "$noenv_out" "/home/zfsbackup/cron.log"
# The other half of the contract: an explicit environment variable still wins.
env_out="$(gen "$pathcfg")"
check "env out-ranks config"      "$env_out" "/REPO/snapsend.sh"
rm -f "$pathcfg"

# D6 (audit 2026-12-04): with no CRON_LOG= and no [defaults] cron_log, root's log is the
# default for root only. Another account (the delegated one) gets its own home -- a run of the
# generator as that account wrote /root/scripts/cron.log into every job line. `id` is stubbed so
# the case does not depend on who runs the suite.
d6dir="$(mktemp -d)"; mkdir -p "$d6dir/bin"
printf '#!/bin/sh\nif [ "$1" = -u ]; then echo "$D6_UID"; else exec /usr/bin/id "$@"; fi\n' > "$d6dir/bin/id"
chmod +x "$d6dir/bin/id"
cat > "$d6dir/c.conf" <<'EOF'
[defaults]
	host_label = d6
[template:hourly]
	send_schedule = 0 * * * *
	prefix        = a_
[dataset:tank/x]
	use_template = hourly
EOF
d6_out="$(env -u REPO_DIR -u NOTIFY_SCRIPT -u WARN_SCRIPT -u DIGEST_SCRIPT -u CRON_LOG \
    D6_UID=1000 HOME=/home/zfsbackup PATH="$d6dir/bin:$PATH" bash "$GEN" -c "$d6dir/c.conf" 2>&1)"
check "D6: another account, no cron_log -> its home" "$d6_out" "/home/zfsbackup/cron.log"
d6_root="$(env -u REPO_DIR -u NOTIFY_SCRIPT -u WARN_SCRIPT -u DIGEST_SCRIPT -u CRON_LOG \
    D6_UID=0 HOME=/root PATH="$d6dir/bin:$PATH" bash "$GEN" -c "$d6dir/c.conf" 2>&1)"
check "D6: root, no cron_log -> root's log" "$d6_root" "/root/scripts/cron.log"
rm -rf "$d6dir"

# ---- the host settings file is a fallback, never a widening ----------------
#
# Reviewer contract, 2026-08-26: `settings.ini` supplies `quiesce` ONLY when the
# tier named none. The second check is the one that matters -- a host default
# that could turn an explicit fail-closed `auto` into `auto,degrade` would mean
# an operator who wrote the safe value silently got the permissive one, which is
# the exact failure `,degrade` is designed not to be.
setcfg="$(mktemp)"; setini="$(mktemp)"
cat > "$setini" <<'EOF'
# a host that has decided crash-consistent beats nothing
quiesce = auto,degrade
EOF
cat > "$setcfg" <<'EOF'
[defaults]
	host_label = t
	dst        = backup/t
[template:hourly]
	send_schedule = 0 * * * *
	prefix        = a_
[dataset:tank/silent]
	use_template = hourly
	notify       = silent
[dataset:tank/explicit]
	use_template = hourly
	quiesce      = auto
	notify       = explicit
EOF
set_out="$(SETTINGS_FILE="$setini" gen "$setcfg")"
silent_line="$(printf '%s\n' "$set_out" | grep -F '(silent)' | head -1)"
explicit_line="$(printf '%s\n' "$set_out" | grep -F '(explicit)' | head -1)"
check "settings fallback fills a silent tier"     "$silent_line"   "-q auto,degrade"
check "settings does NOT widen an explicit auto"  "$explicit_line" "-q auto \""
# ...and the negative control for the fallback itself: with no settings file the
# silent tier must stay silent, or the first check above would pass against a
# gen-cron that always emitted the qualifier.
nofile_out="$(SETTINGS_FILE=/nonexistent/settings.ini gen "$setcfg")"
nofile_line="$(printf '%s\n' "$nofile_out" | grep -F '(silent)' | head -1)"
if printf '%s' "$nofile_line" | grep -qF -- '-q '; then
    echo "FAIL paths/settings absent leaves the tier unquiesced"; printf '  %s\n' "$nofile_line" | head -1; fail=$((fail+1))
else
    echo "PASS paths/settings absent leaves the tier unquiesced"; pass=$((pass+1))
fi
rm -f "$setcfg" "$setini"

# ---- allow-list vs the lookups in the code ----
# Unknown fields are now rejected, which turns "add a field, forget the
# allow-list" into a config that used to work and suddenly does not. This is
# the guard: every field name the code asks for by literal must be accepted.
#
# The accepted set comes from gen-cron.sh --dump-fields (authoritative, no
# source scraping). The used set is a grep, deliberately: if it misses a call
# site the test loses coverage, which is survivable -- a scraper that produced
# FALSE failures on a reformatted line would just get muted, which is not.
declared="$(bash "$GEN" --dump-fields | awk '{print $2}' | sort -u)"
# Comment lines are not lookups. resolve_field_v (#97) takes the variable first and the
# field second; without its own pattern its 64 call sites fell out of this guard.
used="$( { grep -v '^[[:space:]]*#' "$GEN" | grep -oE '\b(resolve_field|require_field|resolve_field_tiered|resolve_field_or_omit) +"?[a-z_]+"?'
           grep -v '^[[:space:]]*#' "$GEN" | grep -oE '\bresolve_field_v +[A-Za-z_][A-Za-z0-9_]* +"?[a-z_]+"?'
           grep -v '^[[:space:]]*#' "$GEN" | grep -oE '\b(ini_has|ini_get) +("\$[a-z_]+"|defaults) +"?[a-z_]+"?'
         } | sed -E 's/.* +"?([a-z_]+)"?$/\1/' | sort -u )"
missing="$(comm -13 <(printf '%s\n' "$declared") <(printf '%s\n' "$used") | tr '\n' ' ')"
missing="$(printf '%s' "$missing" | sed 's/ *$//')"
if [ -z "$missing" ]; then
    echo "PASS fields/every looked-up field is in the allow-list"; pass=$((pass+1))
else
    echo "FAIL fields/looked up but not accepted: $missing"; fail=$((fail+1))
fi

# ---- engine routing contract (REV-20261020-154) ----
# The goldens pin text, and U49 re-blessed a wrong line into one of them
# (push-sync, bare `user@host`, went to snapget). This reads every rendered
# transfer line of every fixture config and checks the engine against the
# transport: a remote dst ([user@]host:path or bare user@host) is a push on
# snapsend; a local dst is a local copy on snapget; no dst is snapshots only
# on snapsend; a source with a host is a pull on snapget.
route_bad=""; route_n=0
for _cfg in "$DIR"/fixtures/*.conf; do
    _out="$(gen "$_cfg" 2>/dev/null)" || continue
    while IFS= read -r _l; do
        _eng="$(printf '%s' "$_l" | grep -oE '/snap(send|get)\.sh' | head -1)"; _eng="${_eng#/}"
        _args="$(printf '%s' "${_l#*${_eng}}" | sed 's/ 2>.*//' | grep -oE '"[^"]*"' | tr -d '"')"
        _src="$(printf '%s\n' "$_args" | sed -n '2p')"; _dst="$(printf '%s\n' "$_args" | sed -n '3p')"
        case "$_src" in
            *:*) _want=snapget.sh ;;                       # pull
            *) case "$_dst" in
                   '') _want=snapsend.sh ;;                # snapshots only
                   *:*|*@*) _want=snapsend.sh ;;           # remote push
                   *) _want=snapget.sh ;;                  # local copy
               esac ;;
        esac
        route_n=$((route_n + 1))
        [ "$_eng" = "$_want" ] || route_bad="$route_bad
  $(basename "$_cfg"): $_eng, want $_want -- src='$_src' dst='$_dst'"
    done < <(printf '%s\n' "$_out" | grep -E '/snap(send|get)\.sh -')
done
if [ -z "$route_bad" ] && [ "$route_n" -gt 0 ]; then
    echo "PASS routing/every rendered transfer line uses the engine its transport needs ($route_n lines)"; pass=$((pass+1))
else
    echo "FAIL routing/engine does not match the transport ($route_n lines):$route_bad"; fail=$((fail+1))
fi

echo "--------------------------------------------"
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
