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

# ---- A9: the job list (--job-list) against what the guards read from the lines ----
# The capacity guard runs for real (--compare) on the real generator; only the trust root is a copy,
# so that the owner and mode checks pass wherever the checkout lies. The growth guard works from the
# list; what it takes from it is held against the lines, read by its former parser (growth-lines.awk).
A9="$(mktemp -d)"; mkdir -p "$A9/bin" "$A9/conf" "$A9/state"; chmod 755 "$A9" "$A9/bin" "$A9/conf"
cp "$DIR/../lib-joblist.sh" "$A9/bin/"; : > "$A9/bin/lib-cron.sh"
# A9_MUT: a sed script put on the finished list, as a generator that lost something would write it.
cat > "$A9/bin/gen-cron.sh" <<GC
#!/bin/bash
bash "$GEN" "\$@"; rc=\$?
for a in "\$@"; do case "\$a" in --job-list=*) [ -z "\${A9_MUT:-}" ] || sed -i "\$A9_MUT" "\${a#*=}" ;; esac; done
exit \$rc
GC
chmod 644 "$A9/bin/"*
a9_growth() (   # as the guard does: check the list, take its rows -- against the lines of the same render
    . "$A9/bin/lib-joblist.sh"; rc=0
    for c in "$A9/conf"/jobs.h.conf "$A9/conf"/jobs.h.*.conf; do
        [ -e "$c" ] || continue
        rm -f "$A9/gl"; bash "$A9/bin/gen-cron.sh" -c "$c" --job-list="$A9/gl" > "$A9/gb" 2>/dev/null
        awk -f "$DIR/growth-lines.awk" "$A9/gb" > "$A9/gf"
        if ! why="$(joblist_check "$A9/gl" "$c" "$(id -un)" unknown-ok)"; then echo "$c: $why"; rc=3; continue; fi
        joblist_rows_growth "$A9/gl" > "$A9/gr"
        if why="$(joblist_diff "$A9/gf" "$A9/gr")"; then echo "$c: zgodne, faktów: $(grep -c . "$A9/gf")"; else printf '%s: RÓŻNICE\n%s\n' "$c" "$why"; rc=3; fi
    done; exit "$rc"
)
a9() {   # <capacity|growth> -> output, rc of the guard's --compare on $A9/conf/jobs.h.conf
    if [ "$1" = growth ]; then a9_growth 2>&1; return; fi
    ZFS_GUARD_CONFDIR="$A9/conf" ZFS_GUARD_CONFHOST=h ZFS_GUARD_GENCRON="$A9/bin/gen-cron.sh" ZFS_GUARD_TRUST_UID="$(id -u)" \
    ZFS_GUARD_LOCK="$A9/lock" ZFS_GROWTH_LOCK="$A9/lock" ZFS_GUARD_PEERS="$A9/peers" ZFS_GROWTH_STATE="$A9/state" SETTINGS_FILE=/dev/null ZFS_ALERT_CONF=/dev/null \
        bash "$DIR/../hostscripts/$1-guard.sh" --compare 2>&1
}
a9_conf() { cat > "$A9/conf/jobs.h.conf"; chmod 644 "$A9/conf/jobs.h.conf"; }
a9_repl() {   # <sources> <section line...>
    local src="$1"; shift
    { printf '[defaults]\nhost_label = h\n\n[replica:r1]\nsource = %s\ndst = usb/replica\nschedule = 0 3 * * *\n' "$src"; printf '%s\n' "$@"; } | a9_conf
}
a9_ok()  { echo "PASS joblist/$1"; pass=$((pass+1)); }
a9_bad() { echo "FAIL joblist/$1"; shift; printf '  %s\n' "$@"; fail=$((fail+1)); }

# Every fixture: the same facts by both roads, for both guards, and a block that does not change.
a9_n=0; a9_diff=""
for _cfg in "$DIR"/fixtures/*.conf; do
    a9_conf < "$_cfg"
    [ "$(gen "$_cfg")" = "$(bash "$GEN" -c "$_cfg" --job-list="$A9/l" 2>&1)" ] || a9_diff="$a9_diff
  $(basename "$_cfg"): the block changes with --job-list"
    for _g in capacity growth; do
        _o="$(a9 $_g)"; _rc=$?; a9_n=$((a9_n + 1))
        [ "$_rc" -eq 0 ] && [[ "$_o" == *"zgodne"* ]] || a9_diff="$a9_diff
  $(basename "$_cfg") $_g rc=$_rc: $_o"
    done
done
if [ -z "$a9_diff" ] && [ "$a9_n" -gt 60 ]; then a9_ok "every fixture: the list and the lines agree for both guards, the block is byte-identical ($a9_n comparisons)"
else a9_bad "fixtures ($a9_n comparisons)" "$a9_diff"; fi

# Replica shapes. <name> <records expected> <growth: same|extra> <sources> <lines...>
a9_long=tank/a; for _i in 1 2 3 4 5 6 7 8 9 10 11 12; do a9_long="$a9_long,tank/a-long-source-name-number-$_i"; done
a9_shape() {
    local name="$1" want="$2" gr="$3" n oc og rc rg; shift 3
    a9_repl "$@"
    bash "$GEN" -c "$A9/conf/jobs.h.conf" --job-list="$A9/l" >/dev/null 2>"$A9/err"
    n="$(grep -cE '^(copy|prune)' "$A9/l" 2>/dev/null)"
    oc="$(a9 capacity)"; rc=$?; og="$(a9 growth)"; rg=$?
    if [ "$gr" = same ]; then [ "$rg" -eq 0 ] || rg=bad
    # The growth guard takes the prune of the replica's own target for a dataset to watch. The
    # list does not; that row is the old reader's mistake, and it must be named, alone.
    else [ "$rg" -eq 3 ] && [[ "$og" == *"tylko stary odczyt: usb/replica/"* ]] && [[ "$og" != *"tylko lista"* ]] || rg=bad; fi
    if [ "$n" = "$want" ] && [ "$rc" -eq 0 ] && [ "$rg" != bad ]; then a9_ok "replica shape: $name ($n records)"
    else a9_bad "replica shape: $name" "records $n, want $want; capacity rc=$rc: $oc" "growth: $og" "$(head -3 "$A9/err")"; fi
}
a9_shape "one source, two disks"            1 same  tank/a 'prefix = replica_' 'media = removable' 'media_guids = 111,222'
a9_shape "two sources, recursive"           2 same  tank/z,tank/a 'prefix = replica_' 'media = removable' 'media_guids = 111,222' 'recursive = yes'
a9_shape "keep, two sources"                4 extra tank/z,tank/a 'prefix = replica_' 'media = removable' 'keep = 5'
a9_shape "own history, fixed, two sources"  8 extra tank/z,tank/a 'passive = yes' 'vacuum = automated_daily:30 automated_monthly:12'
a9_shape "scheduled and on insert"          4 same  tank/z,tank/a 'passive = yes' 'media = removable' 'on_insert = yes'
a9_shape "over cron's limit"               13 same  "$a9_long" 'prefix = replica_' 'media = removable' 'media_guids = 111,222'
a9_shape "a name with a colon"              2 same  tank/a:b,tank/c 'prefix = replica_'
a9_shape "an excluded child"                1 same  tank/a 'prefix = replica_' 'recursive = yes' 'flags = -X ^tank/a/zz$ -E automated_hourly'

# What a list that lost or changed something must meet: never "the same".
a9_repl tank/z,tank/a,tank/m 'prefix = replica_' 'media = removable' 'media_guids = 111,222' 'recursive = yes'
printf '\n[template:t]\nprune_schedule = 5 1 * * *\npattern = automated_daily\nretain = -D7\n[prune:tank/z]\nuse_template = t\nrecursive = yes\n' >> "$A9/conf/jobs.h.conf"
a9_base="$(a9 capacity)"; a9_rc=$?
if [ "$a9_rc" -eq 0 ]; then a9_ok "mutations: the untouched list agrees"; else a9_bad "mutations: the untouched list" "rc=$a9_rc $a9_base"; fi
a9_mut() {   # <what> <sed script> [text the answer must hold]
    local o rc; o="$(A9_MUT="$2" a9 capacity)"; rc=$?
    if [ "$rc" -eq 3 ] && [[ "$o" == *"${3:-}"* ]] && [[ "$o" != *zgodne* ]]; then a9_ok "mutation refused: $1"
    else a9_bad "mutation: $1" "rc=$rc $o"; fi
}
a9_mut "a source dropped, footer mended"      '/source=tank\/a\t/d; s/records=4/records=3/'     'czynności 2 z 3'
a9_mut "a source dropped, counts mended"     '/source=tank\/m\t/d; s,ord=\([12]\)/3,ord=\1/2,; s/records=4/records=3/'  'tylko stary odczyt: SRC'
a9_mut "a source doubled over another"       's/source=tank\/a\t/source=tank\/z\t/'                  'tylko lista'
a9_mut "another tag"                         's/\ttag=\t/\ttag=x\t/'                                 RÓŻNICE
a9_mut "a disk missing"                      's/disks=111,222/disks=111/'                            RÓŻNICE
a9_mut "one digit of a disk"                 's/disks=111,222/disks=111,223/'                        RÓŻNICE
a9_mut "another target"                      's/target=usb/target=usc/'                              RÓŻNICE
a9_mut "recursion lost"                      's/recursive=1/recursive=0/'                            RÓŻNICE
a9_mut "retention called a bookmark prune"   's/scope=snapshots/scope=bookmarks/'                    'tylko stary odczyt: OWN'
a9_mut "another family"                      's/pattern=automated_daily/pattern=automated_/'         RÓŻNICE
a9_mut "a retention line with no record"     '/^prune/d; s/records=4/records=3/'                     'linia R1 bez rekordu'
a9_mut "an action numbered twice"            's,ord=2/3,ord=1/3,'                                    powtórzona
a9_mut "cut before the end"                  '$d'                                                    ucięta
a9_mut "empty"                               '1,$d'                                                  pusta
a9_mut "a field missing"                     's/\ttag=\t/\t/'                                        'pole tag'
a9_mut "an unknown kind"                     's/^prune/purge/'                                       'nieznany rodzaj'
a9_mut "an unknown version"                  '1s/\t1\t/\t2\t/'                                       wersja
a9_mut "an action numbered past the count"   's,ord=3/3,ord=7/3,'                                    'czynność 7 z 3'

# B49 F1: whose list it is, and each field's own values, broken one at a time.
a9_mut "another config"                      '1s,config=,config=/other,'                             'innego configu'
a9_mut "another account"                     '1s/account=/account=x/'                                'innego konta'
a9_mut "no config named"                     '1s/\tconfig=[^\t]*//'                                  'czyja to lista'
a9_mut "no account named"                    '1s/\taccount=.*//'                                     'czyja to lista'
a9_mut "an empty account"                    '1s/account=.*/account=/'                               'czyja to lista'
a9_mut "two accounts"                        '1s/$/\taccount=root/'                                  'czyja to lista'
for _i in 'engine:bogus' 'engine:' 'medium:invalid' 'local:2' 'recursive:' 'atomic:x' 'passive:yes' 'exact:' 'skip_parent:2' 'mirror:' \
          'source_keep:0' 'disks:111,,222' 'port:ssh' 'source:' 'label:' 'schedule:'; do
    a9_mut "copy ${_i%%:*}='${_i#*:}'"       "/^copy/s/\t${_i%%:*}=[^\t]*/\t${_i%%:*}=${_i#*:}/"     "zła wartość pola ${_i%%:*}"
done
a9_mut "prune scope='all'"                   '/^prune/s/scope=[a-z]*/scope=all/'                     'zła wartość pola scope'
a9_mut "prune dataset=''"                    '/^prune/s/dataset=[^\t]*/dataset=/'                    'zła wartość pola dataset'
a9_mut "a field twice"                       '/^copy/s/$/\tport=22/'                                 'pole port'
a9_mut "a field nobody writes"               '/^copy/s/$/\tporrt=22/'                                'nieznane pole porrt'
a9_mut "local with a remote host"            '/^copy/s/remote=/remote=root@far/'                     'się wykluczają'
a9_mut "a retention record on a job line"    's/^prune\tline=R1/prune\tline=J1/'                     'J1'
_o="$(a9 capacity)"; _rc=$?
if [ "$_rc" -eq 0 ]; then a9_ok "the same list, unbroken, still agrees"; else a9_bad "the unbroken list" "rc=$_rc $_o"; fi

# B49 F2: the list never lands on the config, whatever name it is given.
cp "$A9/conf/jobs.h.conf" "$A9/keep"; ln "$A9/conf/jobs.h.conf" "$A9/hard"; ln -s "$A9/conf/jobs.h.conf" "$A9/soft"; echo 'mine' > "$A9/other"
for _f in "$A9/conf/jobs.h.conf" "$A9/conf/../conf/jobs.h.conf" "$A9/hard" "$A9/soft" "$A9/other"; do
    _o="$(bash "$GEN" -c "$A9/conf/jobs.h.conf" --job-list="$_f" 2>&1)"; _rc=$?
    if [ "$_rc" -ne 0 ] && [[ "$_o" == *"--job-list="* ]] && cmp -s "$A9/keep" "$A9/conf/jobs.h.conf" && [ "$(cat "$A9/other")" = mine ]; then
        a9_ok "not written over: ${_f#"$A9"/}"
    else a9_bad "written over: ${_f#"$A9"/}" "rc=$_rc $(head -1 "$A9/conf/jobs.h.conf")"; cp "$A9/keep" "$A9/conf/jobs.h.conf"; fi
done
rm -f "$A9/hard" "$A9/soft" "$A9/new"; a9_new=0
for _i in 1 2; do bash "$GEN" -c "$A9/conf/jobs.h.conf" --job-list="$A9/new" >/dev/null 2>&1 && grep -q '^#end' "$A9/new" && a9_new=$((a9_new + 1)); done
if [ "$a9_new" -eq 2 ]; then a9_ok "a new file and an older list are written"; else a9_bad "an ordinary output" "$a9_new of 2"; fi

# What no guard compares yet is read from the records themselves.
a9_has() {   # <what> <text the list must hold>... ; the config is in place, \t is a tab
    local what="$1" w miss=""; shift
    bash "$GEN" -c "$A9/conf/jobs.h.conf" --job-list="$A9/l" >/dev/null 2>"$A9/err" || miss=" (rc $?: $(head -1 "$A9/err"))"
    for w in "$@"; do grep -qF -- "$(printf '%b' "$w")" "$A9/l" || miss="$miss
    no: $w"; done
    if [ -z "$miss" ]; then a9_ok "record: $what"; else a9_bad "record: $what" "$miss" "$(cat "$A9/l")"; fi
}
a9_repl tank/a 'passive = yes' 'media = removable' 'on_insert = yes' 'recursive = yes' 'flags = -X ^tank/a/zz$ -E automated_hourly'
a9_has "on insert, passive, exclusions, a mirror" 'schedule=0 3 * * *\tengine=get\t' 'schedule=on-insert\tengine=get\t' \
    '\tpassive=1\tmedium=removable\t' '\tmirror=1\tsource_keep=\t' '\texclude=^tank/a/zz$\t' '\texclude_family=automated_hourly\t'
a9_repl tank/a 'prefix = replica_' 'media = removable' 'keep = 5'
a9_has "keep prunes the source too, and does not mirror" '\tmirror=0\tsource_keep=1\t' 'scope=replica\tdataset=usb/replica/tank/a\t'
a9_repl tank/a 'passive = yes' 'vacuum = automated_daily:30'
a9_has "own history does not mirror" '\tmedium=fixed\t' '\tmirror=0\tsource_keep=\t'
a9_tpl() {   # <schedule> <dataset section line...>
    local s="$1"; shift
    { printf '[defaults]\nhost_label = h\n[template:t]\nsend_schedule = %b\nprefix = a_\n[dataset:tank/a]\nuse_template = t\n' "$s"; printf '%s\n' "$@"; } | a9_conf
}
a9_tpl '1 * * * *' 'dst = usb/x' 'recursive = flat' 'flags = -t -S'
a9_has "the exact target, the parent skipped" '\texact=1\tskip_parent=1\t' '\toptions=-R -t -S\t'
a9_tpl '1\t*\t*\t*\t*' 'dst = usb/x'
a9_has "a schedule with tabs" 'schedule=1 * * * *\t'
a9_tpl '1 * * * *' 'dst = usb/x' 'flags = -Y'; _o="$(a9 capacity)"; _rc=$?
if [ "$_rc" -eq 3 ] && [[ "$_o" == *"option -Y"* ]]; then a9_ok "an option not known here refuses the list"; else a9_bad "unknown option" "rc=$_rc $_o"; fi

# The growth guard's own facts, lost one at a time.
printf '[defaults]\nhost_label = h\n[template:t]\nprune_schedule = 5 1 * * *\npattern = automated_daily\nretain = -D7\n[prune:root@far:tank/z,root@far:tank/y]\nuse_template = t\nrecursive = yes\nssh_flags = -p 2222 -K /k -k /kh -c aes\npair_label = rel\n' | a9_conf
_o="$(a9 growth)"; _rc=$?
if [ "$_rc" -eq 0 ] && [[ "$_o" == *"faktów: 2"* ]]; then a9_ok "remote retention: the untouched list agrees"; else a9_bad "remote retention" "rc=$_rc $_o"; fi
a9_gmut() {   # <what> <sed script>
    local o rc; o="$(A9_MUT="$2" a9 growth)"; rc=$?
    if [ "$rc" -eq 3 ] && [[ "$o" == *RÓŻNICE* ]]; then a9_ok "mutation refused (growth): $1"; else a9_bad "growth mutation: $1" "rc=$rc $o"; fi
}
a9_gmut "the host"           's/remote=root@far/remote=root@near/'
a9_gmut "the port"           's/port=2222/port=22/'
a9_gmut "the key"            's,key=/k\t,key=\t,'
a9_gmut "the known hosts"    's,known_hosts=/kh,known_hosts=,'
a9_gmut "the cipher"         's/cipher=aes/cipher=/'
a9_gmut "the pair label"     's/pair=rel/pair=/'
a9_gmut "recursion"          's/recursive=1/recursive=0/'
a9_gmut "one dataset twice"  's,dataset=tank/y\t,dataset=tank/z\t,'
a9_gmut "called local"       's/remote=root@far/remote=/'

# A comparison that could not be made is not an agreement; neither is a host with no config.
printf '#!/bin/sh\nexit 1\n' > "$A9/bin/comm"; chmod 755 "$A9/bin/comm"
_o="$(PATH="$A9/bin:$PATH" a9 growth)"; _rc=$?; rm -f "$A9/bin/comm"
if [ "$_rc" -eq 3 ] && [[ "$_o" != *zgodne* ]]; then a9_ok "a failing comm is not an agreement"; else a9_bad "a failing comm" "rc=$_rc $_o"; fi
mv "$A9/conf/jobs.h.conf" "$A9/x"; _o="$(a9 capacity)"; _rc=$?; mv "$A9/x" "$A9/conf/jobs.h.conf"
if [ "$_rc" -eq 1 ] && [[ "$_o" == *"brak configu"* ]]; then a9_ok "no config: said, rc 1"; else a9_bad "no config" "rc=$_rc $_o"; fi

# A name the engine would take for a host is not guessed at, and the list is refused as a whole.
printf '[defaults]\nhost_label = h\n[template:t]\nsend_schedule = 1 * * * *\nprefix = a_\n[dataset:tank/a:b]\nuse_template = t\ndst = usb/x\n' | a9_conf
bash "$GEN" -c "$A9/conf/jobs.h.conf" --job-list="$A9/l" >/dev/null 2>"$A9/err"; _o="$(a9 capacity)"; _rc=$?
if grep -q "^unknown.*reason=a local source with ':'" "$A9/l" && [ "$_rc" -eq 3 ]; then a9_ok "a local source read as a host is unknown, not a guess"
else a9_bad "a local source with ':'" "rc=$_rc $_o" "$(cat "$A9/l" "$A9/err" 2>/dev/null)"; fi

# B50: one section can name several datasets. Found on a production config: the list counted the
# sections and refused itself. Every shape must agree in both guards with the records it holds.
a9_comma() {   # <what> <records expected> <config text after the defaults>
    local n oc rc og rg
    printf '[defaults]\nhost_label = h\n[template:t]\nsend_schedule = 1 * * * *\nprefix = a_\nprune_schedule = 5 1 * * *\npattern = a_\nretain = -D7\n%b' "$3" | a9_conf
    bash "$GEN" -c "$A9/conf/jobs.h.conf" --job-list="$A9/l" >/dev/null 2>"$A9/err"
    n="$(grep -cE '^(copy|snap|prune)' "$A9/l")"; oc="$(a9 capacity)"; rc=$?; og="$(a9 growth)"; rg=$?
    if [ "$n" = "$2" ] && [ "$rc" -eq 0 ] && [ "$rg" -eq 0 ]; then a9_ok "comma list: $1 ($n records)"
    else a9_bad "comma list: $1" "records $n, want $2" "capacity rc=$rc $oc" "growth rc=$rg $og" "$(head -2 "$A9/err")"; fi
}
a9_comma "a copy and its own prune"            4 '[dataset:tank/a,tank/b]\nuse_template = t\ndst = usb/x\n'
a9_comma "snapshots only, two sections grouped" 6 '[dataset:tank/a,tank/b]\nuse_template = t\n[dataset:tank/c]\nuse_template = t\n'
a9_comma "a push"                              4 '[dataset:tank/a,tank/b]\nuse_template = t\ndst = root@far:usb/x\n'
a9_comma "retention"                           2 '[prune:tank/a,tank/b]\nuse_template = t\n'
a9_comma "bookmarks, two sections grouped"     3 '[prune-bookmarks:tank/a,tank/b]\nage = -d30\nschedule = 30 4 * * *\nrecursive = yes\n[prune-bookmarks:tank/c]\nage = -d30\nschedule = 30 4 * * *\nrecursive = yes\n'
_o="$(A9_MUT='/dataset=tank\/b\t/d; s/records=3/records=2/' a9 capacity)"; _rc=$?
if [ "$_rc" -eq 3 ] && [[ "$_o" == *"czynności 2 z 3"* ]]; then a9_ok "comma list: one dataset of a section dropped is refused"; else a9_bad "comma list: a dropped dataset" "rc=$_rc $_o"; fi
# A pull names one source; the old reader does not look at it, so only the list can say it is odd.
printf '[defaults]\nhost_label = h\n[template:t]\nsend_schedule = 1 * * * *\nprefix = a_\n[dataset:usb/tank/a,tank/b]\nuse_template = t\nsrc = root@h1:tank/a,tank/b\n' | a9_conf
bash "$GEN" -c "$A9/conf/jobs.h.conf" --job-list="$A9/l" >/dev/null 2>"$A9/err"; _o="$(a9 capacity)"; _rc=$?
if grep -q '^unknown.*several sources' "$A9/l" && [ "$_rc" -eq 3 ]; then a9_ok "a pull with a comma list is unknown, not one odd name"; else a9_bad "a pull with a comma list" "rc=$_rc $_o" "$(cat "$A9/l")"; fi

# Two configs of one host are judged apart; a missing reader is said, not skipped.
a9_repl tank/a 'prefix = replica_'; cp "$A9/conf/jobs.h.conf" "$A9/conf/jobs.h.acc.conf"
_o="$(a9 growth)"; _rc=$?
if [ "$_rc" -eq 0 ] && [ "$(printf '%s\n' "$_o" | grep -c zgodne)" = 2 ]; then a9_ok "each config is compared on its own"; else a9_bad "two configs" "rc=$_rc $_o"; fi
rm -f "$A9/conf/jobs.h.acc.conf"; mv "$A9/bin/lib-joblist.sh" "$A9/bin/x"
_o="$(a9 capacity)"; _rc=$?; mv "$A9/bin/x" "$A9/bin/lib-joblist.sh"
if [ "$_rc" -eq 1 ] && [[ "$_o" == *"nie ufam"* ]]; then a9_ok "no reader beside the generator: said, rc 1"; else a9_bad "no reader" "rc=$_rc $_o"; fi
_o="$(bash "$GEN" -c "$A9/conf/jobs.h.conf" --job-list="$A9/l" --install 2>&1)"; _rc=$?
if [ "$_rc" -ne 0 ] && [[ "$_o" == *"--job-list describes"* ]]; then a9_ok "--job-list never goes with --install"; else a9_bad "--job-list with --install" "rc=$_rc $_o"; fi
# --compare must not make a real run step aside, nor leave a trace.
a9_repl tank/a 'prefix = replica_'; rm -rf "$A9/lock" "$A9/state"; _o="$(a9 capacity)"
if [ "$(grep -c zgodne <<< "$_o")" = 1 ] && [ ! -e "$A9/lock" ] && [ ! -e "$A9/state" ]; then a9_ok "--compare takes no lock and writes no state"; else a9_bad "--compare left a trace" "$(ls -d "$A9/lock" "$A9/state" 2>/dev/null)"; fi
rm -rf "$A9"

echo "--------------------------------------------"
echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
