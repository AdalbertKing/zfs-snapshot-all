#!/bin/bash
# Tests for zfs-backup.sh's pure/local logic: name validation, peer_label
# parity with deploy.sh's own, cron-config templating idempotency, and the
# section-removal logic used by remove-client.
#
# No root, no ZFS, no network, no live deploy.sh/--pair/--join call: this
# suite only exercises the functions that do not touch a peer or a pool.
# Everything that DOES (add-client's --pair call, activate-client's
# --draft-config/snapget.sh -n/gen-cron.sh --install) needs a real pairing
# between two hosts and is covered by manual live verification instead --
# see docs/internal/reviews/responses/ for that evidence once it exists.
#
#   ./test/zfsbackup/run.sh
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
. "$SCRIPT_DIR/../harness.sh"   # product_fn / product_range, from THIS checkout (section 96 repoints SCRIPT_DIR later; this runs first)
ZFSBACKUP="${ZFSBACKUP:-$REPO/zfs-backup.sh}"
PY_OR_PYTHON=""; for _c in python3 python; do "$_c" -c "import sys" >/dev/null 2>&1 && { PY_OR_PYTHON="$_c"; break; }; done
[ -r "$ZFSBACKUP" ] || { echo "cannot find zfs-backup.sh at $ZFSBACKUP" >&2; exit 1; }

WORK="$(mktemp -d)"

# Hermetic ssh. This suite's header promises "no network", but several SUT
# functions shell out to `ssh`, and the fixtures point them at unroutable
# addresses (peer.example, 10.x, 192.168.x). A bare ssh to one of those does not
# fail fast: on a CI runner the SYN goes nowhere and the call blocks on the
# kernel's connect timeout (~127s each, since most call sites carry no explicit
# ConnectTimeout). That is what made this leg take 34 minutes on CI while it
# finishes in a few on a laptop, where ssh to the same dead address returns
# almost at once. A global stub makes any UNSTUBBED ssh fail immediately with
# 255 -- "could not connect", the exact result an unreachable host produces,
# only without the wait. Tests that need ssh to behave differently prepend their
# own stub (13 of them do), which still wins on PATH; nothing here can rely on a
# bare ssh SUCCEEDING, because no fixture address is reachable. Exported so the
# `( ... )` subshells and `bash -c` re-sources below inherit it.
_GLOBAL_STUBBIN="$WORK/_ssh_stub"; mkdir -p "$_GLOBAL_STUBBIN"
printf '#!/bin/sh\nexit 255\n' > "$_GLOBAL_STUBBIN/ssh"
chmod +x "$_GLOBAL_STUBBIN/ssh"
export PATH="$_GLOBAL_STUBBIN:$PATH"

# profile_release_tmp: this suite SOURCES zfs-backup.sh, so any profile it loads
# in this very shell (rather than in one of the `( ... )` subshells below) is
# this shell's to release -- zfs-backup.sh arms its own EXIT trap only in the
# shell that rendered the profile, and will not displace the trap of a consumer
# that sourced it. Defined later in the file; by EXIT it exists.
trap 'profile_release_tmp; rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
ok()  { echo "PASS $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; shift; printf '  %s\n' "$@"; FAIL=$((FAIL+1)); }

# Source, not exec: guarded by the same BASH_SOURCE==$0 idiom update-control.sh
# uses, so this reaches the helper functions without running the dispatch.
# shellcheck disable=SC1090
# X27 (owner 2026-10-14): the shipped profiles no longer include the one-family GFS
# LADDER shape (default became "every tier its own family"). The ladder MACHINERY --
# profile rendering, ensure_cron_config, gen-cron -G -- is still here and still tested,
# so this suite runs on the shipped profiles PLUS the old ladder ones from
# test/fixtures/profiles-ladder (where `default` is the ladder). Tests about what is
# SHIPPED read $REPO/profiles directly.
export PROFILE_ROOT="$WORK/profiles"
mkdir -p "$PROFILE_ROOT"
cp "$REPO"/profiles/*.conf "$PROFILE_ROOT"/
cp "$REPO"/test/fixtures/profiles-ladder/*.conf "$PROFILE_ROOT"/
source "$ZFSBACKUP"

# REV-20260811-109 L0 targeted execution. `--section <id>` runs ONLY the named focused
# group and skips every unrelated earlier/later assertion, so a narrow REV-102/108/110
# audit correction can be iterated in seconds instead of the whole suite. No argument
# runs the FULL regression suite (L1) with equivalent coverage -- the targeted group
# is self-contained (it builds its own fixtures below) and is ALSO run by the full
# suite, so there is one source of truth, not a fork. Supported id: `retention` (the
# REV-102/108/110 source-retention audit group) and numeric aliases.
ONLY_SECTION=""
if [ "${1:-}" = "--section" ]; then ONLY_SECTION="${2:-}"; fi
# `./test/remote-suite.sh zfsbackup <ref> only=<section>` hands the word over as SUITE_ONLY,
# the way test/snapsend reads it. Until 2026-11-28 only snapsend read it, so on the lab host
# this suite always ran whole (177 s in CI) for a change to one verb. --section wins.
[ -n "$ONLY_SECTION" ] || ONLY_SECTION="${SUITE_ONLY:-}"
case "$ONLY_SECTION" in
    ""|retention|57|58|59|102|108|110|records|fataldie|invocation|flags|noeval|statusjson|showconfig|listprofiles|monitorjson|rev136|exportrel|saveprof|listjobs|showscope|gfsshape|jobstats|listdatasets|preparesource|delrel|passivepick|probehistory|mirrorguard|k4grant|editrel|runreplicas|statusquiesce|addsource|replicamonitor|editconfig|pairctl|snaponly) ;;
    *) echo "unknown --section '$ONLY_SECTION' (known: retention | 57 | 58 | 59 | 102 | 108 | 110 | records | fataldie | invocation | flags | noeval | statusjson | showconfig | listprofiles | monitorjson | rev136 | exportrel | saveprof | listjobs | showscope | gfsshape | jobstats | listdatasets | preparesource | delrel | passivepick | probehistory | mirrorguard | k4grant | editrel | runreplicas | statusquiesce | addsource | replicamonitor | editconfig | pairctl | snaponly)" >&2; exit 2 ;;
esac

# THE SELECTOR HAS TO SELECT. Measured 2026-09-08: the only guard in this file
# covered 41 lines of 11221, so `--section showscope` ran 99.6% of the suite --
# every "focused" run today was the full battery, about 25 minutes each on the
# Windows box. Each self-contained section is now gated on its own name.
want() {   # <section name> -> 0 when this section should run
    [ -z "$ONLY_SECTION" ] && return 0
    [ "$ONLY_SECTION" = "$1" ] && return 0
    # THE NUMBERED NAMES ARE ALIASES, and saying so is the fix for the second
    # half of the same defect. 57/58/59/102/108/110 are REV ids of cases
    # that live INSIDE the retention block; the usage line offered them, the
    # case statement accepted them, and nothing keyed on them -- so
    # `--section 57` ran the whole suite before, and nothing at all after the
    # sections were gated. Caught by test/realshape, which asserts that every
    # name this file offers actually selects something.
    case "$1:$ONLY_SECTION" in
        retention:57|retention:58|retention:59|retention:102|retention:108|retention:110)
            return 0 ;;
    esac
    return 1
}


# Everything from here to the retention group is full-suite-only: skipped under a
# targeted --section run. The retention group (below the matching `fi`) is self-
# contained and always eligible.
# The profile-fixture helpers live ABOVE the full-suite-only guard, because the
# self-contained group below it calls them. They were inside it until
# 2026-08-27, so every targeted `--section` run died at the first call with
# `mkprof_copy: command not found` and never reached the sections it had been
# asked for -- the L0 execution REV-109 built, silently unusable.

mkprof_copy() {   # <target profile, without the .conf>
    mkdir -p "$(dirname "$1")"
    cp "$PROFILE_ROOT/default.conf" "$1.conf"
}
mkprof_add() {    # <target profile dir> <section header> <line>
    awk -v want="$2" -v add="$3" '
        { print }
        $0 == want && !done { print add; done=1 }
    ' "$1.conf" > "$1.conf.new" && mv "$1.conf.new" "$1.conf"
}

if [ -z "$ONLY_SECTION" ]; then

# --- 1. client_name_valid ----------------------------------------------------
for good in pve2 site-a-pve1 client.1 a_b; do
    if client_name_valid "$good"; then ok "client_name_valid accepts '$good'"; else bad "client_name_valid accepts '$good'" "rejected"; fi
done
for bad_name in "" "pve2/x" "pve2 x" 'pve2;rm' "pve2\`id\`"; do
    if client_name_valid "$bad_name"; then bad "client_name_valid rejects '$bad_name'" "accepted"; else ok "client_name_valid rejects '$bad_name'"; fi
done
# Kampania 3 (2026-10-22): a NEW name may not start with '-' or '.' (later verbs take it
# as an argument; it names a record file). An EXISTING record keeps being accepted.
for bad_name in "-x" ".x" ".." "-"; do
    if client_name_new_ok "$bad_name"; then bad "client_name_new_ok rejects '$bad_name'" "accepted"; else ok "client_name_new_ok rejects a new name '$bad_name'"; fi
done
if client_name_new_ok "pve2.lab-1" && client_name_valid "-x"; then
    ok "client_name_new_ok accepts 'pve2.lab-1'; an existing '-x' record still passes client_name_valid"
else
    bad "client_name_new_ok / client_name_valid split" "pve2.lab-1 refused or -x no longer valid"
fi
nl_out="$( (cmd_local_backup --name=-x --source=hdd/a --target=hdd/b) 2>&1 )"
case "$nl_out" in
    *"not starting with a dot or dash"*) ok "local-backup refuses --name=-x before touching anything" ;;
    *) bad "local-backup refuses --name=-x" "$nl_out" ;;
esac

# --- 1b. simple two-server public flow ---------------------------------------
# add-client's ordinary form accepts --host and injects mode=backup itself.
# This drives the real command function with only deploy.sh stubbed: no root,
# network or ZFS, but the exact package-building arguments and durable client
# record are observed.
SF="$WORK/simpleflow"; mkdir -p "$SF/clients" "$SF/relationships" "$SF/pve-nodes"
SF_DEPLOY="$SF/deploy-stub.sh"
cat > "$SF_DEPLOY" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$SIMPLE_FLOW_PAIR_LOG"
exit 0
EOF
chmod +x "$SF_DEPLOY"
export SIMPLE_FLOW_PAIR_LOG="$SF/pair.log"
out="$( (
    profile_validate_file() { return 0; }
    read_server_conf() { DEFAULT_TARGET=""; LOCAL_USER="zfsbackup"; }
    CLIENTS_DIR="$SF/clients"
    RELATIONSHIPS_DIR="$SF/relationships"
    PVE_NODES_DIR="$SF/pve-nodes"
    DEPLOY="$SF_DEPLOY"
    cmd_add_client pve2 --host=192.168.28.8:22 --target=hdd/backups
) 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
        && grep -q -- '--peer=192.168.28.8' "$SF/pair.log" \
        && grep -q -- '--mode=backup' "$SF/pair.log" \
        && grep -q '^STATE=pending_enroll$' "$SF/clients/pve2.conf" \
        && grep -qF 'ACTIVE_ENDPOINT=192.168.28.8:22' "$SF/clients/pve2.conf"; then
    ok "simple flow: add-client --host defaults to backup and writes pending relationship"
else
    bad "simple flow: add-client --host defaults to backup and writes pending relationship" "rc=$rc out=$out pair=$(cat "$SF/pair.log" 2>/dev/null) record=$(cat "$SF/clients/pve2.conf" 2>/dev/null)"
fi
# Test from zero 2 (2026-11-05, D10): --landing reaches --pair, so the pull root deploy.sh
# creates and delegates is <target>/<landing>, not <target>/<peer address> beside it.
# deploy.sh itself refuses a bad name.
: > "$SF/pair.log"
out="$( (
    profile_validate_file() { return 0; }
    read_server_conf() { DEFAULT_TARGET=""; LOCAL_USER="zfsbackup"; }
    mkdir -p "$SF/d10/clients" "$SF/d10/relationships"   # own record dir: the lifecycle cases below count *.conf in $SF/clients
    CLIENTS_DIR="$SF/d10/clients"; RELATIONSHIPS_DIR="$SF/d10/relationships"; PVE_NODES_DIR="$SF/pve-nodes"
    DEPLOY="$SF_DEPLOY"
    cmd_add_client pve3 --host=192.168.28.9:22 --target=hdd/backups --landing=pve3x
) 2>&1)"; rc=$?
d10_err=$(bash "$REPO/deploy.sh" --landing='a/b' 2>&1 >/dev/null | tail -1)
if [ "$rc" -eq 0 ] && grep -q -- '--landing=pve3x' "$SF/pair.log" \
        && case "$d10_err" in *"--landing='a/b' -- one directory name"*) true ;; *) false ;; esac \
        && grep -qF 'local dest_root="$PEER_TARGET/${PEER_LANDING:-$label}"' "$REPO/deploy.sh"; then
    ok "pairing (D10): add-client --landing passes --landing to deploy.sh --pair, whose pull root is <target>/<landing>; a bad name is refused"
else
    bad "pairing (D10): --landing through --pair" "rc=$rc pair=$(cat "$SF/pair.log" 2>/dev/null)" "deploy=[$d10_err]" "out=$(printf '%s' "$out" | tail -3)"
fi

# A NAME MUST BE REUSABLE AFTER THE RELATIONSHIP IS REMOVED.
#
# Found live on 2026-08-23 while running the four-command trial of issue #9 a
# second time. remove-client deliberately KEEPS the client record and appends
# STATE=removed -- that file is the relationship's own history. add-client
# refused on the file's mere EXISTENCE, so after a completely clean teardown
# (cron gone, config sections gone, keys gone, peer account deleted, zero zfs
# allow entries) the very next step of the documented lifecycle refused, and
# told the operator to run "remove-client" -- the command they had just run,
# which would have changed nothing.
#
# Every other scanner in zfs-backup.sh already skips STATE=removed records.
# These cases pin add-client agreeing with them, and pin the two halves that
# must NOT change: a live record still refuses, and the archived tombstone is
# not visible to anything globbing *.conf.
sf_live_conf="$SF/clients/pve2.conf"
printf 'STATE=removed\nREMOVED_AT="2026-08-23 09:46:13"\n' >> "$sf_live_conf"
: > "$SF/pair.log"
out="$( (
    profile_validate_file() { return 0; }
    read_server_conf() { DEFAULT_TARGET=""; LOCAL_USER="zfsbackup"; }
    CLIENTS_DIR="$SF/clients"
    RELATIONSHIPS_DIR="$SF/relationships"
    PVE_NODES_DIR="$SF/pve-nodes"
    DEPLOY="$SF_DEPLOY"
    cmd_add_client pve2 --host=192.168.28.8:22 --target=hdd/backups
) 2>&1)"; rc=$?
sf_arch=$(ls "$SF/clients"/pve2.conf.removed-* 2>/dev/null | head -1)
if [ "$rc" -eq 0 ] && [ -n "$sf_arch" ]         && grep -q '^STATE=pending_enroll$' "$sf_live_conf"         && ! grep -q '^STATE=removed$' "$sf_live_conf"         && grep -q '^STATE=removed$' "$sf_arch"; then
    ok "lifecycle: a name whose relationship was removed can be used again"
else
    bad "lifecycle: a name whose relationship was removed can be used again"         "rc=$rc arch=${sf_arch:-BRAK}" "out=$out"
fi

# The tombstone is ARCHIVED, not deleted -- and must not be picked up as a live
# record by anything scanning "$CLIENTS_DIR"/*.conf.
sf_confs=$(ls "$SF/clients"/*.conf 2>/dev/null | wc -l)
if [ "$sf_confs" -eq 1 ] && [ -s "${sf_arch:-/nonexistent}" ]; then
    ok "lifecycle: the removed record is archived out of the *.conf namespace, not deleted"
else
    bad "lifecycle: the removed record is archived out of the *.conf namespace, not deleted"         "plikow *.conf=$sf_confs archiwum=${sf_arch:-BRAK}"
fi

# The other half. CONTRACT CHANGE 2026-08-24 (issue #9: "rerun resumes from
# durable state"): repeating add-client on a relationship that already exists
# is no longer a refusal by itself -- an interrupted flow must be replayable
# from step 1. What it still must not do is REDEFINE a live relationship, so
# the refusal moved from "the record exists" to "the record says something
# else", and both halves are asserted here.
addc() {   # <host> <target> -> combined output, rc in $rc
    out="$( (
        profile_validate_file() { return 0; }
        read_server_conf() { DEFAULT_TARGET=""; LOCAL_USER="zfsbackup"; }
        CLIENTS_DIR="$SF/clients"
        RELATIONSHIPS_DIR="$SF/relationships"
        PVE_NODES_DIR="$SF/pve-nodes"
        DEPLOY="$SF_DEPLOY"
        cmd_add_client pve2 --host="$1" --target="$2"
    ) 2>&1)"; rc=$?
}

addc 192.168.28.8:22 hdd/backups
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "nothing to create"; then
    ok "lifecycle: an IDENTICAL add-client rerun resumes instead of refusing"
else
    bad "lifecycle: an IDENTICAL add-client rerun resumes instead of refusing" "rc=$rc out=$out"
fi

addc 192.168.28.99:22 hdd/backups
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "already exists"         && printf '%s' "$out" | grep -q "pending_enroll"         && printf '%s' "$out" | grep -q "DIFFERENT"; then
    ok "lifecycle: a rerun REDEFINING a live relationship still refuses, naming its state"
else
    bad "lifecycle: a rerun REDEFINING a live relationship still refuses, naming its state" "rc=$rc out=$out"
fi

# A PINNED HOST KEY MUST BE FILED UNDER THE NAME ssh ACTUALLY ASKS FOR.
#
# With HostKeyAlias set, OpenSSH looks the key up under the alias ALONE -- it
# does not append the port the way it does for a real hostname. This function
# used to write "[alias]:port" whenever the port was not 22, so every endpoint
# on a non-default port failed "Host key verification failed" with the correct
# key sitting in the file. Port 22 was unaffected, which is why it survived
# until an endpoint switch to another port was tried (issue #9, second path,
# live on 2026-08-23).
#
# Asserted with ssh-keygen -F -- OpenSSH own known_hosts matcher, doing the
# same bare-name lookup ssh does. Grepping for a bracket would only pin the
# current spelling; this pins the property, and it fails on the old code
# because ssh-keygen genuinely cannot find a bracketed entry by bare name.
akh_dir="$WORK/aliaskh"; mkdir -p "$akh_dir"
akh_key="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPhkVkBbh0x3swx+notarealkey"
for akh_port in 22 2222; do
    printf 'peer.example %s\n' "$akh_key" > "$akh_dir/pv_known_hosts"
    akh_out=$( PEER_KEY_DIR="$akh_dir" LOCAL_USER="" ensure_alias_known_hosts pv "" "$akh_port" zfs-client-trial 2>/dev/null )
    if [ -z "$akh_out" ] || [ ! -s "$akh_out" ]; then
        bad "host key: a pinned alias is written for port $akh_port" "ensure_alias_known_hosts gave: ${akh_out:-BRAK}"
    elif ssh-keygen -F zfs-client-trial -f "$akh_out" >/dev/null 2>&1; then
        ok "host key: ssh own matcher finds the pinned alias on port $akh_port"
    else
        bad "host key: ssh own matcher finds the pinned alias on port $akh_port" "ssh-keygen -F nie znalazl w: $(cat "$akh_out")"
    fi
done



pair_lines_before=$(wc -l < "$SF/pair.log")
out="$( (
    profile_validate_file() { return 0; }
    read_server_conf() { DEFAULT_TARGET=""; LOCAL_USER="zfsbackup"; }
    CLIENTS_DIR="$SF/clients-invalid"
    DEPLOY="$SF_DEPLOY"
    cmd_add_client badhost --host='bad;host' --target=hdd/backups
) 2>&1)"; rc=$?
pair_lines_after=$(wc -l < "$SF/pair.log")
if [ "$rc" -ne 0 ] && [ "$pair_lines_before" = "$pair_lines_after" ] \
        && printf '%s' "$out" | grep -q 'invalid endpoint host'; then
    ok "simple flow: an unsafe --host fails before pairing (no command-substitution fail-open)"
else
    bad "simple flow: an unsafe --host fails before pairing (no command-substitution fail-open)" "rc=$rc before=$pair_lines_before after=$pair_lines_after out=$out"
fi

# Stub only the child-process boundary used by cmd_activate. Each simulated
# low-level command commits the same durable state fact as its real counterpart,
# so the orchestrator must choose the correct next step by rereading the file.
simple_flow_activate() {   # <client-file> <requested-host?>
    local record="$1" host="${2:-}" logf="$3"
    (
        CLIENTS_DIR="$(dirname "$record")"
        activation_step() {
            local resume="$1"; shift
            printf '%s\n' "$*" >> "$logf"
            local cmd="$1"; shift
            local STATE="" ACTIVE_ENDPOINT=""; . "$record"
            case "$cmd" in
                final-catchup)
                    printf 'FINAL_CATCHUP_ENDPOINT=%s\nFINAL_CATCHUP_EPOCH=%s\n' \
                        "$ACTIVE_ENDPOINT" "$(date '+%s')" >> "$record" ;;
                set-endpoint)
                    local arg new=""
                    for arg in "$@"; do case "$arg" in --host=*) new="${arg#*=}" ;; esac; done
                    printf 'ACTIVE_ENDPOINT=%s\nSTATE=seed_complete\n' "$new" >> "$record" ;;
                verify-endpoint)
                    # SF_FALLBACK: the real verify-endpoint's failover -- the current
                    # address did not answer, a previously known one did and is promoted.
                    [ -n "${SF_FALLBACK:-}" ] && { ACTIVE_ENDPOINT="$SF_FALLBACK"; printf 'ACTIVE_ENDPOINT=%s\n' "$SF_FALLBACK" >> "$record"; }
                    printf 'STATE=endpoint_verified\nENDPOINT_VERIFIED_FOR=%s\n' "$ACTIVE_ENDPOINT" >> "$record" ;;
                activate-client)
                    printf 'STATE=active\nINSTALLED_ENDPOINT=%s\n' "$ACTIVE_ENDPOINT" >> "$record" ;;
                *) return 99 ;;
            esac
        }
        if [ -n "$host" ]; then
            cmd_activate pve2 --host="$host" --yes ${SF_EXTRA:-}
        else
            cmd_activate pve2 --yes
        fi
    )
}

cat > "$SF/clients/pve2.conf" <<'EOF'
CLIENT_NAME=pve2
PEER_HOST=192.168.28.8
ACTIVE_ENDPOINT=192.168.28.8:22
STATE=seed_complete
EOF
: > "$SF/activate-lan-vpn.log"
out="$(simple_flow_activate "$SF/clients/pve2.conf" vpn.example:2222 "$SF/activate-lan-vpn.log" 2>&1)"; rc=$?
want=$'final-catchup pve2 --yes\nset-endpoint pve2 --host=vpn.example:2222\nverify-endpoint pve2\nactivate-client pve2 --yes'
got="$(cat "$SF/activate-lan-vpn.log")"
if [ "$rc" -eq 0 ] && [ "$got" = "$want" ] \
        && grep -q '^STATE=active$' "$SF/clients/pve2.conf" \
        && grep -q '^INSTALLED_ENDPOINT=vpn.example:2222$' "$SF/clients/pve2.conf"; then
    ok "simple flow: activate LAN-to-VPN owns catch-up, switch, verify and install"
else
    bad "simple flow: activate LAN-to-VPN owns catch-up, switch, verify and install" "rc=$rc got=[$got] out=$out record=$(cat "$SF/clients/pve2.conf")"
fi

before="$(cat "$SF/activate-lan-vpn.log")"
out="$(simple_flow_activate "$SF/clients/pve2.conf" vpn.example:2222 "$SF/activate-lan-vpn.log" 2>&1)"; rc=$?
after="$(cat "$SF/activate-lan-vpn.log")"
if [ "$rc" -eq 0 ] && [ "$before" = "$after" ]; then
    ok "simple flow: repeating completed activate is a no-op (no duplicate steps)"
else
    bad "simple flow: repeating completed activate is a no-op (no duplicate steps)" "rc=$rc before=[$before] after=[$after] out=$out"
fi

cat > "$SF/clients/pve2.conf" <<'EOF'
CLIENT_NAME=pve2
PEER_HOST=192.168.28.8
ACTIVE_ENDPOINT=192.168.28.8:22
STATE=seed_complete
EOF
: > "$SF/activate-same.log"
out="$(simple_flow_activate "$SF/clients/pve2.conf" "" "$SF/activate-same.log" 2>&1)"; rc=$?
got="$(cat "$SF/activate-same.log")"
want=$'verify-endpoint pve2\nactivate-client pve2 --yes'
if [ "$rc" -eq 0 ] && [ "$got" = "$want" ]; then
    ok "simple flow: same-endpoint activate skips catch-up/switch and completes"
else
    bad "simple flow: same-endpoint activate skips catch-up/switch and completes" "rc=$rc got=[$got] out=$out"
fi

# GUI "Adres hosta" (owner 2026-10-17): the collector is ALREADY moved, the old
# address is gone. activate --skip-final-catchup must not try a catch-up over it:
# switch (passing the flag on), verify, install -- from an ACTIVE relationship.
cat > "$SF/clients/pve2.conf" <<'EOF'
CLIENT_NAME=pve2
PEER_HOST=192.168.28.8
ACTIVE_ENDPOINT=192.168.28.8:22
INSTALLED_ENDPOINT=192.168.28.8:22
STATE=active
EOF
: > "$SF/activate-moved.log"
out="$(SF_EXTRA=--skip-final-catchup simple_flow_activate "$SF/clients/pve2.conf" 10.99.0.8 "$SF/activate-moved.log" 2>&1)"; rc=$?
got="$(cat "$SF/activate-moved.log")"
want=$'set-endpoint pve2 --host=10.99.0.8:22 --skip-final-catchup\nverify-endpoint pve2\nactivate-client pve2 --yes'
if [ "$rc" -eq 0 ] && [ "$got" = "$want" ] && grep -q '^INSTALLED_ENDPOINT=10.99.0.8:22$' "$SF/clients/pve2.conf"; then
    ok "simple flow: activate --skip-final-catchup (collector already moved) switches, verifies and installs with no catch-up"
else
    bad "simple flow: activate --skip-final-catchup (collector already moved) switches, verifies and installs with no catch-up" "rc=$rc got=[$got] out=$out"
fi

# Measured on pve10 2026-10-17: the requested address did not answer, verify-endpoint
# promoted the OLD known one, and activate installed it and reported success -- the
# operator asked for one address and silently got another. An explicit --host now
# stops before installing.
cat > "$SF/clients/pve2.conf" <<'EOF'
CLIENT_NAME=pve2
PEER_HOST=192.168.28.8
ACTIVE_ENDPOINT=192.168.28.8:22
INSTALLED_ENDPOINT=192.168.28.8:22
STATE=active
EOF
: > "$SF/activate-fallback.log"
out="$(SF_EXTRA=--skip-final-catchup SF_FALLBACK=192.168.28.8:22 simple_flow_activate "$SF/clients/pve2.conf" 10.99.0.8 "$SF/activate-fallback.log" 2>&1)"; rc=$?
got="$(cat "$SF/activate-fallback.log")"
if [ "$rc" -ne 0 ] && ! grep -q '^activate-client' "$SF/activate-fallback.log" \
   && case "$out" in *"'10.99.0.8:22' did not answer"*"Nothing installed"*) true ;; *) false ;; esac; then
    ok "simple flow: activate --host= whose address did not answer stops (verify fell back to the old one) -- nothing installed"
else
    bad "simple flow: activate --host= whose address did not answer stops (verify fell back to the old one) -- nothing installed" "rc=$rc got=[$got] out=$out"
fi

if activation_is_new_relationship endpoint_verified "" \
        && ! activation_is_new_relationship endpoint_verified "192.168.28.8:22" \
        && ! activation_is_new_relationship active "192.168.28.8:22"; then
    ok "simple flow: endpoint re-verification does not regenerate installed policy as a new relationship"
else
    bad "simple flow: endpoint re-verification does not regenerate installed policy as a new relationship" "new/reactivation discriminator is wrong"
fi

# --- 2. peer_label matches deploy.sh's own -----------------------------------
# Since 2026-09-03 both programs take peer_label() from lib-pairing.sh, so
# they cannot drift from each other any more. This literal is the transform
# the estate's EXISTING labels (accounts, manifests, key files) were made
# with; a change to the shared definition would rename them all, and this is
# where that shows.
deploy_peer_label() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '-'; }
for host in pve2 192.168.28.8 "site-a.example.com" "host with spaces"; do
    want="$(deploy_peer_label "$host")"
    got="$(peer_label "$host")"
    if [ "$got" = "$want" ]; then
        ok "peer_label('$host') matches deploy.sh's own transform"
    else
        bad "peer_label('$host') matches deploy.sh's own transform" "got=$got want=$want"
    fi
done

# --- 3. local_keyfile_path / local_knownhosts_path (root case, no getent) ---
kf="$(local_keyfile_path "pve2" "")"
kh="$(local_knownhosts_path "pve2" "")"
if [ "$kf" = "/root/.ssh/pairing/pve2_ed25519" ]; then
    ok "local_keyfile_path (root) matches deploy.sh's PEER_KEY_DIR layout"
else
    bad "local_keyfile_path (root) matches deploy.sh's PEER_KEY_DIR layout" "got=$kf"
fi
if [ "$kh" = "/root/.ssh/pairing/pve2_known_hosts" ]; then
    ok "local_knownhosts_path (root) matches deploy.sh's PEER_KEY_DIR layout"
else
    bad "local_knownhosts_path (root) matches deploy.sh's PEER_KEY_DIR layout" "got=$kh"
fi

# --- 3b. the pairing-state layout has ONE definition (2026-09-03) ------------
# Until 2026-09-03 the trust-mirror family (peer_label, peer_manifest_path,
# peer_scope_path, peer_scope_granted_hash_path, local_keyfile_path,
# local_knownhosts_path) was duplicated deploy.sh <-> zfs-backup.sh by hand,
# with no source edge, and this section pinned BEHAVIOURAL parity for the one
# formula that had slipped out of both the deps.conf enumeration and the pin
# (audit C1, 2026-08-21). The family lives in lib-pairing.sh now, sourced by
# both programs, so parity is no longer a property to keep true -- it is the
# absence of a second copy. Discriminating control: on main each program
# defines all six (12 copies); here neither defines any and the library
# defines each exactly once. The behavioural pins above (section 3) and
# below keep the LAYOUT itself honest, now against the one definition.
pl_names="peer_label peer_manifest_path peer_scope_path peer_scope_granted_hash_path local_keyfile_path local_knownhosts_path"
pl_lib="$(dirname "$ZFSBACKUP")/lib-pairing.sh"
pl_copies=0; pl_lib_defs=0
for pl_n in $pl_names; do
    pl_copies=$((pl_copies + $(grep -c "^$pl_n() {" "$ZFSBACKUP" "$(dirname "$ZFSBACKUP")/deploy.sh" | awk -F: '{s+=$2} END {print s+0}')))
    [ -r "$pl_lib" ] && pl_lib_defs=$((pl_lib_defs + $(grep -c "^$pl_n() {" "$pl_lib")))
done
if [ "$pl_copies" -eq 0 ]; then
    ok "pairing layout: neither zfs-backup.sh nor deploy.sh carries its own copy of the six path helpers"
else
    bad "pairing layout: neither zfs-backup.sh nor deploy.sh carries its own copy of the six path helpers" "$pl_copies copies still defined in the programs"
fi
if [ "$pl_lib_defs" -eq 6 ]; then
    ok "pairing layout: lib-pairing.sh defines each of the six exactly once"
else
    bad "pairing layout: lib-pairing.sh defines each of the six exactly once" "$pl_lib_defs definitions in ${pl_lib} (readable: $([ -r "$pl_lib" ] && echo yes || echo no))"
fi
# The layout, as the programs see it after sourcing: every path is built from
# the label deploy.sh derived from the peer address, under the state dir a
# suite may redirect. The address carries characters a filename may not.
pl_label=$(peer_label 'pve2.lab:2222/x')
pl_got="$pl_label|$(PEER_STATE_DIR=/PIN peer_manifest_path "$pl_label")|$(PEER_STATE_DIR=/PIN peer_scope_path "$pl_label")|$(PEER_STATE_DIR=/PIN peer_scope_granted_hash_path "$pl_label")"
pl_want="pve2.lab-2222-x|/PIN/pve2.lab-2222-x.conf|/PIN/pve2.lab-2222-x.scope|/PIN/pve2.lab-2222-x.scope.sha256"
if [ "$pl_got" = "$pl_want" ]; then
    ok "pairing layout: label, manifest, scope and granted-hash paths are the documented shapes"
else
    bad "pairing layout: label, manifest, scope and granted-hash paths are the documented shapes" "want $pl_want" "got  $pl_got"
fi
# deploy.sh's do_pair is the one --peer-driven caller; it must hand the
# address in, not rely on a global the shared definition cannot see.
if grep -q 'label=$(peer_label "$PEER_HOST")' "$(dirname "$ZFSBACKUP")/deploy.sh"; then
    ok "pairing layout: deploy.sh do_pair derives its label from \$PEER_HOST through the shared peer_label"
else
    bad "pairing layout: deploy.sh do_pair derives its label from \$PEER_HOST through the shared peer_label" "$(grep -n 'peer_label' "$(dirname "$ZFSBACKUP")/deploy.sh" | head -3)"
fi

# --- 4. ensure_cron_config: creates, templates, and is idempotent -----------
CF="$WORK/jobs.test.conf"
ensure_cron_config "$CF"
# ONE send cadence since REV-20260801-016 F2, so standard_daily must NOT be
# created -- a second send tier would add snapshots and transfers that the GFS
# ladder, which buckets by time and ignores prefixes, gives no retention meaning.
if [ -f "$CF" ] && grep -q '^\[defaults\]' "$CF" && grep -q '^\[template:profile__default__standard_hourly\]' "$CF"    && ! grep -q '^\[template:profile__default__standard_daily\]' "$CF" && grep -q '^\[template:profile__default__keep_monthly\]' "$CF"; then
    ok "ensure_cron_config creates [defaults], one send tier, and the keep ladder"
else
    bad "ensure_cron_config creates [defaults], one send tier, and the keep ladder" "$(cat "$CF" 2>/dev/null)"
fi

before_lines=$(wc -l < "$CF")
ensure_cron_config "$CF"
after_lines=$(wc -l < "$CF")
hourly_count=$(grep -c '^\[template:profile__default__standard_hourly\]' "$CF")
if [ "$before_lines" = "$after_lines" ] && [ "$hourly_count" = "1" ]; then
    ok "ensure_cron_config is idempotent (no duplicate templates on a second call)"
else
    bad "ensure_cron_config is idempotent" "before=$before_lines after=$after_lines hourly_count=$hourly_count"
fi

# Phase 2 property 6 (ACTIVE-WORK-PLAN.md), corrected per REV-20260809-088:
# the collision check is CREATE-time only (check_new_template_collision=1,
# passed by activate-client ONLY on a relationship's first activation) and
# compares SEMANTICS, not raw text -- an ordinary re-activation call
# (the default, flag omitted/0) must never fail just because the active
# profile's current rendering differs from what is already installed.
real_section="$(profile_template_section "profile__default__standard_hourly")"
stale_section="$(printf '%s\n' "$real_section" | sed 's/^\(\tsend_schedule *= *\).*/\1 59 23 * * */')"
# A cosmetically different but semantically IDENTICAL rendering: reordered
# fields and a comment line -- accepted-but-cosmetic per profile_emit's own
# normalization (strips comment lines and blank lines, trims indentation);
# field order does not change CONFIG v4 lookup semantics. The comment is
# unindented (column 0), matching this project's own comment convention and
# what profile_emit's own '#'* case actually recognizes -- an indented '#'
# is not a comment to that normalizer, so it must not be used here either.
cosmetic_section="$(cat <<'EOF'
[template:profile__default__standard_hourly]
	notify_word    = backup
# reordered and commented, same fields
	prefix         = automated_hourly_
	send_schedule  = 1 * * * *
EOF
)"

# 1. Ordinary call (re-activation shape): DIFFERENT content on the ALREADY-
#    PRESENT template must NOT refuse, and that specific section must be
#    left exactly as installed -- independent of whatever the active
#    profile renders today. The fixture deliberately carries only this one
#    template, so ensure_cron_config legitimately appends the others
#    (keep_hourly etc.) and the reserved-prefix floors regardless; the
#    property under test is about THIS section, not the whole file.
CF3="$WORK/jobs.reactivation-stale.conf"
{ echo "[defaults]"; echo "	host_label = x"; echo; echo "$stale_section"; } > "$CF3"
out=$(ensure_cron_config "$CF3" 2>&1); rc=$?
after_section="$(cron_config_section "$CF3" "[template:profile__default__standard_hourly]")"
if [ "$rc" -eq 0 ] && [ "$after_section" = "$stale_section" ]; then
    ok "ensure_cron_config: an ordinary (re-activation) call never fails on profile drift, and never touches the installed section"
else
    bad "ensure_cron_config: an ordinary (re-activation) call never fails on profile drift, and never touches the installed section" "rc=$rc out=$out after=[$after_section]"
fi

# 2. CREATE-time call (flag=1), content matching the current profile exactly:
#    no false positive.
CF4="$WORK/jobs.create-matching.conf"
{ echo "[defaults]"; echo "	host_label = x"; echo; echo "$real_section"; } > "$CF4"
out=$(ensure_cron_config "$CF4" 1 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then
    ok "ensure_cron_config: CREATE-time call reuses a template matching the current profile (no false positive)"
else
    bad "ensure_cron_config: CREATE-time call reuses a template matching the current profile (no false positive)" "rc=$rc out=$out"
fi

# 3. CREATE-time call, cosmetically different but SEMANTICALLY equal
#    rendering: reuse, not refuse -- Gate 2 says "identical SEMANTIC
#    template may be reused", not byte-identical text.
CF5="$WORK/jobs.create-cosmetic.conf"
{ echo "[defaults]"; echo "	host_label = x"; echo; echo "$cosmetic_section"; } > "$CF5"
out=$(ensure_cron_config "$CF5" 1 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then
    ok "ensure_cron_config: CREATE-time call reuses a semantically-equal template despite cosmetic formatting differences"
else
    bad "ensure_cron_config: CREATE-time call reuses a semantically-equal template despite cosmetic formatting differences" "rc=$rc out=$out"
fi

# 4. CREATE-time call, genuinely different policy: refuses, leaves the file
#    untouched.
CF6="$WORK/jobs.create-conflict.conf"
{ echo "[defaults]"; echo "	host_label = x"; echo; echo "$stale_section"; } > "$CF6"
before_md5=$(md5sum "$CF6" | cut -d' ' -f1)
out=$(ensure_cron_config "$CF6" 1 2>&1); rc=$?
after_md5=$(md5sum "$CF6" | cut -d' ' -f1)
if [ "$rc" -ne 0 ] && [ "$before_md5" = "$after_md5" ] && case "$out" in *"different effective policy"*) true ;; *) false ;; esac; then
    ok "ensure_cron_config: CREATE-time call refuses a genuinely conflicting template and leaves the file untouched"
else
    bad "ensure_cron_config: CREATE-time call refuses a genuinely conflicting template and leaves the file untouched" "rc=$rc out=$out"
fi

# ENROLMENT-AGREED-2026-08-02 U6 / resolved question 2: a floor of 2
# protected NEWEST snapshots for every reserved prefix this estate's own
# scripts write, so the collector's own prune sweep can never age one out.
if grep -qF '[excluded:__replicate_]' "$CF" && grep -qF '[excluded:vzdump]' "$CF" && grep -qF '[excluded:__migration__]' "$CF" \
   && [ "$(sed -n '/^\[excluded:__replicate_\]/,/^\[/p' "$CF" | grep -c 'keep = 2')" = 1 ] \
   && [ "$(sed -n '/^\[excluded:vzdump\]/,/^\[/p' "$CF" | grep -c 'keep = 2')" = 1 ] \
   && [ "$(sed -n '/^\[excluded:__migration__\]/,/^\[/p' "$CF" | grep -c 'keep = 2')" = 1 ]; then
    ok "ensure_cron_config adds a keep=2 floor for all three reserved prefixes"
else
    bad "ensure_cron_config adds a keep=2 floor for all three reserved prefixes" "$(cat "$CF")"
fi

before_lines=$(wc -l < "$CF")
ensure_cron_config "$CF"
after_lines=$(wc -l < "$CF")
excl_count=$(grep -c '^\[excluded:' "$CF")
if [ "$before_lines" = "$after_lines" ] && [ "$excl_count" = 3 ]; then
    ok "ensure_cron_config's reserved-prefix floor is idempotent (no duplicate [excluded:] sections)"
else
    bad "ensure_cron_config's reserved-prefix floor is idempotent" "before=$before_lines after=$after_lines excl_count=$excl_count"
fi

# An operator who already protects a prefix more strongly is never narrowed.
CF_EXCL="$WORK/jobs.excl.conf"
printf '[defaults]\n\thost_label = x\n\n[excluded:vzdump]\n\tkeep = 10\n' > "$CF_EXCL"
ensure_cron_config "$CF_EXCL" >/dev/null 2>&1
if [ "$(grep -c 'keep = 10' "$CF_EXCL")" = 1 ] && grep -qF '[excluded:__replicate_]' "$CF_EXCL" && grep -qF '[excluded:__migration__]' "$CF_EXCL"; then
    ok "ensure_cron_config only ADDS a missing floor, never narrows an operator's stronger keep"
else
    bad "ensure_cron_config only ADDS a missing floor, never narrows an operator's stronger keep" "$(cat "$CF_EXCL")"
fi

# A file that already exists (hand-written) must never be touched/recreated --
# only the templates get appended if genuinely missing.
CF2="$WORK/jobs.existing.conf"
printf '[defaults]\n\thost_label = existing\n\n[dataset:rpool/other]\n\tuse_template = hourly\n' > "$CF2"
orig_md5=$(md5sum "$CF2" | cut -d' ' -f1)
ensure_cron_config "$CF2"
if grep -q 'host_label = existing' "$CF2" && grep -q 'dataset:rpool/other' "$CF2" && grep -q '^\[template:profile__default__standard_hourly\]' "$CF2"; then
    ok "ensure_cron_config appends templates to an existing hand-written file without disturbing it"
else
    bad "ensure_cron_config appends templates to an existing hand-written file without disturbing it" "$(cat "$CF2")"
fi

# --- 5. remove_managed_sections: removes ONLY the named sections ------------
# REV-20260802-033 U11: header text is no longer sufficient on its own -- a
# section is only removed if its first content line is the ownership marker
# emit_client_sections writes ("# managed-by: zfs-backup.sh client=<name>"),
# or the path was already recorded in the caller's own MANAGED_DATASETS
# (the legacy/back-compat path, tested separately below). These fixtures
# carry the marker, matching what emit_client_sections actually generates.
CF3="$WORK/jobs.remove.conf"
cat > "$CF3" <<'EOF'
[defaults]
	host_label = x

[template:standard_hourly]
	send_schedule = 1 * * * *

[dataset:hdd/backups/pve2/rpool/data]
	# managed-by: zfs-backup.sh client=pve2
	use_template = standard_hourly
	notify       = pve2-data

[dataset:hdd/backups/pve3/rpool/data]
	# managed-by: zfs-backup.sh client=pve3
	use_template = standard_hourly
	notify       = pve3-data
EOF
remove_managed_sections "$CF3" "pve2" "hdd/backups/pve2/rpool/data"
if ! grep -qF '[dataset:hdd/backups/pve2/rpool/data]' "$CF3" \
   && grep -qF '[dataset:hdd/backups/pve3/rpool/data]' "$CF3" \
   && grep -qF '[template:standard_hourly]' "$CF3" \
   && grep -qF 'notify       = pve3-data' "$CF3"; then
    ok "remove_managed_sections removes exactly the named client's section, leaves the rest"
else
    bad "remove_managed_sections removes exactly the named client's section, leaves the rest" "$(cat "$CF3")"
fi

# Multiple datasets for one client, in one call.
CF4="$WORK/jobs.remove2.conf"
cat > "$CF4" <<'EOF'
[dataset:a/b]
	# managed-by: zfs-backup.sh client=x
	notify = a
[dataset:a/c]
	# managed-by: zfs-backup.sh client=x
	notify = b
[dataset:keep/me]
	notify = c
EOF
remove_managed_sections "$CF4" "x" "a/b" "a/c"
if ! grep -qF '[dataset:a/b]' "$CF4" && ! grep -qF '[dataset:a/c]' "$CF4" && grep -qF '[dataset:keep/me]' "$CF4"; then
    ok "remove_managed_sections handles multiple target sections in one call"
else
    bad "remove_managed_sections handles multiple target sections in one call" "$(cat "$CF4")"
fi

# --- 5b. remove_managed_sections: U11 ownership marker enforcement ----------
# A header match with NO marker and no prior MANAGED_DATASETS record looks
# hand-written -- refuse rather than silently delete it.
CF5="$WORK/jobs.foreign.conf"
cat > "$CF5" <<'EOF'
[dataset:tank/handwritten]
	use_template = custom
	notify       = someone
EOF
out=$( MANAGED_DATASETS='' MANAGED_PRUNE_SCOPE='' remove_managed_sections "$CF5" newclient tank/handwritten 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"looks hand-written"*) true ;; *) false ;; esac \
   && grep -qF '[dataset:tank/handwritten]' "$CF5"; then
    ok "remove_managed_sections refuses a header match with no marker and no prior record"
else
    bad "remove_managed_sections refuses a header match with no marker and no prior record" "rc=$rc out=$out file=$(cat "$CF5")"
fi

# The back-compat path: a section that predates the marker (no marker line
# at all) is still removed if the CALLER already recorded this exact path in
# its own MANAGED_DATASETS -- this is what keeps every client activated
# before U11 shipped working unchanged on its very next rewrite.
CF6="$WORK/jobs.legacy.conf"
cat > "$CF6" <<'EOF'
[dataset:tank/legacy/pve2/data]
	use_template = standard_hourly
	notify       = pve2-data
EOF
out=$( MANAGED_DATASETS='tank/legacy/pve2/data' MANAGED_PRUNE_SCOPE='' remove_managed_sections "$CF6" pve2 tank/legacy/pve2/data 2>&1 ); rc=$?
if [ "$rc" -eq 0 ] && ! grep -qF '[dataset:tank/legacy/pve2/data]' "$CF6"; then
    ok "remove_managed_sections removes a marker-less section already recorded in MANAGED_DATASETS (legacy client)"
else
    bad "remove_managed_sections removes a marker-less section already recorded in MANAGED_DATASETS (legacy client)" "rc=$rc out=$out file=$(cat "$CF6" 2>/dev/null)"
fi

# A marker naming a DIFFERENT client is a real collision signal, not absence
# of a marker -- must also refuse (path-uniqueness makes this unlikely in
# practice, but a manual edit could still produce it).
CF7="$WORK/jobs.wrongowner.conf"
cat > "$CF7" <<'EOF'
[dataset:tank/shared]
	# managed-by: zfs-backup.sh client=otherclient
	notify = x
EOF
out=$( MANAGED_DATASETS='' MANAGED_PRUNE_SCOPE='' remove_managed_sections "$CF7" thisclient tank/shared 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"looks hand-written"*) true ;; *) false ;; esac; then
    ok "remove_managed_sections refuses a header match whose marker names a different client"
else
    bad "remove_managed_sections refuses a header match whose marker names a different client" "rc=$rc out=$out"
fi

# --- 5b. teardown must also strip the REMOTE source prune -------------------
# Found live (pve1<->pve2, 2026-08-14). remove-client stripped the client's
# [dataset:] and target [prune:] sections but left the remote source prune --
# a [prune:<account@host:ds>] section it had written itself. MANAGED_DATASETS and
# MANAGED_PRUNE_SCOPE both record TARGET paths, and a source scope is an endpoint,
# so remove_managed_sections was never told about it.
#
# The consequence was not a leftover line but a LOOP: the next step regenerated
# cron from the uncleaned config and reinstalled the job, then --unpair refused
# because of the line the removal had just recreated. The documented remedy could
# not be followed either -- strip the section, and if it was the last rule,
# gen-cron refuses to install an empty ruleset.
#
# Pinned as a PAIR: the client's own remote prune goes, a foreign one stays. A
# teardown that removed every remote prune would pass the first half and quietly
# delete another client's source retention.
CF5B="$WORK/jobs.srcprune.conf"
cat > "$CF5B" <<'EOF'
[defaults]
	host_label = x

[dataset:hdd/backups/pve2/rpool/data]
	# managed-by: zfs-backup.sh client=pve2
	src = zfsbackup-pve2@10.0.0.2:rpool/data

[prune:hdd/backups/pve2]
	# managed-by: zfs-backup.sh client=pve2
	pattern = automated_
	retain = -H24

[prune:zfsbackup-pve2@10.0.0.2:rpool/data]
	# managed-by: zfs-backup.sh client=pve2
	pattern = automated_
	retain = -H24

[prune:zfsbackup-other@10.0.0.9:tank/x]
	# managed-by: zfs-backup.sh client=other
	pattern = automated_
	retain = -H24
EOF

# The capture half had the same same-statement `local ... marker=...$name`
# defect as removal, but its ordinary caller also had `name=pve2` in scope and
# therefore hid it. Deliberately give the CALLER the wrong name: only the
# function argument may choose which policy is preserved.
name="other"
capture_client_remote_source_prunes "$CF5B" "pve2"
unset name
if [ -n "${SOURCE_PRUNE_PRESERVED[rpool/data]+present}" ] \
   && [ -z "${SOURCE_PRUNE_PRESERVED[tank/x]+present}" ] \
   && printf '%s\n' "${SOURCE_PRUNE_PRESERVED[rpool/data]}" \
        | grep -qF '# managed-by: zfs-backup.sh client=pve2'; then
    ok "capture source prune uses its argument, not a different caller-scope name"
else
    bad "capture source prune uses its argument, not a different caller-scope name" \
        "keys=${!SOURCE_PRUNE_PRESERVED[*]}"
fi

remove_managed_sections "$CF5B" "pve2" "hdd/backups/pve2/rpool/data" "hdd/backups/pve2"
remove_client_remote_source_prunes "$CF5B" "pve2"
if ! grep -q '^\[prune:zfsbackup-pve2@10.0.0.2:rpool/data\]$' "$CF5B" \
   && grep -q '^\[prune:zfsbackup-other@10.0.0.9:tank/x\]$' "$CF5B" \
   && ! grep -q '^\[dataset:hdd/backups/pve2/rpool/data\]$' "$CF5B"; then
    ok "teardown strips the client's own remote source prune and leaves a foreign one"
else
    bad "teardown strips the client's own remote source prune and leaves a foreign one" "$(grep '^\[' "$CF5B" | tr '\n' ' ')"
fi

# --- Batch B: the account is an explicit per-relationship choice -------------
#
# Owner decision (2026-08-19): the account a relationship's jobs run as is stated
# on the command, not resolved from a host-wide file. --local-user=NAME delegates
# to any account (root, zfsbackup, bkp, ...); OMITTING it means root. There is no
# server.conf account, no adopted account, no guessing -- the choice travels WITH
# the relationship (manifest + client record). This replaced the earlier
# "resolve/adopt/refuse" contract, whose magic was exactly what the account
# refactor removed.
#
# The cases assert the rule as a set: root by default, any account by name, root
# by name, and an invalid name refused -- because a build that only handles one
# of them passes some and fails the rest.
BB="$WORK/batchb"; mkdir -p "$BB"
cat > "$BB/deploy.sh" <<'EOF'
#!/bin/bash
# Records what add-client asked deploy.sh --pair for, so the ACCOUNT that reaches
# the pairing (keys, host key, target delegation) is asserted rather than assumed.
printf '%s\n' "$*" > "$BB_PAIRLOG"
exit 0
EOF
chmod +x "$BB/deploy.sh"

# Extra arguments are passed as ARGUMENTS to bash -c, not spliced into its script
# text. Splicing looked equivalent and was not: an argument like
# `--local-user=2bad; rm -rf /` -- which is precisely one of the cases under test
# -- stops being one word the moment it is pasted into a script body, so the
# invalid-name case never reached the code it was written to exercise, and the
# override case lost its quoting too. The two failures that caught this were mine,
# in the harness, not in the product.
# Each case below is an independent "command one" on a fresh collector, so the
# collector is reset here rather than in individual cases. Sharing one client name
# across the four without resetting is what made cases 2 and 5 fail: case 1 created
# bbc, so every later case died on "client 'bbc' already exists" long before it
# reached the account logic it was written to exercise -- and cases 3/3b passed only
# because case 3 happened to clear the directory first. That is a harness fault that
# reports as a product fault, which is the expensive kind.
bb_add() {   # <stub LOCAL_USER value> [extra add-client args...]
    local acct="$1"; shift
    rm -f "$BB/pair.log"
    rm -rf "$BB/clients"
    BB_PAIRLOG="$BB/pair.log" bash -c '
        source "$1" 2>/dev/null
        DEPLOY="$2"; CLIENTS_DIR="$3"
        acct="$4"; shift 4
        read_server_conf() { DEFAULT_TARGET=""; LOCAL_USER="$acct"; }
        cmd_add_client bbc --host=10.9.9.9:22 --target=tank/bb "$@"
    ' _ "$ZFSBACKUP" "$BB/deploy.sh" "$BB/clients" "$acct" "$@" 2>&1
}

# 1. NO --local-user: the jobs run as ROOT. Bare add-client passes NO account to
#    the pairing whatever a server.conf might hold -- root is the honest default,
#    named nowhere and guessed nowhere -- and still creates the client.
out="$(bb_add zfsbackup)"
if [ -f "$BB/pair.log" ] && ! grep -q -- '--local-user=' "$BB/pair.log" 2>/dev/null && [ -d "$BB/clients" ]; then
    ok "Batch B: bare add-client runs as root (no --local-user passed) and still creates the client"
else
    bad "Batch B: bare add-client runs as root (no --local-user passed) and still creates the client" \
        "pair args: $(cat "$BB/pair.log" 2>/dev/null) out: $(printf '%s' "$out" | tail -1)"
fi

# 2. EXPLICIT OVERRIDE beats the configured value -- the expert escape hatch the
#    contract keeps.
out="$(bb_add zfsbackup --local-user=otheracct)"
if grep -q -- '--local-user=otheracct' "$BB/pair.log" 2>/dev/null; then
    ok "Batch B: --local-user overrides the configured account"
else
    bad "Batch B: --local-user overrides the configured account" "pair args: $(cat "$BB/pair.log" 2>/dev/null)"
fi

# 3. ARBITRARY account: any name is delegated and passed through (created if new).
#    The package is not limited to one blessed account -- this is what makes
#    --local-user=NAME a real choice rather than a root/zfsbackup toggle.
out="$(bb_add "" --local-user=bkp)"
if grep -q -- '--local-user=bkp' "$BB/pair.log" 2>/dev/null && [ -d "$BB/clients" ]; then
    ok "Batch B: --local-user=bkp delegates the jobs to an arbitrary account"
else
    bad "Batch B: --local-user=bkp delegates the jobs to an arbitrary account" \
        "pair args: $(cat "$BB/pair.log" 2>/dev/null) out: $(printf '%s' "$out" | tail -1)"
fi

# 3b. ROOT IS STILL REACHABLE, but only by saying so. Without this the guard above
#     would be indistinguishable from "root is now forbidden", which is not the
#     contract -- root must stop being a DEFAULT, not stop being possible.
out="$(bb_add "" --local-user=root)"
if [ -f "$BB/pair.log" ] && ! grep -q -- '--local-user=' "$BB/pair.log"; then
    ok "Batch B: --local-user=root is accepted and passes no account through (root by choice)"
else
    bad "Batch B: --local-user=root is accepted and passes no account through (root by choice)" \
        "pair args: $(cat "$BB/pair.log" 2>/dev/null) out: $(printf '%s' "$out" | tail -1)"
fi

# 4. INVALID ACCOUNT NAME refuses on the spot rather than reaching deploy.sh with
#    something that cannot be a user.
rm -f "$BB/pair.log"
out="$(bb_add zfsbackup --local-user='2bad; rm -rf /')"
if printf '%s' "$out" | grep -q 'is not a valid account name' && [ ! -f "$BB/pair.log" ]; then
    ok "Batch B: an invalid account name refuses before pairing"
else
    bad "Batch B: an invalid account name refuses before pairing" "$(printf '%s' "$out" | tail -1)"
fi

# PR #14 F1. The expert fallback is conditional because every client shares one
# managed cron block. An unconditional "then remove the block" stops the jobs of
# every client whose rules remain in the config.
unpair_body=$(product_fn "$REPO/deploy.sh" unpair_assert_no_cron_users)
if printf '%s\n' "$unpair_body" | grep -qF "On the collector, use 'zfs-backup.sh remove-client <name>'" \
   && printf '%s\n' "$unpair_body" | grep -qF "If any dataset/prune/monitor rules remain" \
   && printf '%s\n' "$unpair_body" | grep -qF "Only if zero rules remain" \
   && ! printf '%s\n' "$unpair_body" | grep -qF "FIRST, then remove the managed block"; then
    ok "unpair remedy reinstalls remaining clients and removes the whole block only at zero rules"
else
    bad "unpair remedy reinstalls remaining clients and removes the whole block only at zero rules" \
        "$(printf '%s\n' "$unpair_body" | tail -12)"
fi

# --unpair TAKES THE ALIAS PINNED HOST KEY TOO, on both sides.
#
# Four key files per peer on the collector: the keypair, its .pub, the pinned
# host key, and the ALIAS pinned host key -- the copy under
# HostKeyAlias=zfs-client-<name>, which is the one the generated cron lines
# actually hand to -k. Only three came out, and clean-relationships.sh recorded
# that in a comment as a standing fact rather than a defect.
#
# Found live on pve0, 2026-09-03: a relationship torn down on 2026-08-16 had
# left both alias copies behind -- root's under pairing/, and the delegated
# account's under the pairing- prefix -- for a peer no client record named any
# more. Asserted on the removal list itself because reaching this branch needs
# a live pairing, an account and a peer; the list is the thing that was wrong.
unpair_rm=$(product_fn "$REPO/deploy.sh" do_unpair)
if printf '%s\n' "$unpair_rm" | grep -qF '"$PEER_KEY_DIR/${label}_alias_known_hosts"' \
   && printf '%s\n' "$unpair_rm" | grep -qF '"$home_dir/.ssh/pairing-${label}_alias_known_hosts"'; then
    ok "unpair removes the alias pinned host key for root AND for the delegated account"
else
    bad "unpair removes the alias pinned host key for root AND for the delegated account" \
        "$(printf '%s\n' "$unpair_rm" | grep -n 'rm -f' -A2)"
fi

# ...and the non-alias ones are still removed. A normalizer that dropped the
# whole rm -f would satisfy the two greps above and leave four files instead of
# one, which is the opposite of the fix.
if printf '%s\n' "$unpair_rm" | grep -qF '"$PEER_KEY_DIR/${label}_known_hosts"' \
   && printf '%s\n' "$unpair_rm" | grep -qF '"$home_dir/.ssh/pairing-${label}_ed25519"'; then
    ok "unpair still removes the keypair and the plain pinned host key"
else
    bad "unpair still removes the keypair and the plain pinned host key" "$unpair_rm"
fi

# --- 6. assert_cron_config_matches_installed --------------------------------
# REAL incident, live on pve0, 2026-07-30: activate-client installed from a
# NEW config file while the host's crontab was already managed by a
# DIFFERENT one (jobs.pve0.v4.conf) -- gen-cron.sh --install replaces the
# WHOLE managed block, so this deleted every real production job until
# `gen-cron.sh -c jobs.pve0.v4.conf --install` restored them by hand. This
# function is the fix: refuse before --install if the crontab's own
# '# Source: <file>' line names a different file. A fake `crontab` stub
# ahead of PATH stands in for the real one -- no root/crontab needed.
STUBDIR="$WORK/stubbin"; mkdir -p "$STUBDIR"
cat > "$STUBDIR/crontab" <<'EOF'
#!/bin/bash
if [ "$1" = "-l" ]; then
    echo "# BEGIN zfs-backup-managed"
    echo "# Source: jobs.pve0.v4.conf -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead"
    echo "# END zfs-backup-managed"
fi
EOF
chmod +x "$STUBDIR/crontab"

# REV-20260730-003 F5 (both passes): basename-only comparison would wrongly
# pass here (a DIFFERENT real file, e.g. /root/other/jobs.pve0.v4.conf, shares
# a basename with the one actually installed) -- canonical-path resolution
# must catch it. A relative name in the crontab's own '# Source:' line (the
# real, common shape) resolves against $SCRIPT_DIR, so the SAME relative
# name used as the target must pass.
out="$( PATH="$STUBDIR:$PATH" assert_cron_config_matches_installed "$REPO/jobs.pve0.v4.conf" 2>&1 )"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "assert_cron_config_matches_installed: same file, relative source resolved against \$SCRIPT_DIR, passes"
else
    bad "assert_cron_config_matches_installed: same file, relative source resolved against \$SCRIPT_DIR, passes" "rc=$rc out=$out"
fi

out="$( PATH="$STUBDIR:$PATH" assert_cron_config_matches_installed "/root/other/jobs.pve0.v4.conf" 2>&1 )"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qi "different file would DELETE"; then
    ok "assert_cron_config_matches_installed: DIFFERENT real file with the SAME basename still refuses"
else
    bad "assert_cron_config_matches_installed: DIFFERENT real file with the SAME basename still refuses" "rc=$rc out=$out"
fi

cat > "$STUBDIR/crontab" <<'EOF'
#!/bin/bash
[ "$1" = "-l" ] && exit 1
EOF
chmod +x "$STUBDIR/crontab"
out="$( PATH="$STUBDIR:$PATH" assert_cron_config_matches_installed "/anything.conf" 2>&1 )"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "assert_cron_config_matches_installed: no existing managed block at all passes (first-ever install)"
else
    bad "assert_cron_config_matches_installed: no existing managed block at all passes" "rc=$rc out=$out"
fi

# --- 7. host_key_alias / ensure_alias_known_hosts (REV-20260730-003 F1/F2) --
got="$(host_key_alias pve2)"
if [ "$got" = "zfs-client-pve2" ]; then
    ok "host_key_alias produces a stable, predictable alias"
else
    bad "host_key_alias produces a stable, predictable alias" "got=$got"
fi

# REV-20260730-004 F1: ensure_alias_known_hosts now takes the alias as an
# explicit 4th arg (derived by the caller from CLIENT_NAME, not from `label`)
# -- the alias-keyed file must carry the STABLE alias, decoupled from
# whatever `label` (deploy.sh's own peer_label, address-derived) happens to
# be used to locate the source pinned-key file.
KHDIR="$WORK/pairing"; mkdir -p "$KHDIR"
printf '192.168.11.11 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest\n' > "$KHDIR/192.168.11.11_known_hosts"
alias_out=$( PEER_KEY_DIR="$KHDIR" ensure_alias_known_hosts 192.168.11.11 '' 22 zfs-client-pve2 )
if [ -f "$alias_out" ] && grep -q '^zfs-client-pve2 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest$' "$alias_out"         && ssh-keygen -F zfs-client-pve2 -f "$alias_out" >/dev/null 2>&1; then
    ok "ensure_alias_known_hosts (port 22) writes an alias-keyed known_hosts under the STABLE alias, and ssh can find it"
else
    bad "ensure_alias_known_hosts (port 22) writes an alias-keyed known_hosts under the STABLE alias" "alias_out=$alias_out content=$(cat "$alias_out" 2>&1)"
fi

# THIS ASSERTION USED TO REQUIRE THE OPPOSITE, AND IT WAS WRONG.
#
# It demanded '[alias]:2222' for a non-default port -- the notation known_hosts
# uses for a real HOSTNAME on a non-default port. But when HostKeyAlias is set,
# OpenSSH looks the key up under the alias ALONE and never appends the port, so
# the pinned key was filed under a name ssh does not ask for and every
# non-default-port endpoint failed "Host key verification failed" with the
# right key in the file. Port 22 was unaffected, so nothing noticed until an
# endpoint switch to another port was tried live (issue #9, 2026-08-23):
#
#   bracketed entry, real connection to :2222   -> Host key verification failed
#   same key, same port, entry without the port -> connects, reads the scope
#
# The old case tested the SPELLING and passed while the product could not
# connect. Both cases now ask ssh-keygen -F -- OpenSSH's own known_hosts
# matcher, doing the same bare-name lookup ssh does -- so what is pinned is
# that ssh can FIND the key, for either port.
alias_out2=$( PEER_KEY_DIR="$KHDIR" ensure_alias_known_hosts 192.168.11.11 '' 2222 zfs-client-pve2 )
if [ -f "$alias_out2" ] && ssh-keygen -F zfs-client-pve2 -f "$alias_out2" >/dev/null 2>&1; then
    ok "ensure_alias_known_hosts (non-default port): ssh's own matcher finds the pinned alias"
else
    bad "ensure_alias_known_hosts (non-default port): ssh's own matcher finds the pinned alias" "alias_out2=$alias_out2 content=$(cat "$alias_out2" 2>&1)"
fi

rc=0
out="$( PEER_KEY_DIR="$KHDIR" ensure_alias_known_hosts nosuchclient '' 22 zfs-client-nope 2>&1 )" || rc=$?
if [ "$rc" -ne 0 ] && [ -z "$out" ]; then
    ok "ensure_alias_known_hosts fails (no output) when there is no pinned key to derive from"
else
    bad "ensure_alias_known_hosts fails (no output) when there is no pinned key to derive from" "rc=$rc out=$out"
fi

# --- 8. endpoint model (REV-20260730-004): parse_endpoint_arg / var names ---
got="$(parse_endpoint_arg 192.168.11.11)"
if [ "$got" = "192.168.11.11 22" ]; then
    ok "parse_endpoint_arg defaults to port 22 when none given"
else
    bad "parse_endpoint_arg defaults to port 22 when none given" "got=$got"
fi
got="$(parse_endpoint_arg 10.8.0.11:2222)"
if [ "$got" = "10.8.0.11 2222" ]; then
    ok "parse_endpoint_arg splits HOST:PORT"
else
    bad "parse_endpoint_arg splits HOST:PORT" "got=$got"
fi

got="$(endpoint_host_var lan)"
if [ "$got" = "ENDPOINT_LAN_HOST" ]; then ok "endpoint_host_var(lan)"; else bad "endpoint_host_var(lan)" "got=$got"; fi
got="$(endpoint_port_var vpn)"
if [ "$got" = "ENDPOINT_VPN_PORT" ]; then ok "endpoint_port_var(vpn)"; else bad "endpoint_port_var(vpn)" "got=$got"; fi

# --- 8b. REV-20260730-005 F1: endpoint input is stored in a file that is
# later SOURCED AS ROOT, so anything that could carry shell syntax must be
# refused before it is ever written. The reviewer named the exact cases; each
# one below must exit non-zero, not be silently accepted or half-parsed.
for badep in 'host;id' '$(id)' '`id`' 'a b' '' 'host&whoami' 'ho|st' 'host
newline' '-leadingdash' 'trailingdash-' '.leadingdot' 'trailingdot.' 'host/../x'; do
    if ( parse_endpoint_arg "$badep" ) >/dev/null 2>&1; then
        bad "parse_endpoint_arg rejects unsafe host '$badep'" "ACCEPTED it"
    else
        ok "parse_endpoint_arg rejects unsafe host '$(printf '%q' "$badep")'"
    fi
done
for badport in 0 65536 99999 abc '' '-1' '22x'; do
    if ( parse_endpoint_arg "host:$badport" ) >/dev/null 2>&1; then
        bad "parse_endpoint_arg rejects bad port '$badport'" "ACCEPTED it"
    else
        ok "parse_endpoint_arg rejects bad port '$badport'"
    fi
done
for goodep in 'pve2' '192.168.11.11' 'pve1-vpn-test' 'a.b.c.d' 'host:1' 'host:65535'; do
    if ( parse_endpoint_arg "$goodep" ) >/dev/null 2>&1; then
        ok "parse_endpoint_arg accepts legitimate endpoint '$goodep'"
    else
        bad "parse_endpoint_arg accepts legitimate endpoint '$goodep'" "REJECTED it"
    fi
done

# write_client_field must produce a line that survives being sourced back with
# its value intact and nothing executed -- the second half of the F1 defence.
inj='$(touch /tmp/zfsbackup-pwned-'"$$"')'
line="$(write_client_field TESTVAL "$inj")"
( eval "$line"; [ "$TESTVAL" = "$inj" ] ) \
    && [ ! -e "/tmp/zfsbackup-pwned-$$" ] \
    && ok "write_client_field survives a command-substitution payload (value intact, nothing executed)" \
    || bad "write_client_field survives a command-substitution payload" "line=$line"
rm -f "/tmp/zfsbackup-pwned-$$"

out="$( ACTIVE_ENDPOINT=vpn ENDPOINT_VPN_HOST=10.8.0.11 ENDPOINT_VPN_PORT=2222; active_endpoint_host_port 2>&1 )"
if [ "$out" = "10.8.0.11 2222" ]; then
    ok "active_endpoint_host_port resolves a LEGACY (slot-named) endpoint's host/port"
else
    bad "active_endpoint_host_port resolves a LEGACY (slot-named) endpoint's host/port" "out=$out"
fi

# REV-20260802-033 U9: a new-shape record carries the literal "host:port" in
# ACTIVE_ENDPOINT directly, no slot indirection -- distinguished from the
# legacy shape purely by the presence of ':' (never valid in a bare hostname).
out="$( ACTIVE_ENDPOINT=10.8.0.11:2222; active_endpoint_host_port 2>&1 )"
if [ "$out" = "10.8.0.11 2222" ]; then
    ok "active_endpoint_host_port resolves a NEW-shape (literal host:port) endpoint (U9)"
else
    bad "active_endpoint_host_port resolves a NEW-shape (literal host:port) endpoint (U9)" "out=$out"
fi

out="$( ACTIVE_ENDPOINT=10.8.0.11:2222 LOAD_HOST=10.8.0.11 LOAD_PORT=2222; endpoint_display 2>&1 )"
if [ "$out" = "10.8.0.11:2222" ]; then
    ok "endpoint_display shows a bare host:port for a new-shape record (nothing extra to add)"
else
    bad "endpoint_display shows a bare host:port for a new-shape record" "out=$out"
fi
out="$( ACTIVE_ENDPOINT=vpn LOAD_HOST=10.8.0.11 LOAD_PORT=2222; endpoint_display 2>&1 )"
if [ "$out" = "vpn (10.8.0.11:2222)" ]; then
    ok "endpoint_display shows 'slot (host:port)' for a legacy record"
else
    bad "endpoint_display shows 'slot (host:port)' for a legacy record" "out=$out"
fi

# --- 9. real bug, live on pve0 (2026-07-30): unquoted date in a client conf -
# `echo "CREATED_AT=$(date '+%Y-%m-%d %H:%M:%S')"` writes a date containing a
# SPACE with no quotes around the value -- sourcing that line later splits it
# into an assignment (CREATED_AT=2026-07-30) plus a second bare "command"
# (20:32:38), which bash tries to execute and fails with "command not found".
# Harmless functionally (source keeps going, no -e), but it is real, visible,
# spurious error output on every single client-conf source -- confirmed live.
# All date fields must be double-quoted in the file so sourcing is silent.
CF9="$WORK/dates.conf"
printf 'CREATED_AT="%s"\nACTIVATED_AT="%s"\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$(date '+%Y-%m-%d %H:%M:%S')" > "$CF9"
out="$(bash -c "set -u; . '$CF9'" 2>&1)"
if [ -z "$out" ]; then
    ok "a quoted date field sources with no stray 'command not found' output"
else
    bad "a quoted date field sources with no stray 'command not found' output" "out=$out"
fi

# --- final-catchup gate (REV-20260730-005 F3 / REV-20260731-007 §7), -------
# rebuilt on the U9 one-current-endpoint model (REV-20260802-033) -----------
#
# Switching a client's endpoint is the relocation moment. Without a final
# incremental over the link that still works, the first transfer over the new
# one carries everything since the SEED -- over the slow link, unattended.
# The gate makes that a decision instead of an accident. Under U9 there is
# only ONE current endpoint (a literal "host:port", no named slots), so every
# actual change goes through this same gate uniformly -- the old asymmetry
# ("correcting the inactive slot is not gated") no longer exists because
# there is no inactive slot to correct.
#
# Run in subshells: the refusal path calls die, which would take this suite with
# it. CLIENTS_DIR is reassigned rather than parameterised because the file is
# sourced, so the assignment is simply in scope.
GATE="$WORK/clients"; mkdir -p "$GATE"
mk_client() {   # mk_client <name> <extra lines...>
    local n="$1"; shift
    { echo "CLIENT_NAME=$n"
      echo "STATE=active"
      echo "PEER_HOST=10.0.0.9"
      echo "ACTIVE_ENDPOINT=10.0.0.9:22"
      echo "INSTALLED_ENDPOINT=10.0.0.9:22"
      echo 'SEED_COMPLETED_AT="2026-07-01 00:00:00"'
      for l in "$@"; do echo "$l"; done
    } > "$GATE/$n.conf"
}
gate_run() {    # gate_run <name> <args...>  -> prints output, sets $?
    ( CLIENTS_DIR="$GATE"; cmd_set_endpoint "$@" ) 2>&1
}

mk_client c1
out=$(gate_run c1 --host=10.9.9.9); r=$?
if [ "$r" != 0 ] && case "$out" in *"final-catchup c1"*) true ;; *) false ;; esac; then
    ok "gate: switching without a catch-up is refused, and names the command"
else
    bad "gate: switching without a catch-up is refused, and names the command" "rc=$r out=$out"
fi

# A catch-up recorded against the endpoint being LEFT is what makes the switch
# safe. Anything else -- including one recorded against the endpoint being
# switched TO -- says nothing about this switch. Under U9, FINAL_CATCHUP_ENDPOINT
# is now always the literal address it was recorded against (cmd_final_catchup),
# so this is a plain string match against ACTIVE_ENDPOINT's own domain.
mk_client c2 'FINAL_CATCHUP_ENDPOINT=10.0.0.9:22' 'FINAL_CATCHUP_HOST=10.0.0.9'              'FINAL_CATCHUP_PORT=22' "FINAL_CATCHUP_EPOCH=$(date '+%s')"              'FINAL_CATCHUP_AT="2026-07-31 10:00:00"'
out=$(gate_run c2 --host=10.9.9.9); r=$?
[ "$r" = 0 ] && ok "gate: a catch-up over the endpoint being left lets the switch through" \
             || bad "gate: a catch-up over the endpoint being left lets the switch through" "rc=$r out=$out"

mk_client c3 'FINAL_CATCHUP_ENDPOINT=10.9.9.9:22' 'FINAL_CATCHUP_AT="2026-07-31 10:00:00"'
out=$(gate_run c3 --host=10.9.9.9); r=$?
[ "$r" != 0 ] && ok "gate: a catch-up over the WRONG endpoint does not count" \
              || bad "gate: a catch-up over the WRONG endpoint does not count" "rc=$r"

# The reviewer's case: the collector is already unplugged, so there is nothing
# to catch up over. Allowed, but it must warn -- and say what it will cost.
mk_client c4
out=$(gate_run c4 --host=10.9.9.9 --skip-final-catchup); r=$?
if [ "$r" = 0 ] && case "$out" in *SKIPPING*) true ;; *) false ;; esac; then
    ok "gate: --skip-final-catchup proceeds but warns"
else
    bad "gate: --skip-final-catchup proceeds but warns" "rc=$r out=$out"
fi

# U9's central claim, now directly testable: giving the ALREADY-current
# host:port is a no-op -- no gate, no catch-up demand, no state mutation.
# This is what makes "no set-endpoint call needed for a routed VPN" true by
# construction rather than by an operator simply not calling it.
mk_client c5
out=$(gate_run c5 --host=10.0.0.9:22); r=$?
if [ "$r" = 0 ] && case "$out" in *"already the current endpoint"*) true ;; *) false ;; esac; then
    ok "gate: giving the endpoint already on record is a no-op (U9)"
else
    bad "gate: giving the endpoint already on record is a no-op (U9)" "rc=$r out=$out"
fi

# ENDPOINT_KNOWN (U9): the address being left is remembered as a fallback
# candidate once the switch actually happens.
mk_client c6 'FINAL_CATCHUP_ENDPOINT=10.0.0.9:22' 'FINAL_CATCHUP_HOST=10.0.0.9'              'FINAL_CATCHUP_PORT=22' "FINAL_CATCHUP_EPOCH=$(date '+%s')"              'FINAL_CATCHUP_AT="2026-07-31 10:00:00"'
gate_run c6 --host=10.9.9.9 >/dev/null 2>&1
known=$(grep -m1 '^ENDPOINT_KNOWN=' "$GATE/c6.conf" 2>/dev/null || true)
if case "$known" in *"10.0.0.9:22"*) true ;; *) false ;; esac; then
    ok "set-endpoint records the address just left as a known candidate (U9)"
else
    bad "set-endpoint records the address just left as a known candidate (U9)" "$known"
fi

# A legacy record's dormant second slot (never migrated) is folded into
# ENDPOINT_KNOWN on its first switch, rather than silently lost.
mk_client c7 'ACTIVE_ENDPOINT=lan' 'ENDPOINT_LAN_HOST=10.0.0.9' 'ENDPOINT_LAN_PORT=22'          'ENDPOINT_VPN_HOST=10.9.9.5' 'ENDPOINT_VPN_PORT=1194'          'FINAL_CATCHUP_ENDPOINT=10.0.0.9:22' 'FINAL_CATCHUP_HOST=10.0.0.9'          'FINAL_CATCHUP_PORT=22' "FINAL_CATCHUP_EPOCH=$(date '+%s')"          'FINAL_CATCHUP_AT="2026-07-31 10:00:00"'
gate_run c7 --host=10.9.9.9:2222 >/dev/null 2>&1
known7=$(grep -m1 '^ENDPOINT_KNOWN=' "$GATE/c7.conf" 2>/dev/null || true)
if case "$known7" in *"10.0.0.9:22"*"10.9.9.5:1194"*) true ;; *"10.9.9.5:1194"*"10.0.0.9:22"*) true ;; *) false ;; esac; then
    ok "set-endpoint migrating a legacy record folds its dormant slot into ENDPOINT_KNOWN too"
else
    bad "set-endpoint migrating a legacy record folds its dormant slot into ENDPOINT_KNOWN too" "$known7"
fi

# GUI "Adres hosta" (owner 2026-10-17): a mistyped address leaves the relationship
# endpoint_change_pending (verify-endpoint refused). set-endpoint used to refuse that
# state, so the typo could not be corrected. Now it re-points the pending switch and
# the state STAYS pending -- the installed cron is still on its old endpoint.
mk_client c8 'STATE=endpoint_change_pending' 'ACTIVE_ENDPOINT=10.0.0.99:22'
out=$(gate_run c8 --host=10.0.0.50 --skip-final-catchup); r=$?
st8=$(grep '^STATE=' "$GATE/c8.conf" | tail -1); ep8=$(grep '^ACTIVE_ENDPOINT=' "$GATE/c8.conf" | tail -1)
if [ "$r" = 0 ] && [ "$st8" = STATE=endpoint_change_pending ] && [ "$ep8" = ACTIVE_ENDPOINT=10.0.0.50:22 ] \
   && case "$out" in *"INSTALLED cron still runs over"*) true ;; *) false ;; esac; then
    ok "set-endpoint corrects a pending (unverified) switch and keeps it pending"
else
    bad "set-endpoint corrects a pending (unverified) switch and keeps it pending" "rc=$r $st8 $ep8 out=$out"
fi

# --- catch-up freshness (REV-20260731-008 F1, simplified under U9) ----------
#
# The endpoint NAME alone was too weak a claim under the old lan/vpn model: it
# survived a change of host or port on that slot, and it never went stale.
# Under U9 there is no slot indirection left to exploit -- FINAL_CATCHUP_ENDPOINT
# IS the literal address -- so identity is now just the string match tested
# above (c3); what remains genuinely separate is freshness (age).

NOW=$(date '+%s')
mk_fresh() {   # mk_fresh <name> <age-seconds> [host:port]
    local n="$1" age="$2" hp="${3:-10.0.0.9:22}"
    mk_client "$n"         "FINAL_CATCHUP_ENDPOINT=$hp"         "FINAL_CATCHUP_EPOCH=$((NOW - age))"         'FINAL_CATCHUP_AT="2026-07-31 10:00:00"'
}

mk_fresh f1 60
out=$(gate_run f1 --host=10.9.9.9); r=$?
[ "$r" = 0 ] && ok "fresh: a 1-minute-old catch-up against the exact endpoint passes"              || bad "fresh: a 1-minute-old catch-up against the exact endpoint passes" "rc=$r out=$out"

mk_fresh f2 7200
out=$(gate_run f2 --host=10.9.9.9); r=$?
if [ "$r" != 0 ] && case "$out" in *"120 min old"*) true ;; *) false ;; esac; then
    ok "stale: a 2-hour-old catch-up is refused, and the age is named"
else
    bad "stale: a 2-hour-old catch-up is refused, and the age is named" "rc=$r out=$out"
fi

# The override exists because relocation plans slip; it must not be silent.
mk_fresh f5 7200
out=$(gate_run f5 --host=10.9.9.9 --allow-stale-catchup); r=$?
if [ "$r" = 0 ] && case "$out" in *"--allow-stale-catchup"*) true ;; *) false ;; esac; then
    ok "override: --allow-stale-catchup proceeds but says what it costs"
else
    bad "override: --allow-stale-catchup proceeds but says what it costs" "rc=$r out=$out"
fi

# A record written before freshness tracking existed has no epoch, so its age
# is unknowable -- treat that as unproven rather than as fresh.
mk_client f6 "FINAL_CATCHUP_ENDPOINT=10.0.0.9:22"
out=$(gate_run f6 --host=10.9.9.9); r=$?
[ "$r" != 0 ] && ok "legacy: a record with no epoch is not treated as fresh"               || bad "legacy: a record with no epoch is not treated as fresh" "rc=$r"

# --- 8. show_activation_proposal --------------------------------------------
#
# activate-client used to print a SUMMARY and then ask for a yes/no. A yes to a
# description is not consent to a change nobody displayed. These cases pin that
# the change itself is shown, and specifically that BOTH diffs exist -- the
# config diff and the cron diff answer different questions, and case 3 below is
# the whole reason the second one is not redundant.
PROP="$WORK/proposal"; mkdir -p "$PROP"
prop_cfg() {   # prop_cfg <file> <hourly-schedule> [extra dataset]
    cat > "$1" <<EOF
[defaults]
	host_label = testhost

[template:standard_hourly]
	send_schedule  = $2
	prefix         = automated_hourly_
	notify_word    = backup
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	retain         = -H24

[dataset:tank/backups/peer1/rpool/data]
	use_template = standard_hourly
	src          = robot@10.0.0.1:rpool/data
	notify       = peer1-data
EOF
    if [ -n "${3:-}" ]; then
        cat >> "$1" <<EOF

[dataset:tank/backups/peer1/$3]
	use_template = standard_hourly
	src          = robot@10.0.0.1:$3
	notify       = peer1-extra
EOF
    fi
}

# A crontab stub: the left side of the cron diff now comes from the LIVE
# crontab, so every case here has to say what is installed. CRONTAB_FIXTURE
# names the file the stub replays for `crontab -l`.
PSTUB="$WORK/propbin"; mkdir -p "$PSTUB"
cat > "$PSTUB/crontab" <<'EOF'
#!/bin/bash
[ "$1" = "-l" ] || exit 0
# CRONTAB_MODE lets a case pick which reality the stub presents:
#   (unset) -- replay CRONTAB_FIXTURE
#   none    -- this user has no crontab (benign: cron exits 1 and says so)
#   broken  -- a real read failure (permissions, spool, missing binary)
case "${CRONTAB_MODE:-}" in
    none)   echo "no crontab for tester" >&2; exit 1 ;;
    broken) echo "/var/spool/cron/crontabs/tester: Permission denied" >&2; exit 1 ;;
esac
[ -n "${CRONTAB_FIXTURE:-}" ] && [ -f "$CRONTAB_FIXTURE" ] && cat "$CRONTAB_FIXTURE"
exit 0
EOF
chmod +x "$PSTUB/crontab"
prop_run() {   # prop_run <installed-fixture> <current cfg> <proposed cfg>
    local fx="$1"; shift
    CRONTAB_FIXTURE="$fx" PATH="$PSTUB:$PATH" GENCRON="$REPO/gen-cron.sh"         show_activation_proposal "$1" "$2" 2>&1
}
prop_rc() {    # prop_rc <mode> <current cfg> <proposed cfg> -> exit status only
    local mode="$1"; shift
    ( CRONTAB_MODE="$mode" PATH="$PSTUB:$PATH" GENCRON="$REPO/gen-cron.sh"         show_activation_proposal "$1" "$2" ) >/dev/null 2>&1
    echo $?
}
: > "$PROP/empty.cron"

# 1. Nothing installed yet: everything is new on both sides.
prop_cfg "$PROP/new.conf" "1 * * * *"
out=$(prop_run "$PROP/empty.cron" "$PROP/absent.conf" "$PROP/new.conf")
if case "$out" in *"(new file)"*) true ;; *) false ;; esac    && case "$out" in *"snapget.sh"*) true ;; *) false ;; esac; then
    ok "proposal: a first client shows the new file and the cron lines it creates"
else
    bad "proposal: a first client shows the new file and the cron lines it creates" "$out"
fi

# 2. The installed block is already exactly what the proposal renders.
prop_cfg "$PROP/same-a.conf" "1 * * * *"
prop_cfg "$PROP/same-b.conf" "1 * * * *"
bash "$REPO/gen-cron.sh" -c "$PROP/same-a.conf" > "$PROP/installed.cron" 2>/dev/null
out=$(prop_run "$PROP/installed.cron" "$PROP/same-a.conf" "$PROP/same-b.conf")
if [ "$(printf '%s' "$out" | grep -c 'no change')" = 2 ]; then
    ok "proposal: an unchanged re-activation says 'no change' on both diffs"
else
    bad "proposal: an unchanged re-activation says 'no change' on both diffs" "$out"
fi

# 3. REV-20260801-015 §1, the case the old preview could not see: the config is
#    unchanged, but the LIVE crontab drifted. Rendering the config twice said
#    "no change" while --install would have rewritten the schedule.
prop_cfg "$PROP/drift.conf" "1 * * * *"
prop_cfg "$PROP/drift-installed.conf" "44 * * * *"
bash "$REPO/gen-cron.sh" -c "$PROP/drift-installed.conf" > "$PROP/drifted.cron" 2>/dev/null
out=$(prop_run "$PROP/drifted.cron" "$PROP/drift.conf" "$PROP/drift.conf")
cron_part="${out#*in the crontab}"
if case "$cron_part" in *"-44 * * * *"*) true ;; *) false ;; esac    && case "$cron_part" in *"+1 * * * *"*) true ;; *) false ;; esac    && case "$cron_part" in *"no change"*) false ;; *) true ;; esac; then
    ok "proposal: drift between config and live crontab is shown, not hidden"
else
    bad "proposal: drift between config and live crontab is shown, not hidden" "$out"
fi

# 4. A template-only edit moves no [dataset:] section and still rewrites every
#    schedule -- the reason the cron diff is not redundant with the config diff.
prop_cfg "$PROP/tmpl-a.conf" "1 * * * *"
prop_cfg "$PROP/tmpl-b.conf" "*/5 * * * *"
bash "$REPO/gen-cron.sh" -c "$PROP/tmpl-a.conf" > "$PROP/tmpl.cron" 2>/dev/null
out=$(prop_run "$PROP/tmpl.cron" "$PROP/tmpl-a.conf" "$PROP/tmpl-b.conf")
cron_part="${out#*in the crontab}"
if case "$cron_part" in *"*/5 * * * *"*) true ;; *) false ;; esac    && case "$cron_part" in *"no change"*) false ;; *) true ;; esac; then
    ok "proposal: a template-only edit still shows the changed cron lines"
else
    bad "proposal: a template-only edit still shows the changed cron lines" "$out"
fi

# 5. A proposed config gen-cron rejects must abort the preview, not show a
#    plausible empty diff (REV-20260801-015 §2).
printf '[dataset:tank/x]
	use_template = nieistniejacy
' > "$PROP/broken.conf"
prop_run "$PROP/empty.cron" "$PROP/absent.conf" "$PROP/broken.conf" >/dev/null 2>&1
if [ "$?" -ne 0 ]; then
    ok "proposal: an unrenderable proposal fails closed"
else
    bad "proposal: an unrenderable proposal fails closed" "zwrocilo 0"
fi

# 6. REV-20260801-016 F1: a crontab that cannot be READ is not an empty one.
#    "no crontab for <user>" is the one benign failure; anything else has to
#    abort before the prompt, because the operator is approving an exact live
#    change and a guess in the reassuring direction is the wrong guess.
prop_cfg "$PROP/rd.conf" "1 * * * *"
if [ "$(prop_rc none "$PROP/absent.conf" "$PROP/rd.conf")" = 0 ]; then
    ok "proposal: a user with no crontab is a normal empty left side"
else
    bad "proposal: a user with no crontab is a normal empty left side" "odmowilo"
fi
if [ "$(prop_rc broken "$PROP/absent.conf" "$PROP/rd.conf")" != 0 ]; then
    ok "proposal: an unreadable crontab aborts instead of reading as empty"
else
    bad "proposal: an unreadable crontab aborts instead of reading as empty" "zwrocilo 0"
fi

# --- 9. the GFS profile and its compatibility guard -------------------------
#
# Retention moved from a flat count per tier per dataset to ONE cascading
# delsnaps.sh -G ladder per client. gen-cron.sh accepts gfs= only in a
# [prune:] section, and a [dataset:] prunes exactly when its tiers resolve a
# prune_schedule -- so the profile had to split into two template families.
# The dangerous half of that change is what happens to a host written before
# it, whose standard_* templates still carry prune_schedule: adding a ladder
# there would prune the same snapshots twice on the same schedule.
PROF="$WORK/profile"; mkdir -p "$PROF"

ensure_cron_config "$PROF/fresh.conf" >/dev/null 2>&1
if grep -q "^\[template:profile__default__keep_hourly\]" "$PROF/fresh.conf" \
   && grep -q "^\[template:profile__default__standard_hourly\]" "$PROF/fresh.conf" \
   && [ "${PROFILE_GFS:-}" = 1 ] \
   && ! sed -n '/^\[template:profile__default__standard_hourly\]/,/^\[/p' "$PROF/fresh.conf" | grep -q prune_schedule; then
    ok "profile: a fresh config gets both families, and standard_* no longer prunes"
else
    bad "profile: a fresh config gets both families, and standard_* no longer prunes" "$(cat "$PROF/fresh.conf")"
fi

# The guard. A pre-split config must be left alone: no keep_* injected, and the
# flag that suppresses the ladder must be off.
cat > "$PROF/legacy.conf" <<'EOF'
[defaults]
	host_label = oldhost

[template:standard_hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	notify_word    = backup
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	retain         = -H24
EOF
# Slice B1 / owner option 3 changed the answer here, and the change IS the
# point: the pre-GFS shape is FROZEN, so ordinary activation REFUSES rather
# than leaving the host quietly half-configured. Silently handing it the GFS
# ladder would prune the same snapshots twice on the same schedule.
#
# The call runs in a SUBSHELL because the refusal is a die(): sourced straight
# into the harness it takes the whole suite down -- which is exactly what
# happened while writing this. 88 of 292 cases ran and there was no summary
# line at all to say so, so "4 failures" was a floor, not a result.
legacy_md5_before=$(md5sum "$PROF/legacy.conf" | cut -d' ' -f1)
legacy_out=$( ensure_cron_config "$PROF/legacy.conf" 2>&1 ); legacy_rc=$?
legacy_md5_after=$(md5sum "$PROF/legacy.conf" | cut -d' ' -f1)
if [ "$legacy_rc" -ne 0 ]; then
    ok "profile: a pre-GFS config is REFUSED by ordinary activation, not converted"
else
    bad "profile: a pre-GFS config is REFUSED by ordinary activation, not converted" "rc=$legacy_rc"
fi
# A refusal that mutated the file on its way out would be the worst of both.
if [ "$legacy_md5_before" = "$legacy_md5_after" ]; then
    ok "profile: the pre-GFS refusal leaves the config byte-identical"
else
    bad "profile: the pre-GFS refusal leaves the config byte-identical"
fi
# A frozen profile with no stated way out is just a wall.
case "$legacy_out" in
    *"edit-relation NAME --profile="*) ok "profile: the pre-GFS refusal names edit-relation --profile as the way out" ;;
    *) bad "profile: the pre-GFS refusal names edit-relation --profile as the way out" "$legacy_out" ;;
esac
if ! grep -q "^\[template:profile__default__keep_" "$PROF/legacy.conf"; then
    ok "profile: no ladder is injected into a pre-GFS config"
else
    bad "profile: no ladder is injected into a pre-GFS config"
fi

# remove_managed_sections has to see [prune:] too, or a re-activation appends a
# second ladder over the same scope on the same schedule.
cat > "$PROF/rm.conf" <<'EOF'
[defaults]
	host_label = h

[prune:tank/backups/peer1]
	# managed-by: zfs-backup.sh client=peer1
	use_template = keep_hourly
	gfs          = yes

[dataset:tank/other]
	use_template = standard_hourly
EOF
remove_managed_sections "$PROF/rm.conf" "peer1" "tank/backups/peer1"
if ! grep -q "^\[prune:tank/backups/peer1\]" "$PROF/rm.conf" && grep -q "^\[dataset:tank/other\]" "$PROF/rm.conf"; then
    ok "profile: remove_managed_sections drops a [prune:] section and spares the rest"
else
    bad "profile: remove_managed_sections drops a [prune:] section and spares the rest" "$(cat "$PROF/rm.conf")"
fi

# End to end through the real generator: the whole point of the change is ONE
# ladder line instead of a flat prune per tier.
ensure_cron_config "$PROF/gen.conf" >/dev/null 2>&1
cat >> "$PROF/gen.conf" <<'EOF'

[dataset:tank/backups/peer1/rpool/data]
	use_template = profile__default__standard_hourly
	src          = robot@10.0.0.1:rpool/data
	notify       = peer1-data

[prune:tank/backups/peer1]
	use_template = profile__default__keep_hourly,profile__default__keep_daily,profile__default__keep_weekly,profile__default__keep_monthly
	recursive    = yes
	gfs          = yes
	gfs_pattern  = automated_
	notify       = peer1
EOF
gen_out=$(bash "$REPO/gen-cron.sh" -c "$PROF/gen.conf" 2>&1)
ladders=$(printf '%s\n' "$gen_out" | grep -c -- "delsnaps.sh -G")
flat=$(printf '%s\n' "$gen_out" | grep "delsnaps.sh" | grep -vc -- "-G")
if [ "$ladders" = 1 ] && [ "$flat" = 0 ]; then
    ok "profile: renders exactly one GFS ladder and no flat per-tier prune"
else
    bad "profile: renders exactly one GFS ladder and no flat per-tier prune" \
        "ladders=$ladders flat=$flat
$gen_out"
fi
# -P "...:2" x3: ensure_cron_config's reserved-prefix floor (U6, tested in
# section 4) applies globally, so it rides on this ladder line too, between
# the recursion flag and the scope.
if printf '%s\n' "$gen_out" | grep -q -- '-G -R -P "__replicate_:2" -P "vzdump:2" -P "__migration__:2" "tank/backups/peer1" "automated_" -H24 -D7 -W4 -M12'; then
    ok "profile: the ladder carries every tier's count in order"
else
    bad "profile: the ladder carries every tier's count in order" "$(printf '%s\n' "$gen_out" | grep -- '-G')"
fi

# REV-20260801-016 F2 required assertions for the single-cadence option.
sends=$(printf '%s\n' "$gen_out" | grep -c "snapget.sh")
if [ "$sends" = 1 ]; then
    ok "profile: exactly one send job per dataset"
else
    bad "profile: exactly one send job per dataset" "$sends"
fi
# No two sends for the same dataset may share a minute -- with one cadence that
# is structural, and the assertion is what keeps a future second tier from
# quietly reintroducing the 00:00 pile-up.
dupmin=$(printf '%s\n' "$gen_out" | grep "snapget.sh" | awk '{print $1,$2,$3,$4,$5}' | sort | uniq -d | wc -l)
[ "$dupmin" = 0 ] && ok "profile: no two send jobs share a schedule slot" \
                  || bad "profile: no two send jobs share a schedule slot" "$dupmin kolizji"
# Exactly one staleness check: only the finest tier carries thresholds, because
# a monitor on 'automated_daily' would watch a prefix nothing creates and sit at
# CRITICAL forever.
mons=$(printf '%s\n' "$gen_out" | grep -c "check-snap-age.sh")
if [ "$mons" = 1 ] && printf '%s\n' "$gen_out" | grep -q 'check-snap-age.sh -R "tank/backups/peer1" "automated_hourly"'; then
    ok "profile: exactly one monitor, on the prefix that actually exists"
else
    bad "profile: exactly one monitor, on the prefix that actually exists" \
        "$mons monitorow: $(printf '%s\n' "$gen_out" | grep -o 'check-snap-age.sh[^)]*' | cut -c1-70)"
fi

# --- 10. --bandwidth validation ---------------------------------------------
# mbuffer -r takes BYTES per second. A value that looks like a bit rate, or a
# typo, has to be refused here rather than in a cron line at 01:00.
bw_rc() { ( cmd_add_client "bwtest" --lan=10.0.0.1 --datasets="tank/x" --bandwidth="$1" ) >/dev/null 2>&1; echo $?; }
bw_bad=0
for v in "20Mb" "abc" "M20" "20MM" "" "20 M"; do
    [ "$(bw_rc "$v")" = 0 ] && bw_bad=$((bw_bad+1))
done
[ "$bw_bad" = 0 ] && ok "bandwidth: every malformed rate is refused" \
                  || bad "bandwidth: every malformed rate is refused" "$bw_bad wartosci przeszlo"

# --- 11. remove_template_section / migrate-profile building blocks ----------
#
# REV-20260801-016 F3: migration is an action of the tool, not template surgery
# by the administrator. ensure_cron_config deliberately never rewrites a
# template that is present, so the legacy ones have to be removed before the new
# families can go back -- that removal is the piece worth pinning.
MIG="$WORK/migrate"; mkdir -p "$MIG"
cat > "$MIG/legacy.conf" <<'EOF'
[defaults]
	host_label = oldhost

[template:standard_hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	notify_word    = backup
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	retain         = -H24

[template:standard_daily]
	send_schedule  = 0 0 * * *
	prefix         = automated_daily_
	prune_schedule = 10 0 * * *
	pattern        = automated_daily
	retain         = -D7

[dataset:tank/backups/peer1/rpool/data]
	use_template = standard_hourly,standard_daily
	notify       = peer1-data
EOF
cp "$MIG/legacy.conf" "$MIG/work.conf"
remove_template_section "$MIG/work.conf" standard_hourly
remove_template_section "$MIG/work.conf" standard_daily
if ! grep -q '^\[template:standard_' "$MIG/work.conf"    && grep -q '^\[dataset:tank/backups/peer1/rpool/data\]' "$MIG/work.conf"    && grep -q '^\[defaults\]' "$MIG/work.conf"; then
    ok "migrate: remove_template_section drops the legacy templates and nothing else"
else
    bad "migrate: remove_template_section drops the legacy templates and nothing else" "$(cat "$MIG/work.conf")"
fi

# After removal, ensure_cron_config must recognise the file as NON-legacy and
# put the new families in -- that is the whole migration in two steps.
PROFILE_GFS=1
ensure_cron_config "$MIG/work.conf" >/dev/null 2>&1
if [ "${PROFILE_GFS:-}" = 1 ] && grep -q '^\[template:profile__default__keep_monthly\]' "$MIG/work.conf"    && ! sed -n '/^\[template:profile__default__standard_hourly\]/,/^\[/p' "$MIG/work.conf" | grep -q prune_schedule; then
    ok "migrate: the rebuilt config is on the GFS profile"
else
    bad "migrate: the rebuilt config is on the GFS profile" "PROFILE_GFS=${PROFILE_GFS:-unset}"
fi

# And the untouched legacy file must still read as legacy, so a host that never
# ran the migration keeps flat retention.
# And the untouched legacy file must still be REFUSED, so a host that never ran
# the migration is never quietly converted by an ordinary activation. Subshell
# again -- the refusal is a die().
mig_legacy_md5=$(md5sum "$MIG/legacy.conf" | cut -d' ' -f1)
( ensure_cron_config "$MIG/legacy.conf" >/dev/null 2>&1 ); mig_legacy_rc=$?
if [ "$mig_legacy_rc" -ne 0 ] && [ "$mig_legacy_md5" = "$(md5sum "$MIG/legacy.conf" | cut -d' ' -f1)" ]; then
    ok "migrate: an unmigrated host is still refused, and left untouched"
else
    bad "migrate: an unmigrated host is still refused, and left untouched" "rc=$mig_legacy_rc"
fi

# --- 12. the dedicated collector account (--local-user) ---------------------
#
# Three things move together when the collector runs its jobs as a dedicated
# account, and getting one wrong is silent: which crontab the block lands in,
# whose alert/log paths the generated lines name, and who gen-cron.sh runs as.
# The stub records what was asked for so each can be checked.
LU="$WORK/localuser"; mkdir -p "$LU/bin"
cat > "$LU/bin/crontab" <<EOF
#!/bin/bash
echo "crontab \$*" >> "$LU/calls"
[ "\$1" = "-u" ] && exit 0
[ "\$1" = "-l" ] && exit 0
exit 0
EOF
chmod +x "$LU/bin/crontab"
lu_calls() { : > "$LU/calls"; }

# root (the default, and --local-user=root): plain `crontab -l`, no -u.
lu_calls
( LOCAL_USER=""; PATH="$LU/bin:$PATH"; crontab_for_target >/dev/null 2>&1 )
if grep -qx "crontab -l" "$LU/calls" && ! grep -q -- "-u" "$LU/calls"; then
    ok "local-user: with no dedicated account the block stays in root's crontab"
else
    bad "local-user: with no dedicated account the block stays in root's crontab" "$(cat "$LU/calls")"
fi

# a dedicated account: every read has to be -u <account>, or the preview would
# compare against the WRONG crontab and the install would land in another.
lu_calls
( LOCAL_USER="zfsbackup"; PATH="$LU/bin:$PATH"; crontab_for_target >/dev/null 2>&1 )
if grep -qx "crontab -u zfsbackup -l" "$LU/calls"; then
    ok "local-user: a dedicated account's own crontab is the one read"
else
    bad "local-user: a dedicated account's own crontab is the one read" "$(cat "$LU/calls")"
fi

lu_calls
( LOCAL_USER="zfsbackup"; PATH="$LU/bin:$PATH"; _restore_target_crontab /tmp/whatever >/dev/null 2>&1 )
if grep -qx "crontab -u zfsbackup /tmp/whatever" "$LU/calls"; then
    ok "local-user: a rollback restores the dedicated account's crontab, not root's"
else
    bad "local-user: a rollback restores the dedicated account's crontab, not root's" "$(cat "$LU/calls")"
fi

# The digest is not a relationship's job and gen-cron no longer writes one.
#
# This test used to assert the opposite -- that `digest_script=none` suppressed
# the line and the default emitted exactly one -- and that contract is what left
# pve9 silent on 2026-08-22: 15 findings queued since the previous day with
# `alert-digest` in ZERO crontabs. There is ONE digest per host, run by root,
# reading the queue BOTH accounts write; a delegated account correctly declines
# it. On a host whose only relationship lives in that account, nobody is left to
# schedule it. The digest moved to deploy.sh's `zfs-backup-host` block, beside
# the capacity check and the auto-pull, where it does not depend on who owns a
# relationship. So: NO digest line from the generator, whatever digest_script
# says -- including the default, which is the case that used to emit one.
for dsv in none "" /root/scripts/alert-digest.sh; do
    n=$(DIGEST_SCRIPT="$dsv" bash "$REPO/gen-cron.sh" -c "$PROF/gen.conf" 2>&1 | grep -c "alert-digest")
    [ "$n" = 0 ] || break
done
if [ "$n" = 0 ]; then
    ok "local-user: gen-cron emits no digest line at all (it is a host-level job now)"
else
    bad "local-user: gen-cron emits no digest line at all (it is a host-level job now)"         "digest_script='$dsv' wyemitowal $n linii"
fi

# ...and deploy.sh is the one that installs it, into the host block, by ADOPT --
# so a host with no relationship in root's crontab still gets a digest, and a
# host that already had a loose line keeps its schedule instead of gaining a
# second line. Source-grep: the behaviour is a cron write on a live host.
if grep -q 'cron_block_adopt_line root "\$CRON_HOST_BLOCK" "\$DIGEST_SCRIPT"' "$REPO/deploy.sh"; then
    ok "digest is installed as a host-level job by deploy.sh (adopt, not ensure)"
else
    bad "digest is installed as a host-level job by deploy.sh (adopt, not ensure)"         "brak cron_block_adopt_line dla DIGEST_SCRIPT w deploy.sh"
fi

# --- 13. never create the config the installed block claims to come from ----
#
# Found live on pve2, 2026-08-01. Its crontab held 14 production jobs whose
# '# Source:' named a config in a directory that had since been deleted.
# setup-server adopted that path and CREATED it: templates only, no job
# sections. A missing config is SAFE (gen-cron -c refuses to run); a config that
# exists and describes nothing is armed, because --install replaces the whole
# managed block with whatever it generates. And
# assert_cron_config_matches_installed passes it, since the Source line does
# name that exact file -- it compares identity, not content.
SRC="$WORK/srcguard"; mkdir -p "$SRC/bin"
cat > "$SRC/bin/crontab" <<EOF
#!/bin/bash
[ "\$1" = "-l" ] || exit 0
echo "# BEGIN zfs-backup-managed"
echo "# Source: $SRC/gone.conf -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead"
echo "1 * * * * /root/scripts/zfs-snapshot-all/snapget.sh something"
echo "21 * * * * /root/scripts/zfs-snapshot-all/delsnaps.sh something"
echo "# END zfs-backup-managed"
EOF
chmod +x "$SRC/bin/crontab"

out=$( PATH="$SRC/bin:$PATH" LOCAL_USER="" ensure_cron_config "$SRC/gone.conf" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$SRC/gone.conf" ]    && case "$out" in *"replace 2 live cron line"*) true ;; *) false ;; esac; then
    ok "src-guard: refuses to create the config the installed block came from, and counts what is at stake"
else
    bad "src-guard: refuses to create the config the installed block came from, and counts what is at stake" "rc=$rc created=$([ -e "$SRC/gone.conf" ] && echo tak || echo nie) out=$out"
fi

# A DIFFERENT path is not the claimed one, so creating it stays allowed --
# otherwise a host could never gain a second config at all.
out=$( PATH="$SRC/bin:$PATH" LOCAL_USER="" ensure_cron_config "$SRC/other.conf" 2>&1 ); rc=$?
if [ "$rc" -eq 0 ] && [ -e "$SRC/other.conf" ]; then
    ok "src-guard: an unrelated config path is still created normally"
else
    bad "src-guard: an unrelated config path is still created normally" "rc=$rc out=$out"
fi

# --- 14. snapget local-base parity with gen-cron -----------------------------
#
# snapget.sh's second argument is the local BASE and it appends the source's own
# dataset path underneath. gen-cron.sh derives that base by stripping the source
# path off a [dataset:] section; this wrapper passed the FINAL path instead, so
# seed/verify-endpoint/test wrote and read one level too deep.
#
# Found live 2026-08-01: seed put 40MB at
#   .../uxtest/<label>/hdd/backuptest_targets/uxsrc/hdd/backuptest_targets/uxsrc
# while the generated job targeted .../uxtest/<label>/hdd/backuptest_targets/uxsrc
# -- PLAN=INCREMENTAL base=null, a full transfer every run, with verify-endpoint
# reporting success because it looked in the same wrong place.
#
# Asserted as PARITY against the real generator rather than as a literal string:
# the two sides have to agree, and which convention they agree on is gen-cron's
# to define.
PEER_SAVED_TARGET="hdd/backuptest_targets/uxtest"
LOAD_LABEL="192.168.28.8"
pb_ds="hdd/backuptest_targets/uxsrc"
wrapper_base=$(snapget_local_base)

cat > "$WORK/parity.conf" <<EOF
[defaults]
	host_label = h

[template:standard_hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	notify_word    = backup

[dataset:$PEER_SAVED_TARGET/$LOAD_LABEL/$pb_ds]
	use_template = standard_hourly
	src          = robot@10.0.0.1:$pb_ds
	notify       = p
EOF
# The last quoted argument of the emitted snapget line IS the local base.
" "~" | cut -c1-200)"
# One sed, no `grep -m1`: an early-exiting grep in a pipeline under `pipefail`
# (inherited from the sourced zfs-backup.sh) sends gen-cron a SIGPIPE and the
# substitution comes back empty -- which reads exactly like "the generator
# emitted nothing" and cost a debugging round to tell apart.
# Truncate at the ENGINE's own redirect, not at the first ' 2>' on the line:
# since the ZFS-JOB markers landed, the wrapper carries an earlier
# ' 2>/dev/null' inside e=$(mktemp ...), and cutting there leaves the BEGIN
# label as the last quoted field -- so this read the notify label as the local
# base and compared it against a dataset path.
gencron_base=$(bash "$REPO/gen-cron.sh" -c "$WORK/parity.conf" 2>/dev/null | awk '/snapget/{sub(/ 2>"[$]e".*/,""); n=split($0,a,"\""); print a[n-1]; exit}')
if [ -n "$gencron_base" ] && [ "$wrapper_base" = "$gencron_base" ]; then
    ok "snapget-base: the wrapper and gen-cron agree on the local base"
else
    bad "snapget-base: the wrapper and gen-cron agree on the local base"         "wrapper='$wrapper_base' gen-cron='$gencron_base'"
fi
# And the base must NOT carry the dataset suffix, which is the shape of the bug.
case "$wrapper_base" in
    *"$pb_ds") bad "snapget-base: the base must not repeat the source dataset path" "$wrapper_base" ;;
    *)         ok "snapget-base: the base must not repeat the source dataset path" ;;
esac
# No call site may pass the final path again.
leftover=$(grep -c 'SNAPGET" .*:\${ds}" "\$localpath"' "$ZFSBACKUP")
[ "$leftover" = 0 ] && ok "snapget-base: no call site passes the final dataset path as the base"                     || bad "snapget-base: no call site passes the final dataset path as the base" "$leftover"

# --- 15. gencron_as_target passes argv, never a shell sentence ---------------
#
# REV-20260801-017 F1. The old form built `su -c "... bash gen-cron.sh $*"`,
# handing the target account's shell a sentence to re-parse. A config path with
# a space arrived as two arguments; a metacharacter arrived as something else
# entirely -- and the preview would then have validated a different file from
# the one installed. The stub records its own argv with a separator, so
# "one argument" is checkable rather than assumed.
AV="$WORK/argv"; mkdir -p "$AV/bin"
cat > "$AV/bin/runuser" <<EOF
#!/bin/bash
: > "$AV/argv"
for a in "\$@"; do printf '%s\n' "\$a" >> "$AV/argv"; done
exit 0
EOF
chmod +x "$AV/bin/runuser"
cat > "$AV/bin/getent" <<'EOF'
#!/bin/bash
[ "$1" = passwd ] && echo "zfsbackup:x:1001:1001::/home/zfsbackup:/bin/bash"
exit 0
EOF
chmod +x "$AV/bin/getent"

# A path with a space AND a quote -- both legal in a filename, both fatal to a
# re-parsed shell string.
nasty="$WORK/con fig's.conf"
: > "$nasty"
( LOCAL_USER="zfsbackup"; GENCRON="$REPO/gen-cron.sh"; PATH="$AV/bin:$PATH"
  gencron_as_target -c "$nasty" --install ) >/dev/null 2>&1

if [ "$(grep -cxF "$nasty" "$AV/argv")" = 1 ]; then
    ok "argv: the config path arrives as exactly one argument, spaces and quotes intact"
else
    bad "argv: the config path arrives as exactly one argument, spaces and quotes intact" "$(cat "$AV/argv")"
fi
# The account's own alert paths must ride along, and the digest must be off.
if grep -qxF "DIGEST_SCRIPT=none" "$AV/argv" && grep -qxF "NOTIFY_SCRIPT=/home/zfsbackup/notify-fail.sh" "$AV/argv"; then
    ok "argv: the account's alert paths are passed, with the digest disabled"
else
    bad "argv: the account's alert paths are passed, with the digest disabled" "$(cat "$AV/argv")"
fi
# And nothing may have been split: --install stays its own argument.
[ "$(grep -cxF -- "--install" "$AV/argv")" = 1 ] \
    && ok "argv: later flags are not merged or re-split" \
    || bad "argv: later flags are not merged or re-split" "$(cat "$AV/argv")"

# runuser_can, not root: an answer without su. su prompts for a password on the
# terminal; a suite as 'tester' on pve9 (runuser in /usr/sbin, off its PATH) hung
# 21 minutes there. The su stub records being called.
if [ "$(id -u)" -ne 0 ]; then
    RU="$WORK/runuser-can"; mkdir -p "$RU/bin"
    printf '#!/bin/bash\n: > "%s/su-called"\nexit 0\n' "$RU" > "$RU/bin/su"; chmod +x "$RU/bin/su"
    ( PATH="$RU/bin:/usr/bin:/bin"; runuser_can "not-$(id -un)" ); ru_rc=$?
    ( PATH="$RU/bin:/usr/bin:/bin"; runuser_can "$(id -un)" ); ru_self=$?
    if [ "$ru_rc" -ne 0 ] && [ "$ru_self" -eq 0 ] && [ ! -e "$RU/su-called" ]; then
        ok "runuser_can: not root -> 'cannot' for another account, 'can' for itself, su never asked"
    else
        bad "runuser_can: not root -> 'cannot' for another account, 'can' for itself, su never asked" "other=$ru_rc self=$ru_self su=$([ -e "$RU/su-called" ] && echo called)"
    fi
fi

# --- 16. moving to a dedicated account must not duplicate root's jobs -------
#
# REV-20260801-018/-019. The first version of this guard compared the
# normalized '# Source:' PATH, and the reviewer's objection is that a real
# migration always changes that path: a delegated account cannot read a config
# under /root (0700), so the documented move puts it in /etc/zfs-snapshot-all/.
# Copy rather than move -- the more natural reflex -- and two paths then
# describe one workload, the guard says "unrelated", and every send/prune/
# monitor runs twice.
#
# So the property under test is now workload overlap, not pathname equality.
# gencron_as_target is stubbed: what is under test is the comparison, not
# gen-cron.
DUP="$WORK/dupguard"; mkdir -p "$DUP/bin"
_dup_crontab_from() {   # <file holding root's crontab>
    cat > "$DUP/bin/crontab" <<EOF
#!/bin/bash
[ "\$1" = "-u" ] && exit 0
[ "\$1" = "-l" ] && cat "$1"
exit 0
EOF
    chmod +x "$DUP/bin/crontab"
}

# The reviewer's exact regression case: different config paths, same jobs.
cat > "$DUP/root.cron" <<'EOF'
# BEGIN zfs-backup-managed
# Source: /root/scripts/jobs.conf -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead
7 * * * * /root/scripts/zfs-snapshot-all/snapsend.sh -m "automated_hourly_" "tank/a" 2>>/root/scripts/cron.log
9 * * * * /root/scripts/zfs-snapshot-all/delsnaps.sh "tank/a" "automated_hourly" -H24 2>>/root/scripts/cron.log
# END zfs-backup-managed
EOF
cat > "$DUP/proposal.txt" <<'EOF'
# BEGIN zfs-backup-managed
# Source: /etc/zfs-snapshot-all/jobs.conf -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead
7 * * * * /home/zfsbackup/zfs-snapshot-all/snapsend.sh -m "automated_hourly_" "tank/a" 2>>/home/zfsbackup/cron.log
9 * * * * /home/zfsbackup/zfs-snapshot-all/delsnaps.sh "tank/a" "automated_hourly" -H24 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
_dup_crontab_from "$DUP/root.cron"
: > "$DUP/etc-jobs.conf"

out=$( PATH="$DUP/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$DUP/proposal.txt'; }; assert_no_foreign_managed_block '$DUP/etc-jobs.conf'" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"2 job line(s) overlap"*) true ;; *) false ;; esac \
   && case "$out" in *"clear root's managed block"*) true ;; *) false ;; esac; then
    ok "dup-guard: a DIFFERENT config path with the same jobs is still refused"
else
    bad "dup-guard: a DIFFERENT config path with the same jobs is still refused" "rc=$rc out=$out"
fi

# ...and the refusal must NAME the overlapping lines. An operator who cannot see
# which jobs collide cannot decide anything about them.
case "$out" in
    *"snapsend.sh"*"tank/a"*) ok "dup-guard: the overlapping job lines are printed" ;;
    *) bad "dup-guard: the overlapping job lines are printed" "$out" ;;
esac

# Two collectors on one host with genuinely disjoint jobs is a real deployment,
# not an accident, and must stay possible.
cat > "$DUP/disjoint.txt" <<'EOF'
# BEGIN zfs-backup-managed
7 * * * * /home/zfsbackup/zfs-snapshot-all/snapsend.sh -m "automated_hourly_" "tank/OTHER" 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
# NARROWED per REV-20260801-021: this guard answering "not a duplicate" does NOT
# authorise the install. Whether the install would DELETE what the target runs is
# a different question -- assert_target_block_not_clobbered, section 26.
out=$( PATH="$DUP/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$DUP/disjoint.txt'; }; assert_no_foreign_managed_block '$DUP/etc-jobs.conf'" 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && ok "dup-guard: disjoint jobs are not a DUPLICATE (says nothing about clobbering)" \
                || bad "dup-guard: disjoint jobs are not a DUPLICATE (says nothing about clobbering)" "rc=$rc out=$out"

# The same path with the same jobs was always caught and must stay caught.
out=$( PATH="$DUP/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$DUP/proposal.txt'; }; assert_no_foreign_managed_block '/root/scripts/jobs.conf'" 2>&1 ); rc=$?
[ "$rc" -ne 0 ] && ok "dup-guard: the same config path with the same jobs is still refused" \
                || bad "dup-guard: the same config path with the same jobs is still refused" "rc=$rc out=$out"

# Staying as root is the normal case and must not be blocked by its own block.
out=$( PATH="$DUP/bin:$PATH" LOCAL_USER="" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$DUP/proposal.txt'; }; assert_no_foreign_managed_block '$DUP/etc-jobs.conf'" 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && ok "dup-guard: root installing over its own block is untouched" \
                || bad "dup-guard: root installing over its own block is untouched" "rc=$rc out=$out"

# A proposal that cannot be rendered leaves overlap UNKNOWN. Fail closed rather
# than read an empty render as "nothing overlaps" (REV-20260801-019 point 5).
out=$( PATH="$DUP/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { return 1; }; assert_no_foreign_managed_block '$DUP/etc-jobs.conf'" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"could not be rendered"*) true ;; *) false ;; esac; then
    ok "dup-guard: an unrenderable proposal fails closed"
else
    bad "dup-guard: an unrenderable proposal fails closed" "rc=$rc out=$out"
fi

# An unreadable root crontab is not an empty one -- same rule as the preview.
cat > "$DUP/bin/crontab" <<'EOF'
#!/bin/bash
[ "$1" = "-u" ] && exit 0
echo "crontab: cannot open spool: Permission denied" >&2
exit 1
EOF
chmod +x "$DUP/bin/crontab"
out=$( PATH="$DUP/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$DUP/proposal.txt'; }; assert_no_foreign_managed_block '$DUP/etc-jobs.conf'" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"unreadable crontab is not an empty one"*) true ;; *) false ;; esac; then
    ok "dup-guard: an unreadable root crontab fails closed"
else
    bad "dup-guard: an unreadable root crontab fails closed" "rc=$rc out=$out"
fi

# "no crontab for X" is the one benign failure and must NOT abort.
cat > "$DUP/bin/crontab" <<'EOF'
#!/bin/bash
[ "$1" = "-u" ] && exit 0
echo "no crontab for root" >&2
exit 1
EOF
chmod +x "$DUP/bin/crontab"
out=$( PATH="$DUP/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$DUP/proposal.txt'; }; assert_no_foreign_managed_block '$DUP/etc-jobs.conf'" 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && ok "dup-guard: 'no crontab' is benign, not a refusal" \
                || bad "dup-guard: 'no crontab' is benign, not a refusal" "rc=$rc out=$out"

# job_identity must strip exactly WHO runs a line and nothing that decides WHAT
# it does. Retention flags in particular have to survive: if two different
# ladders fingerprinted the same, a real difference would read as a duplicate.
ja=$(printf '%s\n' '9 * * * * /root/scripts/zfs-snapshot-all/delsnaps.sh "t/a" "p" -H24 2>>/root/scripts/cron.log' \
     | job_identity)
jb=$(printf '%s\n' '9 * * * * /home/zfsbackup/zfs-snapshot-all/delsnaps.sh "t/a" "p" -H24 2>>/home/zfsbackup/cron.log' \
     | job_identity)
jc=$(printf '%s\n' '9 * * * * /home/zfsbackup/zfs-snapshot-all/delsnaps.sh "t/a" "p" -H48 2>>/home/zfsbackup/cron.log' \
     | job_identity)
[ "$ja" = "$jb" ] && ok "job-identity: the same job under two owners fingerprints identically" \
                  || bad "job-identity: the same job under two owners fingerprints identically" "a=$ja b=$jb"
[ "$ja" != "$jc" ] && ok "job-identity: a different retention flag is a different job" \
                   || bad "job-identity: a different retention flag is a different job" "a=$ja c=$jc"

# --- 17. the dedicated account must be able to READ the config --------------
#
# gen-cron.sh runs AS that account. The default config path is
# $SCRIPT_DIR/jobs.<host>.conf, i.e. /root/scripts/... on a Proxmox host, and
# /root is 0700 -- found on site-a pve1, 2026-08-01. The install would have
# failed AFTER the preview was shown and accepted, which is the worst moment.
RD="$WORK/readable"; mkdir -p "$RD/bin"
# The stub answers for `runuser --user <u> -- test -r <file>`: readable only if
# the path is under $RD/ok.
cat > "$RD/bin/runuser" <<EOF
#!/bin/bash
f="\${!#}"
case "\$f" in "$RD/ok/"*) exit 0 ;; *) exit 1 ;; esac
EOF
chmod +x "$RD/bin/runuser"
mkdir -p "$RD/ok"; : > "$RD/ok/reachable.conf"; : > "$RD/unreachable.conf"

out=$( PATH="$RD/bin:$PATH" LOCAL_USER="zfsbackup" assert_config_readable_by_target "$RD/unreachable.conf" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"cannot read"*) true ;; *) false ;; esac \
   && case "$out" in *"/etc/zfs-snapshot-all/"*) true ;; *) false ;; esac; then
    ok "readable: an unreadable config is refused, and a working location is named"
else
    bad "readable: an unreadable config is refused, and a working location is named" "rc=$rc out=$out"
fi

out=$( PATH="$RD/bin:$PATH" LOCAL_USER="zfsbackup" assert_config_readable_by_target "$RD/ok/reachable.conf" 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && ok "readable: a config the account can open passes" \
                || bad "readable: a config the account can open passes" "rc=$rc out=$out"

# As root the question does not arise, and the check must not invent one.
out=$( PATH="$RD/bin:$PATH" LOCAL_USER="" assert_config_readable_by_target "$RD/unreachable.conf" 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && ok "readable: root is not asked whether it can read its own config" \
                || bad "readable: root is not asked whether it can read its own config" "rc=$rc out=$out"

# --- 18. the dedicated account runs ITS OWN checkout ------------------------
#
# /root is 0700 on a Proxmox host, so a delegated account cannot read
# /root/scripts/zfs-snapshot-all at all -- neither gen-cron.sh nor the
# snapget.sh/delsnaps.sh the generated lines would name. deploy.sh
# --backup-user provisions $HOME/zfs-snapshot-all for that reason. Found live on
# site-a pve1, 2026-08-01: the install failed AFTER the preview was
# accepted, and only the crontab rollback kept it from being a mess.
OWN="$WORK/owncheckout"; mkdir -p "$OWN/bin" "$OWN/home/zfs-snapshot-all"
: > "$OWN/home/zfs-snapshot-all/gen-cron.sh"
cat > "$OWN/bin/getent" <<EOF
#!/bin/bash
[ "\$1" = passwd ] && echo "acct:x:1001:1001::$OWN/home:/bin/bash"
exit 0
EOF
cat > "$OWN/bin/runuser" <<EOF
#!/bin/bash
# test -r answers honestly; anything else records argv and succeeds
if [ "\$4" = "test" ]; then [ -r "\$6" ]; exit \$?; fi
: > "$OWN/argv"; for a in "\$@"; do printf '%s\n' "\$a" >> "$OWN/argv"; done
exit 0
EOF
chmod +x "$OWN/bin/getent" "$OWN/bin/runuser"

( LOCAL_USER="acct"; GENCRON="/root/scripts/zfs-snapshot-all/gen-cron.sh"; PATH="$OWN/bin:$PATH"
  gencron_as_target -c /etc/x.conf --install ) >/dev/null 2>&1
if grep -qxF "$OWN/home/zfs-snapshot-all/gen-cron.sh" "$OWN/argv" 2>/dev/null \
   && ! grep -q "/root/scripts" "$OWN/argv" 2>/dev/null; then
    ok "own-checkout: the account's own gen-cron.sh is run, never root's"
else
    bad "own-checkout: the account's own gen-cron.sh is run, never root's" "$(cat "$OWN/argv" 2>/dev/null)"
fi

# Missing checkout: refuse and say how to provision it, rather than failing
# later inside gen-cron with a permissions error nobody can read.
rm -f "$OWN/home/zfs-snapshot-all/gen-cron.sh"
out=$( LOCAL_USER="acct"; GENCRON="/root/x.sh"; PATH="$OWN/bin:$PATH"; gencron_as_target -c /etc/x.conf 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"--backup-user=acct"*) true ;; *) false ;; esac; then
    ok "own-checkout: a missing account checkout is refused with the command that fixes it"
else
    bad "own-checkout: a missing account checkout is refused with the command that fixes it" "rc=$rc out=$out"
fi

# --- 19. rewrites must not silently re-mode the config ----------------------
#
# The rewrite idiom is `tmp=$(mktemp); ...; mv -f "$tmp" "$file"`, and mktemp
# creates 0600. Every section removal therefore re-moded the config to
# root-only. On a collector with a dedicated account that is fatal and nearly
# invisible: gen-cron runs AS the account and reports "Permission denied" on a
# config in a world-readable directory, several steps after whatever last
# rewrote it. Found on site-a pve1, 2026-08-01, after chmod'ing the file by
# hand twice and watching it go back to 600 both times.
MODE="$WORK/mode"; mkdir -p "$MODE"
printf '[dataset:a/b]\n\t# managed-by: zfs-backup.sh client=modetest\n\tnotify = x\n[dataset:keep/me]\n\t# managed-by: zfs-backup.sh client=modetest2\n\tnotify = y\n' > "$MODE/cfg.conf"
chmod 0644 "$MODE/cfg.conf"
remove_managed_sections "$MODE/cfg.conf" "modetest" "a/b"
got=$(stat -c %a "$MODE/cfg.conf")
if [ "$got" = 644 ] && grep -q 'keep/me' "$MODE/cfg.conf" && ! grep -q 'dataset:a/b' "$MODE/cfg.conf"; then
    ok "mode: removing a section keeps the config readable and removes the right one"
else
    bad "mode: removing a section keeps the config readable and removes the right one" "mode=$got"
fi
# A deliberately tight mode must survive too -- this PRESERVES, it does not
# impose a policy of its own. Asserted as "unchanged" rather than as a literal:
# MSYS cannot represent 0600 at all (chmod 600 reads back as 644), so a literal
# would be testing the filesystem. The same limitation means the ORIGINAL defect
# is invisible on Windows -- there every file is already 644 and the mktemp
# rewrite loses nothing. On Linux, where the live obligations run, it bites.
chmod 0600 "$MODE/cfg.conf"
mode_before=$(stat -c %a "$MODE/cfg.conf")
remove_managed_sections "$MODE/cfg.conf" "modetest2" "keep/me"
mode_after=$(stat -c %a "$MODE/cfg.conf")
[ "$mode_before" = "$mode_after" ] && ok "mode: whatever the mode was, a rewrite keeps it" \
                 || bad "mode: whatever the mode was, a rewrite keeps it" "przed=$mode_before po=$mode_after"

# --- 20. the account's logrotate must cover what the account's cron writes ---
#
# contract:account-paths. Every generated job line redirects into $CRON_LOG,
# which for a non-root target is $HOME/cron.log. deploy.sh's account stanza
# listed only git-pull.log and zfs-snapshot-stats.log -- correct while the
# account only ever ran git-pull and receive-side work, wrong the moment a
# managed cron block can be installed FOR the account. Found on site-a
# pve1, 2026-08-01, while planning the migration of root's block: root's
# equivalent log was 250 KB after one day. An unrotated log alerts nobody; it
# just fills the filesystem months later.
# NOT named DEPLOY: zfs-backup.sh sets that itself, and this suite sources it,
# so an env override would be silently clobbered by the code under test.
DEPLOY_SRC="${DEPLOY_SRC:-$REPO/deploy.sh}"
# deploy.sh writes TWO logrotate stanzas behind the same marker line, root's
# first and the account's second. The old sed range printed both (sed keeps
# matching after a range closes) and the grep picked the account's; a
# product_range lift is the FIRST run only, so it starts on the account's own
# first path line instead -- which is why the assertion below is not vacuous:
# the anchor is any $HOMEDIR path, the claim is that cron.log is among them.
acct_stanza=$(product_range "$DEPLOY_SRC" '^[$]HOMEDIR/' '^}' \
              | grep -A6 'HOMEDIR/')
if printf '%s' "$acct_stanza" | grep -q 'HOMEDIR/cron\.log'; then
    ok "logrotate: the account stanza rotates \$HOME/cron.log"
else
    bad "logrotate: the account stanza rotates \$HOME/cron.log" "$acct_stanza"
fi

# Root's stanza and the account's must rotate the same THREE logical files.
# They differ only in location and ownership; a file appearing in one and not
# the other is the drift this contract exists to catch.
for log in cron.log git-pull.log zfs-snapshot-stats.log; do
    r=$(grep -c "^/root/scripts/$log\$" "$DEPLOY_SRC")
    a=$(grep -c "^\\\$HOMEDIR/$log\$" "$DEPLOY_SRC")
    [ "$r" -ge 1 ] && [ "$a" -ge 1 ] \
        && ok "logrotate: $log is rotated for both root and the account" \
        || bad "logrotate: $log is rotated for both root and the account" "root=$r konto=$a"
done

# A changed stanza that keeps its marker is invisible: deploy.sh reports
# "already current" and no existing host ever gets the fix. Pin the bump.
if grep -q 'LOGROTATE_MARKER="# zfs-snapshot-all \$USERNAME logrotate v2"' "$DEPLOY_SRC"; then
    ok "logrotate: the account stanza marker was bumped past v1"
else
    bad "logrotate: the account stanza marker was bumped past v1" \
        "$(grep -n 'USERNAME logrotate' "$DEPLOY_SRC")"
fi


# --- 23. remove-client acts on the CONFIGURED account's crontab -------------
#
# REV-20260801-019, additional note. The fix for this landed twice: 9af0003 put
# read_server_conf into cmd_final_catchup, 39e610f moved it to
# cmd_remove_client where it was meant to go. Text-pattern patching modified the
# wrong occurrence and nothing caught it, so the reviewer asked for a test that
# pins BOTH halves -- remove-client targeting the right crontab, and
# final-catchup being left alone.
#
# Why it matters: without LOCAL_USER, every crontab operation in remove-client
# silently targets ROOT. On a collector with a dedicated account that means
# reading the wrong crontab and comparing against the wrong '# Source:'.
RC="$WORK/removeclient"; mkdir -p "$RC/bin" "$RC/clients"
cat > "$RC/bin/crontab" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$RC/calls"
echo "# BEGIN zfs-backup-managed"
echo "# Source: /somewhere/else.conf -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead"
echo "1 * * * * x"
echo "# END zfs-backup-managed"
exit 0
EOF
chmod +x "$RC/bin/crontab"
printf 'DEFAULT_TARGET=tank/backups\nCRON_CONFIG=%s/jobs.conf\n' "$RC" > "$RC/server.conf"
: > "$RC/jobs.conf"
# The account is a field of the RELATIONSHIP record now, not server.conf.
printf 'STATE=active\nMANAGED_DATASETS="tank/a"\nCRON_CONFIG=%s/jobs.conf\nLOCAL_USER=zfsbackup\n' "$RC" > "$RC/clients/c1.conf"
: > "$RC/calls"

out=$( PATH="$RC/bin:$PATH" bash -c "
    source '$ZFSBACKUP'
    SERVER_CONF='$RC/server.conf'; CLIENTS_DIR='$RC/clients'
    cmd_remove_client c1" 2>&1 ); rc=$?

# It must have stopped at the config-vs-installed mismatch -- that is the guard
# that fired live on 2026-08-01 and exposed the missing read_server_conf.
if [ "$rc" -ne 0 ] && case "$out" in *"would DELETE every job"*) true ;; *) false ;; esac; then
    ok "remove-client: a config that does not match the installed block still stops it"
else
    bad "remove-client: a config that does not match the installed block still stops it" "rc=$rc out=$out"
fi

# The point of the test: which crontab it asked. The account comes from the
# RELATIONSHIP record (LOCAL_USER=zfsbackup); every call must name it, a bare
# '-l' would be root's.
if grep -q -- '-u zfsbackup -l' "$RC/calls" && ! grep -qx -- '-l' "$RC/calls"; then
    ok "remove-client: the relationship's recorded account is the crontab consulted"
else
    bad "remove-client: the relationship's recorded account is the crontab consulted" "$(cat "$RC/calls")"
fi

# A relationship recorded with NO account (root) targets root's crontab, and
# invents no account from server.conf or anywhere else.
printf 'STATE=active\nMANAGED_DATASETS="tank/a"\nCRON_CONFIG=%s/jobs.conf\n' "$RC" > "$RC/clients/c1.conf"
: > "$RC/calls"
out=$( PATH="$RC/bin:$PATH" bash -c "
    source '$ZFSBACKUP'
    SERVER_CONF='$RC/server.conf'; CLIENTS_DIR='$RC/clients'
    cmd_remove_client c1" 2>&1 ) || :
if grep -qx -- '-l' "$RC/calls" && ! grep -q -- '-u ' "$RC/calls"; then
    ok "remove-client: a relationship recorded as root targets root, inventing no account"
else
    bad "remove-client: a relationship recorded as root targets root, inventing no account" "$(cat "$RC/calls")"
fi

# ONE NAME, TWO RELATIONSHIPS, the remove-client half (lab 2026-11-05, pve10 <-> pve11,
# reproduced twice): $RELATIONSHIPS_DIR/<name> is also the pair gate's state of a
# collector of that name joined to this host. remove-client's rmdir took the empty gate
# dir and the other direction's jobs got PAIR_UNKNOWN (exit 92); the purge's own guard
# (src_keep) tests that directory and so came too late. relationship_dir_rmdir runs on
# real directories: kept while a join manifest of the name is alive, removed without
# one, removed when the manifest of that name is a pairing (no PEER_JOIN_) one.
RD="$WORK/reldir"; rm -rf "$RD"; mkdir -p "$RD/rel/joined" "$RD/rel/plain" "$RD/rel/paironly" "$RD/peers"
printf 'PEER_JOIN_ROLE=pull\nPEER_JOIN_ACCOUNT=zfsbackup-joined\n' > "$RD/peers/joined.conf"
printf 'PEER_CONF_ROLE=pull\n' > "$RD/peers/paironly.conf"
rd_out=$( (
    log() { echo ">>> $*"; }
    eval "$(product_fn "$ZFSBACKUP" relationship_dir_rmdir)"
    RELATIONSHIPS_DIR="$RD/rel" PEER_STATE_DIR="$RD/peers"
    relationship_dir_rmdir joined; relationship_dir_rmdir plain; relationship_dir_rmdir paironly
) 2>&1 )
if [ -d "$RD/rel/joined" ] && [ ! -e "$RD/rel/plain" ] && [ ! -e "$RD/rel/paironly" ] \
        && printf '%s' "$rd_out" | grep -q "kept $RD/rel/joined -- it is also the pair gate's state of the collector 'joined'" \
        && [ "$(grep -c '^ *rmdir "\$RELATIONSHIPS_DIR/' "$ZFSBACKUP")" -eq 1 ] \
        && [ "$(grep -c '^ *relationship_dir_rmdir "\$name"$' "$ZFSBACKUP")" -eq 3 ]; then
    ok "remove-client: the client's state dir is kept while a joined collector of the same name uses it as its gate state; every rmdir of it goes through that check"
else
    bad "remove-client: gate dir of the reverse relationship" "$rd_out" "$(ls -A "$RD/rel")" "$(grep -n 'rmdir "\$RELATIONSHIPS_DIR/\|relationship_dir_rmdir' "$ZFSBACKUP")"
fi
rm -rf "$RD"

# The other half of the same review note: final-catchup must NOT have gained a
# read_server_conf. It resolves the account from the peer manifest
# (PEER_SAVED_LOCAL_USER), and read_server_conf RESETS LOCAL_USER and
# CRON_CONFIG before sourcing the server file -- so calling it there would
# discard what the client record said. That is precisely the edit 9af0003 made
# by accident.
fc_body=$(product_fn "$ZFSBACKUP" cmd_final_catchup)
if [ -n "$fc_body" ] && ! printf '%s\n' "$fc_body" | grep -q 'read_server_conf'; then
    ok "final-catchup: still resolves the client itself, with no read_server_conf"
else
    bad "final-catchup: still resolves the client itself, with no read_server_conf" \
        "$(printf '%s\n' "$fc_body" | grep -n 'read_server_conf')"
fi

# And the guard behind that reasoning: read_server_conf really does clear its
# OWN fields before sourcing, so "it would be harmless there" is false. Since
# the 2026-08-17 restore split the function BODY lives in lib-backup-common.sh
# (shared with zfs-restore.sh).
#
# BOTH HALVES are pinned now, and the second half is the one that cost a bug.
# It used to clear LOCAL_USER as well -- left over from when the account was a
# host-wide setting, which setup-server stopped recording. The loader was wiping
# a variable the file it sources never contains, silently discarding a decision
# its CALLER had made. Two commands worked around that, which made it look
# deliberate; a third (local-backup, 2026-08-21) did not know to, and shipped a
# --local-user that parsed, set the variable, and lost it a hundred lines later.
#
# The reasoning above is unchanged: CRON_CONFIG is still cleared, so calling
# this in final-catchup would still discard what the client record said. What
# changed is that it no longer clears state it does not own.
rsc=$(product_fn "$(dirname "$ZFSBACKUP")/lib-backup-common.sh" read_server_conf)
if printf '%s\n' "$rsc" | grep -q 'CRON_CONFIG=""' \
   && printf '%s\n' "$rsc" | grep -q 'DEFAULT_TARGET=""' \
   && ! printf '%s\n' "$rsc" | grep -q 'LOCAL_USER=""'; then
    ok "read_server_conf: clears its OWN fields before sourcing, and only those"
else
    bad "read_server_conf: clears its OWN fields before sourcing, and only those" "$rsc"
fi

# PR #14 F2. Exercise the PUBLIC command, not its helpers in isolation. This is
# deliberately a multi-client config: removing pve2 must delete all three shapes
# it owns (dataset, target prune, remote source prune), publish the surviving
# config, and reinstall a cron representation that still contains other.
RMC="$WORK/removeclient-multiclient"; mkdir -p "$RMC/clients" "$RMC/relationships/pve2"
cat > "$RMC/jobs.conf" <<'EOF'
[defaults]
	host_label = collector

[dataset:hdd/backups/pve2/rpool/data]
	# managed-by: zfs-backup.sh client=pve2
	use_template = standard_hourly

[prune:hdd/backups/pve2]
	# managed-by: zfs-backup.sh client=pve2
	use_template = standard_hourly

[prune:zfsbackup-pve2@10.0.0.2:rpool/data]
	# managed-by: zfs-backup.sh client=pve2
	use_template = source_standard_hourly

[dataset:hdd/backups/other/tank/x]
	# managed-by: zfs-backup.sh client=other
	use_template = standard_hourly

[prune:hdd/backups/other]
	# managed-by: zfs-backup.sh client=other
	use_template = standard_hourly

[prune:zfsbackup-other@10.0.0.3:tank/x]
	# managed-by: zfs-backup.sh client=other
	use_template = source_standard_hourly
EOF
printf 'STATE=active\nPEER_HOST=10.0.0.2\nMANAGED_DATASETS="hdd/backups/pve2/rpool/data"\nMANAGED_PRUNE_SCOPE="hdd/backups/pve2"\nCRON_CONFIG=%s/jobs.conf\n' "$RMC" \
    > "$RMC/clients/pve2.conf"
cat > "$RMC/gen-cron-ok.sh" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$RMC/deploy-marker.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$RMC/deploy.calls"
exit 0
EOF
chmod +x "$RMC/gen-cron-ok.sh" "$RMC/deploy-marker.sh"

out=$( bash -c "
    source '$ZFSBACKUP'
    CLIENTS_DIR='$RMC/clients'; RELATIONSHIPS_DIR='$RMC/relationships'
    GENCRON='$RMC/gen-cron-ok.sh'; DEPLOY='$RMC/deploy-marker.sh'
    read_server_conf() { LOCAL_USER=''; }
    assert_cron_config_matches_installed() { :; }
    assert_no_foreign_managed_block() { :; }
    atomic_replace_and_install() {
        local realfile=\"\$1\" workfile=\"\$2\"
        awk '/^\\[(dataset|prune):/{print \"JOB \" \$0}' \"\$workfile\" > '$RMC/installed.jobs'
        /bin/mv -f \"\$workfile\" \"\$realfile\"
    }
    cmd_remove_client pve2
" 2>&1 ); rc=$?

if [ "$rc" -eq 0 ]; then
    ok "remove-client public command: multi-client teardown completes"
else
    bad "remove-client public command: multi-client teardown completes" "rc=$rc out=$out"
fi
if ! grep -qF 'client=pve2' "$RMC/jobs.conf" \
   && ! grep -qE '^\[(dataset|prune):.*pve2' "$RMC/jobs.conf"; then
    ok "remove-client public command: own dataset, target prune, and remote source prune are gone"
else
    bad "remove-client public command: own dataset, target prune, and remote source prune are gone" \
        "$(grep -E '^\[|managed-by:' "$RMC/jobs.conf")"
fi
if grep -qF '[dataset:hdd/backups/other/tank/x]' "$RMC/jobs.conf" \
   && grep -qF '[prune:hdd/backups/other]' "$RMC/jobs.conf" \
   && grep -qF '[prune:zfsbackup-other@10.0.0.3:tank/x]' "$RMC/jobs.conf" \
   && grep -qF 'client=other' "$RMC/jobs.conf"; then
    ok "remove-client public command: foreign config survives"
else
    bad "remove-client public command: foreign config survives" \
        "$(grep -E '^\[|managed-by:' "$RMC/jobs.conf")"
fi
if grep -qF 'JOB [dataset:hdd/backups/other/tank/x]' "$RMC/installed.jobs" \
   && grep -qF 'JOB [prune:hdd/backups/other]' "$RMC/installed.jobs" \
   && grep -qF 'JOB [prune:zfsbackup-other@10.0.0.3:tank/x]' "$RMC/installed.jobs" \
   && ! grep -qF 'pve2' "$RMC/installed.jobs"; then
    ok "remove-client public command: reinstall retains only the foreign jobs"
else
    bad "remove-client public command: reinstall retains only the foreign jobs" \
        "$(cat "$RMC/installed.jobs" 2>/dev/null)"
fi
if grep -qxF -- '--unpair --peer=10.0.0.2' "$RMC/deploy.calls" \
   && grep -q '^STATE=removed$' "$RMC/clients/pve2.conf"; then
    ok "remove-client public command: unpairs and records removal only after publish"
else
    bad "remove-client public command: unpairs and records removal only after publish" \
        "deploy=$(cat "$RMC/deploy.calls" 2>/dev/null) record=$(tr '\n' ' ' < "$RMC/clients/pve2.conf")"
fi


# --- 23b. remove-client, last client: a failed config-publish refuses closed,
# does not call --unpair, and does not mark the client removed -------------
#
# REV-20260804-041: found by review -- the last-client branch (REV-20260804-039
# F2, section 39e below) removed the zfs-backup-managed cron block via the
# shared writer, then WARNED (and continued into --unpair and STATE=removed)
# if the config-file swap that follows it failed. That converts a genuinely
# recoverable partial commit (cron side already done, idempotent to retry)
# into a client record that falsely claims removal is complete, with no way
# to retry it (remove-client's own guards key off state this write is about
# to overwrite).
#
# cron_block_remove is function-overridden to a no-op success here -- this
# section is about what happens to the SURROUNDING transaction when the
# publish step fails, not about re-proving cron_block_remove's own
# correctness (REV-036's pause suite already does that).
RL="$WORK/removelast"; mkdir -p "$RL/bin" "$RL/clients"
cat > "$RL/jobs.conf" <<'EOF'
[defaults]
	host_label = testhost

[template:standard_hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_

[dataset:tank/onlyclient]
	# managed-by: zfs-backup.sh client=lastclient
	use_template = standard_hourly
EOF
cat > "$RL/bin/crontab" <<EOF
#!/bin/bash
echo "# BEGIN zfs-backup-managed"
echo "# Source: $RL/jobs.conf -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead"
echo "1 * * * * x"
echo "# END zfs-backup-managed"
exit 0
EOF
chmod +x "$RL/bin/crontab"
printf 'DEFAULT_TARGET=tank/backups\nCRON_CONFIG=%s/jobs.conf\nLOCAL_USER=\n' "$RL" > "$RL/server.conf"
printf 'STATE=active\nPEER_HOST=peer.example\nMANAGED_DATASETS="tank/onlyclient"\nCRON_CONFIG=%s/jobs.conf\n' "$RL" > "$RL/clients/lastclient.conf"

# Force the publish step (mv workfile -> CRON_CONFIG) to fail: a stub `mv`
# that fails ONLY the exact "swap the .zfsbackup-work.* tempfile onto
# jobs.conf" call and delegates everything else to the real mv.
cat > "$RL/bin/mv" <<EOF
#!/bin/bash
if [ "\$#" -ge 2 ]; then
    dst="\${@: -1}"; src="\${@: -2:1}"
    case "\$src" in
        *.zfsbackup-work.*) case "\$dst" in "$RL/jobs.conf") echo "mv: simulated failure for the test" >&2; exit 1 ;; esac ;;
    esac
fi
exec /bin/mv "\$@"
EOF
chmod +x "$RL/bin/mv"

# A marker file, not a text-in-output check: `bash "$DEPLOY" ...` against
# /bin/false or /bin/true proves nothing about whether it ran (neither
# prints its own args), and a real deploy.sh stub is the only way to know
# for certain --unpair was never invoked.
cat > "$RL/deploy_marker.sh" <<EOF
#!/bin/bash
touch "$RL/DEPLOY_WAS_CALLED"
exit 0
EOF
chmod +x "$RL/deploy_marker.sh"

before_conf=$(cat "$RL/clients/lastclient.conf")
before_jobsconf=$(cat "$RL/jobs.conf")

out=$( PATH="$RL/bin:$PATH" bash -c "
    source '$ZFSBACKUP'
    SERVER_CONF='$RL/server.conf'; CLIENTS_DIR='$RL/clients'; DEPLOY='$RL/deploy_marker.sh'
    cron_block_remove() { CRON_CHANGED=1; return 0; }
    cmd_remove_client lastclient
" 2>&1 ); rc=$?

if [ "$rc" -ne 0 ]; then
    ok "remove-client last-client, publish fails: command exits non-zero"
else
    bad "remove-client last-client, publish fails: command exits non-zero" "rc=$rc out=$out"
fi
if [ ! -e "$RL/DEPLOY_WAS_CALLED" ]; then
    ok "remove-client last-client, publish fails: deploy.sh --unpair is not reached"
else
    bad "remove-client last-client, publish fails: deploy.sh --unpair is not reached" "marker file exists -- deploy.sh was invoked"
fi
if [ "$(cat "$RL/clients/lastclient.conf")" = "$before_conf" ]; then
    ok "remove-client last-client, publish fails: client record is untouched (not marked removed)"
else
    bad "remove-client last-client, publish fails: client record is untouched (not marked removed)" "$(cat "$RL/clients/lastclient.conf")"
fi
if [ "$(cat "$RL/jobs.conf")" = "$before_jobsconf" ]; then
    ok "remove-client last-client, publish fails: the old config is left in place (mixed state, not silently swapped)"
else
    bad "remove-client last-client, publish fails: the old config is left in place (mixed state, not silently swapped)" "$(cat "$RL/jobs.conf")"
fi
if printf '%s' "$out" | grep -qF "ALREADY been removed" && printf '%s' "$out" | grep -qF "could not be updated to match"; then
    ok "remove-client last-client, publish fails: the diagnostic names the exact mixed state"
else
    bad "remove-client last-client, publish fails: the diagnostic names the exact mixed state" "$out"
fi

# Retry after the publish problem is fixed: same stubbed crontab (still
# needed for assert_cron_config_matches_installed), but the REAL mv this
# time -- a fresh bin dir rather than removing the stub from $RL/bin, so
# nothing here depends on cleanup order.
mkdir -p "$RL/bin2"
cp "$RL/bin/crontab" "$RL/bin2/crontab"
out2=$( PATH="$RL/bin2:$PATH" bash -c "
    source '$ZFSBACKUP'
    SERVER_CONF='$RL/server.conf'; CLIENTS_DIR='$RL/clients'; DEPLOY='$RL/deploy_marker.sh'
    cron_block_remove() { CRON_CHANGED=1; return 0; }
    cmd_remove_client lastclient
" 2>&1 ); rc2=$?
if [ "$rc2" -eq 0 ] && grep -q 'STATE=removed' "$RL/clients/lastclient.conf" \
   && ! grep -q '\[dataset:' "$RL/jobs.conf" && [ -e "$RL/DEPLOY_WAS_CALLED" ]; then
    ok "remove-client last-client: retry after the publish problem is fixed completes cleanly"
else
    bad "remove-client last-client: retry after the publish problem is fixed completes cleanly" "rc=$rc2 out=$out2"
fi

# --- 26. an install must not delete jobs the target runs today --------------
#
# REV-20260801-021 F1, and the reviewer's own reproduction shape. The overlap
# guard allows a target running DISJOINT jobs, which is correct for that guard
# in isolation -- two collectors on one host is a real deployment. It is not
# sufficient on its own, because gen-cron.sh --install REPLACES the target's
# single managed block and the proposal is rendered only from the config being
# installed. So the disjoint block is not merged; it is deleted. Silently,
# right after the overlap guard said the two workloads were unrelated.
#
#   root managed block:       jobs for tank/a
#   zfsbackup managed block:  disjoint jobs for tank/b
#   install as zfsbackup:     tank/b stops running, nothing says so
CL="$WORK/clobber"; mkdir -p "$CL/bin"
cat > "$CL/target.cron" <<'EOF'
0 8 * * * /root/scripts/check-pool-capacity.sh
# BEGIN zfs-backup-managed
7 * * * * /home/zfsbackup/zfs-snapshot-all/snapsend.sh -m "b_" "tank/b" 2>>/home/zfsbackup/cron.log
9 * * * * /home/zfsbackup/zfs-snapshot-all/delsnaps.sh "tank/b" "b" -H24 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
cat > "$CL/proposal.txt" <<'EOF'
# BEGIN zfs-backup-managed
7 * * * * /home/zfsbackup/zfs-snapshot-all/snapsend.sh -m "a_" "tank/a" 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
cat > "$CL/bin/crontab" <<EOF
#!/bin/bash
[ "\$1" = "-u" ] && { cat "$CL/target.cron"; exit 0; }
cat "$CL/target.cron"
exit 0
EOF
chmod +x "$CL/bin/crontab"
: > "$CL/new.conf"

out=$( PATH="$CL/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CL/proposal.txt'; }; assert_target_block_not_clobbered '$CL/new.conf'" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"would be DELETED"*) true ;; *) false ;; esac \
   && case "$out" in *"tank/b"*) true ;; *) false ;; esac; then
    ok "clobber: disjoint jobs already running in the target are not silently replaced"
else
    bad "clobber: disjoint jobs already running in the target are not silently replaced" "rc=$rc out=$out"
fi

# --- A RETENTION EDIT IS THE SAME JOB, NOT A DELETION ----------------------
#
# Measured on a live pair, pve9 -> pve10, 2026-09-03. An operator edits
# `retain` in the installed config and re-activates; the guard refuses, and
# tells them to "move the other workload out of this account first". There is
# no other workload. The job it names is the very one being edited.
#
# That blocks a workflow REV-20260811-107 explicitly APPROVED. Its finding F1
# is this operator, in these words: "Administrator edits only remote SOURCE
# retention in canonical CONFIG to 6H/2D because the production source is
# space-constrained", followed by an ordinary reactivation. REV-107 made the
# COMPOSITION preserve that edit -- proven live, the re-render did carry it --
# and its evidence was a unit suite, so nothing ever put the INSTALL guard on
# that path. Preserved and then refused at the door.
#
# It is also the architecture the tree states elsewhere: audit-source-retention
# calls the installed config "runtime truth". A guard that refuses to install
# what the config says is refusing to let the truth take effect.
#
# The exemption is deliberately the narrowest one that helps: the SAME line,
# byte for byte, except for the retention flags. Job name (which carries host,
# template and client label), script, ssh flags, -P reservations, dataset and
# pattern must all still match.
CLR="$WORK/clobber-retention"; mkdir -p "$CLR/bin"; : > "$CLR/new.conf"
cat > "$CLR/target-retention.cron" <<'EOF'
# BEGIN zfs-backup-managed
9 * * * * /home/zfsbackup/zfs-snapshot-all/delsnaps.sh -R -L c1 "acct@h:tank/b" "automated_daily" -D7 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
cat > "$CLR/proposal-retention.txt" <<'EOF'
# BEGIN zfs-backup-managed
9 * * * * /home/zfsbackup/zfs-snapshot-all/delsnaps.sh -R -L c1 "acct@h:tank/b" "automated_daily" -D3 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
cat > "$CLR/bin/crontab" <<EOF
#!/bin/bash
cat "$CLR/target-retention.cron"
exit 0
EOF
chmod +x "$CLR/bin/crontab"

out=$( PATH="$CLR/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CLR/proposal-retention.txt'; }; assert_target_block_not_clobbered '$CLR/new.conf'" 2>&1 ); rc=$?
if [ "$rc" -eq 0 ]; then
    ok "clobber: a hand-edited RETENTION is the same job, and the install is not refused"
else
    bad "clobber: a hand-edited RETENTION is the same job, and the install is not refused" "rc=$rc out=$out"
fi

# ...and it does not pass QUIETLY. Retention is how much history exists; the
# guard's whole promise is that nothing about a backup changes without being
# said out loud. Excused, then named -- both values, so the operator reading
# the confirmation sees 7 -> 3 and not just an absence of complaint.
if case "$out" in *"-D7"*) true ;; *) false ;; esac \
   && case "$out" in *"-D3"*) true ;; *) false ;; esac \
   && case "$out" in *[Rr]"etention"*) true ;; *) false ;; esac; then
    ok "clobber: the excused retention change is reported, naming the old and new value"
else
    bad "clobber: the excused retention change is reported, naming the old and new value" "out=$out"
fi

# NEGATIVE CONTROL, and the one that keeps the exemption honest: a line that
# genuinely DISAPPEARS is still a deletion. Same crontab, but the proposal
# drops the job instead of re-stating it with another retention. If this ever
# passes, the normalizer above has stopped comparing anything that matters.
cat > "$CLR/proposal-retention-gone.txt" <<'EOF'
# BEGIN zfs-backup-managed
9 * * * * /home/zfsbackup/zfs-snapshot-all/delsnaps.sh -R -L c1 "acct@h:tank/OTHER" "automated_daily" -D3 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
out=$( PATH="$CLR/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CLR/proposal-retention-gone.txt'; }; assert_target_block_not_clobbered '$CLR/new.conf'" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"would be DELETED"*) true ;; *) false ;; esac; then
    ok "clobber: a job on a DIFFERENT dataset is still a deletion, retention normalizer or not"
else
    bad "clobber: a job on a DIFFERENT dataset is still a deletion, retention normalizer or not" "rc=$rc out=$out"
fi

# A5 (SITE-C 2026-11-05): gen-cron spells out a basename two datasets share, so
# an installed "(pve0-data)" job comes back as "(pve0-hdd-data)". The same job
# under a new label is not a deletion -- and is said out loud.
CLL="$WORK/clobber-label"; mkdir -p "$CLL/bin"; : > "$CLL/new.conf"
cat > "$CLL/target.cron" <<'EOF'
# BEGIN zfs-backup-managed
44 * * * * /R/zfs-job.sh "pve1 hourly snapshot (pve0-data)" --log=/L --notify=/N -- /R/snapget.sh -s -m "automated_hourly_" -R -L pve0 "acct@h:hdd/data"
# END zfs-backup-managed
EOF
cat > "$CLL/proposal.txt" <<'EOF'
# BEGIN zfs-backup-managed
44 * * * * /R/zfs-job.sh "pve1 hourly snapshot (pve0-hdd-data)" --log=/L --notify=/N -- /R/snapget.sh -s -m "automated_hourly_" -R -L pve0 "acct@h:hdd/data"
# END zfs-backup-managed
EOF
cat > "$CLL/proposal-gone.txt" <<'EOF'
# BEGIN zfs-backup-managed
44 * * * * /R/zfs-job.sh "pve1 hourly snapshot (pve0-hdd-data)" --log=/L --notify=/N -- /R/snapget.sh -s -m "automated_hourly_" -R -L pve0 "acct@h:rpool/data"
# END zfs-backup-managed
EOF
printf '#!/bin/bash\ncat "%s"\nexit 0\n' "$CLL/target.cron" > "$CLL/bin/crontab"; chmod +x "$CLL/bin/crontab"
out=$( PATH="$CLL/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CLL/proposal.txt'; }; assert_target_block_not_clobbered '$CLL/new.conf'" 2>&1 ); rc=$?
if [ "$rc" -eq 0 ] && case "$out" in *"job label changed"*"(pve0-data)"*"(pve0-hdd-data)"*) true ;; *) false ;; esac; then
    ok "clobber: the same job under a new label is not a deletion, and the rename is reported (A5)"
else
    bad "clobber: the same job under a new label is not a deletion (A5)" "rc=$rc out=$out"
fi
out=$( PATH="$CLL/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CLL/proposal-gone.txt'; }; assert_target_block_not_clobbered '$CLL/new.conf'" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"would be DELETED"*) true ;; *) false ;; esac; then
    ok "clobber: a new label over a DIFFERENT dataset is still a deletion (A5 control)"
else
    bad "clobber: a new label over a DIFFERENT dataset is still a deletion (A5 control)" "rc=$rc out=$out"
fi

# THE NORMALIZER IS NARROW, and this is the claim its comment makes: a flag is
# only a retention flag when it is a whole argument. Two datasets whose NAMES
# contain the text -- tank/rack-D7 and tank/rack-D3 -- are different datasets,
# and a guard that confused them would excuse a real deletion.
out=$( bash -c "source '$ZFSBACKUP'; printf %s 'a \"tank/rack-D7\" -D7 b' | retention_normalized_identity" 2>&1 )
if [ "$out" = 'a "tank/rack-D7" -D<N> b' ]; then
    ok "clobber: the retention normalizer leaves a dataset NAME containing -D7 alone"
else
    bad "clobber: the retention normalizer leaves a dataset NAME containing -D7 alone" "out=$out"
fi



# Re-installing the SAME jobs is an idempotent retry, not a deletion, and must
# stay possible -- otherwise no config could ever be re-installed.
cp "$CL/target.cron" "$CL/same.cron"
cat > "$CL/proposal-same.txt" <<'EOF'
# BEGIN zfs-backup-managed
7 * * * * /home/zfsbackup/zfs-snapshot-all/snapsend.sh -m "b_" "tank/b" 2>>/home/zfsbackup/cron.log
9 * * * * /home/zfsbackup/zfs-snapshot-all/delsnaps.sh "tank/b" "b" -H24 2>>/home/zfsbackup/cron.log
0 7 * * * /home/zfsbackup/zfs-snapshot-all/snapsend.sh -m "c_" "tank/c" 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
out=$( PATH="$CL/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CL/proposal-same.txt'; }; assert_target_block_not_clobbered '$CL/new.conf'" 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && ok "clobber: a proposal that keeps every current job (and adds one) is allowed" \
                || bad "clobber: a proposal that keeps every current job (and adds one) is allowed" "rc=$rc out=$out"

# Unknown proposal means unknown deletions -- fail closed, same rule as the
# overlap guard.
out=$( PATH="$CL/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { return 1; }; assert_target_block_not_clobbered '$CL/new.conf'" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"could not be rendered"*) true ;; *) false ;; esac; then
    ok "clobber: an unrenderable proposal fails closed"
else
    bad "clobber: an unrenderable proposal fails closed" "rc=$rc out=$out"
fi

# A target with no managed block at all has nothing to lose.
printf '0 8 * * * /root/scripts/check-pool-capacity.sh\n' > "$CL/target.cron"
out=$( PATH="$CL/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CL/proposal.txt'; }; assert_target_block_not_clobbered '$CL/new.conf'" 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && ok "clobber: a target with no managed block passes" \
                || bad "clobber: a target with no managed block passes" "rc=$rc out=$out"

# REV-20260804-042 Gate G, found live: an endpoint switch (set-endpoint +
# activate-client) changes the literal host:port in a client's pull line's
# -A "acct@host:path" argument, which used to look exactly like "a foreign
# job disappearing" to this guard and FATAL-refused every real
# re-activation after a route change -- the documented relocation feature
# never actually worked.
#
# REV-20260804-043 (P1 correction): the first fix (2e02a7d) matched on
# HostKeyAlias alone, shared by every job belonging to one client -- a
# client with two datasets could lose one of them silently as long as the
# OTHER one still appeared under the new endpoint. Fixed to normalize ONLY
# the host between "acct@" and the following ":" and compare the rest of
# each line verbatim (endpoint_normalized_identity). The cases below match
# the reviewer's own acceptance criteria.
cat > "$CL/target.cron" <<'EOF'
0 8 * * * /root/scripts/check-pool-capacity.sh
# BEGIN zfs-backup-managed
1 * * * * /home/zfsbackup/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -O HostKeyAlias=zfs-client-labgateg -A "acct@192.168.28.151:tank/src" "tank/dst" 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF

# Criterion 1: a one-job endpoint change for the same relationship passes.
cat > "$CL/proposal-endpoint-switch.txt" <<'EOF'
# BEGIN zfs-backup-managed
1 * * * * /home/zfsbackup/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -O HostKeyAlias=zfs-client-labgateg -A "acct@10.99.99.2:tank/src" "tank/dst" 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
out=$( PATH="$CL/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CL/proposal-endpoint-switch.txt'; }; assert_target_block_not_clobbered '$CL/new.conf'" 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && ok "clobber: a one-job endpoint change for the same relationship passes" \
                || bad "clobber: a one-job endpoint change for the same relationship passes" "rc=$rc out=$out"

# Criterion 5: a different client's removed job continues to refuse.
cat > "$CL/proposal-other-client.txt" <<'EOF'
# BEGIN zfs-backup-managed
1 * * * * /home/zfsbackup/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -O HostKeyAlias=zfs-client-someoneelse -A "acct@10.1.2.3:tank/other" "tank/otherdst" 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
out=$( PATH="$CL/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CL/proposal-other-client.txt'; }; assert_target_block_not_clobbered '$CL/new.conf'" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"would be DELETED"*) true ;; *) false ;; esac \
   && case "$out" in *"zfs-client-labgateg"*) true ;; *) false ;; esac; then
    ok "clobber: a different client's removed job continues to refuse"
else
    bad "clobber: a different client's removed job continues to refuse" "rc=$rc out=$out"
fi

# THE SAME PROPERTY, IN THE SHAPE gen-cron.sh ACTUALLY EMITS TODAY.
#
# The cases above are written against `-A "acct@host:path"`. gen-cron.sh has
# not emitted that for a long time: `-A` is the AUTOTUNE flag now and the
# endpoint is a positional argument. Measured on a line taken verbatim from a
# live crontab, the old normalizer substituted NOTHING -- so the endpoint-switch
# exemption existed as code and was dead, and every switch after cron was
# installed was refused as if the relationship's own jobs were a foreign
# workload. The fixtures passed the whole time, because they were hand-written
# in a shape the product had stopped producing.
#
# Live on 2026-08-23 (issue #9, second path), isolated by a control:
#   activate --host=<same endpoint>    -> EXIT=0
#   activate --host=<other host:port>  -> EXIT=1, "2 job line(s) would be DELETED"
#
# Three things the old fixtures could not see: the positional endpoint, the
# port in its own -p flag, and delsnaps.sh's REMOTE source-prune line (the call
# site's comment claimed delsnaps.sh lines have no endpoint to switch, which
# stopped being true when managed source retention gained a remote form).
cat > "$CL/target-real.cron" <<'EOF'
0 8 * * * /root/scripts/check-pool-capacity.sh
# BEGIN zfs-backup-managed
1 * * * * /root/scripts/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -R -K /root/.ssh/pairing/k_ed25519 -k /root/.ssh/pairing/k_alias_known_hosts -O HostKeyAlias=zfs-client-pve2prod -p 22 -A -L pve2prod "zfsbackup-pve9@192.168.28.8:hdd/lab9src" "hdd/tgt" 2>"$e"
21 * * * * /root/scripts/zfs-snapshot-all/delsnaps.sh -G -R -K /root/.ssh/pairing/k_ed25519 -O HostKeyAlias=zfs-client-pve2prod -p 22 "zfsbackup-pve9@192.168.28.8:hdd/lab9src" "automated_" -H24 2>"$e"
# END zfs-backup-managed
EOF
cat > "$CL/bin/crontab" <<EOF
#!/bin/bash
[ "\$1" = "-u" ] && { cat "$CL/target-real.cron"; exit 0; }
cat "$CL/target-real.cron"
exit 0
EOF
chmod +x "$CL/bin/crontab"

# Both lines move to a different HOST and a different PORT -- the switch that
# was impossible.
cat > "$CL/proposal-real-switch.txt" <<'EOF'
# BEGIN zfs-backup-managed
1 * * * * /root/scripts/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -R -K /root/.ssh/pairing/k_ed25519 -k /root/.ssh/pairing/k_alias_known_hosts -O HostKeyAlias=zfs-client-pve2prod -p 2222 -A -L pve2prod "zfsbackup-pve9@pve2-prod:hdd/lab9src" "hdd/tgt" 2>"$e"
21 * * * * /root/scripts/zfs-snapshot-all/delsnaps.sh -G -R -K /root/.ssh/pairing/k_ed25519 -O HostKeyAlias=zfs-client-pve2prod -p 2222 "zfsbackup-pve9@pve2-prod:hdd/lab9src" "automated_" -H24 2>"$e"
# END zfs-backup-managed
EOF
out=$( PATH="$CL/bin:$PATH" LOCAL_USER="root" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CL/proposal-real-switch.txt'; }; assert_target_block_not_clobbered '$CL/new.conf'" 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && ok "clobber: an endpoint switch in TODAY'S line shape (host+port, snapget and remote prune) passes" \
                || bad "clobber: an endpoint switch in TODAY'S line shape (host+port, snapget and remote prune) passes" "rc=$rc out=$out"

# Fail-closed control in the same shape: the endpoint moves AND the remote
# prune job disappears. The surviving line must not excuse the missing one.
cat > "$CL/proposal-real-lost.txt" <<'EOF'
# BEGIN zfs-backup-managed
1 * * * * /root/scripts/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -R -K /root/.ssh/pairing/k_ed25519 -k /root/.ssh/pairing/k_alias_known_hosts -O HostKeyAlias=zfs-client-pve2prod -p 2222 -A -L pve2prod "zfsbackup-pve9@pve2-prod:hdd/lab9src" "hdd/tgt" 2>"$e"
# END zfs-backup-managed
EOF
out=$( PATH="$CL/bin:$PATH" LOCAL_USER="root" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CL/proposal-real-lost.txt'; }; assert_target_block_not_clobbered '$CL/new.conf'" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"would be DELETED"*) true ;; *) false ;; esac \
   && case "$out" in *delsnaps.sh*) true ;; *) false ;; esac; then
    ok "clobber: a job that really disappears is still refused, even while the endpoint moves"
else
    bad "clobber: a job that really disappears is still refused, even while the endpoint moves" "rc=$rc out=$out"
fi

# THE EXEMPTION MUST BE ALIVE, not merely present. This is what nothing checked:
# if the generated line shape drifts again so the normalizer stops matching, it
# goes quiet instead of failing, and every endpoint switch starts refusing.
# THE ONLY VERSION OF THIS TEST THAT CANNOT ROT: both sides are rendered by the
# REAL gen-cron.sh, from two configs that differ ONLY in the endpoint.
#
# Every previous attempt at this property -- including my own first one, hours
# earlier the same day -- fed the guard lines a human typed. That is how the
# exemption died unnoticed for months, and it is how the FIRST fix for it still
# failed live: the hand-written fixture carried "-p 22" on both sides, and
# gen-cron.sh emits no -p flag at all for port 22. So the real comparison was
# "-p <PORT>" against nothing, and the guard went on calling the relationship's
# own job a deletion.
#
# gen-cron.sh is a pure text tool (no root, no ZFS, no network), so rendering
# it here costs nothing and removes the human from the loop entirely.
EPC="$WORK/endpointcfg"; mkdir -p "$EPC"
ep_conf() {   # <outfile> <flags-tail>
    cat > "$1" <<CONF
[defaults]
	host_label = pve9

[template:t_hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	notify_word    = backup

[dataset:hdd/tgt/hdd/src]
	use_template = t_hourly
	src          = acct@$2:hdd/src
	flags        = -K /k -k /kh -O HostKeyAlias=zfs-client-x$3
	recursive    = flat
	pair_label   = x
	notify       = x-src
CONF
}
ep_conf "$EPC/lan.conf"  "192.168.28.8" ""
ep_conf "$EPC/prod.conf" "peer-prod"    " -p 2222"
ep_lan=$(  bash "$REPO/gen-cron.sh" -c "$EPC/lan.conf"  2>/dev/null | grep -E '^[0-9*]' )
ep_prod=$( bash "$REPO/gen-cron.sh" -c "$EPC/prod.conf" 2>/dev/null | grep -E '^[0-9*]' )
if [ -z "$ep_lan" ] || [ -z "$ep_prod" ]; then
    bad "clobber: gen-cron.sh renders both endpoint variants for the exemption test"         "lan=${ep_lan:-BRAK} prod=${ep_prod:-BRAK}"
else
    # The premise this test exists to defend, asserted rather than assumed:
    # the port-22 rendering carries NO -p flag, so the exemption has to cope
    # with a token that is present on one side and absent on the other.
    if printf '%s
' "$ep_lan" | grep -q -- ' -p '; then
        bad "clobber: gen-cron.sh omits -p for port 22 (premise of the exemption test)"             "lan line unexpectedly carries -p: $ep_lan"
    else
        ok "clobber: gen-cron.sh omits -p for port 22, so the exemption must handle an ABSENT flag"
    fi
    n_lan=$(  printf '%s
' "$ep_lan"  | bash -c "source '$ZFSBACKUP'; endpoint_normalized_identity" )
    n_prod=$( printf '%s
' "$ep_prod" | bash -c "source '$ZFSBACKUP'; endpoint_normalized_identity" )
    if [ "$n_lan" = "$n_prod" ]; then
        ok "clobber: two REAL gen-cron.sh renderings differing only in endpoint normalize identically"
    else
        bad "clobber: two REAL gen-cron.sh renderings differing only in endpoint normalize identically"             "lan : $n_lan" "prod: $n_prod"
    fi
    # And the exemption must still be ALIVE -- it has to actually rewrite the
    # emitted shape, not silently match nothing.
    if [ "$n_prod" != "$ep_prod" ]; then
        ok "clobber: endpoint_normalized_identity actually rewrites a line in the emitted shape"
    else
        bad "clobber: endpoint_normalized_identity actually rewrites a line in the emitted shape"             "nic nie podmienil -- wyjatek jest martwy" "in : $ep_prod"
    fi
fi


# REV-20260804-043's own counterexample: one client, two datasets, both
# sharing the same HostKeyAlias. The target currently runs both.
cat > "$CL/target-multi.cron" <<'EOF'
0 8 * * * /root/scripts/check-pool-capacity.sh
# BEGIN zfs-backup-managed
1 * * * * /home/zfsbackup/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -O HostKeyAlias=zfs-client-alpha -A "acct@old:tank/a" "tank/a" 2>>/home/zfsbackup/cron.log
2 * * * * /home/zfsbackup/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -O HostKeyAlias=zfs-client-alpha -A "acct@old:tank/b" "tank/b" 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
cat > "$CL/bin/crontab" <<EOF
#!/bin/bash
[ "\$1" = "-u" ] && { cat "$CL/target-multi.cron"; exit 0; }
cat "$CL/target-multi.cron"
exit 0
EOF
chmod +x "$CL/bin/crontab"

# Criterion 2: only tank/a survives under the new endpoint -- tank/b
# disappearing must still refuse, exactly the case the coarse alias match
# missed.
cat > "$CL/proposal-multi-partial.txt" <<'EOF'
# BEGIN zfs-backup-managed
1 * * * * /home/zfsbackup/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -O HostKeyAlias=zfs-client-alpha -A "acct@new:tank/a" "tank/a" 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
out=$( PATH="$CL/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CL/proposal-multi-partial.txt'; }; assert_target_block_not_clobbered '$CL/new.conf'" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"would be DELETED"*) true ;; *) false ;; esac \
   && case "$out" in *"tank/b"*) true ;; *) false ;; esac; then
    ok "clobber: same client, one of two datasets dropped under the new endpoint still refuses"
else
    bad "clobber: same client, one of two datasets dropped under the new endpoint still refuses" "rc=$rc out=$out"
fi

# Criterion 3: both jobs for the same client survive, only the endpoint
# changed on both -- passes.
cat > "$CL/proposal-multi-full.txt" <<'EOF'
# BEGIN zfs-backup-managed
1 * * * * /home/zfsbackup/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -O HostKeyAlias=zfs-client-alpha -A "acct@new:tank/a" "tank/a" 2>>/home/zfsbackup/cron.log
2 * * * * /home/zfsbackup/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -O HostKeyAlias=zfs-client-alpha -A "acct@new:tank/b" "tank/b" 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
out=$( PATH="$CL/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CL/proposal-multi-full.txt'; }; assert_target_block_not_clobbered '$CL/new.conf'" 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && ok "clobber: same client, both datasets survive an endpoint switch, passes" \
                || bad "clobber: same client, both datasets survive an endpoint switch, passes" "rc=$rc out=$out"

# Criterion 4: the SOURCE dataset path changing (not just the endpoint) for
# an otherwise identical job must not be silently classified as an
# endpoint-only update.
cat > "$CL/target-srcchange.cron" <<'EOF'
0 8 * * * /root/scripts/check-pool-capacity.sh
# BEGIN zfs-backup-managed
1 * * * * /home/zfsbackup/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -O HostKeyAlias=zfs-client-alpha -A "acct@old:tank/a" "tank/a" 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
cat > "$CL/bin/crontab" <<EOF
#!/bin/bash
[ "\$1" = "-u" ] && { cat "$CL/target-srcchange.cron"; exit 0; }
cat "$CL/target-srcchange.cron"
exit 0
EOF
chmod +x "$CL/bin/crontab"
cat > "$CL/proposal-srcchange.txt" <<'EOF'
# BEGIN zfs-backup-managed
1 * * * * /home/zfsbackup/zfs-snapshot-all/snapget.sh -m "automated_hourly_" -O HostKeyAlias=zfs-client-alpha -A "acct@new:tank/DIFFERENT" "tank/a" 2>>/home/zfsbackup/cron.log
# END zfs-backup-managed
EOF
out=$( PATH="$CL/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
       "source '$ZFSBACKUP'; gencron_as_target() { cat '$CL/proposal-srcchange.txt'; }; assert_target_block_not_clobbered '$CL/new.conf'" 2>&1 ); rc=$?
[ "$rc" -ne 0 ] && case "$out" in *"would be DELETED"*) true ;; *) false ;; esac \
    && ok "clobber: a source dataset change alongside the endpoint is not disguised as endpoint-only" \
    || bad "clobber: a source dataset change alongside the endpoint is not disguised as endpoint-only" "rc=$rc out=$out"

# --- 29. (retired 2026-09-03) ----------------------------------------------
# Pinned config_datasets(), the comma split of section headers for the
# delegation probe of migrate-to-account. That verb was retired 2026-08-19 and
# the function had no production caller since; it was kept as "the tested
# definition of the convention" a planner supposedly restated inline, but the
# planner named in that comment never existed in this repository, and the
# one list grammar lives in lib-scope.sh (dataset_list_split, pinned by
# test/scope section D, whitespace and empty items included). test/deadcode
# now refuses a product function nobody calls, so the copy is gone.
# --- 36. resolve_mode_datasets (REV-20260802-033 slice 6) -------------------
#
# Fetches a MODE-based client's committed scope file + T3 hash sidecar over
# ssh, verifies the hash, reads the scope (lib-scope.sh), and walks each root
# via a remote `zfs list -r`, filtering through scope_includes -- all fully
# stubbable by faking `ssh` itself, since every remote call this function
# makes goes through it.
MDS="$WORK/modedatasets"; mkdir -p "$MDS/bin"

# REV-20260804-037: found live -- the fetch used to key off $LOAD_LABEL
# (peer_label($PEER_HOST), how THIS side names its OWN local files about
# the relationship) instead of $COLLECTOR_LABEL (this collector's own
# hostname, the label the PEER actually named its committed scope file
# under -- deploy.sh's do_pair/do_join `my_label`). LOAD_LABEL and
# COLLECTOR_LABEL are deliberately given DIFFERENT values below and the
# stub is strict about which one appears in the fetch path -- a loose
# glob (matching any "cat ...scope*") would have passed against the
# reviewed bug too, which is exactly why the bug went uncaught here until
# a real second host disagreed about its own hostname.
mds_ssh_stub() {   # <scope-body> <zfslist-body>
    cat > "$MDS/bin/ssh" <<EOF
#!/bin/bash
cmd="\${@: -1}"
case "\$cmd" in
    *cat*mycollector.scope.sha256*) cat '$MDS/hash' ;;
    *cat*mycollector.scope*)        cat '$MDS/scope' ;;
    *cat*.scope*)
        echo "stub: fetch used the wrong label (expected mycollector.*, got: \$cmd)" >&2
        exit 1
        ;;
    *zfs\ list*)          cat '$MDS/zfslist' ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$MDS/bin/ssh"
}

mds_env='LOAD_LABEL=testlabel COLLECTOR_LABEL=mycollector LOAD_KEYFILE=/dev/null LOAD_PORT=22 LOAD_ALIAS=a LOAD_ALIAS_KH=/dev/null LOAD_ACCOUNT=zfsbackup LOAD_HOST=peer.example'

cat > "$MDS/scope" <<'EOF'
[dataset:tank/data]
	include_parent = no
	include_children = yes
EOF
sha256sum "$MDS/scope" | awk '{print $1}' > "$MDS/hash"
printf 'tank/data\ntank/data/child1\ntank/data/child2\n' > "$MDS/zfslist"
mds_ssh_stub

out=$( PATH="$MDS/bin:$PATH" bash -c "
    source '$ZFSBACKUP'
    $mds_env
    PEER_SAVED_MODE=backup PEER_SAVED_DATASETS=''
    resolve_mode_datasets
    echo \"RESULT=[\$PEER_SAVED_DATASETS]\"
" 2>&1 ); rc=$?
if [ "$rc" -eq 0 ] && case "$out" in *"RESULT=[tank/data/child1 tank/data/child2]"*) true ;; *) false ;; esac; then
    ok "resolve_mode_datasets: fetches, verifies the hash, and resolves the real leaf list"
else
    bad "resolve_mode_datasets: fetches, verifies the hash, and resolves the real leaf list" "rc=$rc out=$out"
fi


# A no-op for a legacy (--peer-datasets) client: PEER_SAVED_DATASETS is
# already non-empty, so no ssh call should even happen.
out=$( PATH="$MDS/bin:$PATH" bash -c "
    source '$ZFSBACKUP'
    $mds_env
    PEER_SAVED_MODE=backup PEER_SAVED_DATASETS='tank/already'
    resolve_mode_datasets
    echo \"RESULT=[\$PEER_SAVED_DATASETS]\"
" 2>&1 ); rc=$?
if [ "$rc" -eq 0 ] && case "$out" in *"RESULT=[tank/already]"*) true ;; *) false ;; esac; then
    ok "resolve_mode_datasets: a no-op when PEER_SAVED_DATASETS is already set"
else
    bad "resolve_mode_datasets: a no-op when PEER_SAVED_DATASETS is already set" "rc=$rc out=$out"
fi

# A no-op for a dataset-list client entirely (PEER_SAVED_MODE unset).
out=$( PATH="$MDS/bin:$PATH" bash -c "
    source '$ZFSBACKUP'
    $mds_env
    PEER_SAVED_DATASETS='tank/x'
    resolve_mode_datasets
    echo \"RESULT=[\$PEER_SAVED_DATASETS]\"
" 2>&1 ); rc=$?
if [ "$rc" -eq 0 ] && case "$out" in *"RESULT=[tank/x]"*) true ;; *) false ;; esac; then
    ok "resolve_mode_datasets: a no-op when PEER_SAVED_MODE is unset (legacy client)"
else
    bad "resolve_mode_datasets: a no-op when PEER_SAVED_MODE is unset (legacy client)" "rc=$rc out=$out"
fi

# T3: a scope file that does not match its own hash sidecar (edited since
# the last --commit-scope, or committed differently) must refuse, not
# silently generate jobs for a scope nobody actually granted from.
printf 'notthehash\n' > "$MDS/hash"
out=$( PATH="$MDS/bin:$PATH"; eval "$mds_env"; SCOPE_ROOTS='' SCOPE_ERR='' PEER_SAVED_MODE=backup PEER_SAVED_DATASETS='' resolve_mode_datasets 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"does not match the hash"*) true ;; *) false ;; esac; then
    ok "resolve_mode_datasets: refuses on a scope/hash mismatch (T3)"
else
    bad "resolve_mode_datasets: refuses on a scope/hash mismatch (T3)" "rc=$rc out=$out"
fi
sha256sum "$MDS/scope" | awk '{print $1}' > "$MDS/hash"   # restore for the next cases

# No hash sidecar at all: --draft-scope ran but --commit-scope never did.
mds_ssh_nohash() {
    cat > "$MDS/bin/ssh" <<EOF
#!/bin/bash
cmd="\${@: -1}"
case "\$cmd" in
    *cat*.scope.sha256*) exit 1 ;;
    *cat*.scope*)        cat '$MDS/scope' ;;
    *zfs\ list*)          cat '$MDS/zfslist' ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$MDS/bin/ssh"
}
mds_ssh_nohash
out=$( PATH="$MDS/bin:$PATH"; eval "$mds_env"; SCOPE_ROOTS='' SCOPE_ERR='' PEER_SAVED_MODE=backup PEER_SAVED_DATASETS='' resolve_mode_datasets 2>&1 ); rc=$?
# Wording changed 2026-08-17 (lab3 F1): the refusal now names whose move it is
# and gives the exact source-side command, instead of only asking a question.
if [ "$rc" -ne 0 ] && case "$out" in *"GRANTED nothing yet"*"--commit-scope"*) true ;; *) false ;; esac; then
    ok "resolve_mode_datasets: refuses when --commit-scope has not run yet on the peer"
else
    bad "resolve_mode_datasets: refuses when --commit-scope has not run yet on the peer" "rc=$rc out=$out"
fi
mds_ssh_stub   # restore for the next case

# Nothing fetchable from the peer. This block asserted the wrong thing twice
# over, and the way it did so is worth keeping.
#
# It used to be TWO cases: "no manifest -> the JOIN is missing" and "manifest
# present -> --draft-scope is missing", split by the presence of
# peers/<addr>.conf HERE. Both passed. Both were green while the code was
# wrong, because the sandbox could CREATE a state the real system never
# produces: the collector writes that file itself at --pair time, so on any
# real host it is always present, the "no manifest" branch was unreachable, and
# every actual failure got the --draft-scope advice -- the exact wrong advice
# the split had been added to stop giving.
#
# A test can be perfectly correct about a scenario that does not exist. These
# two were.
#
# Measured on site-a 2026-08-20: a pair whose SOURCE provably had no
# manifest and no zfsbackup-<label> account still produced "the pairing
# manifest is here, so the join completed".
#
# There is no local fact that proves a remote join completed -- the join runs
# over there, and nothing comes back until a scope can be read, which is the
# thing that just failed. So one case now, and it asserts that the refusal
# names both possibilities and claims neither.
mds_ssh_noscope() {
    cat > "$MDS/bin/ssh" <<EOF
#!/bin/bash
exit 1
EOF
    chmod +x "$MDS/bin/ssh"
}
mds_ssh_noscope
MDS_PEERS="$MDS/peers"; mkdir -p "$MDS_PEERS"

# With the manifest present -- the state EVERY real host is in -- the refusal
# must still offer the join as the first thing to check.
printf 'PEER_JOIN_ROLE="pull"
' > "$MDS_PEERS/peer.example.conf"
out=$( PATH="$MDS/bin:$PATH"; eval "$mds_env"; PEER_STATE_DIR="$MDS_PEERS" SCOPE_ROOTS='' SCOPE_ERR='' PEER_SAVED_MODE=backup PEER_SAVED_DATASETS='' resolve_mode_datasets 2>&1 ); rc=$?
if [ "$rc" -ne 0 ]    && case "$out" in *"did the JOIN complete"*) true ;; *) false ;; esac    && case "$out" in *"draft-scope"*) true ;; *) false ;; esac    && case "$out" in *"so the join completed"*) false ;; *) true ;; esac; then
    ok "resolve_mode_datasets: a failed fetch names BOTH causes and claims neither"
else
    bad "resolve_mode_datasets: a failed fetch names BOTH causes and claims neither" "rc=$rc out=$out"
fi
rm -f "$MDS_PEERS/peer.example.conf"

# --- 37. add-client --mode= validation (REV-20260802-033 slice 6) -----------
# Only the local (pre-network) refusal paths are testable here -- an ACCEPTED
# --mode= still goes on to call deploy.sh --pair for real, same reason the
# existing --bandwidth cases above only test rejection.
mode_rc() { ( cmd_add_client "modeclient" --lan=10.0.0.1 "$@" ) >/dev/null 2>&1; echo $?; }
[ "$(mode_rc --mode=bogus)" != 0 ] \
    && ok "add-client: --mode must be backup or sync" \
    || bad "add-client: --mode must be backup or sync" "accepted a bogus mode"
[ "$(mode_rc --mode=backup --datasets="tank/x")" != 0 ] \
    && ok "add-client: --mode and --datasets are refused together" \
    || bad "add-client: --mode and --datasets are refused together" "accepted both"
[ "$(mode_rc --mode=sync --target=tank/y)" != 0 ] \
    && ok "add-client: --mode=sync refuses an explicit --target" \
    || bad "add-client: --mode=sync refuses an explicit --target" "accepted both"
# Omitted mode/datasets is the normal backup path now; section 1b drives that
# accepted case through a stubbed deploy.sh and asserts --mode=backup exactly.

# --- 38. endpoint model (REV-20260802-033 slice 7 / F4) ---------------------
#
# Owner decisions 13-14: set-endpoint is conditional on the address actually
# changing, never a mandatory step after relocation. Two small, concrete
# defects matched that requirement's failure mode and were fixed here rather
# than a state-machine rewrite -- the seed/set-endpoint/verify-endpoint/
# activate-client machine already implemented 13-14 structurally (a routed-
# VPN relocation with an unchanged host:port never forces a set-endpoint call,
# since nothing but an explicit --lan=/--vpn= mutates the record).

# 38a. The post-seed hint used to read "then set-endpoint/verify-endpoint" as
# a fixed two-step sequence -- exactly the failure mode F4 names ("makes an
# administrator invent or repeat an address that did not change"). Pinned as
# a source grep because completing a real seed needs a live deploy.sh --pair
# (see file header) -- this only pins the wording, not the seed flow itself.
# REWRITTEN for issue #9, not loosened. The old assertion pinned the improved
# WORDING of a hint that recited the low-level sequence: it checked that
# set-endpoint was presented as conditional rather than mandatory. Issue #9
# removes that sequence from the ordinary path altogether, so a hint phrased
# "conditionally" is no longer the contract -- naming exactly ONE next command is.
# The property is therefore stated positively (the hint names `activate`) AND
# negatively (it recites none of the expert verbs), because a hint that added
# `activate` while still listing the others would satisfy either half alone.
seed_hint="$(sed -n "/client '\$name' seed complete/,/^}/p" "$ZFSBACKUP")"
if printf '%s' "$seed_hint" | grep -q 'activate \$name' \
   && ! printf '%s' "$seed_hint" | grep -qE 'set-endpoint|verify-endpoint|final-catchup|activate-client'; then
    ok "seed: the next-step hint names exactly one next command and recites no expert verbs"
else
    bad "seed: the next-step hint names exactly one next command and recites no expert verbs" "old wording still present or new wording missing"
fi

# 38b. verify-endpoint used to discard snapget.sh's stderr (2>/dev/null),
# which silently swallowed the one diagnostic that distinguishes a source-IP/
# firewall restriction from every other failure (lib-zfs-snap.sh's "CONNECTION-
# level failure" message, F4's "source-IP restrictions... clearly reported").
# Stubbing snapget.sh itself (not ssh) is enough: cmd_verify_endpoint's own
# redirect handling is what is under test, not the connection.
VE="$WORK/verifyendpoint"; mkdir -p "$VE/clients" "$VE/peerstate" "$VE/keys"

printf '10.5.5.5 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGZha2VmYWtlZmFrZWZha2VmYWtlZmFrZWZha2VmYWtl\n' \
    > "$VE/keys/10.5.5.5_known_hosts"

cat > "$VE/peerstate/10.5.5.5.conf" <<'EOF'
PEER_SAVED_ACCOUNT=zfsbackup
PEER_SAVED_TARGET=tank/backups
PEER_SAVED_DATASETS="tank/data/ds1"
EOF

cat > "$VE/clients/vetest.conf" <<'EOF'
CLIENT_NAME=vetest
PEER_HOST=10.5.5.5
STATE=seed_complete
ACTIVE_ENDPOINT=lan
ENDPOINT_LAN_HOST=10.5.5.5
ENDPOINT_LAN_PORT=22
EOF

VESTUB="$VE/snapget_fail.sh"
cat > "$VESTUB" <<'EOF'
#!/bin/bash
echo "2026-08-03 22:00:00 - Cannot reach zfsbackup@10.5.5.5 over ssh (exit 255) while listing the snapshots of 'tank/data/ds1' -- a CONNECTION-level failure (authentication, host key, network or DNS), NOT an empty dataset." >&2
exit 1
EOF
chmod +x "$VESTUB"

out=$( ( CLIENTS_DIR="$VE/clients" PEER_STATE_DIR="$VE/peerstate" PEER_KEY_DIR="$VE/keys" SNAPGET="$VESTUB"
         cmd_verify_endpoint vetest ) 2>&1 ); rc=$?
if [ "$rc" != 0 ] && case "$out" in *"CONNECTION-level failure"*) true ;; *) false ;; esac; then
    ok "verify-endpoint: a connectivity failure's stderr diagnostic reaches the operator (F4)"
else
    bad "verify-endpoint: a connectivity failure's stderr diagnostic reaches the operator (F4)" "rc=$rc out=$out"
fi

# 38c. U9: when the CURRENT endpoint does not answer, verify-endpoint tries
# each ENDPOINT_KNOWN candidate before giving up -- and promotes whichever one
# answers to ACTIVE_ENDPOINT, since it just proved itself. The stub picks its
# behaviour off which host it was called against, so both current and known
# addresses can be exercised in one client without touching real ssh.
printf '10.5.6.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGZha2VmYWtlZmFrZWZha2VmYWtlZmFrZWZha2VmYWtl\n' \
    > "$VE/keys/10.5.6.1_known_hosts"

cat > "$VE/peerstate/10.5.6.1.conf" <<'EOF'
PEER_SAVED_ACCOUNT=zfsbackup
PEER_SAVED_TARGET=tank/backups
PEER_SAVED_DATASETS="tank/data/ds1"
EOF

cat > "$VE/clients/vefallback.conf" <<'EOF'
CLIENT_NAME=vefallback
PEER_HOST=10.5.6.1
STATE=seed_complete
ACTIVE_ENDPOINT=10.5.6.6:22
ENDPOINT_KNOWN=10.5.6.7:22
EOF

VESTUB2="$VE/snapget_fallback.sh"
cat > "$VESTUB2" <<'EOF'
#!/bin/bash
for a in "$@"; do
    case "$a" in
        *10.5.6.6:*) echo "current endpoint unreachable" >&2; exit 255 ;;
        *10.5.6.7:*) echo "PLAN=INCREMENTAL base=x src=tank/data/ds1 tgt=tank/backups/lbl/tank/data/ds1"; exit 0 ;;
    esac
done
echo "unexpected args: $*" >&2
exit 1
EOF
chmod +x "$VESTUB2"

out=$( ( CLIENTS_DIR="$VE/clients" PEER_STATE_DIR="$VE/peerstate" PEER_KEY_DIR="$VE/keys" SNAPGET="$VESTUB2"
         cmd_verify_endpoint vefallback ) 2>&1 ); rc=$?
if [ "$rc" -eq 0 ] && case "$out" in *"promoting it to the active endpoint"*) true ;; *) false ;; esac; then
    ok "verify-endpoint: falls back to a known candidate when the current endpoint does not answer (U9)"
else
    bad "verify-endpoint: falls back to a known candidate when the current endpoint does not answer (U9)" "rc=$rc out=$out"
fi
promoted=$(grep '^ACTIVE_ENDPOINT=' "$VE/clients/vefallback.conf" 2>/dev/null | tail -1 || true)
if case "$promoted" in *"10.5.6.7:22"*) true ;; *) false ;; esac; then
    ok "verify-endpoint: the working candidate is promoted to ACTIVE_ENDPOINT"
else
    bad "verify-endpoint: the working candidate is promoted to ACTIVE_ENDPOINT" "$promoted"
fi
knownafter=$(grep '^ENDPOINT_KNOWN=' "$VE/clients/vefallback.conf" 2>/dev/null | tail -1 || true)
if case "$knownafter" in *"10.5.6.6:22"*) true ;; *) false ;; esac; then
    ok "verify-endpoint: the address that stopped answering becomes a known candidate in turn"
else
    bad "verify-endpoint: the address that stopped answering becomes a known candidate in turn" "$knownafter"
fi

# 38d. When NEITHER the current endpoint nor any known candidate answers,
# verify-endpoint refuses and names every address it tried.
cat > "$VE/clients/venone.conf" <<'EOF'
CLIENT_NAME=venone
PEER_HOST=10.5.6.1
STATE=seed_complete
ACTIVE_ENDPOINT=10.5.6.6:22
ENDPOINT_KNOWN=10.5.6.9:22
EOF
VESTUB3="$VE/snapget_none.sh"
cat > "$VESTUB3" <<'EOF'
#!/bin/bash
echo "nope" >&2
exit 255
EOF
chmod +x "$VESTUB3"
out=$( ( CLIENTS_DIR="$VE/clients" PEER_STATE_DIR="$VE/peerstate" PEER_KEY_DIR="$VE/keys" SNAPGET="$VESTUB3"
         cmd_verify_endpoint venone ) 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] \
   && case "$out" in *"10.5.6.6:22"*) true ;; *) false ;; esac \
   && case "$out" in *"10.5.6.9:22"*) true ;; *) false ;; esac \
   && case "$out" in *"set-endpoint"*) true ;; *) false ;; esac; then
    ok "verify-endpoint: refuses and names every tried address when none answer"
else
    bad "verify-endpoint: refuses and names every tried address when none answer" "rc=$rc out=$out"
fi

# --- 39. sync mode: path mapping + cluster-membership refusal (slice 8) -----
#
# REV-20260802-033 F3 "required sync mapping": sync reproduces the source's
# own path exactly, with no per-client namespace -- snapget_local_base/
# client_local_path are the one place that decision is made; emit_client_sections
# and every interactive command read it from there rather than re-deciding.

# 39a. snapget_local_base / client_local_path
out=$( ( PEER_SAVED_MODE=sync PEER_SAVED_TARGET=hdd/backups LOAD_LABEL=pve2
         echo "base=[$(snapget_local_base)]"
         echo "path=[$(client_local_path tank/data/ds1)]" ) )
if case "$out" in *"base=[]"*"path=[tank/data/ds1]"*) true ;; *) false ;; esac; then
    ok "sync: local base is empty, local path equals the source path exactly"
else
    bad "sync: local base is empty, local path equals the source path exactly" "$out"
fi
# LANDING_LABEL (owner 2026-10-21): the directory fixed on the record wins over the label of
# whatever address the record now pairs with; absent, the old label rule.
out=$( ( PEER_SAVED_MODE=backup PEER_SAVED_TARGET=hdd/backups LOAD_LABEL=10.98.0.2 LANDING_LABEL=192.168.28.98
         echo "path=[$(client_local_path hdd/data)]" ) )
if [ "$out" = "path=[hdd/backups/192.168.28.98/hdd/data]" ]; then
    ok "landing: LANDING_LABEL on the record decides the directory, not the label of the current pairing address"
else
    bad "landing: LANDING_LABEL decides the directory" "$out"
fi
out=$( ( PEER_SAVED_MODE=backup PEER_SAVED_TARGET=hdd/backups LOAD_LABEL=pve2
         echo "base=[$(snapget_local_base)]"
         echo "path=[$(client_local_path tank/data/ds1)]" ) )
if case "$out" in *"base=[hdd/backups/pve2]"*"path=[hdd/backups/pve2/tank/data/ds1]"*) true ;; *) false ;; esac; then
    ok "backup: local base and local path are unchanged (namespaced under target/label)"
else
    bad "backup: local base and local path are unchanged (namespaced under target/label)" "$out"
fi

# 39b. emit_client_sections in sync mode: one [dataset:] and one [prune:] per
# source dataset, header equal to the source path (no shared base to strip),
# recursive=no on each prune (no shared recursive parent exists to sweep --
# see the prune-scope-race comment in emit_client_sections itself).
EC1="$WORK/emit_sync.conf"
: > "$EC1"
out=$( ( PEER_SAVED_MODE=sync PEER_SAVED_TARGET="" LOAD_LABEL=pve9 \
         LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.9.9.9 LOAD_FLAGS="-K /dev/null" \
         PEER_SAVED_DATASETS="rpool/data/vm-100-disk-0 hdd/LXC/103" PROFILE_GFS=1
         ssh() { return 0; }
         load_ssh_opts() { LOAD_SSH_OPTS=(); }
         emit_client_sections "$EC1" synctest
         echo "managed=[${managed[*]}]"
         echo "prune_scope=[$prune_scope]" ) 2>&1 ); rc=$?
if [ "$rc" -eq 0 ] \
   && grep -qF '[dataset:rpool/data/vm-100-disk-0]' "$EC1" \
   && grep -qF '[dataset:hdd/LXC/103]' "$EC1" \
   && grep -qF '[prune:rpool/data/vm-100-disk-0]' "$EC1" \
   && grep -qF '[prune:hdd/LXC/103]' "$EC1" \
   && grep -qF 'recursive    = no' "$EC1" \
   && ! grep -qF 'recursive    = yes' "$EC1" \
   && case "$out" in *"managed=[rpool/data/vm-100-disk-0 hdd/LXC/103]"*) true ;; *) false ;; esac \
   && case "$out" in *"prune_scope=[rpool/data/vm-100-disk-0 hdd/LXC/103]"*) true ;; *) false ;; esac; then
    ok "emit_client_sections (sync): per-dataset [dataset:]/[prune:] at the bare source path, recursive=no"
else
    bad "emit_client_sections (sync): per-dataset [dataset:]/[prune:] at the bare source path, recursive=no" "rc=$rc out=$out file=$(cat "$EC1")"
fi

# 39c. is_previously_managed must treat a multi-entry MANAGED_PRUNE_SCOPE
# (one path per dataset, as sync now records) as a LIST, not one exact-match
# string -- a single-entry backup-mode value still has to keep working.
CF7="$WORK/jobs.syncprune.conf"
cat > "$CF7" <<'EOF'
[dataset:rpool/data/vm-100-disk-0]
	notify = a
[dataset:hdd/LXC/103]
	notify = b
EOF
out=$( MANAGED_DATASETS='' MANAGED_PRUNE_SCOPE='rpool/data/vm-100-disk-0 hdd/LXC/103' remove_managed_sections "$CF7" synctest rpool/data/vm-100-disk-0 hdd/LXC/103 2>&1 ); rc=$?
if [ "$rc" -eq 0 ] && ! grep -qF '[dataset:rpool/data/vm-100-disk-0]' "$CF7" && ! grep -qF '[dataset:hdd/LXC/103]' "$CF7"; then
    ok "is_previously_managed: a multi-entry MANAGED_PRUNE_SCOPE is read as a list (sync back-compat)"
else
    bad "is_previously_managed: a multi-entry MANAGED_PRUNE_SCOPE is read as a list (sync back-compat)" "rc=$rc out=$out file=$(cat "$CF7" 2>/dev/null)"
fi

# 39d. add-client --mode=sync refuses at enrolment when the peer looks like a
# member of the SAME PVE cluster (U8) -- checked via PVE_NODES_DIR, overridden
# here instead of the real /etc/pve/nodes so this needs no real cluster.
U8="$WORK/u8nodes"; mkdir -p "$U8/pve2"
out=$( ( PVE_NODES_DIR="$U8"; read_server_conf() { DEFAULT_TARGET=""; LOCAL_USER="zfsbackup"; }; cmd_add_client u8client --lan=pve2 --mode=sync ) 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"SAME PVE cluster"*) true ;; *) false ;; esac; then
    ok "add-client --mode=sync refuses a peer that looks like a same-cluster node (U8)"
else
    bad "add-client --mode=sync refuses a peer that looks like a same-cluster node (U8)" "rc=$rc out=$out"
fi
# A peer with no matching node directory is not refused BY THIS CHECK -- it
# still goes on to call deploy.sh --pair for real (same reason section 37
# only tests refusal paths), so success here just means U8 did not fire.
out=$( ( PVE_NODES_DIR="$U8"; cmd_add_client u8client2 --lan=notacluster.example --mode=sync ) 2>&1 ); rc=$?
if case "$out" in *"SAME PVE cluster"*) false ;; *) true ;; esac; then
    ok "add-client --mode=sync does not refuse a peer with no matching node directory"
else
    bad "add-client --mode=sync does not refuse a peer with no matching node directory" "rc=$rc out=$out"
fi

# --- 40. add-client --join-remotely pass-through (REV-20260802-033 slice 9) -
#
# This file does not reimplement deploy.sh's scp/ssh/ssh-t orchestration
# (do_pair does that -- see test/join/run.sh for the package-field half of
# it); the ONLY thing to pin here is that add-client forwards the flag
# through to deploy.sh --pair, and only when it was actually given. DEPLOY is
# overridden the same way SNAPGET already is in sections 38/39 -- a plain
# global reassigned in a subshell.
JR="$WORK/joinremote"; mkdir -p "$JR/clients"
JRDEPLOY="$JR/deploy_stub.sh"
cat > "$JRDEPLOY" <<EOF
#!/bin/bash
printf '%s\n' "\$@" > "$JR/args.out"
exit 0
EOF
chmod +x "$JRDEPLOY"

out=$( ( CLIENTS_DIR="$JR/clients" DEPLOY="$JRDEPLOY"
         read_server_conf() { DEFAULT_TARGET=""; LOCAL_USER="zfsbackup"; }
         cmd_add_client jrtest --lan=10.7.7.7 --datasets="tank/a" --target=tank/backups --join-remotely ) 2>&1 ); rc=$?
if [ "$rc" -eq 0 ] && grep -qF -- "--join-remotely" "$JR/args.out"; then
    ok "add-client --join-remotely: forwarded to deploy.sh --pair"
else
    bad "add-client --join-remotely: forwarded to deploy.sh --pair" "rc=$rc out=$out args=$(cat "$JR/args.out" 2>/dev/null)"
fi

out2=$( ( CLIENTS_DIR="$JR/clients" DEPLOY="$JRDEPLOY"
          read_server_conf() { DEFAULT_TARGET=""; LOCAL_USER="zfsbackup"; }
          cmd_add_client jrtest2 --lan=10.7.7.8 --datasets="tank/a" --target=tank/backups ) 2>&1 ); rc2=$?
if [ "$rc2" -eq 0 ] && ! grep -qF -- "--join-remotely" "$JR/args.out"; then
    ok "add-client without --join-remotely: deploy.sh --pair is not passed the flag"
else
    bad "add-client without --join-remotely: deploy.sh --pair is not passed the flag" "rc=$rc2 args=$(cat "$JR/args.out" 2>/dev/null)"
fi

# --- 41. role-naming corrections (REV-20260802-033 slice 10) --------------
#
# U9 confirmed in code that the machine relocated in these three messages
# is the collector (this host), never "the source" -- but two of the three
# still said "the source" for the OTHER party (the peer SSH connects to),
# right next to a correct "this collector" a few words earlier. That is
# the same failure mode in a subtler shape: a reader who just parsed
# "the collector relocates" then hits "the source" again has no textual
# signal it now means the far end, not the same machine renamed back.
# Pinned as source greps (like 38a) because exercising these end to end
# needs a live seed/final-catchup/verify-endpoint cycle -- see file header.

# Same rewrite, same reason: the VOCABULARY rule survives issue #9 even though the
# sentence carrying it did not. Pinning a whole sentence made the rule hostage to
# any rewording; pinning the words keeps the property that actually matters -- a
# reader who has just been told about "the collector" must not meet "the source"
# and have to guess which machine it means.
if printf '%s' "$seed_hint" | grep -q 'the peer' \
   && ! printf '%s' "$seed_hint" | grep -q 'the source'; then
    ok "seed hint: the far end is named 'the peer', not 'the source'"
else
    bad "seed hint: the far end is named 'the peer', not 'the source'" "old wording still present or new wording missing"
fi

if grep -q "If the peer is still reachable at the SAME host:port" "$ZFSBACKUP" \
   && ! grep -q "If the source is still reachable at the SAME host:port" "$ZFSBACKUP"; then
    ok "final-catchup hint: the far end is named 'the peer', not 'the source'"
else
    bad "final-catchup hint: the far end is named 'the peer', not 'the source'" "old wording still present or new wording missing"
fi

if grep -q "If the peer has a genuinely new address" "$ZFSBACKUP" \
   && ! grep -q "If the source has a genuinely new address" "$ZFSBACKUP"; then
    ok "verify-endpoint failure: the far end is named 'the peer', not 'the source'"
else
    bad "verify-endpoint failure: the far end is named 'the peer', not 'the source'" "old wording still present or new wording missing"
fi

# --- 41b. ensure_alias_known_hosts: the alias file's OWNER follows its PATH -
# (found live twice: 2026-08-01 and again 2026-08-06 during REV-045 slice 4).
# $user chose ~account/.ssh as the destination, so $user must own the result;
# keying the chown on $LOCAL_USER left root:root 0600 in the account's own
# ~/.ssh whenever the calling flow had not run read_server_conf -- and every
# account-side pull then failed host key verification with the correct pinned
# key sitting right there, unreadable.
AKH_HOME="$WORK/akh-home"; mkdir -p "$AKH_HOME/.ssh"
printf 'fakehost ssh-ed25519 AAAATESTKEY\n' > "$AKH_HOME/.ssh/pairing-fakepeer_known_hosts"
akh_out="$(
    LOCAL_USER=""
    getent() { [ "$2" = "fakeacct" ] && echo "fakeacct:x:1234:1234::$AKH_HOME:/bin/bash"; }
    chown() { echo "CHOWN $*" >> "$WORK/akh-chown.log"; }
    ensure_alias_known_hosts fakepeer fakeacct 22 zfs-client-fk
)"
if [ "$akh_out" = "$AKH_HOME/.ssh/pairing-fakepeer_alias_known_hosts" ] \
        && grep -q "^CHOWN fakeacct:fakeacct $AKH_HOME/.ssh/pairing-fakepeer_alias_known_hosts$" "$WORK/akh-chown.log" 2>/dev/null; then
    ok "ensure_alias_known_hosts chowns to the PATH's account even with LOCAL_USER unset"
else
    bad "ensure_alias_known_hosts chowns to the PATH's account even with LOCAL_USER unset" "out=$akh_out" "$(cat "$WORK/akh-chown.log" 2>/dev/null)"
fi
if grep -q "^zfs-client-fk ssh-ed25519 AAAATESTKEY$" "$AKH_HOME/.ssh/pairing-fakepeer_alias_known_hosts"; then
    ok "ensure_alias_known_hosts still rewrites the pinned key under the alias"
else
    bad "ensure_alias_known_hosts still rewrites the pinned key under the alias" "$(cat "$AKH_HOME/.ssh/pairing-fakepeer_alias_known_hosts" 2>/dev/null)"
fi

# --- 42. pause-client / resume-client (REV-20260804-045, logical pause) -----
# The ONLY mutation either verb is allowed is the marker under
# $RELATIONSHIPS_DIR. Both dirs overridden into $WORK; the root gate is
# satisfied by shadowing id(1) with a function inside each subshell -- the
# gate protects /var/lib in real life, not the logic under test here.
PAUSE_CLIENTS="$WORK/pause-clients"
PAUSE_REL="$WORK/pause-relationships"
mkdir -p "$PAUSE_CLIENTS"
printf 'CLIENT_NAME=alpha\nSTATE=active\nACTIVE_ENDPOINT=10.0.0.1:22\n' > "$PAUSE_CLIENTS/alpha.conf"
printf 'CLIENT_NAME=beta\nSTATE=active\nACTIVE_ENDPOINT=10.0.0.2:22\n'  > "$PAUSE_CLIENTS/beta.conf"

run_pause() {  # <verb> <args...> -- captured subshell with overridden state
    (
        id() { echo 0; }
        CLIENTS_DIR="$PAUSE_CLIENTS"
        RELATIONSHIPS_DIR="$PAUSE_REL"
        "cmd_$1" "${@:2}"
    ) >"$WORK/pause.out" 2>&1
}

# 1. pause creates exactly one marker, with a timestamp and the reason.
if run_pause pause_client alpha --reason="disk swap" \
        && [ -f "$PAUSE_REL/alpha/paused" ] \
        && grep -q '^PAUSED_AT="' "$PAUSE_REL/alpha/paused" \
        && grep -q '^PAUSED_REASON="disk swap"' "$PAUSE_REL/alpha/paused" \
        && [ "$(find "$PAUSE_REL" -type f | wc -l)" = "1" ]; then
    ok "pause-client creates exactly one marker with timestamp and reason"
else
    bad "pause-client creates exactly one marker with timestamp and reason" "$(cat "$WORK/pause.out")" "$(find "$PAUSE_REL" 2>/dev/null)"
fi

# ...and no leftover staging file survives next to it.
if ls "$PAUSE_REL/alpha/"*.new >/dev/null 2>&1; then
    bad "pause-client leaves no staging file behind" "$(ls "$PAUSE_REL/alpha/")"
else
    ok "pause-client leaves no staging file behind"
fi

# 2. repeated pause: no-op success, marker unchanged.
before="$(cat "$PAUSE_REL/alpha/paused")"
if run_pause pause_client alpha && grep -q "already paused" "$WORK/pause.out" \
        && [ "$(cat "$PAUSE_REL/alpha/paused")" = "$before" ]; then
    ok "repeated pause-client is a no-op success, marker byte-identical"
else
    bad "repeated pause-client is a no-op success, marker byte-identical" "$(cat "$WORK/pause.out")"
fi

# 6. isolation: alpha's pause does not touch beta, and beta's own state
# machinery sees it unpaused.
if ( RELATIONSHIPS_DIR="$PAUSE_REL"; client_paused beta ); then
    bad "one paused client does not affect a second client" "beta reads as paused"
else
    ok "one paused client does not affect a second client"
fi

# status (list) marks the paused one and only it.
stat_out="$( ( CLIENTS_DIR="$PAUSE_CLIENTS"; RELATIONSHIPS_DIR="$PAUSE_REL"; cmd_status ) 2>&1 )"
if echo "$stat_out" | grep 'alpha' | grep -q 'PAUSED_LOCAL' \
        && ! echo "$stat_out" | grep 'beta' | grep -q 'PAUSED_LOCAL'; then
    ok "status list shows PAUSED_LOCAL for alpha and not for beta"
else
    bad "status list shows PAUSED_LOCAL for alpha and not for beta" "$stat_out"
fi

# 5. invalid / path-traversal labels refuse without filesystem mutation.
snap_before="$(find "$PAUSE_REL" | sort)"
for evil in "../alpha" "a/b" "" "x;rm"; do
    if run_pause pause_client "$evil"; then
        bad "pause-client refuses label '$evil'" "accepted: $(cat "$WORK/pause.out")"
    else
        ok "pause-client refuses label '$evil'"
    fi
done
if [ "$(find "$PAUSE_REL" | sort)" = "$snap_before" ]; then
    ok "refused labels caused no filesystem mutation under the state dir"
else
    bad "refused labels caused no filesystem mutation under the state dir" "$(find "$PAUSE_REL")"
fi

# pause of a name with no client record refuses (typo cannot create orphan
# state a future client would inherit).
if run_pause pause_client ghost; then
    bad "pause-client refuses a name with no client record" "accepted: $(cat "$WORK/pause.out")"
else
    ok "pause-client refuses a name with no client record"
fi

# 3. resume removes exactly that marker (and its now-empty dir).
if run_pause resume_client alpha && [ ! -e "$PAUSE_REL/alpha/paused" ] \
        && [ ! -e "$PAUSE_REL/alpha" ]; then
    ok "resume-client removes exactly the marker and its empty dir"
else
    bad "resume-client removes exactly the marker and its empty dir" "$(cat "$WORK/pause.out")" "$(find "$PAUSE_REL" 2>/dev/null)"
fi

# 4. repeated resume: no-op success.
if run_pause resume_client alpha && grep -q "not paused" "$WORK/pause.out"; then
    ok "repeated resume-client is a no-op success"
else
    bad "repeated resume-client is a no-op success" "$(cat "$WORK/pause.out")"
fi

# resume works for a label whose client record is GONE (cleanup path).
mkdir -p "$PAUSE_REL/orphan"; printf 'PAUSED_AT="x"\n' > "$PAUSE_REL/orphan/paused"
if run_pause resume_client orphan && [ ! -e "$PAUSE_REL/orphan/paused" ]; then
    ok "resume-client clears a marker whose client record no longer exists"
else
    bad "resume-client clears a marker whose client record no longer exists" "$(cat "$WORK/pause.out")"
fi

# 9/10. source pins for the halves that need a live pairing to exercise:
# add-client reports-and-clears a stale marker; remove-client clears its own.
if grep -q "does not start paused" "$ZFSBACKUP" \
        && grep -q "secretly paused" "$ZFSBACKUP"; then
    ok "add-client carries the report-and-clear rule for a stale pause marker"
else
    bad "add-client carries the report-and-clear rule for a stale pause marker" "source pin missing"
fi
if grep -q "cleared this client's PAUSED_LOCAL marker" "$ZFSBACKUP"; then
    ok "remove-client carries its own pause-state cleanup"
else
    bad "remove-client carries its own pause-state cleanup" "source pin missing"
fi

# The documented limitation is part of the surface: help and pause output
# both say a label-less manual run is NOT blocked.
if run_pause pause_client beta && grep -q "not blocked" "$WORK/pause.out" \
        && usage 2>&1 | grep -q "NOT" && usage 2>&1 | grep -qi "orchestration switch"; then
    ok "limitation (label-less manual run not blocked) is stated by pause output and --help"
else
    bad "limitation (label-less manual run not blocked) is stated by pause output and --help" "$(cat "$WORK/pause.out")"
fi
# REV-053 F2: and it must point at the control that DOES have the property,
# now that one exists. A limitation notice naming no alternative aged into a
# command telling its operator that a shipped feature is unimplemented -- and
# the runbook quoted it verbatim.
if grep -q "disable-client beta" "$WORK/pause.out" \
        && ! grep -qi "unimplemented" "$WORK/pause.out"; then
    ok "pause output points at disable-client and no longer calls it unimplemented"
else
    bad "pause output points at disable-client and no longer calls it unimplemented" "$(cat "$WORK/pause.out")"
fi
run_pause resume_client beta || :

# --- 42b. test plan A8/A11: the two baseline properties hard disable builds on
# (docs/testing/pair-pause-test-plan.md). Both are about IDENTITY and
# DURABILITY of the pause state, which is exactly what a peer-side DISABLED
# marker will later have to match.

# A8: the state is durable across a restart. The property that decides this
# is WHERE it lives: /run and /tmp are cleared on boot, /var/lib is not. A
# marker under a volatile directory would "work" in every other test here
# and silently resume every paused relationship at the next reboot.
default_rel_dir=$(bash -c "source '$ZFSBACKUP' 2>/dev/null; printf '%s' \"\$RELATIONSHIPS_DIR\"")
case "$default_rel_dir" in
    /var/lib/*) ok "A8 pause state lives under /var/lib (survives reboot), not /run or /tmp" ;;
    *) bad "A8 pause state lives under /var/lib (survives reboot), not /run or /tmp" "got: $default_rel_dir" ;;
esac

# ...and it is read from disk by a FRESH process, holding no state of its own:
# pause written by one process is seen by another that shares nothing but the
# filesystem (a restart differs from this only in taking longer).
run_pause pause_client alpha --reason="A8 durability" >/dev/null
if bash -c "source '$ZFSBACKUP' 2>/dev/null; RELATIONSHIPS_DIR='$PAUSE_REL'; client_paused alpha"; then
    ok "A8 a fresh process reads the pause state from disk, holding nothing in memory"
else
    bad "A8 a fresh process reads the pause state from disk, holding nothing in memory" "a separate process did not see the marker"
fi

# A11: an endpoint switch preserves pause identity. The label is the CLIENT
# NAME, so a relationship that moves from LAN to VPN keeps the same -L and
# the same marker path -- the address changes in src=, nothing else. This is
# the ADR-0012 identity rule ("not hostname, IP, LAN/VPN endpoint") asserted
# on the generator that actually writes the cron lines.
EP1="$WORK/emit_ep_lan.conf"; : > "$EP1"
EP2="$WORK/emit_ep_vpn.conf"; : > "$EP2"
( PEER_SAVED_MODE="" PEER_SAVED_TARGET="hdd/backups" LOAD_LABEL=10.0.0.5 \
  LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.0.0.5 LOAD_FLAGS="-K /dev/null" \
  PEER_SAVED_DATASETS="rpool/data/vm-1" PROFILE_GFS=1
  emit_client_sections "$EP1" epclient ) >/dev/null 2>&1
( PEER_SAVED_MODE="" PEER_SAVED_TARGET="hdd/backups" LOAD_LABEL=10.0.0.5 \
  LOAD_ACCOUNT=zfsbackup LOAD_HOST=172.16.9.9 LOAD_FLAGS="-K /dev/null" \
  PEER_SAVED_DATASETS="rpool/data/vm-1" PROFILE_GFS=1
  emit_client_sections "$EP2" epclient ) >/dev/null 2>&1
lan_label=$(grep -c '^	pair_label   = epclient$' "$EP1")
vpn_label=$(grep -c '^	pair_label   = epclient$' "$EP2")
if [ "$lan_label" -ge 1 ] && [ "$lan_label" = "$vpn_label" ] \
        && grep -q 'src          = zfsbackup@10.0.0.5:' "$EP1" \
        && grep -q 'src          = zfsbackup@172.16.9.9:' "$EP2"; then
    ok "A11 an endpoint switch changes src= only -- pair_label (the pause identity) is unchanged"
else
    bad "A11 an endpoint switch changes src= only -- pair_label (the pause identity) is unchanged" "lan=$lan_label vpn=$vpn_label" "$(grep -E 'src|pair_label' "$EP1" "$EP2")"
fi

# ...and the marker path itself never mentions the endpoint, so no address
# change can strand or duplicate the state.
mp=$( RELATIONSHIPS_DIR="$PAUSE_REL"; pause_marker_path epclient )
case "$mp" in
    *10.0.0.5*|*172.16.9.9*) bad "A11 the marker path is keyed by relationship only, never by endpoint" "$mp" ;;
    "$PAUSE_REL/epclient/paused") ok "A11 the marker path is keyed by relationship only, never by endpoint" ;;
    *) bad "A11 the marker path is keyed by relationship only, never by endpoint" "unexpected: $mp" ;;
esac
run_pause resume_client alpha >/dev/null || :

# --- 43. disable-client / enable-client ordering (ADR-0012) ------------------
# The ADR fixes the ORDER, and the order is the safety property: disable
# pauses locally BEFORE the peer is touched (so no scheduled job can start in
# the window), enable clears the PEER first and verifies before the local
# pause lifts (so no job starts against a peer that still refuses). Every
# case below stubs the peer and asserts the sequence plus what survives a
# failure at each boundary.
DIS_CLIENTS="$WORK/dis-clients"; DIS_REL="$WORK/dis-rel"
mkdir -p "$DIS_CLIENTS"
printf 'CLIENT_NAME=dc\nSTATE=active\nPEER_HOST=10.0.0.9\nACTIVE_ENDPOINT=10.0.0.9:22\n' > "$DIS_CLIENTS/dc.conf"

# run_dis <verb> <disable_rc> <status_reply> -- captures the call sequence
run_dis() {
    local verb="$1" ctl_rc="$2" status_reply="$3"
    ( set +e
      id() { echo 0; }
      CLIENTS_DIR="$DIS_CLIENTS"; RELATIONSHIPS_DIR="$DIS_REL"
      load_client_and_connection() { . "$1"; LOAD_KEYFILE=/dev/null; LOAD_PORT=22
                                     LOAD_ALIAS=a; LOAD_ALIAS_KH=/dev/null
                                     LOAD_ACCOUNT=acct; LOAD_HOST=10.0.0.9; }
      pair_control() {
          echo "CALL $1" >> "$WORK/dis.seq"
          case "$1" in
              status) printf 'PAIR_STATE=%s\nPAIR_LABEL=dc\n' "$status_reply"; return 0 ;;
              *) return "$ctl_rc" ;;
          esac
      }
      "cmd_${verb}_client" dc
      echo "RC=$?" >> "$WORK/dis.seq" ) >"$WORK/dis.out" 2>&1
}

# 1. disable, happy path: local pause exists BEFORE the peer is asked, and
#    the peer's state is READ BACK rather than trusted from the write.
: > "$WORK/dis.seq"; rm -rf "$DIS_REL"
run_dis disable 0 DISABLED
seq_got=$(tr '\n' ' ' < "$WORK/dis.seq")
if [ -f "$DIS_REL/dc/paused" ] && [ "$seq_got" = "CALL disable CALL status RC=0 " ]; then
    ok "43 disable: local pause first, then the peer, then a read-back"
else
    bad "43 disable: local pause first, then the peer, then a read-back" "seq=[$seq_got] paused=$([ -f "$DIS_REL/dc/paused" ] && echo yes || echo NO)" "$(cat "$WORK/dis.out")"
fi

# 2. disable, peer unreachable: the local pause STAYS (the relationship is
#    stopped), the failure is named as partial, and the retry is spelled out.
: > "$WORK/dis.seq"; rm -rf "$DIS_REL"
run_dis disable 1 ACTIVE
# (no RC= line is expected on the failure paths: die exits the subshell
# before run_dis can record one, which is itself the contract -- a partial
# transition must be fatal to the command, not a warning it survives.)
if [ -f "$DIS_REL/dc/paused" ] && grep -q "PAUSED_LOCAL, peer NOT disabled" "$WORK/dis.out" \
        && grep -q "safe retry" "$WORK/dis.out"; then
    ok "43 disable: a peer failure leaves the local pause in place and says so"
else
    bad "43 disable: a peer failure leaves the local pause in place and says so" "$(cat "$WORK/dis.out")"
fi

# 3. disable, peer accepts but read-back disagrees: never reported as
#    disabled -- the operator must not act as though it is blocked.
: > "$WORK/dis.seq"; rm -rf "$DIS_REL"
run_dis disable 0 ACTIVE
if grep -q "TRANSITION_INCOMPLETE" "$WORK/dis.out" && ! grep -q "is DISABLED" "$WORK/dis.out"; then
    ok "43 disable: a read-back that disagrees is TRANSITION_INCOMPLETE, never success"
else
    bad "43 disable: a read-back that disagrees is TRANSITION_INCOMPLETE, never success" "$(cat "$WORK/dis.out")"
fi

# 4. enable, happy path: the PEER is cleared and verified BEFORE the local
#    pause lifts.
: > "$WORK/dis.seq"; rm -rf "$DIS_REL"; mkdir -p "$DIS_REL/dc"; printf 'PAUSED_AT="x"\n' > "$DIS_REL/dc/paused"
run_dis enable 0 ACTIVE
seq_got=$(tr '\n' ' ' < "$WORK/dis.seq")
if [ "$seq_got" = "CALL enable CALL status RC=0 " ] && [ ! -e "$DIS_REL/dc/paused" ]; then
    ok "43 enable: peer cleared and verified first, local pause lifted last"
else
    bad "43 enable: peer cleared and verified first, local pause lifted last" "seq=[$seq_got] paused=$([ -e "$DIS_REL/dc/paused" ] && echo STILL-THERE || echo gone)" "$(cat "$WORK/dis.out")"
fi

# 5. enable, peer refuses: the local pause must NOT lift -- otherwise a
#    scheduled job starts against a peer that still refuses, turning a
#    deliberate block into a nightly alert.
: > "$WORK/dis.seq"; rm -rf "$DIS_REL"; mkdir -p "$DIS_REL/dc"; printf 'PAUSED_AT="x"\n' > "$DIS_REL/dc/paused"
run_dis enable 1 DISABLED
if [ -f "$DIS_REL/dc/paused" ] && grep -q "STATE unchanged" "$WORK/dis.out"; then
    ok "43 enable: a peer failure leaves the local pause in place"
else
    bad "43 enable: a peer failure leaves the local pause in place" "$(cat "$WORK/dis.out")"
fi

# 6. enable, peer accepts but still reports DISABLED: same rule, and the
#    local pause stays.
: > "$WORK/dis.seq"; rm -rf "$DIS_REL"; mkdir -p "$DIS_REL/dc"; printf 'PAUSED_AT="x"\n' > "$DIS_REL/dc/paused"
run_dis enable 0 DISABLED
if [ -f "$DIS_REL/dc/paused" ] && grep -q "TRANSITION_INCOMPLETE" "$WORK/dis.out"; then
    ok "43 enable: a read-back still showing DISABLED keeps the local pause"
else
    bad "43 enable: a read-back still showing DISABLED keeps the local pause" "$(cat "$WORK/dis.out")"
fi

# 7b. A deliberate refusal is not a dead endpoint. verify-endpoint's probe is
# a data-plane command, so a DISABLED relationship refuses it at the peer --
# and blaming the address sends the operator hunting a network fault that
# does not exist. Source pin: the discrimination and the remedy must both be
# there (the live campaign hit exactly this, 2026-08-06).
if grep -q "is DISABLED at the peer, so its endpoints cannot be verified" "$ZFSBACKUP" \
        && grep -q "This is not an address problem" "$ZFSBACKUP" \
        && grep -q "Enable it first" "$ZFSBACKUP"; then
    ok "43 verify-endpoint tells a disabled relationship apart from an unreachable address"
else
    bad "43 verify-endpoint tells a disabled relationship apart from an unreachable address" "the PAIR_DISABLED discrimination is missing"
fi

# 7a. Every ssh in zfs-backup.sh must be bounded on BOTH failure modes a dead
# peer produces: ConnectTimeout for one that never answers the SYN (measured:
# ~130s to a black-holed address, and the reason a single leaked fixture ssh
# turned this very suite's leg into 34 minutes), and ServerAlive* for one that
# goes silent AFTER connecting. Counted per option, so a NEW ssh added without
# either trips it. Fails on the pre-fix tree (9 BatchMode vs 1 ConnectTimeout).
_bm=$(grep -c 'o BatchMode=yes' "$ZFSBACKUP")
_ct=$(grep -c 'o ConnectTimeout=' "$ZFSBACKUP")
_sa=$(grep -c 'o ServerAliveInterval=' "$ZFSBACKUP")
if [ "$_bm" -gt 0 ] && [ "$_bm" -eq "$_ct" ] && [ "$_bm" -eq "$_sa" ]; then
    ok "every BatchMode ssh in zfs-backup.sh carries ConnectTimeout + ServerAlive ($_bm groups)"
else
    bad "every BatchMode ssh in zfs-backup.sh carries ConnectTimeout + ServerAlive" \
        "BatchMode=$_bm ConnectTimeout=$_ct ServerAlive=$_sa -- an unbounded ssh hangs on a dead peer"
fi

# 7. An unreachable peer is never read as "active": peer_pair_state must fail
#    rather than default to a comfortable answer.
out=$( ( pair_control() { return 255; }; peer_pair_state; echo "rc=$?; state=[${PEER_PAIR_STATE:-}]" ) 2>&1 )
if case "$out" in *"rc=1; state=[]"*) true;; *) false;; esac; then
    ok "43 an unreachable peer yields no state at all, never ACTIVE"
else
    bad "43 an unreachable peer yields no state at all, never ACTIVE" "$out"
fi

# --- 44. FIELD SURVIVAL: the profile fragment is composed, not translated ----
#
# REV-20260809-082 F1. The runtime used to lift three named keys out of the
# rendered fragment and write them by hand, so any other valid profile field
# validated at the boundary and was then silently dropped. The built-in profile
# carries only use_template, which is why nothing failed.
#
# This is also the case that caught a much worse thing while it was being
# written: with profile_emit UNDEFINED -- client sections losing their entire
# policy reference -- the suite still reported 295/295. Nothing here asserted
# that a generated [dataset:] carries a use_template line at all. So this block
# pins the field, not just the extra one.

# A profile is ONE file since 2026-08-25, so a fixture that wants a variant of
# the built-in copies profile.conf and appends into the right section instead of
# editing one of three files. `mkprof_add <dir> <section> <lines...>` appends the
# lines directly after that section header, which is where an operator would put
# them and where the splitter expects them.

FS="$WORK/fieldsurvival"; mkdir -p "$FS/p/prof"
mkprof_copy "$FS/p/prof"
# A second VALID dataset field the built-in profile does not carry.
#
# THIS USED TO BE `recursive`, on the grounds that REV-20260808-076 said
# "recursion remains profile-owned" and the forbidden list did not carry it. It
# is `media` since 2026-08-31, and the swap is the point rather than a
# workaround: that sentence was written when the design had NO relation-level
# recursion, and the owner revision it describes had just removed one. Today
# `--recursive=flat|atomic` is back on the relationship, recorded in the client
# record, and written into the section by emit_client_sections -- so a profile
# setting it made the section carry the field TWICE and gen-cron refused the
# whole config. The reason THIS fixture never saw that is worth keeping: it
# enrols a NON-recursive relationship, so the caller writes no recursive line
# and the collision has nothing to collide with.
#
# `media` is now the only other field a [dataset] fragment may carry: everything
# else is identity, link, scope, topology, or has a [template:] layer and
# belongs there. That is a narrow surface, and it is the honest one -- the
# fragment's job is to point at templates, not to carry policy.
mkprof_add "$FS/p/prof" '[dataset]' '\tmedia = removable'

EC_FS="$FS/out.conf"; : > "$EC_FS"
out=$( ( PROFILE_ROOT="$FS/p" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
         PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" LOAD_LABEL=pveX \
         LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.1.1.1 LOAD_FLAGS="-K /dev/null" \
         PEER_SAVED_DATASETS="rpool/data" PROFILE_GFS=1
         emit_client_sections "$EC_FS" fstest ) 2>&1 ); rc=$?

# The field that was always there. Asserted because it was NOT: see the header.
if [ "$rc" -eq 0 ] && grep -q 'use_template *= *profile__prof__standard_hourly' "$EC_FS"; then
    ok "field survival: the emitted [dataset:] carries the profile's use_template at all"
else
    bad "field survival: the emitted [dataset:] carries the profile's use_template at all" "rc=$rc out=$out file=$(cat "$EC_FS")"
fi

# The field the old extractor dropped.
if grep -q '^	media = removable$' "$EC_FS"; then
    ok "field survival: a valid profile-owned field the extractor did not know survives"
else
    bad "field survival: a valid profile-owned field the extractor did not know survives" "$(cat "$EC_FS")"
fi

# Prune policy comes from the fragment too, not from literals in the runtime.
if grep -q 'gfs *= *yes' "$EC_FS" && grep -q 'gfs_pattern *= *automated_' "$EC_FS"; then
    ok "field survival: the [prune:] policy fields come from the profile fragment"
else
    bad "field survival: the [prune:] policy fields come from the profile fragment" "$(cat "$EC_FS")"
fi

# ...and the relationship still owns what is its: the RECURSIVE target ladder is
# written by the caller, and the profile boundary refuses it, so there is exactly
# one `recursive = yes`. (REV-20260811-102 step 3 also emits one NON-recursive
# `recursive = no` per remote source dataset -- one here for rpool/data -- which is
# a separate scope and does not double the target ladder.)
# Since 2026-09-08 the target ladder is scoped to the LANDING PATH of each
# dataset, not to TARGET/<peer>: a flat root lands as one entry with nothing
# under it, so its ladder is `recursive = no` like the remote source prune --
# two `no`, zero `yes`. A recursive `yes` on a flat landing would be the
# leaf-under-a-recursive-parent race delsnaps already had fixed.
if [ "$(grep -c 'recursive    = yes' "$EC_FS")" = 0 ] \
        && [ "$(grep -c 'recursive    = no' "$EC_FS")" = 2 ]; then
    ok "field survival: prune recursion is written once, by the relationship"
else
    bad "field survival: prune recursion is written once, by the relationship" "$(grep -n recursive "$EC_FS")"
fi

# REV-20260809-082 V1. The assertions above prove the field reaches the emitted
# TEXT. They do not prove the resulting candidate is a config the real consumer
# accepts -- and "it appears in the file" is exactly the kind of appearance this
# project keeps mistaking for the property.
#
# So the same discriminating profile is composed into a COMPLETE candidate --
# [defaults], its own rendered templates, and the emitted stanzas -- and run
# through the real gen-cron.sh. No new framework: same profile, same output,
# one more boundary.
FS_CAND="$FS/candidate.conf"
( . "$REPO/lib-profile.sh"
  _t=$(mktemp); _d=$(mktemp); _p=$(mktemp); _e=$(mktemp); _L=$(mktemp)
  bash "$REPO/gen-cron.sh" --dump-tier-letters > "$_L"
  profile_split_one_file "$FS/p/prof.conf" "$_t" "$_d" "$_p" "$_e"
  profile_render_templates "$_t" prof "$FS/tpl.conf" "" "$_L" ) || true
{
    # No [defaults] dst: this client PULLS -- the emitted section carries src --
    # and gen-cron refuses a section that resolves both.
    printf '[defaults]
	host_label = fstest

'
    cat "$FS/tpl.conf"
    printf '\n'
    cat "$EC_FS"
} > "$FS_CAND"
gen_rc=0
gen_out="$(bash "$REPO/gen-cron.sh" -c "$FS_CAND" 2>&1)" || gen_rc=$?
if [ "$gen_rc" -eq 0 ]; then
    ok "field survival: the complete candidate is accepted by the REAL gen-cron.sh"
else
    bad "field survival: the complete candidate is accepted by the REAL gen-cron.sh" "rc=$gen_rc $(printf '%s' "$gen_out" | tail -3)"
fi

# And the extra field must have MEANT something, not merely parsed. `media =
# removable` brackets the generated line with the media gate -- import the pool
# before the write, export it after -- so its absence is visible in the rendered
# output rather than only in the config text.
if printf '%s
' "$gen_out" | grep -q 'zfs-media-gate.sh attach' \
   && printf '%s
' "$gen_out" | grep -q 'zfs-media-gate.sh detach'; then
    ok "field survival: the profile's media=removable reaches the rendered cron line"
else
    bad "field survival: the profile's media=removable reaches the rendered cron line" "$(printf '%s' "$gen_out" | grep -E 'snap(send|get)' | head -2)"
fi


# --- 45. coverage overlap: one fail-closed preflight (REV-20260809-083) ------
#
# Exact-path collisions were already refused by relationship ownership. Overlap
# that is NOT an exact match was not: A owning rpool/data and B later taking
# rpool/data/vm-101 produce different section headers, so no marker check fires,
# and both then send and prune the same snapshots under different policy.
#
# The guard reads other clients' records, so these cases substitute CLIENTS_DIR.
# Without that substitution the guard silently does nothing here -- /etc/... does
# not exist on this machine -- which is why the reachability case below exists at
# all: a suite that cannot reach the guard would pass whether it worked or not.
OV="$WORK/overlap"; mkdir -p "$OV/clients"
cat > "$OV/clients/peerA.conf" <<'EOF'
CLIENT_NAME=peerA
STATE=active
MANAGED_DATASETS="tank/backups/peerA/rpool/data"
MANAGED_PRUNE_SCOPE="tank/backups/peerA"
EOF

ov_emit() {   # <client name> <datasets> -> rc, output on stdout
    # NOT one `local` statement: bash expands every word BEFORE performing any
    # of the assignments, so `wf="$OV/$nm.conf"` would see nm unset.
    local nm="$1" dss="$2"
    local wf="$OV/$nm.conf"
    : > "$wf"
    ( CLIENTS_DIR="$OV/clients" PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" \
      LOAD_LABEL="$nm" LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.2.2.2 LOAD_FLAGS="-K /dev/null" \
      PEER_SAVED_DATASETS="$dss" PROFILE_GFS=1
      emit_client_sections "$wf" "$nm" ) 2>&1
}

# 1. parent already owned, child requested.
#
# MEASURED WHILE WRITING THIS, and it corrects the review's example: in BACKUP
# mode each relationship lands under its own label directory
# (tank/backups/<label>/...), so two backup clients cannot collide by taking a
# parent and a child of the same source -- their target paths differ at the
# label. The hazard is real in SYNC mode, where client_local_path returns the
# BARE source path with no label to separate them. So this case is written in
# sync mode, which is where the failure actually lives.
cat > "$OV/clients/syncA.conf" <<'EOF'
CLIENT_NAME=syncA
STATE=active
MANAGED_DATASETS="rpool/data"
MANAGED_PRUNE_SCOPE="rpool/data"
EOF
outB="$OV/syncB.conf"; : > "$outB"
out=$( ( CLIENTS_DIR="$OV/clients" PEER_SAVED_MODE=sync PEER_SAVED_TARGET=""          LOAD_LABEL=syncB LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.3.3.3 LOAD_FLAGS="-K /dev/null"          PEER_SAVED_DATASETS="rpool/data/vm-101" PROFILE_GFS=1
         ssh() { return 0; }; load_ssh_opts() { LOAD_SSH_OPTS=(); }
         emit_client_sections "$outB" syncB ) 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *syncA*) true ;; *) false ;; esac; then
    ok "overlap (sync): a child of an owned path is refused, naming the other relationship"
else
    bad "overlap (sync): a child of an owned path is refused, naming the other relationship" "rc=$rc out=$out"
fi
rm -f "$OV/clients/syncA.conf"

# 2. child already owned, parent requested -- the other direction
cat > "$OV/clients/peerC.conf" <<'EOF'
CLIENT_NAME=peerC
STATE=active
MANAGED_DATASETS="tank/backups/peerC/rpool/data/vm-9"
MANAGED_PRUNE_SCOPE=""
EOF
out=$(ov_emit peerC2 "rpool/data"); rc=$?
# peerC2's own path is tank/backups/peerC2/rpool/data, which does NOT contain
# peerC's -- so build the colliding case explicitly instead of pretending.
cat > "$OV/clients/peerD.conf" <<'EOF'
CLIENT_NAME=peerD
STATE=active
MANAGED_DATASETS="tank/backups/peerE/rpool/data/vm-9"
MANAGED_PRUNE_SCOPE=""
EOF
out=$(ov_emit peerE "rpool/data"); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *peerD*) true ;; *) false ;; esac; then
    ok "overlap: a parent of an owned path is refused too (both directions)"
else
    bad "overlap: a parent of an owned path is refused too (both directions)" "rc=$rc out=$out"
fi

# 3. disjoint is still allowed -- the guard must not refuse ordinary additive work
rm -f "$OV/clients/peerD.conf" "$OV/clients/peerC.conf"
out=$(ov_emit peerF "rpool/lxc"); rc=$?
if [ "$rc" -eq 0 ]; then
    ok "overlap: a disjoint source is still appendable"
else
    bad "overlap: a disjoint source is still appendable" "rc=$rc out=$out"
fi

# 4. exact-path collision still refuses.
#
# I first wrote "it always did; kept as regression" and the negative control
# disproved it: this case FAILS against the pre-guard build. The old marker
# mechanism protects sections ALREADY PRESENT in the config being edited, and
# this fixture starts from an empty working config -- so what refuses here is
# the new preflight, reading another relationship's record. Both mechanisms are
# wanted; they cover different moments.
out=$(ov_emit peerG "rpool/data"); rc=$?
cat > "$OV/clients/peerH.conf" <<'EOF'
CLIENT_NAME=peerH
STATE=active
MANAGED_DATASETS="tank/backups/peerI/rpool/data"
MANAGED_PRUNE_SCOPE=""
EOF
out=$(ov_emit peerI "rpool/data"); rc=$?
if [ "$rc" -ne 0 ]; then
    ok "overlap: an exact-path collision is still refused"
else
    bad "overlap: an exact-path collision is still refused" "rc=$rc out=$out"
fi

# 5. the refusal happens BEFORE any mutation: the working config stays empty.
if [ ! -s "$OV/peerI.conf" ]; then
    ok "overlap: the refusal leaves the working config untouched"
else
    bad "overlap: the refusal leaves the working config untouched" "$(cat "$OV/peerI.conf")"
fi

# 6. a removed relationship owns nothing -- otherwise a torn-down pair would
#    block its own replacement forever.
cat > "$OV/clients/peerJ.conf" <<'EOF'
CLIENT_NAME=peerJ
STATE=removed
MANAGED_DATASETS="tank/backups/peerK/rpool/zzz"
MANAGED_PRUNE_SCOPE=""
EOF
out=$(ov_emit peerK "rpool/zzz"); rc=$?
if [ "$rc" -eq 0 ]; then
    ok "overlap: a removed relationship no longer reserves its coverage"
else
    bad "overlap: a removed relationship no longer reserves its coverage" "rc=$rc out=$out"
fi


# --- 46. coverage overlap: an unreadable/unparseable record refuses, it does
#         not silently vanish (REV-20260809-084) ----------------------------
#
# coverage_conflicts() used to do `. "$f" 2>/dev/null || exit 0` per record: a
# damaged record read as "no conflict" and assert_no_coverage_overlap's own
# fail-closed diagnostic ("could not check ... refusing rather than guessing")
# was therefore unreachable for exactly the failure it names. A record that
# cannot be read is not proof it is irrelevant -- it might own the requested
# path, so the guard must refuse rather than guess.
cat > "$OV/clients/peerL.conf" <<'EOF'
CLIENT_NAME=peerL
STATE=active
MANAGED_DATASETS="rpool/unrelated
EOF
# ^ deliberately unterminated quote: `.` fails to parse this file. The naming
# of an "unrelated" path is the point -- the guard cannot know that, because it
# cannot read the record at all, so it must refuse regardless of what the
# broken record would have said if it had parsed.
out=$(ov_emit peerM "rpool/disjoint-from-everything"); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *peerL*) true ;; *) false ;; esac; then
    ok "overlap: an unparseable existing record refuses rather than being skipped"
else
    bad "overlap: an unparseable existing record refuses rather than being skipped" "rc=$rc out=$out"
fi
if [ ! -s "$OV/peerM.conf" ]; then
    ok "overlap: the unparseable-record refusal also leaves the working config untouched"
else
    bad "overlap: the unparseable-record refusal also leaves the working config untouched" "$(cat "$OV/peerM.conf")"
fi

# A record with STATE=active but no CLIENT_NAME at all parses cleanly yet
# names no relationship -- it could own anything, so it must refuse too, not
# just records that fail to source.
rm -f "$OV/clients/peerL.conf"
cat > "$OV/clients/peerN.conf" <<'EOF'
STATE=active
MANAGED_DATASETS="rpool/also-unrelated"
EOF
out=$(ov_emit peerO "rpool/disjoint-again"); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *peerN*) true ;; *) false ;; esac; then
    ok "overlap: a nameless record refuses rather than being skipped"
else
    bad "overlap: a nameless record refuses rather than being skipped" "rc=$rc out=$out"
fi
rm -f "$OV/clients/peerN.conf"

# --- 47. seed-time overlap guard: refuse BEFORE the real transfer, not just
#         at activate-client time (REV-20260809-085) -------------------------
#
# coverage_conflicts()/assert_no_coverage_overlap() only ran inside
# emit_client_sections(), reached at activate-client time. But the backup-mode
# namespace is peer_label(PEER_HOST) (LOAD_LABEL in load_client_and_
# connection), NOT the client's own name -- so two DIFFERENTLY NAMED clients
# pairing with the SAME peer land in the SAME namespace, and cmd_seed() could
# perform a REAL, non-dry-run snapget.sh receive into another relationship's
# coverage before that guard ever ran. This section drives the real cmd_seed()
# with a recording SNAPGET stub: a refused case must show ZERO invocations of
# it, proving no real transfer was attempted, not merely that it "would have
# failed anyway".
SD="$WORK/seedoverlap"; mkdir -p "$SD/clients" "$SD/peerstate" "$SD/keys"
printf '10.9.9.9 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGZha2VmYWtlZmFrZWZha2VmYWtlZmFrZWZha2VmYWtl\n' \
    > "$SD/keys/10.9.9.9_known_hosts"

SD_RECORDER="$SD/recorder.log"
SD_SNAPGET="$SD/snapget_recorder.sh"
cat > "$SD_SNAPGET" <<EOF
#!/bin/bash
echo "\$@" >> "$SD_RECORDER"
exit 0
EOF
chmod +x "$SD_SNAPGET"

# alpha: already-active relationship owning rpool/data under peer 10.9.9.9's
# namespace -- the coverage a second, differently-named relationship must not
# be allowed to write into.
cat > "$SD/clients/alpha.conf" <<'EOF'
CLIENT_NAME=alpha
PEER_HOST=10.9.9.9
STATE=active
MANAGED_DATASETS="tank/backups/10.9.9.9/rpool/data"
MANAGED_PRUNE_SCOPE="tank/backups/10.9.9.9"
EOF

sd_seed() {   # <candidate client name> <peer datasets string> -> rc, output on stdout
    local nm="$1" dss="$2"
    cat > "$SD/clients/$nm.conf" <<EOF2
CLIENT_NAME=$nm
PEER_HOST=10.9.9.9
STATE=pending_enroll
ACTIVE_ENDPOINT=lan
ENDPOINT_LAN_HOST=10.9.9.9
ENDPOINT_LAN_PORT=22
EOF2
    # PEER_SAVED_MODE is set purely so cmd_seed's own peer_mode check skips
    # its deploy.sh --draft-config refresh (the dataset list below is already
    # final) -- resolve_mode_datasets() itself is a no-op whenever
    # PEER_SAVED_DATASETS is already non-empty, mode or not.
    cat > "$SD/peerstate/10.9.9.9.conf" <<EOF2
PEER_SAVED_ACCOUNT=zfsbackup
PEER_SAVED_TARGET=tank/backups
PEER_SAVED_MODE=backup
PEER_SAVED_DATASETS="$dss"
EOF2
    ( ssh() { return 0; }; load_ssh_opts() { LOAD_SSH_OPTS=(); }
      CLIENTS_DIR="$SD/clients" PEER_STATE_DIR="$SD/peerstate" PEER_KEY_DIR="$SD/keys" SNAPGET="$SD_SNAPGET" \
      cmd_seed "$nm" --yes ) 2>&1
}

# 1. parent already owned (rpool/data), child requested (rpool/data/vm-101).
rm -f "$SD_RECORDER"
out=$(sd_seed beta "rpool/data/vm-101"); rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$SD_RECORDER" ] && case "$out" in *alpha*) true ;; *) false ;; esac; then
    ok "seed overlap: child of an owned path refuses before any real transfer"
else
    bad "seed overlap: child of an owned path refuses before any real transfer" "rc=$rc out=$out recorder=$(cat "$SD_RECORDER" 2>/dev/null)"
fi

st=$(record_get "$SD/clients/beta.conf" STATE)
if [ "$st" = "pending_enroll" ]; then
    ok "seed overlap: a refused seed leaves the record in pending_enroll, not 'seeding' (pve10 2026-09-23: F3 then offered 'seed' forever)"
else
    bad "seed overlap: a refused seed leaves the record in pending_enroll, not 'seeding' (pve10 2026-09-23: F3 then offered 'seed' forever)" "STATE=$st $(cat "$SD/clients/beta.conf")"
fi

# 2. child already owned would be the mirror case; exercised instead as
#    parent-requested here (rpool, parent of alpha's rpool/data) -- both
#    directions of path_overlaps() are already pinned locally in section 45,
#    this section's job is proving the SEED-TIME wiring, not re-deriving the
#    directionality.
rm -f "$SD_RECORDER"
out=$(sd_seed gamma "rpool"); rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$SD_RECORDER" ] && case "$out" in *alpha*) true ;; *) false ;; esac; then
    ok "seed overlap: parent of an owned path refuses before any real transfer"
else
    bad "seed overlap: parent of an owned path refuses before any real transfer" "rc=$rc out=$out recorder=$(cat "$SD_RECORDER" 2>/dev/null)"
fi

# 3. exact-path overlap under a different client name.
rm -f "$SD_RECORDER"
out=$(sd_seed delta "rpool/data"); rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$SD_RECORDER" ] && case "$out" in *alpha*) true ;; *) false ;; esac; then
    ok "seed overlap: exact-path collision refuses before any real transfer"
else
    bad "seed overlap: exact-path collision refuses before any real transfer" "rc=$rc out=$out recorder=$(cat "$SD_RECORDER" 2>/dev/null)"
fi

# 4. disjoint coverage still reaches the real transfer path -- the guard must
#    not become a second reason ordinary seeds stop working.
#
# MEASURED WHILE WRITING THIS: a same-peer, same-target candidate is NOT a
# valid disjoint case here. A GFS client's real MANAGED_PRUNE_SCOPE is the
# WHOLE `target/label` subtree (line ~1170, `prune_scope="$PEER_SAVED_TARGET/
# $LOAD_LABEL"`, recursive) -- and coverage_conflicts() checks a candidate's
# requested paths against both MANAGED_DATASETS and MANAGED_PRUNE_SCOPE of
# every other active relationship. So once alpha exists, EVERY dataset under
# the SAME peer+target is covered by alpha's own prune scope, by design --
# that is one relationship per peer+target namespace under GFS, not a defect
# this section should paper over. A genuine disjoint case needs a DIFFERENT
# peer, landing in a different `target/label` subtree entirely.
printf '10.9.9.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGZha2VmYWtlZmFrZWZha2VmYWtlZmFrZWZha2VmYWtl\n' \
    > "$SD/keys/10.9.9.10_known_hosts"
sd_seed_other_peer() {   # <candidate client name> <peer datasets string>
    local nm="$1" dss="$2"
    cat > "$SD/clients/$nm.conf" <<EOF2
CLIENT_NAME=$nm
PEER_HOST=10.9.9.10
STATE=pending_enroll
ACTIVE_ENDPOINT=lan
ENDPOINT_LAN_HOST=10.9.9.10
ENDPOINT_LAN_PORT=22
EOF2
    cat > "$SD/peerstate/10.9.9.10.conf" <<EOF2
PEER_SAVED_ACCOUNT=zfsbackup
PEER_SAVED_TARGET=tank/backups
PEER_SAVED_MODE=backup
PEER_SAVED_DATASETS="$dss"
EOF2
    ( ssh() { return 0; }; load_ssh_opts() { LOAD_SSH_OPTS=(); }
      CLIENTS_DIR="$SD/clients" PEER_STATE_DIR="$SD/peerstate" PEER_KEY_DIR="$SD/keys" SNAPGET="$SD_SNAPGET" \
      cmd_seed "$nm" --yes ) 2>&1
}
rm -f "$SD_RECORDER"
out=$(sd_seed_other_peer epsilon "rpool/other"); rc=$?
if [ "$rc" -eq 0 ] && [ -s "$SD_RECORDER" ] && case "$(cat "$SD_RECORDER")" in *rpool/other*) true ;; *) false ;; esac; then
    ok "seed overlap: a disjoint dataset (different peer) still reaches the real transfer"
else
    bad "seed overlap: a disjoint dataset (different peer) still reaches the real transfer" "rc=$rc out=$out recorder=$(cat "$SD_RECORDER" 2>/dev/null)"
fi

# 5. --own-snapshots (2026-10-24): the source ALREADY carries an automated_* family.
#    Undeclared, the seed takes it for a chain and goes PASSIVE (-e, creates nothing);
#    a record that declares OWN_SNAPSHOTS=1 says it is leftovers, so the seed stamps its
#    own base -- no probe, no -e. Same fixture, only the record line differs.
sd_seed_family() {   # <client name> <peer ip> <extra record line or ""> -> output; family present on the source
    local nm="$1" ip="$2" extra="$3"
    printf '%s ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGZha2VmYWtlZmFrZWZha2VmYWtlZmFrZWZha2VmYWtl\n' "$ip" > "$SD/keys/${ip}_known_hosts"
    cat > "$SD/clients/$nm.conf" <<EOF2
CLIENT_NAME=$nm
PEER_HOST=$ip
STATE=pending_enroll
ACTIVE_ENDPOINT=lan
ENDPOINT_LAN_HOST=$ip
ENDPOINT_LAN_PORT=22
${extra}
EOF2
    cat > "$SD/peerstate/$ip.conf" <<EOF2
PEER_SAVED_ACCOUNT=zfsbackup
PEER_SAVED_TARGET=tank/backups
PEER_SAVED_MODE=backup
PEER_SAVED_DATASETS="rpool/fam"
EOF2
    ( ssh() { printf 'rpool/fam@automated_hourly_x\t100\n'; }; load_ssh_opts() { LOAD_SSH_OPTS=(); }
      CLIENTS_DIR="$SD/clients" PEER_STATE_DIR="$SD/peerstate" PEER_KEY_DIR="$SD/keys" SNAPGET="$SD_SNAPGET" \
      cmd_seed "$nm" --yes ) 2>&1
}
rm -f "$SD_RECORDER"
out_plain=$(sd_seed_family famplain 10.9.9.11 "")
rm -f "$SD_RECORDER"
out_own=$(sd_seed_family famown 10.9.9.12 "OWN_SNAPSHOTS=1")
if printf '%s\n' "$out_plain" | grep -q 'PASSIVE seed' \
   && ! printf '%s\n' "$out_own" | grep -q 'PASSIVE seed' \
   && printf '%s\n' "$out_own" | grep -q 'OWN snapshots declared'; then
    ok "seed own-snapshots: the same family on the source -- undeclared = PASSIVE seed (control); OWN_SNAPSHOTS=1 = 'OWN snapshots declared', no PASSIVE seed"
else
    bad "seed own-snapshots: OWN_SNAPSHOTS=1 must not seed passively" "plain: $(printf '%s\n' "$out_plain" | tail -4)" "own: $(printf '%s\n' "$out_own" | tail -4)"
fi

# --- 47a. client_recursive_args(): the recursion flag and every recorded
#          exclusion travel together, filled from the record fields directly
#          (no word splitting, no globbing of a regex like ^tank/vms/vm[0-9]$)
#          -- 2026-09-23, see the function's own header. -----------------
out=$( (
    is_recursive_root() { [ "$1" = tank/vms ]; }
    EXCLUDE_CHILD_1='^tank/vms/vm[0-9]$'
    EXCLUDE_CHILD_2='^tank/vms/a b$'
    client_recursive_args tank/vms
    printf '%s\n' "${REC_ARGS[@]}"
) )
expected=$'-R\n-X\n^tank/vms/vm[0-9]$\n-X\n^tank/vms/a b$'
if [ "$out" = "$expected" ]; then
    ok "exclude-child: client_recursive_args carries -R with every -X regex intact (no splitting, no globbing)"
else
    bad "exclude-child: client_recursive_args carries -R with every -X regex intact (no splitting, no globbing)" "out=$out"
fi

out=$( (
    is_recursive_root() { [ "$1" = tank/vms ]; }
    client_recursive_args tank/other
    printf '%s\n' "${#REC_ARGS[@]}"
) )
if [ "$out" = "0" ]; then
    ok "exclude-child: a non-recursive dataset gets no -R and no -X"
else
    bad "exclude-child: a non-recursive dataset gets no -R and no -X" "count=$out"
fi

# Test from zero 2 (2026-11-05, D6): the SECTION flags. A hand-narrowed root (hdd/data with
# photos excluded) is enumerated into per-dataset sections with recursive=no/flat-less, and
# client_exclude_flags still wrote -X into them -- the engines refuse -X without -R, so the
# wizard's first copy of hdd/data, docs and mail failed. With a dataset the helper is gated
# on is_recursive_root; without one (legacy callers) it is unchanged.
out=$( (
    is_recursive_root() { [ "$1" = tank/vms ]; }
    EXCLUDE_CHILD_1='^tank/vms/vm3$'
    printf '[%s][%s][%s]' "$(client_exclude_flags tank/vms)" "$(client_exclude_flags tank/vms/vm1)" "$(client_exclude_flags)"
) )
xflag_lines=$(grep -c 'flags        = $LOAD_FLAGS$(client_exclude_flags "$ds")' "$ZFSBACKUP")
if [ "$out" = '[ -X ^tank/vms/vm3$][][ -X ^tank/vms/vm3$]' ] && [ "$xflag_lines" -eq 2 ] \
        && grep -qF '_pick="$(client_exclude_flags "$ds")"' "$ZFSBACKUP"; then
    ok "exclude-child (D6): -X only on a section that rides -R; a hand-narrowed member gets none; both section writers and the re-activation refresh pass the dataset"
else
    bad "exclude-child (D6): -X gated on recursion" "out=$out" "section writers passing \$ds: $xflag_lines/2"
fi

# --- 47b. probe_snapget_endpoint() passes those same exclusions to the real
#          engine invocation -- REV-20260923, measured live on pve11 <- pve9b:
#          without this, an excluded child was probed anyway and reported
#          FULL-FOREVER, stopping activation of a relationship that uses
#          --exclude-child. -----------------------------------------------
EP="$WORK/excludeprobe"; mkdir -p "$EP"
EP_LOG="$EP/recorder.log"
EP_SNAPGET="$EP/snapget_recorder.sh"
cat > "$EP_SNAPGET" <<EOF
#!/bin/bash
printf '%s\n' "\$@" >> "$EP_LOG"
args=("\$@")
n=\${#args[@]}
endpoint="\${args[\$((n-2))]}"
ds="\${endpoint#*:}"
echo "PLAN=INCREMENTAL base=x src=\$ds"
exit 0
EOF
chmod +x "$EP_SNAPGET"

rm -f "$EP_LOG"
( ensure_alias_known_hosts() { echo /dev/null; }
  is_recursive_root() { [ "$1" = tank/vms ]; }
  snapget_local_base() { echo tank/backups; }
  probe_source_has_no_snapshots() { return 1; }
  SNAPGET="$EP_SNAPGET"
  LOAD_LABEL=x LOAD_ALIAS=a LOAD_KEYFILE=/dev/null LOAD_ACCOUNT=acc
  PEER_SAVED_DATASETS=tank/vms
  EXCLUDE_CHILD_1='^tank/vms/vm3$'
  probe_snapget_endpoint 10.0.0.1 22 ) >/dev/null 2>&1
if awk 'BEGIN{a="";b="";c="";found=0} {a=b;b=c;c=$0; if(a=="-R" && b=="-X" && c=="^tank/vms/vm3$") found=1} END{exit !found}' "$EP_LOG" 2>/dev/null; then
    ok "exclude-child: verify-endpoint's probe passes -X with -R (pve11 2026-09-23: an excluded child stopped activation as FULL-FOREVER)"
else
    bad "exclude-child: verify-endpoint's probe passes -X with -R (pve11 2026-09-23: an excluded child stopped activation as FULL-FOREVER)" "log=$(cat "$EP_LOG" 2>/dev/null)"
fi


# --- 48. read_server_conf() clobbers a client's own recorded CRON_CONFIG,
#         found live during the REV-082/083/085 campaign -------------------
#
# read_server_conf() unconditionally does CRON_CONFIG="" and only refills it
# by sourcing $SERVER_CONF -- on a host with no server.conf (setup-server
# never run with an explicit --config, exactly site-a pve1's shape),
# that reset is never undone. Both cmd_remove_client and cmd_activate_client
# source the client's OWN record first (which carries CRON_CONFIG from the
# client's own prior activation) and call read_server_conf AFTER -- so the
# recorded value was silently replaced with an empty string every time,
# regardless of what the client actually has installed.
#
# The EXISTING remove-client test (section 23) never caught this: its fixture
# gives server.conf and the client record the SAME CRON_CONFIG value, so
# clobbering it with an identical value is invisible. This section uses a
# server.conf that does not exist at all, and a client CRON_CONFIG that
# differs from any recomputed default -- the shape that actually broke live.
RSC="$WORK/readserverconf"; mkdir -p "$RSC/bin" "$RSC/clients"
cat > "$RSC/bin/crontab" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$RSC/calls"
echo "# BEGIN zfs-backup-managed"
echo "# Source: $RSC/jobs.recorded.conf -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead"
echo "1 * * * * x"
echo "# END zfs-backup-managed"
exit 0
EOF
chmod +x "$RSC/bin/crontab"
: > "$RSC/jobs.recorded.conf"
printf 'STATE=active\nMANAGED_DATASETS="tank/a"\nCRON_CONFIG=%s/jobs.recorded.conf\n' "$RSC" > "$RSC/clients/rc1.conf"

# No SERVER_CONF at all -- points at a path that does not exist, matching a
# host that never ran setup-server with an explicit --config.
out=$( PATH="$RSC/bin:$PATH" bash -c "
    source '$ZFSBACKUP'
    SERVER_CONF='$RSC/no-such-server.conf'; CLIENTS_DIR='$RSC/clients'
    cmd_remove_client rc1" 2>&1 ); rc=$?
if case "$out" in *"no managed dataset list on file"*) false ;; *) true ;; esac; then
    ok "remove-client: with no server.conf, the client's own recorded CRON_CONFIG survives read_server_conf"
else
    bad "remove-client: with no server.conf, the client's own recorded CRON_CONFIG survives read_server_conf" "rc=$rc out=$out"
fi
# The recorded file must be the one actually consulted -- proven by the
# crontab stub being asked at all (any 'no managed dataset' skip means
# remove-client never got far enough to call crontab -l in the first place).
if [ -s "$RSC/calls" ]; then
    ok "remove-client: cron cleanup actually engaged the recorded CRON_CONFIG, not a skipped no-op"
else
    bad "remove-client: cron cleanup actually engaged the recorded CRON_CONFIG, not a skipped no-op" "no crontab calls recorded; out=$out"
fi

# Same defect, same fix shape, in cmd_activate_client's RE-activation path:
# a client already STATE=active has its OWN CRON_CONFIG on record from its
# FIRST activation. Re-activating (e.g. after set-endpoint) must keep writing
# to that SAME file, not silently recompute a fresh default and orphan the
# actually-installed one. Driven far enough to name the file it is about to
# validate -- it need not succeed end to end (that needs a real peer/dry-run,
# covered live) to prove WHICH path it chose.
AC="$WORK/activateclient"; mkdir -p "$AC/clients" "$AC/peerstate" "$AC/keys" "$AC/recorded-dir"
printf '10.7.7.7 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGZha2VmYWtlZmFrZWZha2VmYWtlZmFrZWZha2VmYWtl\n' \
    > "$AC/keys/10.7.7.7_known_hosts"
cat > "$AC/peerstate/10.7.7.7.conf" <<EOF
PEER_SAVED_ACCOUNT=zfsbackup
PEER_SAVED_TARGET=tank/backups
PEER_SAVED_MODE=backup
PEER_SAVED_DATASETS="rpool/data"
EOF
cat > "$AC/clients/reactivate.conf" <<EOF
CLIENT_NAME=reactivate
PEER_HOST=10.7.7.7
STATE=active
ACTIVE_ENDPOINT=lan
ENDPOINT_LAN_HOST=10.7.7.7
ENDPOINT_LAN_PORT=22
MANAGED_DATASETS=tank/backups/10.7.7.7/rpool/data
CRON_CONFIG=$AC/recorded-dir/jobs.recorded.conf
EOF
: > "$AC/recorded-dir/jobs.recorded.conf"
out=$( CLIENTS_DIR="$AC/clients" PEER_STATE_DIR="$AC/peerstate" PEER_KEY_DIR="$AC/keys" \
       SERVER_CONF="$AC/no-such-server.conf" SNAPGET=/bin/false \
       cmd_activate_client reactivate --yes 2>&1 ); rc=$?
if case "$out" in *"$AC/recorded-dir/jobs.recorded.conf"*) true ;; *) false ;; esac; then
    ok "activate-client: re-activation keeps writing to the recorded CRON_CONFIG, not a recomputed default"
else
    bad "activate-client: re-activation keeps writing to the recorded CRON_CONFIG, not a recomputed default" "rc=$rc out=$out"
fi
# And it must not have silently fallen back to the SCRIPT_DIR default path.
if case "$out" in *"$SCRIPT_DIR/jobs."*".conf"*) false ;; *) true ;; esac; then
    ok "activate-client: re-activation does not target the SCRIPT_DIR default path instead"
else
    bad "activate-client: re-activation does not target the SCRIPT_DIR default path instead" "out=$out"
fi

# --- 49. PHASE 3 / REV-20260809-089: reactivation preserves installed policy --
#
# emit_client_sections() used to remove-and-regenerate EVERY section on EVERY
# call, from whatever the active profile renders at that moment. Correct exactly
# once, at CREATE. On every later re-activation it silently discarded operator
# customization and re-derived installed policy from a profile that may have
# changed since -- breaking the one-way handoff
# (PROFILE -> generate once -> CONFIG v4 -> runtime truth), the same boundary
# REV-20260809-088 F1 drew one level up in ensure_cron_config.
#
# The nine steps below are the reviewer's required discriminating proof.
P9="$WORK/phase3"; mkdir -p "$P9/prof"
mkprof_copy "$P9/prof"

# THE SOURCE MUST ANSWER, and until 2026-08-22 these cases relied on it not
# answering. LOAD_HOST is an unroutable test address and ssh was never stubbed,
# so sync mode's passive/active decision ran through a probe that could not
# reach anything -- and passed because "unreachable" silently read as "no family
# here". That is exactly the fail-open the tri-state probe removed, so the moment
# it refused instead of guessing, five cases went red. They had been green for
# the wrong reason, which is the worst way for a test to be green.
#
# The stub answers on purpose now. EMIT9_SSH_RC picks WHAT it answers:
#   0 + no output   = reachable, no family (the shape these cases assumed)
#   0 + a snapshot  = reachable, family present
#   255             = unreachable, which must refuse
EMIT9_SSH_RC=0
EMIT9_SSH_OUT=""
emit9() {   # <conf> <name> <host> <is_new> [mode] [datasets]
    # MANAGED_DATASETS/MANAGED_PRUNE_SCOPE deliberately EMPTY: ownership must be
    # proven by the marker this function itself wrote, which is the harder half
    # of remove_managed_sections' own test and the one a fresh record relies on.
    ( ssh() { [ -n "$EMIT9_SSH_OUT" ] && printf '%s\n' "$EMIT9_SSH_OUT"; return "$EMIT9_SSH_RC"; }
      load_ssh_opts() { LOAD_SSH_OPTS=(); }
      PROFILE_ROOT="$P9" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
      PEER_SAVED_MODE="${5:-backup}" PEER_SAVED_TARGET="tank/backups" LOAD_LABEL=pve9 \
      LOAD_ACCOUNT=zfsbackup LOAD_HOST="$3" LOAD_FLAGS="-K /dev/null" \
      PEER_SAVED_DATASETS="${6:-rpool/data}" PROFILE_GFS=1 \
      MANAGED_DATASETS="" MANAGED_PRUNE_SCOPE="" \
      emit_client_sections "$1" "$2" "$4" ) 2>&1
}

# --- backup mode: one [dataset:] + one recursive GFS ladder ---
# PR9 == DS9 since 2026-09-08: the ladder is scoped to what THIS relationship
# lands (one [prune:] per landing path), no longer to the peer's whole subtree,
# which is shared by every relationship pointing at that peer and so belongs to
# none of them (measured on pve10; account in client_section_plan).
C9="$P9/backup.conf"; DS9="tank/backups/pve9/rpool/data"; PR9="$DS9"
: > "$C9"

# STEP 1 -- first activation creates the normal managed sections.
out=$(emit9 "$C9" c9 10.9.9.1 1); rc=$?
if [ "$rc" -eq 0 ] && grep -qxF "[dataset:$DS9]" "$C9" && grep -qxF "[prune:$PR9]" "$C9" \
        && grep -q "src *= *zfsbackup@10.9.9.1:rpool/data" "$C9"; then
    ok "89 step 1: first activation creates the managed [dataset:] and GFS [prune:]"
else
    bad "89 step 1: first activation creates the managed [dataset:] and GFS [prune:]" "rc=$rc out=$out file=$(cat "$C9")"
fi

# STEP 2 -- customize the installed policy by hand, both section kinds.
# `recursive` is explicitly profile-owned (REV-073), so pinning it per
# relationship is a legitimate operator edit, not an abuse of the format.
sed -i "/^\[dataset:$(printf '%s' "$DS9" | sed 's,/,\\/,g')\]/,/^\[prune:/ s/^\tsrc /\trecursive    = flat\n\tsrc /" "$C9"
# Customize the TARGET prune's pattern only. The REMOTE source prune
# (REV-20260811-102 step 3) is deliberately REGENERATED on every re-activation --
# its scope embeds the endpoint, so it is topology-derived like `src` and is NOT
# preservation-safe by design -- so a hand-edit to it would (correctly) be
# discarded on the endpoint switch below and must not be part of this preservation
# assertion. Scope the sed to the target ladder's own section.
#
# The customized value is NOT an arbitrary marker string. Step 6b below feeds
# the result to the REAL gen-cron.sh, which requires every contributing tier's
# 'pattern' to start with 'gfs_pattern' -- otherwise the ladder cannot see the
# snapshots whose retention counts it was handed. The profile's keep_* tiers all
# use pattern = automated_hourly, so narrowing the ladder to that same series is
# both a realistic operator edit and a legal one. It is still plainly distinct
# from the profile default (automated_) and from the drift marker
# (automated_PROFILEDRIFT_), which is all the preservation assertion needs.
# A marker chosen only for looking custom (this was automated_custom_ until
# 2026-08-20) describes a ladder blind to its own tiers, and step 6b would be
# asserting that gen-cron.sh accepts a config that silently prunes nothing.
# Step 7's sync marker stays arbitrary on purpose: that config is never handed
# to gen-cron.sh, so nothing there depends on it describing a coherent ladder.
sed -i "/^\[prune:$(printf '%s' "$PR9" | sed 's,/,\\/,g')\]/,/^\[/ s/^\tgfs_pattern *=.*/\tgfs_pattern  = automated_hourly/" "$C9"
before_recursive=$(grep -c 'recursive    = flat' "$C9")
before_pattern=$(grep -c 'gfs_pattern  = automated_hourly' "$C9")

# STEP 3 -- a real endpoint change, then a real re-activation.
out=$(emit9 "$C9" c9 10.9.9.2 0); rc=$?

# STEP 4 -- the endpoint-owned field DID change.
if [ "$rc" -eq 0 ] && grep -q "src *= *zfsbackup@10.9.9.2:rpool/data" "$C9" \
        && ! grep -q "10.9.9.1" "$C9"; then
    ok "89 step 4: re-activation refreshes src to the new endpoint"
else
    bad "89 step 4: re-activation refreshes src to the new endpoint" "rc=$rc out=$out file=$(cat "$C9")"
fi

# STEP 5 -- the customized/policy fields did NOT.
if [ "$(grep -c 'recursive    = flat' "$C9")" = "$before_recursive" ] \
        && [ "$before_recursive" -ge 1 ] \
        && [ "$(grep -c 'gfs_pattern  = automated_hourly' "$C9")" = "$before_pattern" ] \
        && [ "$before_pattern" -ge 1 ]; then
    ok "89 step 5: re-activation preserves the hand-customized dataset and prune policy"
else
    bad "89 step 5: re-activation preserves the hand-customized dataset and prune policy" \
        "recursive before=$before_recursive after=$(grep -c 'recursive    = flat' "$C9") pattern before=$before_pattern after=$(grep -c 'gfs_pattern  = automated_hourly' "$C9") file=$(cat "$C9")"
fi

# The section must not have grown a second copy of itself either.
if [ "$(grep -cxF "[dataset:$DS9]" "$C9")" = 1 ] && [ "$(grep -cxF "[prune:$PR9]" "$C9")" = 1 ]; then
    ok "89 step 5b: preserving a section does not append a duplicate of it"
else
    bad "89 step 5b: preserving a section does not append a duplicate of it" "$(cat "$C9")"
fi

# STEP 6 -- edit the ACTIVE PROFILE between activations. An installed
# relationship must be independent of it: this is the one-way handoff itself.
# The drift is expressed in VALID profile fields on purpose: an invalid one
# would be refused at the profile boundary and would prove nothing about the
# handoff. `recursive` was that field until 2026-08-31, when it became one of
# the invalid ones -- recursion is the relationship's topology and a profile
# setting it made the emitted section carry the field twice. `media` is what a
# [dataset] fragment may still carry besides use_template.
mkprof_add "$P9/prof" '[dataset]' '\tmedia = removable'
sed -i 's/^\tgfs_pattern *=.*/\tgfs_pattern  = automated_PROFILEDRIFT_/' "$P9/prof.conf"
out=$(emit9 "$C9" c9 10.9.9.3 0); rc=$?
if [ "$rc" -eq 0 ] && ! grep -q "PROFILEDRIFT" "$C9" \
        && grep -q 'recursive    = flat' "$C9" \
        && grep -q 'gfs_pattern  = automated_hourly' "$C9" \
        && grep -q "src *= *zfsbackup@10.9.9.3:rpool/data" "$C9"; then
    ok "89 step 6: a profile edited after CREATE does not reach an installed relationship"
else
    bad "89 step 6: a profile edited after CREATE does not reach an installed relationship" "rc=$rc out=$out file=$(cat "$C9")"
fi

# ...and the preserved-plus-refreshed result is still a config the REAL consumer
# accepts, with the new endpoint actually reaching the rendered line. "The text
# looks right" is the appearance this project keeps mistaking for the property
# (REV-20260809-082 V1), so the boundary is crossed here too.
P9_CAND="$P9/candidate.conf"
( . "$REPO/lib-profile.sh"
  _t=$(mktemp); _d=$(mktemp); _p=$(mktemp); _e=$(mktemp); _L=$(mktemp)
  bash "$REPO/gen-cron.sh" --dump-tier-letters > "$_L"
  profile_split_one_file "$P9/prof.conf" "$_t" "$_d" "$_p" "$_e"
  profile_render_templates "$_t" prof "$P9/tpl.conf" "" "$_L" ) || true
{ printf '[defaults]\n\thost_label = p9test\n\n'; cat "$P9/tpl.conf"; printf '\n'; cat "$C9"; } > "$P9_CAND"
gen_rc=0; gen_out="$(bash "$REPO/gen-cron.sh" -c "$P9_CAND" 2>&1)" || gen_rc=$?
if [ "$gen_rc" -eq 0 ] && printf '%s\n' "$gen_out" | grep -q 'zfsbackup@10.9.9.3'; then
    ok "89 step 6b: the preserved+refreshed config is accepted by the REAL gen-cron.sh, carrying the new endpoint"
else
    bad "89 step 6b: the preserved+refreshed config is accepted by the REAL gen-cron.sh, carrying the new endpoint" "rc=$gen_rc $(printf '%s' "$gen_out" | tail -5)"
fi

# STEP 7 -- sync mode's OTHER prune shape: one [prune:] per dataset, at the
# same path as the [dataset:] section, which is why both halves must be owned
# before either is preserved.
S9="$P9/sync.conf"; : > "$S9"
out=$(emit9 "$S9" s9 10.9.9.1 1 sync "rpool/a rpool/b"); rc=$?
if [ "$rc" -eq 0 ] && grep -qxF "[prune:rpool/a]" "$S9" && grep -qxF "[prune:rpool/b]" "$S9" \
        && grep -qxF "[dataset:rpool/a]" "$S9"; then
    ok "89 step 7: sync mode first activation writes one [prune:] per dataset"
else
    bad "89 step 7: sync mode first activation writes one [prune:] per dataset" "rc=$rc out=$out file=$(cat "$S9")"
fi
sed -i 's/^\tgfs_pattern *=.*/\tgfs_pattern  = sync_custom_/' "$S9"
out=$(emit9 "$S9" s9 10.9.9.4 0 sync "rpool/a rpool/b"); rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -c 'gfs_pattern  = sync_custom_' "$S9")" -ge 2 ] \
        && grep -q "src *= *zfsbackup@10.9.9.4:rpool/a" "$S9" \
        && grep -q "src *= *zfsbackup@10.9.9.4:rpool/b" "$S9" \
        && [ "$(grep -cxF "[prune:rpool/a]" "$S9")" = 1 ]; then
    ok "89 step 7b: sync mode re-activation refreshes every src and preserves every prune policy"
else
    bad "89 step 7b: sync mode re-activation refreshes every src and preserves every prune policy" "rc=$rc out=$out file=$(cat "$S9")"
fi

# First activation is UNAFFECTED -- still full generation. This is not a
# leftover: migrate-profile passes 1 deliberately, because re-deriving policy
# from the profile is that command's entire purpose.
out=$(emit9 "$C9" c9 10.9.9.5 1); rc=$?
if [ "$rc" -eq 0 ] && grep -q "gfs_pattern *= *automated_PROFILEDRIFT_" "$C9" \
        && ! grep -q 'gfs_pattern  = automated_hourly' "$C9"; then
    ok "89 first-activation/migrate path still regenerates from the profile"
else
    bad "89 first-activation/migrate path still regenerates from the profile" "rc=$rc out=$out file=$(cat "$C9")"
fi

# Fail-closed is preserved: a section at a path this client manages that it
# does NOT own is still refused, never silently adopted by header alone.
F9="$P9/foreign.conf"
printf '\n[dataset:%s]\n\tuse_template = something_else\n\tsrc          = a@b:c\n' "$DS9" > "$F9"
out=$(emit9 "$F9" c9 10.9.9.1 0); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"looks hand-written"*) true ;; *) false ;; esac; then
    ok "89 a foreign section at a managed path is still refused, not adopted"
else
    bad "89 a foreign section at a managed path is still refused, not adopted" "rc=$rc out=$out"
fi

# An owned section with no src field cannot be refreshed -- refusing beats
# leaving the relationship silently pointing at the old endpoint.
N9="$P9/nosrc.conf"
# The owned [prune:] at the landing path is what puts the dataset on the
# PRESERVE path (2026-09-08 shape); without it the section would be
# regenerated from scratch, which is not the refresh this asserts about.
printf '\n[dataset:%s]\n\t# managed-by: zfs-backup.sh client=c9\n\tuse_template = x\n\tflags        = -K /dev/null\n\n[prune:%s]\n\t# managed-by: zfs-backup.sh client=c9\n\tuse_template = x\n' "$DS9" "$DS9" > "$N9"
out=$(emit9 "$N9" c9 10.9.9.1 0); rc=$?
if [ "$rc" -ne 0 ] && case "$out" in *"no 'src' field to refresh"*) true ;; *) false ;; esac; then
    ok "89 an owned section with no src refuses rather than silently keeping the old endpoint"
else
    bad "89 an owned section with no src refuses rather than silently keeping the old endpoint" "rc=$rc out=$out"
fi

# --- 50. REV-20260810-090: reactivation is independent of the profile ---------
#
# REV-089 stopped the relationship-local section body from being regenerated,
# but `cmd_activate_client()` still called `ensure_cron_config`, which still
# called `load_active_profile` unconditionally and still appended any profile
# template the installed CONFIG did not carry. So the one-way handoff still had
# two holes: an already-installed relationship could not be reactivated at all
# once its CREATE-time profile was gone or invalid (F1), and ordinary endpoint
# maintenance could silently re-introduce policy material (F2).
#
# Section 49 drove emit_client_sections() directly and kept the profile
# directory present and valid, so it could not have caught either. These cross
# the REAL cmd_activate_client()/ensure_cron_config() boundary.
AP="$WORK/profilegone"
mkdir -p "$AP/clients" "$AP/peerstate" "$AP/keys" "$AP/dir" "$AP/root" "$AP/cap"
mkprof_copy "$AP/root/prof"
# X27: a relationship is a [relation:] block; the ladder `default` has no block shape.
cp "$REPO/profiles/d7h24.conf" "$AP/root/prof.conf"
# An extra template nothing references: the "otherwise-unused generated template
# the operator removed" of the review's proof step 4. A referenced one could not
# tell F2 apart from gen-cron simply rejecting a dangling use_template.
printf '\n[template:extra_unused]\n\tsend_schedule = 0 5 * * *\n\tprefix        = automated_extra_\n' >> "$AP/root/prof.conf"

for h in 10.7.7.8 10.7.7.9; do
    printf '%s ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGZha2VmYWtlZmFrZWZha2VmYWtlZmFrZWZha2VmYWtl\n' "$h" \
        > "$AP/keys/${h}_known_hosts"
done
cat > "$AP/peerstate/10.7.7.8.conf" <<EOF
PEER_SAVED_ACCOUNT=zfsbackup
PEER_SAVED_TARGET=tank/backups
PEER_SAVED_MODE=backup
PEER_SAVED_DATASETS="rpool/data"
EOF

# The installed CONFIG is built by the REAL generators at their REAL first-CREATE
# setting, so the fixture is what a first activation actually leaves behind
# rather than a hand-written approximation of it.
APC="$AP/dir/jobs.conf"
printf '[defaults]\n\thost_label = aptest\n' > "$APC"
( PROFILE_ROOT="$AP/root" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
  PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" LOAD_LABEL=10.7.7.8 \
  LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.7.7.8 LOAD_FLAGS="-K /dev/null" \
  PEER_SAVED_DATASETS="rpool/data" MANAGED_DATASETS="" MANAGED_PRUNE_SCOPE="" ENSURE_NO_TEMPLATES=1 \
  ensure_cron_config "$APC" 1 1 >/dev/null 2>&1
  PROFILE_ROOT="$AP/root" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
  PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" LOAD_LABEL=10.7.7.8 \
  LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.7.7.8 LOAD_FLAGS="-K /dev/null" \
  PEER_SAVED_DATASETS="rpool/data" PROFILE_GFS=1 MANAGED_DATASETS="" MANAGED_PRUNE_SCOPE="" ENSURE_NO_TEMPLATES=1 \
  emit_client_sections "$APC" apx 1
  relblock_adopt_remote "$APC" apx 1 ) >/dev/null 2>&1
# A per-relationship customization an operator might reasonably make.
sed -i '/^\tsrc          = zfsbackup@10.7.7.8/i\\trecursive    = flat' "$APC"

cat > "$AP/clients/apx.conf" <<EOF
CLIENT_NAME=apx
PEER_HOST=10.7.7.8
STATE=active
ACTIVE_ENDPOINT=lan
ENDPOINT_LAN_HOST=10.7.7.9
ENDPOINT_LAN_PORT=22
MANAGED_DATASETS=tank/backups/10.7.7.8/rpool/data
MANAGED_PRUNE_SCOPE=tank/backups/10.7.7.8
CRON_CONFIG=$APC
EOF

# The working copy never survives the run (it is removed on any failure and
# swapped away on success), so the dry-run stub copies it out at the one moment
# it is guaranteed to exist -- the same $SNAPGET-substitution pattern sections
# 38/39 already use to observe an interior step.
cat > "$AP/snapget-capture.sh" <<EOF
#!/usr/bin/env bash
cp -f "$AP/dir"/.zfsbackup-work.* "$AP/cap/workfile" 2>/dev/null
exit 0
EOF
chmod +x "$AP/snapget-capture.sh"

run_ap() {   # <profile-root> -> output; leaves the captured workfile in $AP/cap
    # Clear stale working copies first. cmd_activate_client removes its own on
    # every path it controls, but a die raised INSIDE ensure_cron_config (the
    # "first activation with no profile" case below) exits before that cleanup,
    # leaving one behind -- and then the capture stub's `cp` would have two
    # sources and one non-directory destination, which fails silently and makes
    # the next assertion look like a code defect.
    rm -f "$AP/cap/workfile" "$AP/dir"/.zfsbackup-work.*
    ( CLIENTS_DIR="$AP/clients" PEER_STATE_DIR="$AP/peerstate" PEER_KEY_DIR="$AP/keys" \
      SERVER_CONF="$AP/no-such-server.conf" SNAPGET="$AP/snapget-capture.sh" \
      PROFILE_ROOT="$1" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
      cmd_activate_client apx --yes ) 2>&1
}

# --- F1: the CREATE-time profile is gone. Reactivation must still work. ---
mv "$AP/root/prof.conf" "$AP/root/prof.gone"
out=$(run_ap "$AP/root")
if [ -f "$AP/cap/workfile" ] && case "$out" in *"profile 'prof'"*) false ;; *) true ;; esac; then
    ok "90 F1: reactivation gets past profile handling when the CREATE-time profile is gone"
else
    bad "90 F1: reactivation gets past profile handling when the CREATE-time profile is gone" \
        "captured=$([ -f "$AP/cap/workfile" ] && echo yes || echo NO) out=$(printf '%s' "$out" | tail -5)"
fi
# ...and it did the topology work while doing it.
if [ -f "$AP/cap/workfile" ] \
        && grep -q "src *= *zfsbackup@10.7.7.9:rpool/data" "$AP/cap/workfile" \
        && grep -q 'recursive    = flat' "$AP/cap/workfile" \
        && grep -qxF '[relation:apx]' "$AP/cap/workfile" && grep -q 'relation     = apx' "$AP/cap/workfile"; then
    ok "90 F1: with no profile at all it still refreshes src and preserves installed policy"
else
    bad "90 F1: with no profile at all it still refreshes src and preserves installed policy" \
        "$([ -f "$AP/cap/workfile" ] && cat "$AP/cap/workfile" || echo '(no workfile captured)')"
fi
mv "$AP/root/prof.gone" "$AP/root/prof.conf"

# A profile that is PRESENT but no longer valid is the same class of dependency
# -- an installed CONFIG must not stop being reactivatable because a file it no
# longer needs stopped parsing.
mkprof_add "$AP/root/prof" '[dataset]' '	src = zfsbackup@nope:x'
out=$(run_ap "$AP/root")
if [ -f "$AP/cap/workfile" ] && case "$out" in *"profile 'prof'"*) false ;; *) true ;; esac; then
    ok "90 F1: reactivation is unaffected by the CREATE-time profile becoming invalid"
else
    bad "90 F1: reactivation is unaffected by the CREATE-time profile becoming invalid" \
        "captured=$([ -f "$AP/cap/workfile" ] && echo yes || echo NO) out=$(printf '%s' "$out" | tail -5)"
fi
sed -i '/^	src = zfsbackup@nope:x$/d' "$AP/root/prof.conf"

# --- F2: a removed, otherwise-unused generated template stays removed. ---
# X27: no template sections any more. What a reactivation must not do now is REBUILD
# the relationship's block from the profile -- a hand change in the block (hourly
# keeps 11, the profile says 24) is the relationship, and it survives.
if grep -qxF '[relation:apx]' "$APC" && ! grep -q '^\[template:' "$APC"; then
    ok "90 F2 precondition: the first activation wrote the relationship as its [relation:apx] block, no template section"
else
    bad "90 F2 precondition: the first activation wrote a [relation:apx] block" "$(cat "$APC")"
fi
sed -i 's/^\(\s*hourly\.retain\s*=\s*\)-H24$/\1-H11/' "$APC"
out=$(run_ap "$AP/root")
if [ -f "$AP/cap/workfile" ] && grep -qE '^\s*hourly\.retain\s*=\s*-H11$' "$AP/cap/workfile" \
        && ! grep -q '^\[template:' "$AP/cap/workfile"; then
    ok "90 F2: an ordinary reactivation keeps the block as it is -- a hand change (-H11) survives, nothing from the profile comes back"
else
    bad "90 F2: an ordinary reactivation keeps the block" \
        "out=$(printf '%s' "$out" | tail -3) workfile=$([ -f "$AP/cap/workfile" ] && sed -n '/^\[relation:apx\]/,/^$/p' "$AP/cap/workfile" || echo none)"
fi

cat > "$AP/clients/apnew.conf" <<EOF
CLIENT_NAME=apnew
PEER_HOST=10.7.7.8
STATE=endpoint_verified
ACTIVE_ENDPOINT=lan
ENDPOINT_LAN_HOST=10.7.7.9
ENDPOINT_LAN_PORT=22
CRON_CONFIG=$APC
EOF
mv "$AP/root/prof.conf" "$AP/root/prof.gone"
out=$( ( CLIENTS_DIR="$AP/clients" PEER_STATE_DIR="$AP/peerstate" PEER_KEY_DIR="$AP/keys" \
         SERVER_CONF="$AP/no-such-server.conf" SNAPGET="$AP/snapget-capture.sh" \
         PROFILE_ROOT="$AP/root" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
         cmd_activate_client apnew --yes ) 2>&1 ); rc=$?
mv "$AP/root/prof.gone" "$AP/root/prof.conf"
if [ "$rc" -ne 0 ] && case "$out" in *"profile 'prof'"*) true ;; *) false ;; esac; then
    ok "90 a first activation with no profile still fails loudly at the additive boundary"
else
    bad "90 a first activation with no profile still fails loudly at the additive boundary" "rc=$rc out=$(printf '%s' "$out" | tail -5)"
fi

# --- 51. REV-20260810-091: pure reactivation creates/repairs/migrates nothing --
#
# REV-090 stopped reactivation from loading the profile and appending its
# templates, but `ensure_cron_config()` still did two policy things
# unconditionally: it re-added the CONFIG-WIDE [excluded:] retention floors (F1),
# and it refused a pre-GFS installed CONFIG outright (F2). Neither is a topology
# fact, so `needs_profile=0` did not actually mean topology-only.
#
# Both are now gated on the same needs_profile the template loop uses. The rule
# is one sentence: pure topology reactivation does not create, repair, normalize
# or migrate policy.

# --- F1: a deliberately removed CONFIG-wide [excluded:] stays removed. ---
# Reuses section 50's fixture, which is already a valid active relationship
# built by the real generators. run_ap never installs, so $APC is still the
# installed CONFIG it was.
if grep -qF "[excluded:vzdump]" "$APC"; then
    ok "91 F1 precondition: the reserved-prefix floor was installed at CREATE"
else
    bad "91 F1 precondition: the reserved-prefix floor was installed at CREATE" "$(grep -c '^\[excluded:' "$APC") excluded section(s)"
fi
awk '/^\[excluded:vzdump\]/{skip=1;next} skip&&/^\[/{skip=0} !skip' "$APC" > "$APC.tmp" && mv "$APC.tmp" "$APC"
out=$(run_ap "$AP/root")
if [ -f "$AP/cap/workfile" ] \
        && ! grep -qF "[excluded:vzdump]" "$AP/cap/workfile" \
        && grep -q "src *= *zfsbackup@10.7.7.9:rpool/data" "$AP/cap/workfile" \
        && case "$out" in *"added missing reserved-prefix protection"*) false ;; *) true ;; esac; then
    ok "91 F1: endpoint-only reactivation does not re-add a removed [excluded:] floor"
else
    bad "91 F1: endpoint-only reactivation does not re-add a removed [excluded:] floor" \
        "captured=$([ -f "$AP/cap/workfile" ] && echo yes || echo NO) out=$(printf '%s' "$out" | tail -5)"
fi
# The floor is not abolished, only moved to the boundary that creates policy: a
# genuine first activation still installs it. Otherwise F1's fix would have
# quietly dropped a real safety default instead of relocating it.
printf '[defaults]\n\thost_label = fltest\n' > "$AP/dir/floor.conf"
( PROFILE_ROOT="$AP/root" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
  ensure_cron_config "$AP/dir/floor.conf" 1 1 ) >/dev/null 2>&1
if grep -qF "[excluded:vzdump]" "$AP/dir/floor.conf"; then
    ok "91 F1: a policy-creating call still installs the reserved-prefix floors"
else
    bad "91 F1: a policy-creating call still installs the reserved-prefix floors" "$(cat "$AP/dir/floor.conf")"
fi

# --- F2 (pre-GFS configs) removed with X27 (owner 2026-10-14: no backward
# compatibility): a relationship is a [relation:] block; the old shapes are moved by
# nothing (refused, X27), never reactivated in place.

# --- 52. REV-20260810-092: additive CREATE must not mutate installed global policy
#
# [excluded:] is CONFIG-WIDE. gen-cron.sh resolves every one of them into a
# single PROTECT_FLAGS fragment and pastes it onto EVERY generated prune line in
# the file. So "append a missing reserved-prefix floor" is only additive while
# nothing else is installed; into a populated CONFIG it silently rewrites the
# effective prune command of relationships that were already there -- breaking
# Gate 2's own invariant, "add one new independent relationship -> old
# relationships unchanged".
#
# Section 51's positive guard proved a policy-creating call on a FRESH fixture
# installs the floors. That cannot tell initial-config scaffolding apart from
# forbidden shared-policy mutation, because it had no established task to
# disturb. This section adds one.
GX="$WORK/gate2additive"; mkdir -p "$GX/prof"
mkprof_copy "$GX/prof"
GXC="$GX/shared.conf"

emit_gx() {   # <client> <label> <host> -- a normal first activation into $GXC
    ( PROFILE_ROOT="$GX" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
      PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" LOAD_LABEL="$2" \
      LOAD_ACCOUNT=zfsbackup LOAD_HOST="$3" LOAD_FLAGS="-K /dev/null" \
      PEER_SAVED_DATASETS="rpool/data" MANAGED_DATASETS="" MANAGED_PRUNE_SCOPE="" \
      ensure_cron_config "$GXC" 1 1
      PROFILE_ROOT="$GX" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
      PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" LOAD_LABEL="$2" \
      LOAD_ACCOUNT=zfsbackup LOAD_HOST="$3" LOAD_FLAGS="-K /dev/null" \
      PEER_SAVED_DATASETS="rpool/data" PROFILE_GFS=1 MANAGED_DATASETS="" MANAGED_PRUNE_SCOPE="" \
      emit_client_sections "$GXC" "$1" 1 ) 2>&1
}
gx_prune_line() {   # <label> -> A's rendered delsnaps line, from the REAL generator
    bash "$REPO/gen-cron.sh" -c "$GXC" 2>/dev/null | grep "delsnaps.sh" | grep -F "tank/backups/$1"
}

# STEP 1 -- relationship A created into a new shared CONFIG through the normal
# path. A brand-new CONFIG legitimately gets the CONFIG-wide safety defaults.
printf '[defaults]\n\thost_label = gxtest\n' > "$GXC"
out=$(emit_gx cliA labelA 10.8.8.1); rc=$?
if [ "$rc" -eq 0 ] && grep -qF "[excluded:vzdump]" "$GXC" && grep -qxF "[prune:tank/backups/labelA/rpool/data]" "$GXC"; then
    ok "92 step 1: a genuinely new CONFIG still gets the CONFIG-wide safety defaults"
else
    bad "92 step 1: a genuinely new CONFIG still gets the CONFIG-wide safety defaults" "rc=$rc out=$out file=$(cat "$GXC")"
fi

# STEP 2 -- the administrator customizes the installed global policy, keeping
# the CONFIG valid.
awk '/^\[excluded:vzdump\]/{skip=1;next} skip&&/^\[/{skip=0} !skip' "$GXC" > "$GXC.tmp" && mv "$GXC.tmp" "$GXC"

# STEP 3 -- record A's effective prune command as the REAL generator renders it.
# The assertion is on the rendered command, not on the config text: PROTECT_FLAGS
# is a generator-side concatenation, so config-level equality would not prove the
# thing Gate 2 actually promises.
a_before=$(gx_prune_line labelA)
if [ -n "$a_before" ] && case "$a_before" in *"-P vzdump"*) false ;; *) true ;; esac; then
    ok "92 step 3: with the floor removed, A's rendered prune line no longer carries it"
else
    bad "92 step 3: with the floor removed, A's rendered prune line no longer carries it" "a_before=$a_before"
fi

# STEP 4 -- a disjoint relationship B is created into the SAME populated CONFIG
# through the normal first-activation path.
out=$(emit_gx cliB labelB 10.8.8.2); rc=$?

# STEP 6 -- B is added successfully under the existing global policy.
if [ "$rc" -eq 0 ] && grep -qxF "[dataset:tank/backups/labelB/rpool/data]" "$GXC" \
        && bash "$REPO/gen-cron.sh" -c "$GXC" >/dev/null 2>&1; then
    ok "92 step 6: B is created successfully under the installed global policy"
else
    bad "92 step 6: B is created successfully under the installed global policy" "rc=$rc out=$(printf '%s' "$out" | tail -3)"
fi

# STEP 5 -- and A is untouched: the customized global state was not repaired,
# and A's effective prune command is byte-identical.
a_after=$(gx_prune_line labelA)
if ! grep -qF "[excluded:vzdump]" "$GXC" && [ "$a_after" = "$a_before" ] && [ -n "$a_after" ]; then
    ok "92 step 5: creating B neither restores the removed floor nor changes A's prune command"
else
    bad "92 step 5: creating B neither restores the removed floor nor changes A's prune command" \
        "restored=$(grep -qF '[excluded:vzdump]' "$GXC" && echo YES || echo no)
before=$a_before
after =$a_after"
fi

# ...and the operator is told, rather than left to find out from a missing pvesr
# snapshot. Inheriting the installed policy is correct; doing it silently is not.
if case "$out" in *"inherits the CONFIG-wide protection policy exactly as installed"*) true ;; *) false ;; esac; then
    ok "92 the additive CREATE says out loud which floors it is inheriting as absent"
else
    bad "92 the additive CREATE says out loud which floors it is inheriting as absent" "$(printf '%s' "$out" | tail -3)"
fi

# The explicit-migration escape hatch still lays global policy down deliberately:
# migrate-profile is previewed and confirmed, and it is the one command that
# INSTALLS the broad GFS ladder these floors exist to fence.
( PROFILE_ROOT="$GX" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
  ensure_cron_config "$GXC" 0 1 always ) >/dev/null 2>&1
if grep -qF "[excluded:vzdump]" "$GXC"; then
    ok "92 an explicit migration may still install the CONFIG-wide floors"
else
    bad "92 an explicit migration may still install the CONFIG-wide floors" "$(grep -c '^\[excluded:' "$GXC") excluded section(s)"
fi

# --- 53. Phase 4: --profile=NAME on add-client -------------------------------
#
# Goal (ACTIVE-WORK-PLAN.md Phase 4): a CREATE-time preset choice, validated
# up front, stored as provenance, consulted exactly once (first activation),
# never re-consulted on re-activation, and a zero-choice default unchanged.

# 1. An unknown profile name is refused at add-client, before any pairing --
# same pattern as the --bandwidth validation above (section 10): the check
# runs before the deploy.sh --pair call, so a subshell against a bogus /
# unreachable --lan is enough to prove refusal without a real peer.
prof_rc() { ( cmd_add_client "proftest" --lan=10.0.0.1 --datasets="tank/x" --profile="$1" ) >/dev/null 2>&1; echo $?; }
if [ "$(prof_rc "does-not-exist")" != 0 ]; then
    ok "add-client: an unknown --profile name is refused"
else
    bad "add-client: an unknown --profile name is refused" "exit 0 for --profile=does-not-exist"
fi

# 2. The default profile is accepted, and the choice is stored on the client
# record -- proven through the real add-client path (deploy.sh stubbed with a
# marker, same technique used for remove-client above) rather than asserting
# the write_client_field call was reached.
P53="$WORK/profile53"; mkdir -p "$P53/clients"
printf 'DEFAULT_TARGET=tank/backups\nCRON_CONFIG=%s/jobs.conf\nLOCAL_USER=zfsbackup\n' "$P53" > "$P53/server.conf"
cat > "$P53/deploy_marker.sh" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$P53/deploy_marker.sh"
( SERVER_CONF="$P53/server.conf" CLIENTS_DIR="$P53/clients" DEPLOY="$P53/deploy_marker.sh" \
  cmd_add_client "proftest2" --lan=10.0.0.1 --datasets="tank/x" ) >/dev/null 2>&1
if grep -q "^PROFILE=default$" "$P53/clients/proftest2.conf"; then
    ok "add-client: omitted --profile stores the zero-choice default"
else
    bad "add-client: omitted --profile stores the zero-choice default" "$(cat "$P53/clients/proftest2.conf" 2>&1)"
fi

# 3. A second, real, DIFFERENT profile name is validated and stored correctly
# -- not just "default" happening to work.
mkdir -p "$P53/profiles"
cp "$PROFILE_ROOT/default.conf" "$P53/profiles/altprofile.conf"
( SERVER_CONF="$P53/server.conf" CLIENTS_DIR="$P53/clients" DEPLOY="$P53/deploy_marker.sh" \
  PROFILE_ROOT="$P53/profiles" \
  cmd_add_client "proftest3" --lan=10.0.0.1 --datasets="tank/x" --profile=altprofile ) >/dev/null 2>&1
if grep -q "^PROFILE=altprofile$" "$P53/clients/proftest3.conf"; then
    ok "add-client: a named non-default profile is validated and stored"
else
    bad "add-client: a named non-default profile is validated and stored" "$(cat "$P53/clients/proftest3.conf" 2>&1)"
fi

# 3b. --own-snapshots (2026-10-24): the admin's declaration that the family already on
# the source is leftovers. Written as OWN_SNAPSHOTS=1 ONLY when given (proftest2 above is
# the control: same command without the flag, no such field); opposite of --passive,
# refused before any record exists. Since U141 (2026-11-03) it is ALSO a snaponly answer
# (the plain family on the source is leftovers), and its opposite there is --stamp-family.
( SERVER_CONF="$P53/server.conf" CLIENTS_DIR="$P53/clients" DEPLOY="$P53/deploy_marker.sh" \
  cmd_add_client "ownsnap" --lan=10.0.0.1 --datasets="tank/x" --own-snapshots ) >/dev/null 2>&1
if grep -q "^OWN_SNAPSHOTS=1$" "$P53/clients/ownsnap.conf" && ! grep -q "OWN_SNAPSHOTS" "$P53/clients/proftest2.conf"; then
    ok "add-client: --own-snapshots writes OWN_SNAPSHOTS=1; the same command without the flag writes no such field"
else
    bad "add-client: --own-snapshots record field" "with: $(cat "$P53/clients/ownsnap.conf" 2>&1)" "without: $(cat "$P53/clients/proftest2.conf" 2>&1)"
fi
# 3c. A RESUME with the family answer (Site-B 2026-11-04): the stop says "re-run the exact
# command", so the SAME answer already on the record passes (once, no second line); the
# OTHER answer and an active relationship are refused; an empty record takes the answer.
RFA="$P53/rfa.conf"; printf 'NAME=rfa\n' > "$RFA"
rfa1=$( ( rux_record_family_answer "$RFA" rfa added 1 0 ) 2>&1 ); rfa1_rc=$?
rfa2=$( ( rux_record_family_answer "$RFA" rfa added 1 0 ) 2>&1 ); rfa2_rc=$?
rfa3=$( ( rux_record_family_answer "$RFA" rfa added 0 1 ) 2>&1 ); rfa3_rc=$?
rfa4=$( ( rux_record_family_answer "$RFA" rfa active 1 0 ) 2>&1 ); rfa4_rc=$?
if [ "$rfa1_rc" -eq 0 ] && [ "$rfa2_rc" -eq 0 ] && printf '%s' "$rfa2" | grep -q 'the same answer is already recorded' \
   && [ "$(grep -c '^OWN_SNAPSHOTS=1$' "$RFA")" -eq 1 ] && ! grep -q FAMILY_STAMP "$RFA" \
   && [ "$rfa3_rc" -ne 0 ] && printf '%s' "$rfa3" | grep -q 'OTHER answer' \
   && [ "$rfa4_rc" -ne 0 ] && printf '%s' "$rfa4" | grep -q 'active already'; then
    ok "rux resume: the same family answer again passes (one record line); the other answer and an active relationship are refused"
else
    bad "rux resume: family answer" "1:$rfa1_rc 2:$rfa2_rc $rfa2" "3:$rfa3_rc $rfa3" "4:$rfa4_rc $rfa4" "$(cat "$RFA")"
fi
out=$( ( SERVER_CONF="$P53/server.conf" CLIENTS_DIR="$P53/clients" DEPLOY="$P53/deploy_marker.sh" \
  cmd_add_client "ownpas" --lan=10.0.0.1 --datasets="tank/x" --passive --own-snapshots ) 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'opposite answers' && [ ! -e "$P53/clients/ownpas.conf" ]; then
    ok "add-client: --passive together with --own-snapshots is refused ('opposite answers'), no record is created"
else
    bad "add-client: --passive --own-snapshots" "rc=$rc" "$out"
fi
# U141: --snaponly --own-snapshots is no longer refused at the command line (the old
# refusal's words must be gone); --stamp-family with --own-snapshots, and --stamp-family
# without --snaponly, are -- before any record exists.
out=$( ( SERVER_CONF="$P53/server.conf" CLIENTS_DIR="$P53/clients" DEPLOY="$P53/deploy_marker.sh" \
  cmd_add_client "ownsnaponly" --host=10.0.0.1 --snaponly --datasets="tank/x" --own-snapshots ) 2>&1 ); rc=$?
o2=$( ( SERVER_CONF="$P53/server.conf" CLIENTS_DIR="$P53/clients" DEPLOY="$P53/deploy_marker.sh" \
  cmd_add_client "stampown" --host=10.0.0.1 --snaponly --datasets="tank/x" --own-snapshots --stamp-family ) 2>&1 ); rc2=$?
o3=$( ( SERVER_CONF="$P53/server.conf" CLIENTS_DIR="$P53/clients" DEPLOY="$P53/deploy_marker.sh" \
  cmd_add_client "stampcopy" --host=10.0.0.1 --datasets="tank/x" --stamp-family ) 2>&1 ); rc3=$?
if ! printf '%s' "$out" | grep -q "snaponly families are always this collector's own" \
   && [ "$rc2" -ne 0 ] && printf '%s' "$o2" | grep -q 'opposite answers' && [ ! -e "$P53/clients/stampown.conf" ] \
   && [ "$rc3" -ne 0 ] && printf '%s' "$o3" | grep -q -- '--stamp-family names the family of a snaponly' && [ ! -e "$P53/clients/stampcopy.conf" ]; then
    ok "add-client: --snaponly --own-snapshots passes the flag check (U141); --stamp-family with --own-snapshots, or without --snaponly, is refused and no record is created"
else
    bad "add-client: U141 flag checks" "own+snaponly rc=$rc: $out" "stamp+own rc=$rc2: $o2" "stamp copy rc=$rc3: $o3"
fi

# 4. apply_client_profile_choice: the wiring that turns the stored field into
# PROFILE_ACTIVE, unit-tested directly rather than through the full
# activate-client flow (which needs a live peer/manifest this suite
# deliberately does not stub -- see the file header).
#
# First activation with a chosen profile: adopted.
( PROFILE_ACTIVE=default; apply_client_profile_choice 1 altprofile; [ "$PROFILE_ACTIVE" = altprofile ] ) \
    && ok "apply_client_profile_choice: first activation adopts the stored profile" \
    || bad "apply_client_profile_choice: first activation adopts the stored profile" "not adopted"

# Re-activation: the profile field is never re-consulted, even if a client
# record happens to carry one (e.g. after this feature ships and an old
# relationship is later touched by set-endpoint) -- matches REV-20260809-089's
# one-way handoff for the profile in general.
( PROFILE_ACTIVE=default; apply_client_profile_choice 0 altprofile; [ "$PROFILE_ACTIVE" = default ] ) \
    && ok "apply_client_profile_choice: re-activation ignores the stored profile" \
    || bad "apply_client_profile_choice: re-activation ignores the stored profile" "PROFILE_ACTIVE was overwritten on a re-activation"

# Old client record, created before this field existed: PROFILE is empty on
# first activation too -- must be a no-op, not an error and not a switch to
# some other default.
( PROFILE_ACTIVE=default; apply_client_profile_choice 1 ""; [ "$PROFILE_ACTIVE" = default ] ) \
    && ok "apply_client_profile_choice: a pre-existing client record with no PROFILE field is a no-op" \
    || bad "apply_client_profile_choice: a pre-existing client record with no PROFILE field is a no-op" "PROFILE_ACTIVE changed with no chosen profile"

# --- 54. REV-20260810-095: the stored profile drives the REAL first activation -
#
# Section 53 proves add-client validates/stores the choice and unit-tests
# apply_client_profile_choice() directly. Neither crosses cmd_activate_client(),
# so neither proves the property Gate 4 exposes to the operator: a CREATE-time
# --profile choice, stored on the record, is what actually sources the candidate
# CONFIG on a real first activation. REV-089/090 already showed helper-level
# green while the caller still mishandled the profile -- so the discriminating
# test has to run the caller.
#
# Same fixture/stub strategy as section 50 (peerstate + keys + no-such-server +
# a $SNAPGET stub that copies the working copy out), with one difference that
# makes it safe on a host that HAS crontab: the stub captures the workfile and
# then exits non-zero, so cmd_activate_client dies at the "dry-run failed --
# not installing" gate, BEFORE the grant check and atomic_replace_and_install.
# The candidate CONFIG is fully rendered by then; nothing real is touched.
#
# The environment forces PROFILE_ACTIVE=default. The ONLY path by which the
# alternate profile can reach the rendered config is the record's PROFILE field
# threaded through apply_client_profile_choice() on first activation -- exactly
# the wiring under test.
PC="$WORK/profilechoice"
mkdir -p "$PC/clients" "$PC/peerstate" "$PC/keys" "$PC/dir" "$PC/cap" "$PC/root"
# X27: a relationship is a [relation:] block; the ladder `default` has no block shape,
# so both profiles here are copies of the flat d7h24 (alt differs in the send minute).
for p in default alt; do
    cp "$REPO/profiles/d7h24.conf" "$PC/root/$p.conf"
done
# ALT's only difference is an observable, safe-to-render marker: the hourly
# send cadence. If the candidate carries minute 7 it came from ALT's content,
# not just ALT's namespace string.
sed -i 's/^\tsend_schedule  = 1 \* \* \* \*/\tsend_schedule  = 7 * * * */' "$PC/root/alt.conf"

for h in 10.7.7.8 10.7.7.9; do
    printf '%s ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGZha2U\n' "$h" > "$PC/keys/${h}_known_hosts"
done
cat > "$PC/peerstate/10.7.7.8.conf" <<EOF
PEER_SAVED_ACCOUNT=zfsbackup
PEER_SAVED_TARGET=tank/backups
PEER_SAVED_MODE=backup
PEER_SAVED_DATASETS="rpool/data"
EOF
printf '[defaults]\n\thost_label = pctest\n' > "$PC/dir/jobs.conf"
cat > "$PC/snapget-capture.sh" <<EOF
#!/usr/bin/env bash
cp -f "$PC/dir"/.zfsbackup-work.* "$PC/cap/workfile" 2>/dev/null
exit 1
EOF
chmod +x "$PC/snapget-capture.sh"

pc_client() {   # <name> <PROFILE-line-or-empty>
    { printf 'CLIENT_NAME=%s\nPEER_HOST=10.7.7.8\nSTATE=endpoint_verified\n' "$1"
      printf 'ACTIVE_ENDPOINT=lan\nENDPOINT_LAN_HOST=10.7.7.9\nENDPOINT_LAN_PORT=22\n'
      [ -n "$2" ] && printf '%s\n' "$2"
      printf 'CRON_CONFIG=%s/dir/jobs.conf\n' "$PC"
    } > "$PC/clients/$1.conf"
}
pc_client apalt "PROFILE=alt"
pc_client apdef "PROFILE=default"

run_pc() {   # <client> <neuter 0|1> -> leaves the captured candidate in $PC/cap/workfile
    rm -f "$PC/cap/workfile" "$PC/dir"/.zfsbackup-work.*
    ( if [ "$2" = 1 ]; then apply_client_profile_choice() { :; }; fi
      CLIENTS_DIR="$PC/clients" PEER_STATE_DIR="$PC/peerstate" PEER_KEY_DIR="$PC/keys" \
      SERVER_CONF="$PC/no-such-server.conf" SNAPGET="$PC/snapget-capture.sh" \
      PROFILE_ROOT="$PC/root" PROFILE_ACTIVE=default PROFILE_LOADED="" \
      cmd_activate_client "$1" --yes ) >/dev/null 2>&1
}

# 1. First activation with PROFILE=alt: the candidate CONFIG is sourced from ALT.
run_pc apalt 0
if [ -f "$PC/cap/workfile" ] \
        && grep -qxF '[relation:apalt]' "$PC/cap/workfile" \
        && grep -qE 'hourly.(target_)?send_schedule[[:space:]]+= 7 \* \* \* \*' "$PC/cap/workfile" \
        && grep -qE 'relation[[:space:]]+= apalt' "$PC/cap/workfile" \
        && ! grep -q '^\[template:' "$PC/cap/workfile"; then
    ok "95: a stored PROFILE=alt drives the real first activation's candidate CONFIG"
else
    bad "95: a stored PROFILE=alt drives the real first activation's candidate CONFIG" \
        "$([ -f "$PC/cap/workfile" ] && cat "$PC/cap/workfile" || echo '(no candidate captured)')"
fi

# ...and the ALT semantics reach the rendered cron through the REAL gen-cron.sh,
# not just the config text (REV-20260809-082 V1: "the text looks right" is the
# appearance this project keeps mistaking for the property). Render into a
# variable first: this suite runs under pipefail, so `gen-cron | grep -q` would
# report the whole pipeline as failed (gen-cron takes SIGPIPE the moment grep -q
# short-circuits on a match), which is the opposite of what the grep found.
# CONTRACT CHANGE 2026-08-24 (schedule stagger): the MINUTE is no longer the
# profile's to decide -- relationships are spread across the clock so they stop
# firing in one bucket, and the chosen minute is written into the section. What
# the profile still owns, and what this therefore asserts, is the CADENCE: the
# remaining four cron fields must arrive from the ALT template untouched. The
# assertion was rewritten rather than deleted, because the property it was built
# for (profile semantics reach the real gen-cron output, not just the config
# text) is exactly the property that must survive the stagger.
pc_rendered="$(bash "$REPO/gen-cron.sh" -c "$PC/cap/workfile" 2>/dev/null)"
pc_send_line="$(printf '%s
' "$pc_rendered" | grep -E 'snapget|snapsend' | grep -v delsnaps | head -1)"
pc_cadence="$(printf '%s' "$pc_send_line" | awk '{print $2, $3, $4, $5}')"
pc_minute="$(printf '%s' "$pc_send_line" | awk '{print $1}')"
if [ -n "$pc_send_line" ] && [ "$pc_cadence" = "* * * *" ]         && printf '%s' "$pc_minute" | grep -qE '^[0-9]+$'; then
    ok "95: the ALT send cadence reaches the rendered cron via the real gen-cron.sh"
else
    bad "95: the ALT send cadence reaches the rendered cron via the real gen-cron.sh"         "cadence='$pc_cadence' minute='$pc_minute' line='$pc_send_line'"
fi

# 2. The omitted-choice path (add-client stores PROFILE=default) still resolves
# to the existing default semantics -- minute 1, default namespace, no ALT leak.
run_pc apdef 0
if [ -f "$PC/cap/workfile" ] \
        && grep -qxF '[relation:apdef]' "$PC/cap/workfile" \
        && grep -qE 'hourly.(target_)?send_schedule[[:space:]]+= 1 \* \* \* \*' "$PC/cap/workfile" \
        && ! grep -qE '= 7 \* \* \* \*' "$PC/cap/workfile"; then
    ok "95: the default (omitted-choice) profile still yields the default semantics"
else
    bad "95: the default (omitted-choice) profile still yields the default semantics" \
        "$([ -f "$PC/cap/workfile" ] && cat "$PC/cap/workfile" || echo '(no candidate captured)')"
fi

# 3. Negative control: remove the wiring (apply_client_profile_choice neutered).
# Same PROFILE=alt record, same run -- but with the setter bypassed the stored
# choice must have NO effect, so the candidate falls back to the environment's
# default profile. If this "control" still produced ALT, the assertions above
# would be proving nothing.
run_pc apalt 1
if [ -f "$PC/cap/workfile" ] \
        && grep -qE 'hourly.(target_)?send_schedule[[:space:]]+= 1 \* \* \* \*' "$PC/cap/workfile" \
        && ! grep -qE '= 7 \* \* \* \*' "$PC/cap/workfile"; then
    ok "95 control: with the wiring bypassed, the stored PROFILE has no effect"
else
    bad "95 control: with the wiring bypassed, the stored PROFILE has no effect" \
        "the neutered run still carried ALT -- the positive assertions are not discriminating: $([ -f "$PC/cap/workfile" ] && grep -c '= 7 \* \* \* \*' "$PC/cap/workfile")"
fi

# 4. Re-activation must still ignore the stored profile even now that the caller
# reads it -- the one-way handoff REV-089 drew. A STATE=active record with
# PROFILE=alt, reactivated, must NOT pull ALT policy in.
pc_client apre "PROFILE=alt"
sed -i 's/^STATE=endpoint_verified$/STATE=active/' "$PC/clients/apre.conf"
# reactivation needs the section already owned/installed; point it at a config
# that carries a default-profile section this client owns.
PRE="$PC/dir/jobs-apre.conf"
printf '[defaults]\n\thost_label = pctest\n' > "$PRE"
( PROFILE_ROOT="$PC/root" PROFILE_ACTIVE=default PROFILE_LOADED="" \
  PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" LOAD_LABEL=10.7.7.8 \
  LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.7.7.8 LOAD_FLAGS="-K /dev/null" \
  PEER_SAVED_DATASETS="rpool/data" PROFILE_GFS=1 MANAGED_DATASETS="" MANAGED_PRUNE_SCOPE="" ENSURE_NO_TEMPLATES=1 \
  ensure_cron_config "$PRE" 1 1 >/dev/null 2>&1
  PROFILE_ROOT="$PC/root" PROFILE_ACTIVE=default PROFILE_LOADED="" \
  PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" LOAD_LABEL=10.7.7.8 \
  LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.7.7.8 LOAD_FLAGS="-K /dev/null" \
  PEER_SAVED_DATASETS="rpool/data" PROFILE_GFS=1 MANAGED_DATASETS="" MANAGED_PRUNE_SCOPE="" ENSURE_NO_TEMPLATES=1 \
  emit_client_sections "$PRE" apre 1
  relblock_adopt_remote "$PRE" apre 1 ) >/dev/null 2>&1
sed -i "s#^CRON_CONFIG=.*#CRON_CONFIG=$PRE#; s#^ENDPOINT_LAN_HOST=.*#ENDPOINT_LAN_HOST=10.7.7.9#" "$PC/clients/apre.conf"
printf 'MANAGED_DATASETS=tank/backups/10.7.7.8/rpool/data\nMANAGED_PRUNE_SCOPE=tank/backups/10.7.7.8\n' >> "$PC/clients/apre.conf"
rm -f "$PC/cap/workfile" "$PC/dir"/.zfsbackup-work.*
( CLIENTS_DIR="$PC/clients" PEER_STATE_DIR="$PC/peerstate" PEER_KEY_DIR="$PC/keys" \
  SERVER_CONF="$PC/no-such-server.conf" SNAPGET="$PC/snapget-capture.sh" \
  PROFILE_ROOT="$PC/root" PROFILE_ACTIVE=default PROFILE_LOADED="" \
  cmd_activate_client apre --yes ) >/dev/null 2>&1
if [ -f "$PC/cap/workfile" ] && ! grep -qE 'profile__alt__|= 7 \* \* \* \*' "$PC/cap/workfile"; then
    ok "95: re-activation still ignores the stored profile (one-way handoff intact)"
else
    bad "95: re-activation still ignores the stored profile (one-way handoff intact)" \
        "$([ -f "$PC/cap/workfile" ] && grep -c profile__alt__ "$PC/cap/workfile" || echo '(no candidate captured)')"
fi

# --- 55. REV-20260811-102 step 3 (owner Q4): assert_source_prune_grant fail-closed ---
#
# Before a collector-scheduled REMOTE source prune is installed, the relationship's
# delegated identity must already hold `destroy` on the source (delsnaps' zfs
# destroy). This must FAIL CLOSED -- refuse rather than install a job that fails,
# and never widen the grant. Stub `zfs allow` output over ssh; no real host.
SPG="$WORK/srcgrant"; mkdir -p "$SPG/bin"
cat > "$SPG/bin/ssh" <<'EOF'
#!/bin/sh
# the remote command is the tail; find which dataset zfs allow was asked about
case "$*" in
  *"tank/ok"*)        printf '%b' '---- Permissions on tank/ok ----\nLocal+Descendent permissions:\n\tuser zfsbackup snapshot,destroy,send,hold,release,bookmark\n' ;;
  *"tank/nodestroy"*) printf '%b' '---- Permissions on tank/nodestroy ----\nLocal+Descendent permissions:\n\tuser zfsbackup snapshot,send,hold,release\n' ;;
  # REV-20260812-111 A: everything the source prune itself needs, but no
  # `bookmark` -- the shape deploy.sh warns about and the shape measured live
  # on 2026-08-12, where the transfer still exits 0 and only warns.
  *"tank/nobookmark"*) printf '%b' '---- Permissions on tank/nobookmark ----\nLocal+Descendent permissions:\n\tuser zfsbackup snapshot,destroy,send,hold,release\n' ;;
  *"tank/sshfail"*)   exit 255 ;;
  *) : ;;
esac
EOF
chmod +x "$SPG/bin/ssh"
spg() { ( PATH="$SPG/bin:$PATH"; assert_source_prune_grant zfsbackup 10.0.0.9 22 /dev/null zfs-client-x /dev/null "$@" ) >/dev/null 2>&1; }
spg tank/ok           && ok "55 grant with destroy on the source passes"        || bad "55 grant with destroy on the source passes" ""
spg tank/nodestroy    && bad "55 missing destroy FAILS CLOSED" "returned 0"      || ok "55 missing destroy FAILS CLOSED (refuse, no widening)"
spg tank/sshfail      && bad "55 an ssh/zfs-allow failure FAILS CLOSED" "rc=0"   || ok "55 an ssh/zfs-allow failure FAILS CLOSED"
spg tank/ok tank/nodestroy && bad "55 one missing-destroy dataset among many FAILS CLOSED" "" || ok "55 one missing-destroy dataset among many FAILS CLOSED"
# the refusal names 'destroy' and does not propose widening beyond it.
msg="$( ( PATH="$SPG/bin:$PATH"; assert_source_prune_grant zfsbackup 10.0.0.9 22 /dev/null zfs-client-x /dev/null tank/nodestroy ) 2>&1 )"
{ printf '%s' "$msg" | grep -qi "does not hold 'destroy'" && ! printf '%s' "$msg" | grep -qiw 'mount'; } \
    && ok "55 the refusal names destroy and proposes no mount/widening" \
    || bad "55 the refusal names destroy and proposes no mount/widening" "$(printf '%s' "$msg"|tail -1)"

# REV-20260812-111 A: `destroy` alone is not enough. A source the identity can
# prune but cannot bookmark activates looking healthy and carries no continuity
# insurance -- refuse at activation, not at 03:00 on the night the common base
# ages out. Discriminating pair: the ONLY difference between tank/ok and
# tank/nobookmark is the bookmark permission, so a check that ignored it would
# pass both.
spg tank/nobookmark && bad "55 REV-111: destroy without bookmark FAILS CLOSED" "returned 0" \
                    || ok "55 REV-111: destroy without bookmark FAILS CLOSED"
spg tank/ok         && ok "55 REV-111: the same source WITH bookmark still passes (control)" \
                    || bad "55 REV-111: the same source WITH bookmark still passes (control)" ""
spg tank/ok tank/nobookmark && bad "55 REV-111: one un-bookmarkable source among many FAILS CLOSED" "" \
                            || ok "55 REV-111: one un-bookmarkable source among many FAILS CLOSED"
msg="$( ( PATH="$SPG/bin:$PATH"; assert_source_prune_grant zfsbackup 10.0.0.9 22 /dev/null zfs-client-x /dev/null tank/nobookmark ) 2>&1 )"
{ printf '%s' "$msg" | grep -qi "NOT 'bookmark'" \
  && printf '%s' "$msg" | grep -qi 'commit-scope' \
  && ! printf '%s' "$msg" | grep -qi 'zfs allow -u'; } \
    && ok "55 REV-111: the refusal names bookmark, points at --commit-scope, widens nothing" \
    || bad "55 REV-111: the refusal names bookmark, points at --commit-scope, widens nothing" "$(printf '%s' "$msg"|tail -1)"

# --- 55c. REV-20260812-111 B: atomic -r + managed source retention is refused ---
#
# An atomic (-r) relationship keeps NO bookmark -- both engines gate the bookmark
# path on RECURSIVE -ne 1 -- so combining it with managed source retention builds a
# relationship guaranteed to stop permanently once retention outruns the target
# (measured, REV-102 campaign legs B3/B4). The high-level layer never emits
# `recursive = atomic`, so the check reads the CANDIDATE about to be installed
# rather than trusting what this run generated.
ATOM="$WORK/atomicrec"; mkdir -p "$ATOM"
cat > "$ATOM/cand.conf" <<'EOF'
[dataset:tank/bk/plain]
	src          = zfsbackup@10.0.0.9:tank/plain
	recursive    = no

[dataset:tank/bk/flat]
	src          = zfsbackup@10.0.0.9:tank/flat
	recursive    = flat

[dataset:tank/bk/atomic]
	src          = zfsbackup@10.0.0.9:tank/atomic
	recursive    = atomic

[dataset:tank/bk/silent]
	src          = zfsbackup@10.0.0.9:tank/silent
EOF
ana() { ( assert_no_atomic_with_source_retention "$ATOM/cand.conf" "$@" ) >/dev/null 2>&1; }
ana tank/bk/plain  && ok "55c REV-111B: recursive = no passes"        || bad "55c REV-111B: recursive = no passes" ""
ana tank/bk/silent && ok "55c REV-111B: an absent recursive field passes (default no)" \
                   || bad "55c REV-111B: an absent recursive field passes (default no)" ""
# The discriminating control: flat is ALSO recursive, and it is explicitly allowed
# because -R keeps per-dataset bookmarks (measured, leg B5). A guard that refused
# "any recursion" would fail this and would be wrong.
ana tank/bk/flat   && ok "55c REV-111B: recursive = flat passes -- -R keeps bookmark insurance" \
                   || bad "55c REV-111B: recursive = flat passes -- -R keeps bookmark insurance" ""
ana tank/bk/atomic && bad "55c REV-111B: recursive = atomic FAILS CLOSED" "returned 0" \
                   || ok "55c REV-111B: recursive = atomic FAILS CLOSED"
ana tank/bk/plain tank/bk/atomic && bad "55c REV-111B: one atomic among many FAILS CLOSED" "" \
                                 || ok "55c REV-111B: one atomic among many FAILS CLOSED"
msg="$( ( assert_no_atomic_with_source_retention "$ATOM/cand.conf" tank/bk/atomic ) 2>&1 )"
{ printf '%s' "$msg" | grep -qi "recursive = atomic" \
  && printf '%s' "$msg" | grep -qi "recursive = flat" \
  && printf '%s' "$msg" | grep -qi "nothing was changed"; } \
    && ok "55c REV-111B: the refusal names the conflict, both resolutions, and that nothing changed" \
    || bad "55c REV-111B: the refusal names the conflict, both resolutions, and that nothing changed" "$(printf '%s' "$msg"|tail -1)"

# --- 55d. owner note 16 (2026-09-24): assert_no_foreign_source_pruner ---
#
# A DIFFERENT collector account (zfsbackup-<peer>) already holding `destroy` on a
# source dataset must refuse the installation of a second, independent source
# prune -- the two would delete each other's incremental bases while each run
# still reports success. The source's own plain `zfsbackup` account and a peer
# WITHOUT `destroy` do not count. Stub `zfs allow` output over ssh; no real host.
FSP="$WORK/foreignpruner"; mkdir -p "$FSP/bin"
cat > "$FSP/bin/ssh" <<'EOF'
#!/bin/sh
case "$*" in
  *"tank/a"*) printf '%b' '---- Permissions on tank/a ----\nLocal+Descendent permissions:\n\tuser zfsbackup-pve10 bookmark,destroy,hold,send,snapshot\n\tuser zfsbackup-me bookmark,destroy,snapshot\n\tuser zfsbackup destroy,snapshot\n' ;;
  *"tank/b"*) printf '%b' '---- Permissions on tank/b ----\nLocal+Descendent permissions:\n\tuser zfsbackup-me bookmark,destroy,snapshot\n\tuser zfsbackup destroy\n\tuser zfsbackup-other send,snapshot\n' ;;
  *"tank/c"*) exit 1 ;;
  *) : ;;
esac
EOF
chmod +x "$FSP/bin/ssh"
fsp() { ( PATH="$FSP/bin:$PATH"; assert_no_foreign_source_pruner zfsbackup-me 10.0.0.9 22 /dev/null zfs-client-x /dev/null "$@" ) >/dev/null 2>&1; }
fsp tank/b && ok "55d foreign-pruner: own account, the source's local zfsbackup and a peer without destroy do not count" \
           || bad "55d foreign-pruner: own account, the source's local zfsbackup and a peer without destroy do not count" ""
fsp tank/b tank/a && bad "55d foreign-pruner: a DIFFERENT peer account with destroy refuses the source prune (pve11 <- pve9b hdd/vm-disks, owner note 16)" "returned 0" \
                  || ok "55d foreign-pruner: a DIFFERENT peer account with destroy refuses the source prune (pve11 <- pve9b hdd/vm-disks, owner note 16)"
msg="$( ( PATH="$FSP/bin:$PATH"; assert_no_foreign_source_pruner zfsbackup-me 10.0.0.9 22 /dev/null zfs-client-x /dev/null tank/b tank/a ) 2>&1 )"
{ printf '%s' "$msg" | grep -qF "tank/a: zfsbackup-pve10" \
  && printf '%s' "$msg" | grep -qi "another collector can already DELETE"; } \
    && ok "55d foreign-pruner: the refusal names tank/a: zfsbackup-pve10 and the reason" \
    || bad "55d foreign-pruner: the refusal names tank/a: zfsbackup-pve10 and the reason" "$(printf '%s' "$msg"|tail -3)"
msg="$( ( PATH="$FSP/bin:$PATH"; assert_no_foreign_source_pruner zfsbackup-me 10.0.0.9 22 /dev/null zfs-client-x /dev/null tank/c ) 2>&1 )"
fsp tank/c && bad "55d foreign-pruner: an unreadable zfs allow fails closed" "returned 0" \
           || ok "55d foreign-pruner: an unreadable zfs allow fails closed"
printf '%s' "$msg" | grep -qi 'failed' \
    && ok "55d foreign-pruner: the ssh/zfs-allow failure message says failed" \
    || bad "55d foreign-pruner: the ssh/zfs-allow failure message says failed" "$(printf '%s' "$msg"|tail -2)"

# --- 56. REV-20260811-102 step 3: REMOTE source prune emission (pull relationship) ---
#
# emit_client_sections must also bound the tool-owned automated_ snapshots on the
# REMOTE source, over the same pinned SSH, with the INDEPENDENT (REV-106) source
# family, NON-recursive, and fully REGENERATED per activation so an endpoint switch
# moves it. Uses a FRESH profile dir (NOT the shared P9, which an earlier test
# deliberately contaminates with `recursive = yes` to prove reactivation ignores a
# changed profile) + emit9-style harness, with the SSH connection vars set so
# ssh_flags render realistically and gen-cron accepts the result.
P56="$WORK/step3prof"; mkdir -p "$P56/prof"
mkprof_copy "$P56/prof"
emit_src3() {   # <conf> <name> <host> <is_new>
    ( PROFILE_ROOT="$P56" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
      PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" LOAD_LABEL=pve9 \
      LOAD_ACCOUNT=zfsbackup LOAD_HOST="$3" LOAD_PORT=22 LOAD_KEYFILE=/dev/null \
      LOAD_ALIAS=pve9alias LOAD_ALIAS_KH=/dev/null LOAD_FLAGS="-K /dev/null" \
      PEER_SAVED_DATASETS="rpool/data" PROFILE_GFS=1 \
      MANAGED_DATASETS="" MANAGED_PRUNE_SCOPE="" \
      emit_client_sections "$1" "$2" "$4" ) 2>&1
}
S3="$WORK/step3.conf"; : > "$S3"
out=$(emit_src3 "$S3" s3c 10.7.7.1 1); rc=$?
# emission: remote source [prune:account@host:ds], non-recursive, with ssh_flags
if [ "$rc" -eq 0 ] \
        && grep -qxF '[prune:zfsbackup@10.7.7.1:rpool/data]' "$S3" \
        && awk '/^\[prune:zfsbackup@10.7.7.1:rpool\/data\]/{f=1;next} /^\[/{f=0} f' "$S3" | grep -q 'recursive    = no' \
        && awk '/^\[prune:zfsbackup@10.7.7.1:rpool\/data\]/{f=1;next} /^\[/{f=0} f' "$S3" | grep -q 'ssh_flags    = -K /dev/null'; then
    ok "56 step3: a remote source [prune:account@host:ds] is emitted, non-recursive, with ssh_flags"
else
    bad "56 step3: a remote source [prune:account@host:ds] is emitted, non-recursive, with ssh_flags" "rc=$rc file=$(cat "$S3")"
fi
# the source prune uses the INDEPENDENT src_ family, not the target's
if awk '/^\[prune:zfsbackup@10.7.7.1:rpool\/data\]/{f=1;next} /^\[/{f=0} f' "$S3" | grep -q 'use_template = profile__prof__src_keep_' \
        && grep -q '^\[template:profile__prof__src_keep_hourly\]' "$S3"; then
    ok "56 step3: the source prune references the INDEPENDENT src_ template family"
else
    bad "56 step3: the source prune references the INDEPENDENT src_ template family" "$(grep -E '^\[template:|use_template' "$S3")"
fi
# the SOURCE templates carry NO monitor_ fields: source-age monitoring of an
# ordinary backup relationship is the source host's business. (Since REV-152
# round 2 a remote-scope monitor IS possible over ssh; using it for a snaponly
# relationship's source is round 1, not this ordinary source retention.)
src_hourly="$(awk '/^\[template:profile__prof__src_keep_hourly\]/{f=1;next} /^\[/{f=0} f' "$S3")"
if [ -n "$src_hourly" ] && ! printf '%s' "$src_hourly" | grep -q 'monitor_'; then
    ok "56 step3: the SOURCE template family drops monitor_ fields (valid on a remote scope)"
else
    bad "56 step3: the SOURCE template family drops monitor_ fields" "src_hourly=[$src_hourly]"
fi
# 2026-10-12 (pve9b): an ORPHANED [template:profile__prof__src_keep_hourly] left by an
# older local relationship (with monitor fields, referenced by nothing) is REPLACED,
# not inherited -- every remote install with that profile died on it. Control: the
# same template REFERENCED by a section is left as it is.
S3o="$WORK/step3o.conf"
printf '[template:profile__prof__src_keep_hourly]\n\tprune_schedule = 21 * * * *\n\tpattern = automated_hourly\n\tretain = -H24\n\tmonitor_warn = 90m\n\tmonitor_crit = 150m\n' > "$S3o"
emit_src3 "$S3o" s3o 10.7.7.3 1 >/dev/null 2>&1
o_tpl="$(awk '/^\[template:profile__prof__src_keep_hourly\]/{f=1;next} /^\[/{f=0} f' "$S3o")"
S3k="$WORK/step3k.conf"
printf '[template:profile__prof__src_keep_hourly]\n\tprune_schedule = 21 * * * *\n\tpattern = automated_hourly\n\tretain = -H24\n\tmonitor_warn = 90m\n\tmonitor_crit = 150m\n\n[prune:other]\n\tuse_template = profile__prof__src_keep_hourly\n' > "$S3k"
emit_src3 "$S3k" s3k 10.7.7.4 1 >/dev/null 2>&1
k_tpl="$(awk '/^\[template:profile__prof__src_keep_hourly\]/{f=1;next} /^\[/{f=0} f' "$S3k")"
if [ "$(grep -c '^\[template:profile__prof__src_keep_hourly\]' "$S3o")" -eq 1 ] && ! printf '%s' "$o_tpl" | grep -q 'monitor_' \
   && printf '%s' "$k_tpl" | grep -q 'monitor_warn = 90m'; then
    ok "56 step3: an orphaned src_ template (monitors, used by nothing) is replaced; a referenced one is left as it is"
else
    bad "56 step3: orphaned src_ template" "orphan=[$o_tpl]" "kept=[$k_tpl]"
fi
# the COMPLETE config -- [defaults], the profile's rendered target templates, and
# the emitted stanzas (which already carry the src_ templates + the source prune) --
# is accepted by the REAL gen-cron.sh AND renders a delsnaps line against the remote
# source scope. Assembled the same way as the field-survival render test, because
# emit_client_sections alone does not write [defaults] or the TARGET templates
# (ensure_cron_config does that first in the real flow).
# One file now: split it, then render the templates half. The renderer takes a
# templates FILE, not a profile directory.
( PROFILE_ROOT="$P56"
  _t=$(mktemp); _d=$(mktemp); _p=$(mktemp); _e=$(mktemp); _L=$(mktemp)
  bash "$REPO/gen-cron.sh" --dump-tier-letters > "$_L"
  profile_split_one_file "$P56/prof.conf" "$_t" "$_d" "$_p" "$_e"
  profile_render_templates "$_t" prof "$WORK/s3tpl.conf" "" "$_L" ) || true
{ printf '[defaults]\n\thost_label = pve9\n\n'; cat "$WORK/s3tpl.conf"; cat "$S3"; } > "$WORK/s3full.conf"
s3_render="$(bash "$REPO/gen-cron.sh" -c "$WORK/s3full.conf" 2>"$WORK/s3.err")"; s3_rc=$?
if [ "$s3_rc" -eq 0 ]; then
    ok "56 step3: the complete config with the remote source prune is accepted by the REAL gen-cron.sh"
else
    bad "56 step3: the complete config with the remote source prune is accepted by the REAL gen-cron.sh" "$(tail -3 "$WORK/s3.err")"
fi
if printf '%s\n' "$s3_render" | grep -q 'delsnaps\.sh.*"zfsbackup@10.7.7.1:rpool/data" "automated_"'; then
    ok "56 step3: the rendered cron prunes the remote source scope with pattern automated_"
else
    bad "56 step3: the rendered cron prunes the remote source scope with pattern automated_" "$(printf '%s\n' "$s3_render" | grep delsnaps)"
fi
# endpoint switch MOVES the source prune to the new endpoint (its scope is
# topology-derived), leaving no stale [prune:<old account@host>] behind.
out=$(emit_src3 "$S3" s3c 10.7.7.2 0); rc=$?
if [ "$rc" -eq 0 ] \
        && grep -qxF '[prune:zfsbackup@10.7.7.2:rpool/data]' "$S3" \
        && ! grep -qF '[prune:zfsbackup@10.7.7.1:rpool/data]' "$S3"; then
    ok "56 step3: an endpoint switch moves the source prune, leaving no stale-endpoint scope"
else
    bad "56 step3: an endpoint switch moves the source prune, leaving no stale-endpoint scope" "rc=$rc file=$(cat "$S3")"
fi

# REV-20260811-107: re-activation must MOVE only topology (scope + ssh_flags) and
# PRESERVE the installed source-retention POLICY -- CONFIG v4 is runtime truth after
# CREATE, source and target independently editable. Discriminating regression:
R7="$WORK/step3rev107.conf"; : > "$R7"
srcsec() { awk -v h="[prune:$1]" '$0==h{f=1;next} /^\[/{f=0} f' "$R7"; }
emit_src3b() { emit_src3 "$R7" r7c "$1" "$2" >/dev/null 2>&1; }   # writes into $R7
emit_src3b 10.9.9.1 1   # CREATE at endpoint 1
# admin edits SOURCE retention ONLY: drop weekly+monthly from the source prune's
# use_template (a 6H/2D-style shortening), leaving TARGET at the full profile ladder.
sed -i '/^\[prune:zfsbackup@10.9.9.1:rpool\/data\]/,/^\[/{s/\(use_template = profile__prof__src_keep_hourly,profile__prof__src_keep_daily\),profile__prof__src_keep_weekly,profile__prof__src_keep_monthly/\1/}' "$R7"
before_src="$(srcsec 'zfsbackup@10.9.9.1:rpool/data' | grep use_template)"
emit_src3b 10.9.9.2 0   # ordinary endpoint change / re-activation
after_src="$(srcsec 'zfsbackup@10.9.9.2:rpool/data' | grep use_template)"
after_sshf="$(srcsec 'zfsbackup@10.9.9.2:rpool/data' | grep ssh_flags)"
# emit_src3 uses LOAD_LABEL=pve9; since 2026-09-08 the TARGET ladder is scoped
# to the landing path tank/backups/pve9/rpool/data, not to the peer root.
after_tgt="$(srcsec 'tank/backups/pve9/rpool/data' | grep use_template)"
# 1. the edited SOURCE policy survived the endpoint change (NOT regenerated)
if [ "$after_src" = "	use_template = profile__prof__src_keep_hourly,profile__prof__src_keep_daily" ]; then
    ok "56/107: re-activation PRESERVES the edited source retention (policy not regenerated)"
else
    bad "56/107: re-activation PRESERVES the edited source retention (policy not regenerated)" "before=[$before_src] after=[$after_src]"
fi
# 2. only topology moved: new scope + no stale endpoint + refreshed ssh_flags
if grep -qxF '[prune:zfsbackup@10.9.9.2:rpool/data]' "$R7" \
        && ! grep -qF '10.9.9.1' "$R7" \
        && printf '%s' "$after_sshf" | grep -q 'HostKeyAlias='; then
    ok "56/107: re-activation moves ONLY topology (scope + ssh_flags) to the new endpoint"
else
    bad "56/107: re-activation moves ONLY topology (scope + ssh_flags) to the new endpoint" "$(cat "$R7")"
fi
# 3. TARGET retention is untouched throughout
if [ "$after_tgt" = "	use_template = profile__prof__keep_hourly,profile__prof__keep_daily,profile__prof__keep_weekly,profile__prof__keep_monthly" ]; then
    ok "56/107: TARGET retention is unchanged by the source edit + re-activation"
else
    bad "56/107: TARGET retention is unchanged by the source edit + re-activation" "after=[$after_tgt]"
fi
# the flow reads SOURCE_PRUNE_EMITTED_DS to grant-check exactly the emitted datasets
out=$( ( PROFILE_ROOT="$P56" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
         PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" LOAD_LABEL=pve9 \
         LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.7.7.3 LOAD_PORT=22 LOAD_KEYFILE=/dev/null \
         LOAD_ALIAS=a LOAD_ALIAS_KH=/dev/null LOAD_FLAGS="-K /dev/null" \
         PEER_SAVED_DATASETS="rpool/data" PROFILE_GFS=1 MANAGED_DATASETS="" MANAGED_PRUNE_SCOPE=""
         emit_client_sections "$WORK/step3b.conf" s3d 1 >/dev/null 2>&1
         echo "EMITTED=[${SOURCE_PRUNE_EMITTED_DS[*]}]" ) 2>&1 )
case "$out" in
    *"EMITTED=[rpool/data]"*) ok "56 step3: emit records the source datasets for the flow's fail-closed grant check" ;;
    *) bad "56 step3: emit records the source datasets for the flow's fail-closed grant check" "$out" ;;
esac

fi   # === end of full-suite-only sections; the retention group below is L0-targetable ===

if want retention; then
# ============================================================================
# RETENTION GROUP (REV-102 / REV-108 / REV-110 source-retention audit).
# Self-contained: builds its own profile fixture here, so `--section retention`
# never depends on state produced by the skipped sections above (REV-109 4.3).
# Runs both standalone (targeted) and as part of the full suite.
# ============================================================================
RP56="$WORK/retprof"; mkdir -p "$RP56/prof"
mkprof_copy "$RP56/prof"

# --- 57. REV-20260811-102 step 5: audit-source-retention (read-only, no silent repair) ---
#
# Relationships installed BEFORE step 3 have a [dataset:]/[prune:target] but no
# bounded source [prune:account@host:ds]. The audit must, read-only, name exactly
# those and NOT touch the config; and report nothing once the source prune exists.
# read_server_conf and load_client_and_connection carry endpoint machinery this unit
# does not exercise, so they are stubbed to the fixture endpoint.
A5="$WORK/audit5"; mkdir -p "$A5/clients"
cat > "$A5/clients/c1.conf" <<'EOF'
CLIENT_NAME=c1
STATE=active
EOF
# a config that pulls rpool/data but carries NO source prune for it. The audit keys the
# source scope off the INSTALLED [dataset:] src, so the header path must match
# client_local_path = PEER_SAVED_TARGET/LOAD_LABEL/ds = tank/backups/c1/rpool/data.
cat > "$A5/jobs.conf" <<'EOF'
[defaults]
	host_label = h
[dataset:tank/backups/c1/rpool/data]
	# managed-by: zfs-backup.sh client=c1
	use_template = profile__default__standard_hourly
	src          = zfsbackup@10.5.5.5:rpool/data
	flags        = -K /dev/null
	pair_label   = c1
	notify       = c1-data
[prune:tank/backups/c1]
	# managed-by: zfs-backup.sh client=c1
	use_template = profile__default__keep_hourly
	gfs          = yes
	gfs_pattern  = automated_
	recursive    = yes
	pair_label   = c1
	notify       = c1
EOF
# F3: the audit decides "bounded" from EFFECTIVE retention -- the config rendered
# through gen-cron -- not from a [prune:] header. A gen-cron stub lets this test
# control exactly what the render contains for the source scope, so the decision rule
# (delsnaps-for-scope present?) is exercised directly, including the case where the
# header exists but resolves to no bounded prune. The real-gen-cron delsnaps ARGUMENT
# format the audit greps for is separately pinned by section 56.
GC5="$A5/gencron-stub.sh"
cat > "$GC5" <<'EOF'
#!/usr/bin/env bash
# ignores its -c arg; emits whatever render fixture the test staged
cat "$GENCRON_RENDER"
EOF
chmod +x "$GC5"
A5_RENDER="$A5/render.crontab"
audit5() {  # runs the read-only audit against the fixture, render controlled by $A5_RENDER
    GENCRON_RENDER="$A5_RENDER" bash -c "source '$ZFSBACKUP'
        read_server_conf() { CRON_CONFIG='$A5/jobs.conf'; }
        load_client_and_connection() { LOAD_ACCOUNT=zfsbackup; LOAD_HOST=10.5.5.5; LOAD_PORT=22; LOAD_KEYFILE=/dev/null; LOAD_ALIAS=a; LOAD_ALIAS_KH=/dev/null; LOAD_LABEL=c1; PEER_SAVED_DATASETS=rpool/data; PEER_SAVED_MODE=backup; PEER_SAVED_TARGET=tank/backups; }
        GENCRON='$GC5' CLIENTS_DIR='$A5/clients' SCRIPT_DIR='$A5' cmd_audit_source_retention" 2>&1
}
# render fixture WITHOUT a delsnaps for the source scope (unbounded / pre-step-3)
: > "$A5_RENDER"
md5_before="$(md5sum "$A5/jobs.conf" | awk '{print $1}')"
out="$(audit5)"; rc=$?
md5_after="$(md5sum "$A5/jobs.conf" | awk '{print $1}')"
# 1. names the missing source prune, counts it, and is read-only (no mutation)
if [ "$rc" -eq 0 ] \
        && printf '%s' "$out" | grep -qE 'without bounded source retention: +1' \
        && printf '%s' "$out" | grep -qF '[prune:zfsbackup@10.5.5.5:rpool/data]' \
        && printf '%s' "$out" | grep -qi 'READ-ONLY' \
        && [ "$md5_before" = "$md5_after" ]; then
    ok "57 step5: audit names the missing source retention and does NOT touch the config"
else
    bad "57 step5: audit names the missing source retention and does NOT touch the config" "rc=$rc md5eq=$([ "$md5_before" = "$md5_after" ] && echo y || echo N) out=$out"
fi
# 2. F3 NEGATIVE CONTROL: add the exact [prune:<scope>] HEADER to the config, but the
#    render STILL emits no delsnaps for that scope (header present, effectively
#    unbounded). The audit must NOT report it safe -- header existence is not proof.
cat >> "$A5/jobs.conf" <<'EOF'
[prune:zfsbackup@10.5.5.5:rpool/data]
	# managed-by: zfs-backup.sh client=c1
	use_template = profile__default__src_keep_hourly
	recursive    = no
	ssh_flags    = -K /dev/null
	pair_label   = c1
	notify       = c1-src-data
EOF
out="$(audit5)"; rc=$?
if [ "$rc" -eq 0 ] \
        && printf '%s' "$out" | grep -qE 'without bounded source retention: +1' \
        && ! printf '%s' "$out" | grep -qi 'nothing to add'; then
    ok "57 step5 (F3): a [prune:] header that renders no bounded delsnaps is NOT reported safe"
else
    bad "57 step5 (F3): a [prune:] header that renders no bounded delsnaps is NOT reported safe" "rc=$rc out=$out"
fi
# 3. F3 RESIDUAL negative control: the render carries a `delsnaps -B` BOOKMARK cleanup
#    for the exact scope. It mentions delsnaps + the scope but deletes bookmarks, not
#    the managed automated_hourly_ snapshots -> audit must STILL report missing.
printf '31 4 * * * e=$(mktemp); /x/delsnaps.sh -B -K /dev/null "zfsbackup@10.5.5.5:rpool/data" "automated_" -d30 2>"$e"\n' > "$A5_RENDER"
out="$(audit5)"; rc=$?
if [ "$rc" -eq 0 ] \
        && printf '%s' "$out" | grep -qE 'without bounded source retention: +1' \
        && ! printf '%s' "$out" | grep -qi 'nothing to add'; then
    ok "57 step5 (F3res): a bookmark-only (delsnaps -B) job for the scope is NOT bounded"
else
    bad "57 step5 (F3res): a bookmark-only (delsnaps -B) job for the scope is NOT bounded" "rc=$rc out=$out"
fi
# 4. F3 RESIDUAL negative control: the render prunes an UNRELATED prefix (manual_) at
#    the exact scope. It bounds a different family, not automated_hourly_ -> still missing.
printf '30 * * * * e=$(mktemp); /x/delsnaps.sh -K /dev/null -G "zfsbackup@10.5.5.5:rpool/data" "manual_" -H24 2>"$e"\n' > "$A5_RENDER"
out="$(audit5)"; rc=$?
if [ "$rc" -eq 0 ] \
        && printf '%s' "$out" | grep -qE 'without bounded source retention: +1' \
        && ! printf '%s' "$out" | grep -qi 'nothing to add'; then
    ok "57 step5 (F3res): a snapshot prune of an unrelated prefix is NOT bounded"
else
    bad "57 step5 (F3res): a snapshot prune of an unrelated prefix is NOT bounded" "rc=$rc out=$out"
fi
# 5. bounded: a snapshot prune whose pattern COVERS the managed automated_hourly_
#    family with finite retention -> audit reports nothing to add (idempotent).
printf '0 * * * * /x/snapget.sh -m "automated_hourly_" -A -L c1 "zfsbackup@10.5.5.5:rpool/data" tank/backups/c1/rpool/data\n30 * * * * e=$(mktemp); /x/delsnaps.sh -K /dev/null -G "zfsbackup@10.5.5.5:rpool/data" "automated_" -H24 -D7 2>"$e"\n' > "$A5_RENDER"
out="$(audit5)"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -qi 'nothing to add'; then
    ok "57 step5: audit reports nothing to add once a managed-prefix bounded prune renders (idempotent)"
else
    bad "57 step5: audit reports nothing to add once a managed-prefix bounded prune renders" "rc=$rc out=$out"
fi

# --- 57b. F4/F5: --apply is a NARROW retrofit (add only missing source retention),
#     proven against a REAL profile + REAL gen-cron, with the grant gate and install
#     stubbed. Build a valid pre-step-3 "installed" config by generating a full client
#     config and stripping its source prune, then --apply must re-add ONLY the source
#     prune while leaving [dataset:] src (topology) and target prune byte-identical. ---
AP="$WORK/apply5"; mkdir -p "$AP/clients"
# generate a full valid client config (dataset + target prune + source prune + templates)
( PROFILE_ROOT="$RP56" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
  PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" LOAD_LABEL=pve9 \
  LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.7.7.1 LOAD_PORT=22 LOAD_KEYFILE=/dev/null \
  LOAD_ALIAS=a LOAD_ALIAS_KH=/dev/null LOAD_FLAGS="-K /dev/null" \
  PEER_SAVED_DATASETS="rpool/data" PROFILE_GFS=1 MANAGED_DATASETS="" MANAGED_PRUNE_SCOPE="" \
  emit_client_sections "$AP/full.conf" apc 1 ) >/dev/null 2>&1
( PROFILE_ROOT="$RP56"
  _t=$(mktemp); _d=$(mktemp); _p=$(mktemp); _e=$(mktemp); _L=$(mktemp)
  bash "$REPO/gen-cron.sh" --dump-tier-letters > "$_L"
  profile_split_one_file "$RP56/prof.conf" "$_t" "$_d" "$_p" "$_e"
  profile_render_templates "$_t" prof "$AP/tpl.conf" "" "$_L" ) || true
# assemble the "installed" config, then STRIP the source prune section + its src_
# templates to simulate a relationship installed BEFORE step 3
{ printf '[defaults]\n\thost_label = pve9\n\n'; cat "$AP/tpl.conf"; cat "$AP/full.conf"; } > "$AP/installed.raw"
awk '
  /^\[prune:zfsbackup@/{skip=1}
  /^\[template:profile__prof__src_/{skip=1}
  /^\[/{ if ($0 !~ /^\[prune:zfsbackup@/ && $0 !~ /^\[template:profile__prof__src_/) skip=0 }
  !skip{print}
' "$AP/installed.raw" > "$AP/jobs.conf"
cat > "$AP/clients/apc.conf" <<'EOF'
CLIENT_NAME=apc
STATE=active
EOF
inst_src_before="$(awk '/^\[dataset:/{f=1} /^\[prune:/{f=0} f&&/src /' "$AP/jobs.conf")"
apply5() {  # <grantrc> <loaded-host> : runs --apply with a controllable endpoint + grant
    local grantrc="$1" loadhost="$2"
    ( PROFILE_ROOT="$RP56" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
      bash -c "source '$ZFSBACKUP'
        read_server_conf() { CRON_CONFIG='$AP/jobs.conf'; }
        load_client_and_connection() { LOAD_ACCOUNT=zfsbackup; LOAD_HOST=$loadhost; LOAD_PORT=22; LOAD_KEYFILE=/dev/null; LOAD_ALIAS=a; LOAD_ALIAS_KH=/dev/null; LOAD_FLAGS='-K /dev/null'; LOAD_LABEL=pve9; PEER_SAVED_MODE=backup; PEER_SAVED_TARGET='tank/backups'; PEER_SAVED_DATASETS=rpool/data; }
        assert_source_prune_grant() { return $grantrc; }
        show_activation_proposal() { return 0; }
        assert_cron_config_matches_installed() { return 0; }
        assert_no_foreign_managed_block() { return 0; }
        assert_target_block_not_clobbered() { return 0; }
        assert_config_readable_by_target() { return 0; }
        atomic_replace_and_install() { cp \"\$2\" \"\$1\"; }
        GENCRON='$REPO/gen-cron.sh' PROFILE_ROOT='$RP56' PROFILE_ACTIVE=prof PROFILE_LOADED='' \
          CLIENTS_DIR='$AP/clients' SCRIPT_DIR='$AP' cmd_audit_source_retention --apply --yes" 2>&1 )
}
# 4. F5 REFUSAL: endpoints agree, but the grant check fails -> non-zero, byte-identical
md5_ap_before="$(md5sum "$AP/jobs.conf" | awk '{print $1}')"
out="$(apply5 1 10.7.7.1)"; rc=$?
md5_ap_after="$(md5sum "$AP/jobs.conf" | awk '{print $1}')"
if [ "$rc" -ne 0 ] && [ "$md5_ap_before" = "$md5_ap_after" ]; then
    ok "57b step5 (F5): --apply with a failing grant check installs nothing (config byte-identical)"
else
    bad "57b step5 (F5): --apply with a failing grant check installs nothing" "rc=$rc md5eq=$([ "$md5_ap_before" = "$md5_ap_after" ] && echo y || echo N) out=$out"
fi
# 5. F4 DISCRIMINATING REGRESSION: the client's current endpoint (10.9.9.9) DIFFERS
#    from the installed [dataset:] src (10.7.7.1). The retrofit must NOT opportunistically
#    repair topology -- it refuses, names the mismatch, and changes nothing.
md5_ap_before="$(md5sum "$AP/jobs.conf" | awk '{print $1}')"
out="$(apply5 0 10.9.9.9)"; rc=$?
md5_ap_after="$(md5sum "$AP/jobs.conf" | awk '{print $1}')"
if [ "$rc" -ne 0 ] \
        && [ "$md5_ap_before" = "$md5_ap_after" ] \
        && printf '%s' "$out" | grep -qiE 'disagree|reconcile'; then
    ok "57b step5 (F4): --apply refuses when client endpoint disagrees with installed src (no topology repair)"
else
    bad "57b step5 (F4): --apply refuses when client endpoint disagrees with installed src" "rc=$rc md5eq=$([ "$md5_ap_before" = "$md5_ap_after" ] && echo y || echo N) out=$out"
fi
# 6. F4 SUCCESS: endpoints agree, grant OK -> a bounded source prune is ADDED at the
#    INSTALLED endpoint, and the [dataset:] src (topology) is byte-identical (NOT rewritten)
out="$(apply5 0 10.7.7.1)"; rc=$?
inst_src_after="$(awk '/^\[dataset:/{f=1} /^\[prune:/{f=0} f&&/src /' "$AP/jobs.conf")"
new_render="$(bash "$REPO/gen-cron.sh" -c "$AP/jobs.conf" 2>/dev/null)"
if [ "$rc" -eq 0 ] \
        && grep -qF '[prune:zfsbackup@10.7.7.1:rpool/data]' "$AP/jobs.conf" \
        && printf '%s\n' "$new_render" | grep -q 'delsnaps\.sh.*"zfsbackup@10.7.7.1:rpool/data"' \
        && [ "$inst_src_after" = "$inst_src_before" ] \
        && printf '%s' "$inst_src_before" | grep -qF '10.7.7.1'; then
    ok "57b step5 (F4): --apply adds a bounded source prune and leaves [dataset:] src topology byte-identical"
else
    bad "57b step5 (F4): --apply adds a bounded source prune and leaves [dataset:] src topology byte-identical" \
        "rc=$rc src_before=[$inst_src_before] src_after=[$inst_src_after] hassrcprune=$(grep -cF '[prune:zfsbackup@10.7.7.1:rpool/data]' "$AP/jobs.conf")"
fi

# --- 58. REV-20260811-108: the audit must NOT take source-retention ownership of a
#     PASSIVE external-snapshot relationship (installed transfer flags carry -e). Such a
#     relationship consumes externally-owned snapshots; adding a source prune would take
#     destructive ownership. It must be reported as intentionally outside ownership,
#     never entered into the "missing" set, and --apply must leave it byte-identical
#     with no destroy-grant requirement. ---
A8="$WORK/audit8"; mkdir -p "$A8/clients"
cat > "$A8/clients/p1.conf" <<'EOF'
CLIENT_NAME=p1
STATE=active
EOF
GC8="$A8/gencron-stub.sh"; cp "$GC5" "$GC8" 2>/dev/null || { printf '#!/usr/bin/env bash\ncat "$GENCRON_RENDER"\n' > "$GC8"; }
chmod +x "$GC8"
A8_RENDER="$A8/render.crontab"; : > "$A8_RENDER"   # no source delsnaps rendered
# passive [dataset:] -- transfer flags carry -e -- and NO source prune
write_a8() {  # <flags line value>
    cat > "$A8/jobs.conf" <<EOF
[defaults]
	host_label = h
[dataset:tank/backups/p1/rpool/data]
	# managed-by: zfs-backup.sh client=p1
	use_template = profile__default__standard_hourly
	src          = zfsbackup@10.6.6.6:rpool/data
	flags        = $1
	pair_label   = p1
	notify       = p1-data
[prune:tank/backups/p1]
	# managed-by: zfs-backup.sh client=p1
	use_template = profile__default__keep_hourly
	gfs          = yes
	gfs_pattern  = automated_
	recursive    = yes
	pair_label   = p1
	notify       = p1
EOF
}
audit8() {  # <--apply?> : runs the audit against the passive fixture
    GENCRON_RENDER="$A8_RENDER" bash -c "source '$ZFSBACKUP'
        read_server_conf() { CRON_CONFIG='$A8/jobs.conf'; }
        load_client_and_connection() { LOAD_ACCOUNT=zfsbackup; LOAD_HOST=10.6.6.6; LOAD_PORT=22; LOAD_KEYFILE=/dev/null; LOAD_ALIAS=a; LOAD_ALIAS_KH=/dev/null; LOAD_LABEL=p1; PEER_SAVED_DATASETS=rpool/data; PEER_SAVED_MODE=backup; PEER_SAVED_TARGET=tank/backups; }
        assert_source_prune_grant() { echo GRANT-CALLED >&2; return 0; }
        GENCRON='$GC8' CLIENTS_DIR='$A8/clients' SCRIPT_DIR='$A8' cmd_audit_source_retention ${1:-}" 2>&1
}
# 1. passive (-e) relationship is reported outside ownership, NOT missing, read-only
write_a8 "-e -K /dev/null"
md5_before="$(md5sum "$A8/jobs.conf" | awk '{print $1}')"
out="$(audit8)"; rc=$?
md5_after="$(md5sum "$A8/jobs.conf" | awk '{print $1}')"
if [ "$rc" -eq 0 ] \
        && printf '%s' "$out" | grep -qE 'passive \(-e, not owned\): +1$' \
        && printf '%s' "$out" | grep -qE 'without bounded source retention: +0$' \
        && printf '%s' "$out" | grep -qi 'outside source-retention ownership' \
        && [ "$md5_before" = "$md5_after" ]; then
    ok "58 REV-108: a passive (-e) source is reported outside ownership, not missing (read-only)"
else
    bad "58 REV-108: a passive (-e) source is reported outside ownership, not missing" "rc=$rc md5eq=$([ "$md5_before" = "$md5_after" ] && echo y || echo N) out=$out"
fi
# 2. --apply on a passive-only config touches nothing and never invokes the grant check
md5_before="$(md5sum "$A8/jobs.conf" | awk '{print $1}')"
out="$(audit8 --apply)"; rc=$?
md5_after="$(md5sum "$A8/jobs.conf" | awk '{print $1}')"
if [ "$rc" -eq 0 ] \
        && [ "$md5_before" = "$md5_after" ] \
        && ! printf '%s' "$out" | grep -q 'GRANT-CALLED'; then
    ok "58 REV-108: --apply leaves a passive relationship byte-identical, no destroy-grant check"
else
    bad "58 REV-108: --apply leaves a passive relationship byte-identical, no destroy-grant check" "rc=$rc md5eq=$([ "$md5_before" = "$md5_after" ] && echo y || echo N) out=$out"
fi
# 3. NEGATIVE CONTROL (evidence #4): the SAME fixture WITHOUT -e is a managed relationship
#    and IS flagged missing -- proving the -e flag is the discriminator, not the shape.
write_a8 "-K /dev/null"
out="$(audit8)"; rc=$?
if [ "$rc" -eq 0 ] \
        && printf '%s' "$out" | grep -qE 'passive \(-e, not owned\): +0$' \
        && printf '%s' "$out" | grep -qE 'without bounded source retention: +1$' \
        && printf '%s' "$out" | grep -qF '[prune:zfsbackup@10.6.6.6:rpool/data]'; then
    ok "58 REV-108: the same relationship WITHOUT -e is managed and flagged missing (discriminator control)"
else
    bad "58 REV-108: the same relationship WITHOUT -e is managed and flagged missing" "rc=$rc out=$out"
fi

# --- 59. REV-20260811-110: managed-prefix lookup must be relationship-EXACT ---
#
# managed_source_prefix_for_scope must associate a scope with ITS OWN snapget -m prefix
# via an exact quoted-argument match, not a substring test. Two neighbouring scopes
# where one is a textual prefix of the other (rpool/data vs rpool/data2) must not
# cross-associate -- with the colliding neighbour rendered FIRST, a substring test
# deterministically picks the wrong prefix. Pure helper-level check (L0).
R110="$WORK/rev110.render"
cat > "$R110" <<'EOF'
0 * * * * /x/snapget.sh -m "other_" -A -L b "zfsbackup@10.5.5.5:rpool/data2" tank/backups/b/rpool/data2
0 * * * * /x/snapget.sh -m "automated_hourly_" -A -L a "zfsbackup@10.5.5.5:rpool/data" tank/backups/a/rpool/data
30 * * * * e=$(mktemp); /x/delsnaps.sh -G "zfsbackup@10.5.5.5:rpool/data2" "other_" -H24 2>"$e"
EOF
p_data="$( ( source "$ZFSBACKUP"; managed_source_prefix_for_scope "$R110" "zfsbackup@10.5.5.5:rpool/data" ) )"
p_data2="$( ( source "$ZFSBACKUP"; managed_source_prefix_for_scope "$R110" "zfsbackup@10.5.5.5:rpool/data2" ) )"
if [ "$p_data" = "automated_hourly_" ] && [ "$p_data2" = "other_" ]; then
    ok "59 REV-110: each scope is associated with its OWN -m prefix (exact, not substring)"
else
    bad "59 REV-110: each scope is associated with its OWN -m prefix (exact, not substring)" "data=[$p_data] data2=[$p_data2]"
fi
# evidence #5: a delsnaps that bounds ONLY the neighbour (data2/other_) must NOT make the
# requested relationship (data/automated_hourly_) safe; data2 itself IS bounded.
data_bounded=no; data2_bounded=no
( source "$ZFSBACKUP"; source_scope_is_bounded "$R110" "zfsbackup@10.5.5.5:rpool/data" ) && data_bounded=yes
( source "$ZFSBACKUP"; source_scope_is_bounded "$R110" "zfsbackup@10.5.5.5:rpool/data2" ) && data2_bounded=yes
if [ "$data_bounded" = no ] && [ "$data2_bounded" = yes ]; then
    ok "59 REV-110: a prune bounding only the neighbour does not make the requested relationship safe"
else
    bad "59 REV-110: a prune bounding only the neighbour does not make the requested relationship safe" "data_bounded=$data_bounded data2_bounded=$data2_bounded"
fi

# --- 60. rendered profile artifacts must not be left in $TMPDIR ---------------
#
# load_active_profile allocates three mktemp files and, until this section
# existed, never removed them. Measured on pve0 2026-08-14: 1824 rendered-profile
# copies in /tmp, ~1800 per full run of THIS suite, because the suite drives its
# profile loads inside `( ... )` subshells and each one leaked its three.
#
# The check is hermetic rather than a /tmp diff: every case runs with TMPDIR
# pointed at its own empty directory, so "left nothing behind" is `ls` on that
# directory and cannot be confused by another process's temporary files. mktemp
# honours TMPDIR, which is what makes the isolation real.
#
# TMPDIR is EXPORTED, not merely assigned. mktemp is an external binary and reads
# it from the environment, so a plain `TMPDIR=...` in the subshell leaves it
# writing to the real /tmp and every case here passes for the wrong reason. The
# positive control below is what caught that while this section was written.
LK="$WORK/leak"
mkdir -p "$LK/root" "$LK/tmp"
mkprof_copy "$LK/root/prof"
# A profile that is COMPLETE (so it gets past the completeness check and reaches
# lib-profile.sh's own mktemp'd schema dump) but INVALID: `src` is
# relationship-owned and refused at the profile boundary.
mkprof_copy "$LK/root/bad"
mkprof_add "$LK/root/bad" '[dataset]' '	src = zfsbackup@nope:x'

lk_env() {   # <profile name> <command...>  -- PROFILE_ROOT is always $LK/root
    local prof="$1"; shift
    PROFILE_ROOT="$LK/root" PROFILE_ACTIVE="$prof" PROFILE_LOADED="" GENCRON="$REPO/gen-cron.sh" \
    PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" LOAD_LABEL=10.7.7.8 \
    LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.7.7.8 LOAD_FLAGS="-K /dev/null" \
    PEER_SAVED_DATASETS="rpool/data" MANAGED_DATASETS="" MANAGED_PRUNE_SCOPE="" \
    PROFILE_GFS=1 "$@"
}
lk_conf() { printf '[defaults]\n\thost_label = lktest\n' > "$1"; }

# Guard the harness itself. Every case below hides the body's output, so a body
# that never ran would leave an empty TMPDIR and pass -- which is exactly what
# the first version of this section did (lk_env passed the profile root on to
# the command as an argument, so nothing was ever emitted). Prove ONCE, loudly,
# that this env really drives a profile load and a real emission.
lk_conf "$LK/probe.conf"
lk_env prof emit_client_sections "$LK/probe.conf" lkp 1 >/dev/null 2>&1
if grep -q 'profile__prof__' "$LK/probe.conf"; then
    ok "60: harness control -- lk_env really loads the profile and emits from it"
else
    bad "60: harness control -- lk_env really loads the profile and emits from it" \
        "no profile__prof__ section in the emitted config; every case below would pass vacuously"
fi

# 1. the ordinary path: one load, one emission, nothing left behind.
lk_conf "$LK/one.conf"
n="$(rm -rf "$LK/tmp/one"; mkdir -p "$LK/tmp/one"
     ( export TMPDIR="$LK/tmp/one"; lk_env prof emit_client_sections "$LK/one.conf" lkc 1 ) >/dev/null 2>&1
     find "$LK/tmp/one" -mindepth 1 | wc -l | tr -d ' ')"
if [ "$n" = 0 ]; then
    ok "60: a profile-loading run leaves no file in TMPDIR"
else
    bad "60: a profile-loading run leaves no file in TMPDIR" "$n entr(ies) left: $(ls -1 "$LK/tmp/one" | tr '\n' ' ')"
fi

# 2. POSITIVE CONTROL. The same body with the release defeated must leave the
#    rendered artifacts behind -- otherwise case 1 proves only that the check
#    cannot see.
#
#    The count is derived, not typed. It was the literal 3, and the day the
#    profile gained a FOURTH rendered artifact (the shared [excluded:] sections,
#    which compose differently from templates and so cannot share their file)
#    this control failed for a reason that had nothing to do with leaking. A
#    control that has to be edited whenever the thing it watches grows will
#    eventually be edited without being understood.
n="$(rm -rf "$LK/tmp/ctl"; mkdir -p "$LK/tmp/ctl"
     ( export TMPDIR="$LK/tmp/ctl"
       profile_release_tmp() { :; }; _profile_arm_release() { :; }
       lk_env prof emit_client_sections "$LK/one.conf" lkc 1 ) >/dev/null 2>&1
     find "$LK/tmp/ctl" -mindepth 1 | wc -l | tr -d ' ')"
want_leak="$(grep -cE '^[[:space:]]*PROFILE_[A-Z_]+FILE=\$\(mktemp\)' "$REPO/zfs-backup.sh")"
if [ "$n" = "$want_leak" ] && [ "$want_leak" -gt 0 ]; then
    ok "60: control -- with the release defeated the same run leaks every rendered artifact ($want_leak) (the check discriminates)"
else
    bad "60: control -- with the release defeated the same run leaks every rendered artifact" "left=$n, artefaktow renderowania=$want_leak"
fi

# 3. TWO loads in one shell. A trap alone cannot fix this: it fires once, on the
#    LAST allocation, and the first three would survive. Pins the release that
#    load_active_profile does before it re-renders.
lk_conf "$LK/two.conf"
n="$(rm -rf "$LK/tmp/two"; mkdir -p "$LK/tmp/two"
     ( export TMPDIR="$LK/tmp/two"
       lk_env prof ensure_cron_config "$LK/two.conf" 1 1
       lk_env prof emit_client_sections "$LK/two.conf" lkc 1 ) >/dev/null 2>&1
     find "$LK/tmp/two" -mindepth 1 | wc -l | tr -d ' ')"
if [ "$n" = 0 ]; then
    ok "60: two loads in one shell leave nothing (the re-render releases the first set)"
else
    bad "60: two loads in one shell leave nothing" "$n entr(ies) left: $(ls -1 "$LK/tmp/two" | tr '\n' ' ')"
fi

# 4. The `die` path. zfs-backup.sh dies in several places after these files are
#    allocated, so a delete at the end of the happy path would not have been a
#    fix at all. `die` exits, which is what the EXIT trap is for.
n="$(rm -rf "$LK/tmp/die"; mkdir -p "$LK/tmp/die"
     ( export TMPDIR="$LK/tmp/die"
       lk_env prof load_active_profile
       die "simulated post-load failure" ) >/dev/null 2>&1
     find "$LK/tmp/die" -mindepth 1 | wc -l | tr -d ' ')"
if [ "$n" = 0 ]; then
    ok "60: a die() after the profile is loaded still leaves nothing"
else
    bad "60: a die() after the profile is loaded still leaves nothing" "$n entr(ies) left: $(ls -1 "$LK/tmp/die" | tr '\n' ' ')"
fi

# 5. lib-profile.sh's own mktemp'd schema dump, on the path that FAILS
#    validation -- the branch where a leak would be easiest to miss, because the
#    run is already on its way to dying.
n="$(rm -rf "$LK/tmp/inv"; mkdir -p "$LK/tmp/inv"
     ( export TMPDIR="$LK/tmp/inv"
       lk_env bad load_active_profile ) >/dev/null 2>&1
     find "$LK/tmp/inv" -mindepth 1 | wc -l | tr -d ' ')"
if [ "$n" = 0 ]; then
    ok "60: a profile REFUSED by the boundary leaves no schema dump behind (lib-profile.sh)"
else
    bad "60: a profile REFUSED by the boundary leaves no schema dump behind" "$n entr(ies) left: $(ls -1 "$LK/tmp/inv" | tr '\n' ' ')"
fi
# and the refusal is the reason it stopped, not some unrelated failure. Without
# this, a typo in the fixture path makes case 5 pass by dying at the
# completeness check, before lib-profile.sh's mktemp is ever reached -- which is
# how the first version of it passed.
out="$( ( lk_env bad load_active_profile ) 2>&1 )"
if printf '%s' "$out" | grep -q "relationship-owned"; then
    ok "60: control -- that profile is refused for the boundary reason, not an unrelated one"
else
    bad "60: control -- that profile is refused for the boundary reason" "out=$out"
fi

# 6. A real EXECUTED invocation, not a sourced function: the process lifetime a
#    host actually sees. Until 2026-10-14 this was migrate-profile dying at its
#    prompt; that verb is gone (X27). list-profiles --json is the executed path
#    that loads and RENDERS a profile (the mktemp-heavy part) with no zfs and no
#    root -- the die() path itself is pinned by case 5 above.
mkdir -p "$LK/clients"
rm -rf "$LK/tmp/exec"; mkdir -p "$LK/tmp/exec"
xout="$(TMPDIR="$LK/tmp/exec" PROFILE_ROOT="$LK/root" PROFILE_ACTIVE=prof \
        CRON_CONFIG="$LK/no-such-jobs.conf" CLIENTS_DIR="$LK/clients" SERVER_CONF="$LK/no-such.conf" \
        bash "$ZFSBACKUP" list-profiles --json </dev/null 2>&1)"
n="$(find "$LK/tmp/exec" -mindepth 1 | wc -l | tr -d ' ')"
# the discriminator: it must have RENDERED a profile, not returned before loading one.
if [ "$n" = 0 ] && printf '%s' "$xout" | grep -q '"valid":true'; then
    ok "60: an executed zfs-backup.sh invocation that renders a profile leaves nothing in TMPDIR"
else
    bad "60: an executed zfs-backup.sh invocation that renders a profile leaves nothing in TMPDIR" \
        "$n entr(ies) left: $(ls -1 "$LK/tmp/exec" | tr '\n' ' ')" "out=$xout"
fi

# 7. Arming is decided by BASHPID, never by `trap -p`.
#
#    Measured on bash 5.1.4: inside a subshell `trap -p EXIT` reports an
#    ANCESTOR's action string although that trap is not armed there. The first
#    version of the fix used `trap -p` to avoid clobbering a foreign owner,
#    therefore read this suite's own parent trap in every subshell, declined to
#    arm, and leaked exactly as before. This pins the discriminator: a subshell
#    running under an ancestor EXIT trap must STILL release.
n="$(rm -rf "$LK/tmp/anc"; mkdir -p "$LK/tmp/anc"
     ( export TMPDIR="$LK/tmp/anc"
       trap 'echo ancestor-action >/dev/null' EXIT   # armed in THIS shell...
       ( lk_env prof load_active_profile )           # ...but not in this one
     ) >/dev/null 2>&1
     find "$LK/tmp/anc" -mindepth 1 | wc -l | tr -d ' ')"
if [ "$n" = 0 ]; then
    ok "60: a subshell under an ancestor EXIT trap still releases (BASHPID, not trap -p)"
else
    bad "60: a subshell under an ancestor EXIT trap still releases (BASHPID, not trap -p)" \
        "$n entr(ies) left: $(ls -1 "$LK/tmp/anc" | tr '\n' ' ')"
fi
# and the ancestor's own trap is untouched: it is still what runs at ITS exit,
# not something the profile load replaced.
out="$( ( trap 'echo ANCESTOR-RAN' EXIT
          ( export TMPDIR="$LK/tmp/anc"; lk_env prof load_active_profile ) >/dev/null 2>&1
          : ) 2>&1 )"
if [ "$out" = "ANCESTOR-RAN" ]; then
    ok "60: control -- the ancestor's EXIT trap still runs at its own exit"
else
    bad "60: control -- the ancestor's EXIT trap still runs at its own exit" "out=$out"
fi

# 8. The release reports a failure it cannot fix instead of swallowing it
#    (REV-20260813-119 F1.4): a file it cannot remove must be named and must
#    make the helper return non-zero.
#
#    Staged as a non-empty DIRECTORY rather than a mode-protected file: `rm -f`
#    refuses a directory for root and non-root alike, and for the same reason on
#    every filesystem, so this exercises the reporting branch in the suite's real
#    environment (the PVE hosts run these as root) instead of skipping there --
#    and it does not depend on chmod meaning anything, which it does not under
#    Git Bash on Windows.
UD="$LK/undel"; mkdir -p "$UD/keeps-it-non-empty"
out="$( PROFILE_TPL_FILE="$UD" PROFILE_DS_FILE="" PROFILE_PRUNE_FILE="" \
        profile_release_tmp 2>&1 )"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qF "$UD" && [ -d "$UD" ]; then
    ok "60: a removal it cannot do is reported with the path and returns non-zero"
else
    bad "60: a removal it cannot do is reported with the path and returns non-zero" "rc=$rc out=$out"
fi
# control: the same helper on a removable file is silent and succeeds -- so the
# assertion above is about the failure, not about the helper always complaining.
: > "$LK/removable"
out="$( PROFILE_TPL_FILE="$LK/removable" PROFILE_DS_FILE="" PROFILE_PRUNE_FILE="" \
        profile_release_tmp 2>&1 )"; rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ] && [ ! -e "$LK/removable" ]; then
    ok "60: control -- a removable file is removed silently with status 0"
else
    bad "60: control -- a removable file is removed silently with status 0" "rc=$rc out=$out exists=$([ -e "$LK/removable" ] && echo y || echo n)"
fi

# 9. A PARTIAL allocation must leave nothing (REV PR#15 F1).
#
#    Arming after the third mktemp meant a failure at allocation 2 or 3 exited
#    with everything already allocated still on disk and no trap to reach it.
#    Measured on the reviewed head: failing the second render allocation left one
#    file behind.
#
#    The counter lives in a FILE and outside TMPDIR: each allocation happens in
#    its own $( ) subshell, so a shell variable resets every call and the
#    injection would silently never fire -- a 0-file result that proves nothing.
cat > "$LK/partial.sh" <<'EOF'
source "$ZB" 2>/dev/null
mktemp() {
    local n
    n=$(( $(cat "$NFILE") + 1 ))
    echo "$n" > "$NFILE"
    # allocation 3 overall = the second RENDER allocation, after lib-profile.sh's
    # validation dump. That is where the leak was measured.
    [ "$n" = 3 ] && return 1
    command mktemp -p "$TMPDIR"
}
PROFILE_ROOT="$PR" PROFILE_ACTIVE=prof PROFILE_LOADED="" GENCRON="$GC" \
    load_active_profile
EOF
rm -rf "$LK/tmp/part"; mkdir -p "$LK/tmp/part"; echo 0 > "$LK/partn"
pout="$(TMPDIR="$LK/tmp/part" NFILE="$LK/partn" ZB="$ZFSBACKUP" PR="$LK/root" GC="$REPO/gen-cron.sh" \
        bash "$LK/partial.sh" 2>&1)"; prc=$?
n="$(find "$LK/tmp/part" -mindepth 1 | wc -l | tr -d ' ')"
if [ "$n" = 0 ]; then
    ok "60: a failed allocation part-way through leaves nothing behind"
else
    bad "60: a failed allocation part-way through leaves nothing behind" \
        "$n entr(ies) left: $(ls -1 "$LK/tmp/part" | tr '\n' ' ')"
fi
# control: the injection really fired and really stopped the load. Without this,
# a fixture that never reaches three allocations passes the case vacuously.
if [ "$(cat "$LK/partn")" = 3 ] && [ "$prc" -ne 0 ]; then
    ok "60: control -- the allocation failure was injected and did stop the load"
else
    bad "60: control -- the allocation failure was injected and did stop the load" \
        "calls=$(cat "$LK/partn") rc=$prc out=$pout"
fi

# 10/11. Sourcing must not silently delete the CALLER's own EXIT trap (F2).
#
#    Case 7 above pins the subshell direction: an ancestor's reported trap must
#    not stop a subshell from arming. This is the other direction, and replacing
#    unconditionally got it wrong -- a consumer that sources this file and loads
#    a profile in its OWN shell had its cleanup discarded. In the host shell the
#    `trap -p` report IS authoritative (that is what PROFILE_HOST_PID decides),
#    so the foreign action can be composed rather than clobbered.
cat > "$LK/hosttrap.sh" <<'EOF'
trap 'echo FOREIGN-RAN' EXIT
source "$ZB" 2>/dev/null
PROFILE_ROOT="$PR" PROFILE_ACTIVE=prof PROFILE_LOADED="" GENCRON="$GC" \
    load_active_profile >/dev/null 2>&1
echo BODY-DONE
EOF
rm -rf "$LK/tmp/host"; mkdir -p "$LK/tmp/host"
out="$(TMPDIR="$LK/tmp/host" ZB="$ZFSBACKUP" PR="$LK/root" GC="$REPO/gen-cron.sh" \
       bash "$LK/hosttrap.sh" 2>&1)"
n="$(find "$LK/tmp/host" -mindepth 1 | wc -l | tr -d ' ')"
if printf '%s' "$out" | grep -q 'FOREIGN-RAN' && [ "$n" = 0 ]; then
    ok "60: sourcing keeps the caller's own EXIT trap AND still releases"
else
    bad "60: sourcing keeps the caller's own EXIT trap AND still releases" \
        "out=$out left=$n"
fi

#    An action containing a single quote is the case a naive un-escape corrupts.
#    `trap -p` prints the action single-quoted with embedded quotes written as
#    '\'', and undoing that is a pattern context where a lone backslash escapes
#    the next character instead of matching one. Getting it wrong hands the shell
#    an unbalanced string and the caller's handler dies at exit with
#    "unexpected EOF" -- worse than the loss it was meant to prevent.
cat > "$LK/hostquote.sh" <<'EOF'
trap 'echo "it'"'"'s-here"' EXIT
source "$ZB" 2>/dev/null
PROFILE_ROOT="$PR" PROFILE_ACTIVE=prof PROFILE_LOADED="" GENCRON="$GC" \
    load_active_profile >/dev/null 2>&1
EOF
rm -rf "$LK/tmp/hq"; mkdir -p "$LK/tmp/hq"
out="$(TMPDIR="$LK/tmp/hq" ZB="$ZFSBACKUP" PR="$LK/root" GC="$REPO/gen-cron.sh" \
       bash "$LK/hostquote.sh" 2>&1)"
if [ "$out" = "it's-here" ]; then
    ok "60: a caller action containing a quote is composed back intact"
else
    bad "60: a caller action containing a quote is composed back intact" "out=$out"
fi

# --- 61. (removed 2026-10-20, U39) setup-server is gone: the wizard and F10 record
# what it wrote; an existing server.conf is still READ (read_server_conf).

# --- 62. P5: a sync relationship may not quietly take more than was asked -----
# Campaign finding P5 (docs/LAB5-POPRAWKI.md): one sync enrolment naming ONE
# dataset replicated THREE, one of them another relationship's. The chain is
# structural -- rux drops the dataset half of --source before add-client, so the
# source drafts its scope from an empty request, and an empty request drafts the
# whole pool inventory. Nothing downstream compared the two, because
# rux_verify_requested_scope asks only whether the request is COVERED (it is;
# the scope is wider), and wider is the direction that hurts: sync writes every
# dataset to the same path here.
#
# These assertions pin the comparison itself, not the enrolment chain that
# produces it -- that chain needs two live hosts and a committed scope file, and
# is the zfsbackup-live-pair manual obligation.

# 62a. the request is respected: itself and its children are not "extra"
out=$( RUX_SOURCE="src.example:tank/lab" \
       PEER_SAVED_DATASETS="tank/lab tank/lab/a tank/lab/a/b" \
       bash -c "source '$ZFSBACKUP'; sync_scope_extra_datasets" 2>&1 )
if [ -z "$out" ]; then
    ok "62a: sync scope check treats the requested dataset and its children as requested"
else
    bad "62a: sync scope check treats the requested dataset and its children as requested" "extra=[$out]"
fi

# 62b. THE BUG. The measured shape: asked for one, scope resolved to three.
out=$( RUX_SOURCE="src.example:hdd/lab4/src" \
       PEER_SAVED_DATASETS="hdd/lab4/src hdd/other rpool/ROOT/pve-1" \
       bash -c "source '$ZFSBACKUP'; sync_scope_extra_datasets" 2>&1 )
if [ "$out" = "hdd/other rpool/ROOT/pve-1" ]; then
    ok "62b: sync scope check names exactly the datasets outside the request"
else
    bad "62b: sync scope check names exactly the datasets outside the request" "extra=[$out]"
fi

# 62c. a prefix is not a parent -- tank/lab must not swallow tank/labour.
# Without the '/' in the pattern this is the classic unanchored-match bug that
# -X already cost this project once (see project_exclude_and_skip_parent).
out=$( RUX_SOURCE="src.example:tank/lab" \
       PEER_SAVED_DATASETS="tank/lab tank/labour" \
       bash -c "source '$ZFSBACKUP'; sync_scope_extra_datasets" 2>&1 )
if [ "$out" = "tank/labour" ]; then
    ok "62c: sync scope check anchors on the path boundary, not the string prefix"
else
    bad "62c: sync scope check anchors on the path boundary, not the string prefix" "extra=[$out]"
fi

# 62d. no recorded request (plain `add-client --mode=sync`) -> nothing to
#      compare, and the check invents nothing. The list is still LOGGED; that is
#      resolve_mode_datasets' job and is asserted separately at 62g.
out=$( RUX_SOURCE="" \
       PEER_SAVED_DATASETS="tank/a tank/b" \
       bash -c "source '$ZFSBACKUP'; sync_scope_extra_datasets" 2>&1 )
if [ -z "$out" ]; then
    ok "62d: with no recorded request the check declines to invent one"
else
    bad "62d: with no recorded request the check declines to invent one" "extra=[$out]"
fi

# 62e. --yes REFUSES a wider scope, and the refusal names the extras.
out=$( RUX_SOURCE="src.example:hdd/lab4/src" \
       PEER_SAVED_DATASETS="hdd/lab4/src hdd/other" \
       PEER_HOST="192.168.28.99" \
       bash -c "source '$ZFSBACKUP'; assert_sync_scope_within_request 1 seed" 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'hdd/other' \
   && printf '%s' "$out" | grep -q 'Nothing was transferred'; then
    ok "62e: --yes refuses a scope wider than the request, and says which datasets"
else
    bad "62e: --yes refuses a scope wider than the request, and says which datasets" "rc=$rc out=$out"
fi

# 62f. WITHOUT --yes the same scope passes this gate. Deliberate, and the
#      difference is the whole design: an interactive run prints `Zrodla:` and
#      demands a `t`, so an operator who READS a wider list may still consent to
#      it (adopting an existing broader grant is a real thing to want). --yes has
#      no reader. Refusing both would be us overruling a decision that was made;
#      refusing neither is what shipped the bug.
out=$( RUX_SOURCE="src.example:hdd/lab4/src" \
       PEER_SAVED_DATASETS="hdd/lab4/src hdd/other" \
       PEER_HOST="192.168.28.99" \
       bash -c "source '$ZFSBACKUP'; assert_sync_scope_within_request 0 seed" 2>&1 ); rc=$?
if [ "$rc" -eq 0 ]; then
    ok "62f: without --yes the gate defers to the interactive confirmation"
else
    bad "62f: without --yes the gate defers to the interactive confirmation" "rc=$rc out=$out"
fi

# 62g. the resolved list is logged UNCONDITIONALLY. Source-grep, because the
#      producer needs ssh and a committed scope file to run. The point is the
#      placement: cmd_seed's own `Zrodla:` line sits inside `if [ "$yes" -ne 1 ]`,
#      so before this the list was invisible on exactly the runs that had no
#      human to see it.
rmd=$(product_fn "$ZFSBACKUP" resolve_mode_datasets)
if printf '%s\n' "$rmd" | grep -q 'log "scope on \$LOAD_HOST resolves to'; then
    ok "62g: resolve_mode_datasets logs the resolved dataset list unconditionally"
else
    bad "62g: resolve_mode_datasets logs the resolved dataset list unconditionally" "$rmd"
fi

# 62h. both consumers gate. seed moves the data once; activate is what makes an
#      unrequested dataset keep arriving every hour. One without the other
#      leaves a reachable path -- activate runs directly on a seeded client.
for fn in cmd_seed cmd_activate_client; do
    body=$(awk -v F="$fn" 'index($0, F "() {")==1{f=1} f{print} f&&/^\}$/{exit}' "$ZFSBACKUP")
    if printf '%s\n' "$body" | grep -q 'assert_sync_scope_within_request "\$yes"'; then
        ok "62h: $fn gates on the requested sync scope"
    else
        bad "62h: $fn gates on the requested sync scope" "not found in $fn"
    fi
done

# --- 63. the extracted decision layer: which config, and as which account ----
# Five commands used to answer these two questions for themselves. The answers
# had diverged in ways nothing could see, and both of the last two days' live
# bugs came out of that: read_server_conf clearing LOCAL_USER (two callers
# worked around it, the third did not know to), and P10 (two callers resolve the
# config with no adoption step and no flag to aim them).
#
# These assertions pin two separate things, and the difference matters:
#   63a-63f  the LADDERS themselves, so a future edit cannot quietly reorder one
#   63g-63h  that each command still asks for the SAME ladder it asked for
#            before the extraction -- this commit moves the decision, it does
#            not change any answer.
ctx() {   # <policy> <x-config> <x-user> <r-config> <r-user> [env assignments...]
    local pol="$1" xc="$2" xu="$3" rc="$4" ru="$5"; shift 5
    env "$@" bash -c "
        source '$ZFSBACKUP'
        crontab_for_target() { printf '%s\n' \"\${FAKE_CRONTAB:-}\"; }
        default_cron_config() { echo /etc/zfs-snapshot-all/jobs.HOST.conf; }
        # Per-account managed blocks. FAKE_BLOCK_<account>=<config>; an account
        # with no variable has no managed block, which is what the real
        # cron_source_for_user signals with a non-zero return.
        cron_source_for_user() {
            local v=\"FAKE_BLOCK_\$1\"
            [ -n \"\${!v:-}\" ] || return 1
            printf '%s' \"\${!v}\"
        }
        cron_known_accounts() { printf '%s\n' \${FAKE_ACCOUNTS:-root}; }
        cron_context_resolve '$pol' '$xc' '$xu' '$rc' '$ru'
        printf '%s|%s\n' \"\$CRON_CTX_FILE\" \"\$CRON_CTX_USER\"
    " 2>&1
}

# 63a. the config ladder, top rung: an explicit --config outranks everything.
got=$(ctx adopt /explicit.conf "" /recorded.conf "" CRON_CONFIG=/server.conf)
if [ "$got" = "/explicit.conf|" ]; then
    ok "63a: an explicit --config outranks the record and server.conf"
else
    bad "63a: an explicit --config outranks the record and server.conf" "got=$got"
fi

# 63b. the record outranks server.conf. This is the rung whose ABSENCE was the
#      2026-08-09 site-a bug: read_server_conf blanked the recorded value and
#      remove-client then read the client as "never activated".
got=$(ctx adopt "" "" /recorded.conf "" CRON_CONFIG=/server.conf)
if [ "$got" = "/recorded.conf|" ]; then
    ok "63b: a value recorded with the relationship outranks server.conf"
else
    bad "63b: a value recorded with the relationship outranks server.conf" "got=$got"
fi

# 63c. policy 'adopt' takes the '# Source:' of the block ALREADY INSTALLED
#      rather than defaulting. A crontab has ONE managed block, so defaulting
#      instead would DELETE every job the installed file describes.
got=$(ctx adopt "" "" "" "" FAKE_BLOCK_root=/etc/zfs-snapshot-all/jobs.HOST.v4.conf)
if [ "$got" = "/etc/zfs-snapshot-all/jobs.HOST.v4.conf|" ]; then
    ok "63c: policy 'adopt' adopts the installed block's source instead of defaulting"
else
    bad "63c: policy 'adopt' adopts the installed block's source instead of defaulting" "got=$got"
fi

# 63d. policy 'host' is GONE. It was recorded -> server.conf -> host default
#      with no adoption, three callers used it, and none of them meant to: it
#      was not a decision, it was the absence of one, and it is what P10
#      measured. An unknown policy must be refused, not silently treated as
#      one of the survivors -- otherwise removing it would be a no-op for any
#      caller that still asked for it.
out=$(ctx host "" "" "" "")
if printf '%s' "$out" | grep -q "unknown policy 'host'"; then
    ok "63d: policy 'host' is gone, and asking for it is refused rather than ignored"
else
    bad "63d: policy 'host' is gone, and asking for it is refused rather than ignored" "got=$out"
fi

# 63e. policy 'record' leaves an unrecorded config EMPTY. remove-client keys its
#      whole cron-cleanup branch on that emptiness meaning "never activated";
#      a default here would have teardown rewrite a config it never installed.
got=$(ctx record "" "" "" "" "FAKE_CRONTAB=# Source: /whatever.conf -- x")
if [ "$got" = "|" ]; then
    ok "63e: policy 'record' returns nothing rather than inventing a config"
else
    bad "63e: policy 'record' returns nothing rather than inventing a config" "got=$got"
fi

# 63f. the ACCOUNT ladder: record, then the manifest, then root -- and never
#      server.conf, which is why LOCAL_USER=... is set in the environment here
#      and still does not win. The account is a fact of the RELATIONSHIP.
got=$(ctx adopt "" "" "" acctfromrecord PEER_SAVED_LOCAL_USER=acctfrommanifest)
[ "$got" = "/etc/zfs-snapshot-all/jobs.HOST.conf|acctfromrecord" ] \
    && ok "63f: the account comes from the record when it has one" \
    || bad "63f: the account comes from the record when it has one" "got=$got"
got=$(ctx adopt "" "" "" "" PEER_SAVED_LOCAL_USER=acctfrommanifest)
[ "$got" = "/etc/zfs-snapshot-all/jobs.HOST.conf|acctfrommanifest" ] \
    && ok "63f: it falls back to the pairing manifest when the record predates the field" \
    || bad "63f: it falls back to the pairing manifest when the record predates the field" "got=$got"

# 63g. Every config writer goes through the one decision layer. A writer that
#      re-derives its own answer is the exact shape this extraction removed.
#
#      ASSERTED PER FUNCTION, not by equal counts. Equal counts were a proxy that
#      held only while writers were the sole callers of the resolver, and it
#      stopped holding on 2026-08-29 when list-replicas -- a READER -- had to
#      resolve too, so that a front end is shown the same config an install would
#      write. The proxy then failed for a case that is correct, which is how a
#      tripwire gets loosened to go green. Checking the real property instead
#      makes it stronger: a reader may resolve without writing, but no writer may
#      write without resolving.
writer_gap=$(awk '
    /^[a-z_]+\(\) \{/ { fn=$1; has_w=0; has_r=0; next }
    /^\}/ { if (fn != "" && has_w && !has_r) print fn; fn=""; next }
    fn != "" && /^[ \t]*atomic_replace_and_install / { has_w=1 }
    fn != "" && /^[ \t]*cron_context_resolve [a-z]/  { has_r=1 }
' "$ZFSBACKUP")
if [ -z "$writer_gap" ]; then
    ok "63g: EVERY function that installs a config also resolved the context first"
else
    bad "63g: EVERY function that installs a config also resolved the context first" \
        "writes without resolving: $(printf '%s' "$writer_gap" | tr '\n' ' ')"
fi
# ...and the counts stay pinned on top of it, because the property above cannot
# see a writer that resolves in a HELPER it calls -- correct, but no longer the
# one decision layer. A new number here is a prompt to look, not a failure to
# paper over.
writers=$(grep -c '^\s*atomic_replace_and_install ' "$ZFSBACKUP")
resolvers=$(grep -c '^\s*cron_context_resolve [a-z]' "$ZFSBACKUP")
# 9 writers / 12 resolvers, MEASURED on the merged tree rather than carried over
# from either side. main had reached 8/11 and this branch adds set-bandwidth,
# which rewrites every active relationship of one pair in a single transaction:
# 9. The resolver count moves with it because a writer that does not resolve is
# a writer aimed at a guessed config.
#
# The numbers are pinned rather than merely compared so that ADDING a config
# writer forces this line to be edited -- which is the moment to prove the new
# writer is aimed at a config instead of guessing one. Bumping it is the
# acknowledgement, not a formality. Equality between the two was never the
# property: the gap is READERS (list-replicas, run-replicas,
# install-media-trigger) which resolve the same config an install would write,
# so that what they show or run is what cron would.
# 10/14 since 2026-09-21: remove-source. It is a WRITER -- it drops one dataset's
# sections from the installed config -- and it is aimed the same way every other
# writer is: cron_context_resolve record, then assert_cron_config_matches_installed,
# then a validated candidate through atomic_replace_and_install. Bumping this line
# is that acknowledgement. (Its first version got the install arguments backwards
# and DELETED the live config on pve10; this contract is the other half of why
# such a writer is pinned here at all.)
# 13 since 2026-09-02: purge-replica-copy joined that reader set. It resolves
# the config to learn WHERE the copy lives and never writes it back, which is
# why the writer count is unchanged -- and it is the acknowledgement this
# pinned number exists to force.
# 11/16 since 2026-10-08: edit-config. A WRITER (it installs the config the
# admin edited) and aimed like the others: with a relationship named,
# cron_context_resolve record; without, cron_context_resolve adopt -- the file
# this account's crontab was installed from -- then
# assert_cron_config_matches_installed and atomic_replace_and_install.
# 12/17 since 2026-10-09: remove_local_relation, the collector half of a LOCAL
# relationship (local-backup --name). A WRITER (it drops that relationship's
# sections and installs the result), aimed like the others: cron_context_resolve
# record from its record, then assert_cron_config_matches_installed and
# atomic_replace_and_install.
# 13/18 since 2026-10-12: set-transfer (W16), the engine settings of ONE
# relationship. A WRITER (it sets fields in that relationship's [dataset:]
# sections and installs the result), aimed like the others: cron_context_resolve
# record from its record, assert_cron_config_matches_installed, then
# atomic_replace_and_install.
# 13/19 since 2026-10-12: replica-restart (W18) joined the READER set -- it resolves
# the config to find the replica and renders its line for the engine options, and
# never writes the config (it rewrites the copy on the MEDIUM). Writer count unchanged.
# 13/20 since 2026-10-13: sync_relation_profiles ("config wins") joined the READER
# set -- it resolves the relationship's config (cron_context_resolve record) to
# bring the HIDDEN PROFILE in line with it, and never writes the config.
# 14/22 since 2026-10-13: set-tiers ("config jako jedyne zrodlo prawdy", etap A), the
# tiers of ONE relationship changed in its config. A WRITER, aimed like the others:
# cron_context_resolve record, assert_cron_config_matches_installed, then
# atomic_replace_and_install. show-tiers joined the READER set (cron_context_resolve
# record, never writes).
# 15/23 since 2026-10-13 (stage B): local_source_change -- add-source / remove-source of a
# LOCAL relationship change only that source's sections IN the config. A WRITER, aimed
# like the others (cron_context_resolve record, assert, atomic_replace_and_install).
# 15/22 since 2026-10-13 (stage C): sync_relation_profiles is gone -- the tiers live in
# the config (set-tiers, local_source_change), so no hidden profile is brought in line.
# 16/23 since 2026-10-14 (X22): clean-templates -- the template sections nothing uses
# removed from the config. A WRITER, aimed like migrate-profile (cron_context_resolve
# aim, assert_cron_config_matches_installed, then atomic_replace_and_install).
# 17/24 since 2026-10-14 (X27 S3): migrate-config -- the config's relationships moved once
# into their [relation:] blocks. A WRITER, aimed like migrate-profile (cron_context_resolve
# aim, assert_cron_config_matches_installed, then atomic_replace_and_install).
# 16/23 since 2026-10-14 (X27 S4): clean-templates is gone -- no package writer leaves
# template sections behind any more, so there is nothing for it to sweep.
# 15/22 since 2026-10-14 (X27 S4): migrate-profile is gone (owner: "Usunac") -- a whole
# collector moved to a profile is "Uzyj szablonu" on each relationship now.
# 14/21 since 2026-10-14 (X27 S4): migrate-config is gone -- every lab config is in
# blocks; the old shape is refused, never converted.
# 15/22 since 2026-10-17 (REV-20261017-152 round 1): activate_snaponly -- the
# activation of a snaponly relationship. A WRITER, aimed like activate-client
# (cron_context_resolve adopt, assert_cron_config_matches_installed, then
# atomic_replace_and_install).
# 15/21 since 2026-10-18: purge-replica-copy is gone (owner: "nie chcemy tego" -- a
# disk is cleared by formatting it), and with it one READER of the config.
# 16/22 since 2026-10-19 (U23): settings_reinstall_crons -- `settings set` of a cron key
# re-renders each account's block from its own config. A WRITER, aimed like the others.
# 17/23 since 2026-10-19 (campaign): import_restore_relblock -- import-relation writes the
# file's [relation:] block back after the create. A WRITER, aimed like set-tiers.
# 18/24 since 2026-10-26 (relation = its config): set-datasets -- what a relationship covers,
# rewritten in its config for every kind. A WRITER, aimed like the others (cron_context_resolve
# record, assert_cron_config_matches_installed, then atomic_replace_and_install).
# 18/25 since 2026-10-26: relation-sources -- the GUI's read of what a relationship covers,
# aimed at the relationship's own config like the others (a READER, no install).
# 18/26 since 2026-11-29 (owner note #29): scrub-media -- reads the replica's medium from
# its config, aimed like the others (a READER, no install).
# 18/27 since 2026-11-29 (owner note #46b): stop-replica -- the same read, a READER.
if [ "$writers" -eq 18 ] && [ "$resolvers" -eq 27 ]; then
    ok "63g: all six config writers resolve through cron_context_resolve"
else
    bad "63g: all six config writers resolve through cron_context_resolve" \
        "atomic_replace_and_install call sites=$writers cron_context_resolve call sites=$resolvers"
fi

# 63h. and each one asks for the policy it asked for BEFORE the extraction.
#      This is the assertion that makes "no behaviour change" checkable rather
#      than asserted: get one of these wrong and a command silently changes
#      which file it writes.
while read -r fn want; do
    body=$(awk -v F="$fn" 'index($0, F "() {")==1{f=1} f{print} f&&/^\}$/{exit}' "$ZFSBACKUP")
    # Matched on the VARIABLE, not through a pipe. `printf | grep -q` over a
    # 45 KB body races: grep -q exits on the first match and printf takes EPIPE
    # on the rest -- "write error: Broken pipe" on the runner, never here. The
    # body was byte-identical to the commit where this last passed, so what
    # failed was the harness, not its subject. A case match has no pipe.
    case "$body" in
        *"cron_context_resolve $want "*)
            ok "63h: $fn uses policy '$want'" ;;
        *)
            bad "63h: $fn uses policy '$want'" \
                "$(printf '%s\n' "$body" | grep -n 'cron_context_resolve' || echo 'no call at all')" ;;
    esac
done <<'POLICIES'
cmd_local_backup adopt
cmd_activate_client adopt
cmd_audit_source_retention aim
cmd_remove_client record
cmd_edit_config record
cmd_edit_config adopt
POLICIES

# --- 64. P10 closed: aim it, or be told you have not ------------------------
# Measured on pve2 and pve1 (2026-08-21): root's crontab runs the lab from
# jobs.<host>.conf while the delegated account runs production from
# jobs.<host>.v4.conf. `audit-source-retention` reported "1 active pull
# dataset, nothing to add" -- describing the lab, never opening production.
# It was not wrong about anything it looked at. It looked at one of two.
#
# The shape of the fix matters: it does NOT pick. Picking would be the same
# mistake with better odds. It refuses, names both, and offers two ways to say
# which -- which is why the flags had to come with it.

# 64a. THE MEASURED CASE. Two accounts, two blocks, nothing says which.
out=$(ctx aim "" "" "" "" \
      "FAKE_ACCOUNTS=root zfsbackup" \
      FAKE_BLOCK_root=/etc/zfs-snapshot-all/jobs.pve2.conf \
      FAKE_BLOCK_zfsbackup=/etc/zfs-snapshot-all/jobs.pve2.v4.conf)
if printf '%s' "$out" | grep -q 'more than one account' \
   && printf '%s' "$out" | grep -q 'jobs.pve2.conf' \
   && printf '%s' "$out" | grep -q 'jobs.pve2.v4.conf' \
   && printf '%s' "$out" | grep -q 'Nothing was read and nothing was changed'; then
    ok "64a: two accounts with managed blocks and no aim -> refuses, naming BOTH"
else
    bad "64a: two accounts with managed blocks and no aim -> refuses, naming BOTH" "got=$out"
fi

# 64b. --local-user answers it. The refusal has to be answerable or it is just
#      a wall; this is the half that makes 64a a question.
got=$(ctx aim "" zfsbackup "" "" \
      "FAKE_ACCOUNTS=root zfsbackup" \
      FAKE_BLOCK_root=/etc/zfs-snapshot-all/jobs.pve2.conf \
      FAKE_BLOCK_zfsbackup=/etc/zfs-snapshot-all/jobs.pve2.v4.conf)
if [ "$got" = "/etc/zfs-snapshot-all/jobs.pve2.v4.conf|zfsbackup" ]; then
    ok "64b: --local-user aims it at that account's own block"
else
    bad "64b: --local-user aims it at that account's own block" "got=$got"
fi

# 64b2. --local-user=root is an ANSWER, not an absence. This is the one the
#       refusal itself recommends -- "use root's own jobs with --local-user=root"
#       -- and until 2026-08-21 it landed straight back in the refusal, because
#       the parsers blanked a literal "root" to "" and the resolver could no
#       longer tell it from silence. A guard whose printed remedy it rejects is
#       a dead end, which is worse than no guard: it stops the work AND misleads
#       about how to continue. Found live on pve2 and pve1 by exit code -- the
#       output looked like a clean audit, and only `echo $?` disagreed.
got=$(ctx aim "" root "" "" \
      "FAKE_ACCOUNTS=root zfsbackup" \
      FAKE_BLOCK_root=/etc/zfs-snapshot-all/jobs.pve2.conf \
      FAKE_BLOCK_zfsbackup=/etc/zfs-snapshot-all/jobs.pve2.v4.conf)
if [ "$got" = "/etc/zfs-snapshot-all/jobs.pve2.conf|" ]; then
    ok "64b2: --local-user=root escapes the refusal that recommends it, and picks root's block"
else
    bad "64b2: --local-user=root escapes the refusal that recommends it, and picks root's block" "got=$got"
fi

# 64b3. And the parsers must not blank it before the resolver ever sees it --
#       source-grep, because that is where the defect lived, not in the resolver.
for fn in cmd_audit_source_retention; do
    body=$(awk -v F="$fn" 'index($0, F "() {")==1{f=1} f{print} f&&/^\}$/{exit}' "$ZFSBACKUP")
    if ! printf '%s\n' "$body" | grep -q 'local_user_arg="" ;;'; then
        ok "64b3: $fn passes an explicit root through instead of blanking it"
    else
        bad "64b3: $fn passes an explicit root through instead of blanking it" \
            "still blanks root before the resolver can see it"
    fi
done

# 64c. --config answers it too, and wins outright -- no crontab is consulted.
got=$(ctx aim /etc/mine.conf "" "" "" \
      "FAKE_ACCOUNTS=root zfsbackup" \
      FAKE_BLOCK_root=/etc/zfs-snapshot-all/jobs.pve2.conf \
      FAKE_BLOCK_zfsbackup=/etc/zfs-snapshot-all/jobs.pve2.v4.conf)
if [ "$got" = "/etc/mine.conf|" ]; then
    ok "64c: --config answers it without consulting any crontab"
else
    bad "64c: --config answers it without consulting any crontab" "got=$got"
fi

# 64d. ONE account with a block is not ambiguous -- it adopts and says so.
#      Without this the refusal would fire on every single-relationship host,
#      which is most of them, and the fix would be worse than the defect.
got=$(ctx aim "" "" "" "" \
      "FAKE_ACCOUNTS=root zfsbackup" \
      FAKE_BLOCK_zfsbackup=/etc/zfs-snapshot-all/jobs.pve9.conf)
if [ "$got" = "/etc/zfs-snapshot-all/jobs.pve9.conf|zfsbackup" ]; then
    ok "64d: a single managed block is adopted, account and all, with no refusal"
else
    bad "64d: a single managed block is adopted, account and all, with no refusal" "got=$got"
fi

# 64e. NO managed block anywhere -- a fresh host -- still falls back to the
#      default. A first install must not be blocked by a check about second
#      relationships.
got=$(ctx aim "" "" "" "" "FAKE_ACCOUNTS=root zfsbackup")
if [ "$got" = "/etc/zfs-snapshot-all/jobs.HOST.conf|" ]; then
    ok "64e: a host with no managed block at all still gets the default"
else
    bad "64e: a host with no managed block at all still gets the default" "got=$got"
fi

# 64f. a RELATIONSHIP knows its own account, so the ambiguity check must not
#      fire for it: activate-client on a two-relationship host is normal.
got=$(ctx adopt "" "" "" zfsbackup \
      "FAKE_ACCOUNTS=root zfsbackup" \
      FAKE_BLOCK_root=/etc/zfs-snapshot-all/jobs.pve2.conf \
      FAKE_BLOCK_zfsbackup=/etc/zfs-snapshot-all/jobs.pve2.v4.conf)
if [ "$got" = "/etc/zfs-snapshot-all/jobs.pve2.v4.conf|zfsbackup" ]; then
    ok "64f: a recorded account is an answer, so a relationship never sees the refusal"
else
    bad "64f: a recorded account is an answer, so a relationship never sees the refusal" "got=$got"
fi

# 64g. both orphan commands now take the two flags. Source-grep, because
#      reaching their parsers needs a config, a crontab and a peer.
for fn in cmd_audit_source_retention; do
    body=$(awk -v F="$fn" 'index($0, F "() {")==1{f=1} f{print} f&&/^\}$/{exit}' "$ZFSBACKUP")
    # Here-strings, not `printf | grep -q`: the body is ~10 KB and this suite
    # runs under pipefail -- an early grep is 141 on a match (U149).
    if grep -q -- '--config=\*)' <<<"$body" \
       && grep -q -- '--local-user=\*)' <<<"$body"; then
        ok "64g: $fn accepts --config and --local-user"
    else
        bad "64g: $fn accepts --config and --local-user" "not both found in $fn"
    fi
done

# 64h. Where the candidate accounts come from -- and this assertion is the one
#      that was WRONG, caught live on pve2 rather than by CI.
#
#      It used to pin "our own records only, never /home or passwd", on the
#      reasoning that an account exists for reasons unrelated to this project
#      and claiming one because it has a home directory is a local fact standing
#      in for a decision. That reasoning is still right -- /home and passwd are
#      still not read. The PREMISE was wrong: it assumed every account running
#      our jobs got there through a relationship. Production on this fleet did
#      not; those are plain local jobs older than the relationship model, named
#      by no record of ours. So on the very host P10 was measured against, the
#      refusal did not fire and the tool called root "the only account".
#
#      The crontab spool answers "who has a crontab" and nothing more; the
#      CALLER filters on our own block marker, so an unrelated account cannot be
#      claimed -- it would have to be running a block we wrote.
body=$(awk 'index($0,"cron_known_accounts() {")==1{f=1} f{print} f&&/^\}$/{exit}' "$ZFSBACKUP")
if printf '%s\n' "$body" | grep -q 'CLIENTS_DIR' \
   && printf '%s\n' "$body" | grep -q 'PEER_STATE_DIR' \
   && printf '%s\n' "$body" | grep -q 'CRON_SPOOL_DIRS' \
   && ! printf '%s\n' "$body" | grep -qE '/home|/etc/passwd|getent'; then
    ok "64h: candidates come from our records AND the crontab spool, never /home or passwd"
else
    bad "64h: candidates come from our records AND the crontab spool, never /home or passwd" "$body"
fi

# 64i. An account with a crontab but NO managed block of ours is not a
#      candidate for anything. The spool is where the names come from; our own
#      marker is what makes one ours. Without this, adding the spool would have
#      turned every unrelated cron user into an ambiguity and the refusal would
#      fire on hosts that have no second relationship at all.
got=$(ctx aim "" "" "" "" \
      "FAKE_ACCOUNTS=root someunrelateduser zfsbackup" \
      FAKE_BLOCK_zfsbackup=/etc/zfs-snapshot-all/jobs.pve9.conf)
if [ "$got" = "/etc/zfs-snapshot-all/jobs.pve9.conf|zfsbackup" ]; then
    ok "64i: a crontab without one of our blocks is not treated as a second relationship"
else
    bad "64i: a crontab without one of our blocks is not treated as a second relationship" "got=$got"
fi

# 64z. THE LAB6 R1 REGRESSION -- the one that reached production before any
#      test did. Policy 'adopt' (a RELATIONSHIP command), nobody named an
#      account, and another account carries the only managed block on the
#      host. The answer must be ROOT and root's own resolution -- never the
#      other account. On live pve1 (2026-08-21) the pre-fix resolver adopted
#      production's zfsbackup here, and a fresh lab enrolment installed its
#      cron lines into the production account's crontab and v4 config, with
#      root-owned key paths that would have failed at :01. Reverted live in
#      minutes. This is the fourth defect a live host found after green CI,
#      and the third my own test had pinned as correct behaviour (64d).
#
#      Stated once, asserted here: for a relationship, "nobody named an
#      account" IS the answer; a host-wide fact must never become a
#      relationship's identity.
got=$(ctx adopt "" "" "" ""       "FAKE_ACCOUNTS=root zfsbackup"       FAKE_BLOCK_zfsbackup=/etc/zfs-snapshot-all/jobs.pve1.v4.conf)
if [ "$got" = "/etc/zfs-snapshot-all/jobs.HOST.conf|" ]; then
    ok "64z: a fresh relationship with no account resolves to ROOT, never to whoever else has jobs"
else
    bad "64z: a fresh relationship with no account resolves to ROOT, never to whoever else has jobs" "got=$got"
fi

# 64z2. Positive control: the SAME shape under policy 'aim' still aims -- the
#       host-scoped commands keep their P10 behaviour, the fence is the policy.
got=$(ctx aim "" "" "" ""       "FAKE_ACCOUNTS=root zfsbackup"       FAKE_BLOCK_zfsbackup=/etc/zfs-snapshot-all/jobs.pve1.v4.conf)
if [ "$got" = "/etc/zfs-snapshot-all/jobs.pve1.v4.conf|zfsbackup" ]; then
    ok "64z2: control -- the same shape under 'aim' still aims at the single block"
else
    bad "64z2: control -- the same shape under 'aim' still aims at the single block" "got=$got"
fi

# --- 65. the signed scope is the contract (owner decision A, LAB6-F1) --------
# LAB6 R1 measured the split this closes: the request named hdd/lab6/tree, the
# auto-draft carried include_children=yes, the source SIGNED four datasets --
# and the job replicated two. tree/a and tree/b had a signed grant, zero
# snapshots, and every report was green. When a committed scope exists it now
# supersedes the recorded request for every relationship kind; a legacy
# relationship with no committed scope keeps its recorded list, because there
# is no signed contract to supersede it with.
rmd_env() {   # <scope-exists 0|1> <saved-datasets> <scope-body-file> -> "list|recursive-roots"
    local sx="$1" sd="$2" sc="$3"
    local SB="$WORK/rmd-stub"; mkdir -p "$SB"
    cat > "$SB/ssh" <<'EOS'
#!/bin/sh
case "$*" in
  *"test -s"*) exit ${SCOPE_EXISTS:-1} ;;
  *"zfs list"*) printf '%s
' "tank/x" "tank/x/kid" ;;
esac
EOS
    chmod +x "$SB/ssh"
    PATH="$SB:$PATH" SCOPE_EXISTS="$sx" ZB="$ZFSBACKUP" SD="$sd" SCOPEF="$sc" bash -c '
        source "$ZB"
        LOAD_KEYFILE=/dev/null LOAD_PORT=22 LOAD_ALIAS=a LOAD_ALIAS_KH=/dev/null
        LOAD_ACCOUNT=u LOAD_HOST=h COLLECTOR_LABEL=me
        fetch_committed_scope() { cat "$SCOPEF" > "$1"; }
        PEER_SAVED_MODE=""
        PEER_SAVED_DATASETS="$SD"
        resolve_mode_datasets >/dev/null 2>&1             && printf "%s|%s" "$PEER_SAVED_DATASETS" "${PEER_SAVED_RECURSIVE_ROOTS:-}"
    '
}
SOLID="$WORK/scope-solid"; NARROW="$WORK/scope-narrow"
cat > "$SOLID" <<'EOS'
[dataset:tank/x]
include_parent = yes
include_children = yes
EOS
cat > "$NARROW" <<'EOS'
[dataset:tank/x]
include_parent = yes
include_children = yes
exclude = tank/x/kid
EOS

got=$(rmd_env 1 "tank/x" "$SOLID")
if [ "$got" = "tank/x|" ]; then
    ok "65a: no committed scope -> the recorded request stays the contract (legacy)"
else
    bad "65a: no committed scope -> the recorded request stays the contract (legacy)" "got=[$got]"
fi

# 65b. A SOLID signed root stays ONE entry, marked recursive -- the ENGINE
#      re-expands it on the source at every run (snapget -R does a remote
#      zfs list -r before each transfer), so a child created tomorrow joins
#      at the next cron tick. The owner rejected the frozen-enumeration
#      boundary in exactly those words; this is the assertion that holds him
#      to getting what he asked for.
got=$(rmd_env 0 "tank/x" "$SOLID")
if [ "$got" = "tank/x|tank/x" ]; then
    ok "65b: a solid signed root collapses to one RECURSIVE entry (engine expands at run time)"
else
    bad "65b: a solid signed root collapses to one RECURSIVE entry (engine expands at run time)" "got=[$got]"
fi

# 65c. A hand-NARROWED root cannot ride engine recursion (the engine would
#      take the whole subtree, excludes and all), so it enumerates now and is
#      NOT marked -- its membership honestly freezes at activation, and
#      resolve says so in its log.
got=$(rmd_env 0 "tank/x" "$NARROW")
if [ "$got" = "tank/x|" ]; then
    ok "65c: a hand-narrowed root enumerates without the recursive marker"
else
    bad "65c: a hand-narrowed root enumerates without the recursive marker" "got=[$got]"
fi

got=$(rmd_env 0 "" "$SOLID")
if [ "$got" = "|" ]; then
    ok "65d: empty request without mode stays a no-op"
else
    bad "65d: empty request without mode stays a no-op" "got=[$got]"
fi

# --- 66. one config = one account (LAB6-F2) ----------------------------------
# Measured on pve1: a bkpsvc relationship's activation resolved to the HOST
# default jobs.pve1.conf -- the same file root's R1 renders from. A config
# renders WHOLE into one account's crontab (single-writer design, no
# per-section account filter), so sharing the file means the next
# regeneration for EITHER account installs BOTH relationships' jobs under
# itself -- one of them on keys it cannot read. Only withheld consent stopped
# it; these assertions make the stop structural.
ctx2() {   # <x-config> <x-user> [env...] -> "file|user" or the refusal
    local xc="$1" xu="$2"; shift 2
    env "$@" ZB="$ZFSBACKUP" XC="$xc" XU="$xu" bash -c '
        source "$ZB"
        cron_known_accounts() { printf "%s
" root bkpsvc; }
        cron_source_for_user() { [ "$1" = root ] && { echo /etc/zfs-snapshot-all/jobs.pve1.conf; return 0; }; return 1; }
        hostname() { echo pve1; }
        cron_context_resolve adopt "$XC" "$XU" "" ""             && printf "%s|%s" "$CRON_CTX_FILE" "$CRON_CTX_USER"
    ' 2>&1
}

# 66a. a non-root account with nothing recorded gets its OWN default file.
got=$(ctx2 "" bkpsvc)
if [ "$got" = "/etc/zfs-snapshot-all/jobs.pve1.bkpsvc.conf|bkpsvc" ]; then
    ok "66a: a delegated account defaults to its own jobs.<host>.<account>.conf"
else
    bad "66a: a delegated account defaults to its own jobs.<host>.<account>.conf" "got=$got"
fi

# 66b. root keeps the historical bare name -- fleet compatibility.
got=$(ctx2 "" root)
if [ "$got" = "/etc/zfs-snapshot-all/jobs.pve1.conf|" ]; then
    ok "66b: root keeps the historical jobs.<host>.conf"
else
    bad "66b: root keeps the historical jobs.<host>.conf" "got=$got"
fi

# 66c. EXPLICITLY naming another account's live config is refused, not obeyed
#      -- the flag names a file, but the file already answers to somebody.
out=$(ctx2 /etc/zfs-snapshot-all/jobs.pve1.conf bkpsvc)
if printf '%s' "$out" | grep -q "already drives root's managed crontab block"    && printf '%s' "$out" | grep -q 'Nothing was read and nothing was changed'; then
    ok "66c: another account's config is refused even when named explicitly"
else
    bad "66c: another account's config is refused even when named explicitly" "got=$out"
fi

# 66d. the SAME account's own file passes -- the guard is about crossing
#      accounts, not about files having owners.
got=$(ctx2 /etc/zfs-snapshot-all/jobs.pve1.conf root)
if [ "$got" = "/etc/zfs-snapshot-all/jobs.pve1.conf|" ]; then
    ok "66d: an account naming its own config passes the ownership guard"
else
    bad "66d: an account naming its own config passes the ownership guard" "got=$got"
fi

# --- 67. the family probe is ONE function, depth-aware (LAB6-F4, two rounds) --
# Round one made the seed passive when the source already carries an
# automated_* family. Round two -- caught by the clean pass itself -- was the
# probe's DEPTH: -d 1 on a RECURSIVE root reads "fresh" when the family lives
# only on descendants (the measured chain shape: R3 stamps tree/child deep
# inside, the chain root is never snapshotted), so the seed re-stamped all six
# datasets; and the emit-time passivity probe had the same blind spot, which
# meant fixing the seed alone would have flipped the CRON line active instead.
# One helper now: -r for recursive roots, -d 1 for enumerated datasets, used by
# the seed, the catch-up and the emit-time decision alike.

# 67a. recursive root, family only on a descendant -> the probe SEES it.
fam_probe() {   # <recursive-roots> -> PASYWNY|AKTYWNY
    local SB="$WORK/fam-stub"; mkdir -p "$SB"
    cat > "$SB/ssh" <<'EOS'
#!/bin/sh
case "$*" in
  *" -r "*) printf '%s
' "tank/mid/deep@automated_hourly_x" ;;
  *" -d 1 "*) : ;;
esac
EOS
    chmod +x "$SB/ssh"
    PATH="$SB:$PATH" RR="$1" ZB="$ZFSBACKUP" bash -c '
        source "$ZB"
        LOAD_KEYFILE=/k LOAD_ALIAS=a LOAD_ALIAS_KH=/kh LOAD_PORT=22 LOAD_ACCOUNT=u LOAD_HOST=h
        PEER_SAVED_RECURSIVE_ROOTS="$RR"
        source_family_exists tank/mid && echo PASYWNY || echo AKTYWNY'
}
got=$(fam_probe tank/mid)
[ "$got" = PASYWNY ]     && ok "67a: a recursive root sees a family living only on its descendants"     || bad "67a: a recursive root sees a family living only on its descendants" "got=$got"

# 67b. the SAME topology, enumerated root -> -d 1, correctly blind to the
#      descendant (its children are separate list entries probed on their own).
got=$(fam_probe "")
[ "$got" = AKTYWNY ]     && ok "67b: an enumerated dataset keeps the -d 1 probe (children probed separately)"     || bad "67b: an enumerated dataset keeps the -d 1 probe (children probed separately)" "got=$got"

# 67b2. campaign 2026-10-19 (pve11 <- pve10, mirror with d7h24): the wizard's own seed
#       stamps the first family snapshot, and activate took it for someone else's family
#       (PASSIVE) -- gen-cron then refused the tiered template. A cutoff (the record's
#       CREATED_AT) keeps only what was there BEFORE the relationship.
fam_cut() {   # <cutoff-epoch> -> PASYWNY|AKTYWNY ; the source has one snapshot, created at 1000
    local SB="$WORK/fam-cut"; mkdir -p "$SB"
    printf '#!/bin/sh\nprintf "tank/a@automated_daily_x\\t1000\\n"\n' > "$SB/ssh"; chmod +x "$SB/ssh"
    PATH="$SB:$PATH" CUT="$1" ZB="$ZFSBACKUP" bash -c '
        source "$ZB"
        LOAD_KEYFILE=/k LOAD_ALIAS=a LOAD_ALIAS_KH=/kh LOAD_PORT=22 LOAD_ACCOUNT=u LOAD_HOST=h
        PEER_SAVED_RECURSIVE_ROOTS=""
        source_family_exists tank/a automated_ "$CUT" && echo PASYWNY || echo AKTYWNY'
}
g1=$(fam_cut 900); g2=$(fam_cut 2000); g3=$(fam_cut "")
if [ "$g1" = AKTYWNY ] && [ "$g2" = PASYWNY ] && [ "$g3" = PASYWNY ]; then
    ok "67b2: a family snapshot made after the relationship was created is its own seed's, not someone else's family (cutoff); without a cutoff -- as before"
else
    bad "67b2: family cutoff" "after=$g1 (want AKTYWNY)" "before=$g2 (want PASYWNY)" "none=$g3 (want PASYWNY)"
fi

# 67c. every consumer goes through the ONE helper -- copies of this probe drift
#      exactly like everything else this campaign measured. Source-grep: one
#      implementation, and no caller keeps a private "-t snapshot" probe.
#
# This used to allow a SECOND, looser query: activate-client's dry-run had its
# own newest-matching-snapshot lookup, excused here as answering WHICH rather
# than WHETHER. LAB6 pass 7 F-2 measured what that excuse cost. The copy
# hardcoded -d 1 while the helper follows the recursion contract, so on the
# chain-middle shape (family only on descendants) ONE activation run said
# "already carries an automated_* family -- PASSIVE" and then "no snapshot
# reachable" about the same dataset, and the relationship could not be
# activated although its installed line was healthy. WHICH and WHETHER are the
# same lookup: the helper now returns the newest match and existence is "did it
# return anything", so there is one implementation for both questions.
#
# The implementation is the single remote `zfs list -H -t snapshot` in the file.
# TWO probe implementations now, and they answer questions on opposite sides:
# source_family_newest asks a REMOTE source over ssh, local_newest_snapshot asks
# this collector's own copies (move-to-client's guid proof, 2026-08-29; local-backup's
# passive rehearsal, U138). The
# remote one cannot serve the local case -- it always opens ssh to
# LOAD_ACCOUNT@LOAD_HOST. Both are NAMED functions with their callers counted
# below, so a third, hand-rolled one still trips this.
# The third is lb_landing_state (REV-20261118-B01 F1): its answer lets root unmount, so it
# must see the probe's rc, which local_newest_snapshot's pipeline drops. Named, rc-checked.
# The fourth is pvesr_targets_under (#46, 2026-11-27): not a family probe -- which datasets
# of a replica's source are Proxmox replication targets. Named, one caller (add-replica).
n_impl=$(grep -c 'zfs list -H -t snapshot' "$ZFSBACKUP")
n_pvt=$(grep -c 'pvesr_targets_under "\$' "$ZFSBACKUP")
# move-to-client's guid proof and local-backup's passive rehearsal (U138: is the family there yet).
n_local=$(grep -c 'local_newest_snapshot "\$' "$ZFSBACKUP")
# The old idiom must be gone entirely, not merely reduced -- a lingering
# `grep -q '@automated_'` would be a second existence test with its own depth.
n_inline=$(grep -c "grep -q '@automated_'" "$ZFSBACKUP")
# seed, catch-up, emit-time passivity -- unchanged, still through the wrapper.
n_calls=$(grep -c 'source_family_exists "\$' "$ZFSBACKUP")
# the wrapper itself, activate-client's rehearsal (the ex-copy), and the plain-family
# guard of a snaponly relationship (U141: does the family already exist on the source).
n_newest=$(grep -c 'source_family_newest "\$' "$ZFSBACKUP")
if [ "$n_impl" -eq 4 ] && [ "$n_pvt" -eq 1 ] && [ "$n_local" -eq 2 ] && [ "$n_inline" -eq 0 ] &&    [ "$n_calls" -eq 3 ] && [ "$n_newest" -eq 3 ]; then
    ok "67c: one probe implementation, every consumer through it (seed, catch-up, emit, activation rehearsal, snaponly plain-family guard)"
else
    bad "67c: one probe implementation, every consumer through it (seed, catch-up, emit, activation rehearsal)"         "impl=$n_impl local-callers=$n_local inline=$n_inline exists-callers=$n_calls newest-callers=$n_newest"
fi

# 67c2. the activation rehearsal specifically: it must not re-derive the depth.
#       F-2's copy was invisible to 67c above because it looked like a
#       different question; what made it wrong was `-d 1` written out by hand
#       in a block whose installed line carries -R. Pin the absence.
#       Comments are stripped first: the block explains the old `-d 1` in prose
#       on purpose, and a test that cannot tell the explanation from the code
#       would forbid writing down why.
dryrun_block=$(awk '/dry-run test of each dataset/{f=1} f{print} f&&/^    if \[ "\$failed"/{exit}' "$ZFSBACKUP"     | grep -v '^[[:space:]]*#')
if printf '%s
' "$dryrun_block" | grep -q -- '-d 1'; then
    bad "67c2: the activation rehearsal does not hardcode a probe depth"         "'-d 1' still appears in the dry-run block"
else
    ok "67c2: the activation rehearsal does not hardcode a probe depth"
fi

# 67d. both transfer sites still carry the passive branch itself.
for fn in cmd_seed cmd_final_catchup; do
    body=$(awk -v F="$fn" 'index($0, F "() {")==1{f=1} f{print} f&&/^\}$/{exit}' "$ZFSBACKUP")
    # 2026-08-23: the family root is profile-derived now (profile_family_root),
    # so the branch adopts with -m "$seed_root" -e instead of the automated_
    # literal this test used to pin. The question is unchanged: the branch
    # must still exist and still adopt (-e) under the family name.
    if printf '%s
' "$body" | grep -q 'seed_flags=(-m "\$seed_root" -e)'; then
        ok "67d: $fn seeds passively when the family exists"
    else
        bad "67d: $fn seeds passively when the family exists" "brak galezi w $fn"
    fi
done

# 67e. the engine half (owner-authorized unfreeze, snapget v2.70): an
#      under -R -e ANY member with no matching family (the recv -p path
#      containers, and equally a bare root whose family lives in its
#      descendants) is scaffolding -- skipped with a log, never a failure --
#      and an aggregate guard fails the run only when NOTHING in the whole
#      expansion had a family. A plainly named dataset (no -R) keeps the hard
#      error. Source-grep of the frozen file; the live proof is the chain's
#      R2 running green. Owner 2026-11-07: when EVERY member had no snapshot at
#      all (ADOPT_EMPTY), the subtree has nothing to copy -- rc 0 with a log line;
#      the live proof of that split is scenarios S14.
SG="$(dirname "$ZFSBACKUP")/snapget.sh"
if grep -q 'scaffolding under -R -e, skipped' "$SG"    && grep -q 'ADOPT_SKIPPED' "$SG"    && grep -q 'ADOPT_EMPTY' "$SG"    && grep -q 'nothing to copy (-e -R); not a failure' "$SG"    && grep -q 'No matching family anywhere under the requested root' "$SG"    && grep -q 'log 0 "No source snapshots found"' "$SG"; then
    ok "67e: snapget skips family-less expanded children under -e, roots still fail hard"
else
    bad "67e: snapget skips family-less expanded children under -e, roots still fail hard"         "$(grep -c 'scaffolding, skipped' "$SG") skip / $(grep -c 'REQUESTED_ROOTS' "$SG") roots"
fi

# 63i. an unknown policy is refused rather than silently treated as one of them.
out=$(ctx nonsense "" "" "" ""); rc=$?
if printf '%s' "$out" | grep -q "unknown policy"; then
    ok "63i: an unknown policy is refused by name"
else
    bad "63i: an unknown policy is refused by name" "rc=$rc out=$out"
fi

# ---------------------------------------------------------------------------
# 68. THE PROBE MUST NOT ANSWER A QUESTION IT COULD NOT ASK.
#
# Found on review and measured live 2026-08-22 on the LAB6 chain, with a working
# positive control:
#
#   live channel, dataset WITH a family    -> exists: yes
#   live channel, dataset with no family   -> exists: no
#   SAME dataset with a family, host down  -> exists: no    <-- the defect
#
# The seed call site reads "no family" as licence for an ACTIVE seed, which
# stamps snapshots on a source this relationship may not own. That is how
# LAB6-F4's damage begins: the chain middle gets re-stamped, its owner's GFS
# ladder destroys its own base, and the pulls wedge on a GUID refusal. So an
# unreachable source must be its own answer, and every caller must refuse on it.
#
# Behavioural, not a source-grep: ssh is stubbed per case and the real functions
# run. 67c/67c2 pin the SHAPE; these pin what it DOES.
probe_case() {   # <family-stub-body> <scope-stub-body> -> "<exists-rc> <scope-rc>"
    (
        source "$ZFSBACKUP"
        # One stub, two questions: it dispatches on the remote command the way
        # the real sshd would, so each function gets its own answer and the
        # cases below can vary them independently.
        __fam="$1"; __scope="$2"
        ssh() {
            case "$*" in
                *"zfs list"*) eval "$__fam" ;;
                *"test -s"*)  eval "$__scope" ;;
                *) return 127 ;;
            esac
        }
        load_ssh_opts() { LOAD_SSH_OPTS=(); }
        peer_scope_granted_hash_path() { echo /tmp/whatever.sha256; }
        LOAD_ACCOUNT=probe; LOAD_HOST=probe.invalid; COLLECTOR_LABEL=probe
        PEER_SAVED_RECURSIVE_ROOTS=""
        source_family_exists rpool/x; e=$?
        has_committed_scope; s=$?
        echo "$e $s"
    ) 2>/dev/null
}

# 68a. POSITIVE CONTROL -- the source answers and there IS a family / a sidecar.
got=$(probe_case 'printf "rpool/x@automated_hourly_2026-01-01_00-00-00	1735689600
"; return 0' 'return 0')
if [ "$got" = "0 0" ]; then
    ok "68a: source answers, family present + scope signed -> 0 0"
else
    bad "68a: source answers, family present + scope signed -> 0 0" "dostalem: $got"
fi

# 68b. NEGATIVE CONTROL -- the source answers, and the answer is "nothing here".
#      An existing dataset with no snapshots is rc 0 + empty output; a missing
#      sidecar is `test -s` exiting 1. Both are real answers, both may continue.
got=$(probe_case 'return 0' 'return 1')
if [ "$got" = "1 1" ]; then
    ok "68b: source answers 'nothing here' -> 1 1 (no family, no scope)"
else
    bad "68b: source answers 'nothing here' -> 1 1 (no family, no scope)" "dostalem: $got"
fi

# 68c. THE DEFECT -- ssh's own failure status. Must differ from 68b.
got=$(probe_case 'return 255' 'return 255')
if [ "$got" = "2 2" ]; then
    ok "68c: SSH transport error -> 2 2 (unknown), NOT confused with 'nothing here'"
else
    bad "68c: SSH transport error -> 2 2 (unknown), NOT confused with 'nothing here'"         "dostalem: $got -- rowne 68b znaczy, ze martwe lacze nadal mowi 'nie ma rodziny'"
fi

# 68e. The other way to get no output: the remote `zfs list` itself failed --
#      dataset gone, or the delegated account cannot see it. Also not evidence
#      of an empty family, and also not a licence to seed actively.
got=$(probe_case 'return 1' 'return 0')
case "$got" in
    "2 "*) ok "68e: remote 'zfs list' failure -> unknown, not 'no family'" ;;
    *)     bad "68e: remote 'zfs list' failure -> unknown, not 'no family'" "dostalem: $got" ;;
esac

# 68f. THE ONE THAT MATTERS: SSH error -> refusal, and no fallback to the
#      recorded dataset list. 68c proves the probe returns 2; this proves what
#      the consumer DOES with it, which is the property the fix exists for.
#      `has_committed_scope || return 0` used to mean a dead link downgraded the
#      relationship out of THE SIGNED SCOPE IS THE CONTRACT (#101) and back to
#      whatever list was on file -- silently, and with the run continuing.
#
#      Paired with its own control: a source that genuinely has no sidecar must
#      STILL continue on the recorded list, because that is the legacy path and
#      breaking it would be a different bug wearing this fix's clothes.
resolve_case() {   # <scope-stub-body> -> "<rc>"
    (
        source "$ZFSBACKUP"
        __scope="$1"
        ssh() { case "$*" in *"test -s"*) eval "$__scope" ;; *) return 0 ;; esac; }
        load_ssh_opts() { LOAD_SSH_OPTS=(); }
        peer_scope_granted_hash_path() { echo /tmp/whatever.sha256; }
        LOAD_ACCOUNT=probe; LOAD_HOST=probe.invalid; COLLECTOR_LABEL=probe
        PEER_SAVED_MODE=""
        PEER_SAVED_DATASETS="rpool/stara rpool/lista"
        resolve_mode_datasets
        echo "rc=$?"
    ) 2>&1
}

got=$(resolve_case 'return 255')
if printf '%s' "$got" | grep -q "rc=0"; then
    bad "68f: SSH 255 -> resolve_mode_datasets REFUSES (no fallback to the recorded list)"         "wrocilo rc=0 -- martwe lacze przeszlo jako 'brak podpisu' i lista zostala uzyta"
elif printf '%s' "$got" | grep -qi "cannot reach"; then
    ok "68f: SSH 255 -> resolve_mode_datasets REFUSES (no fallback to the recorded list)"
else
    bad "68f: SSH 255 -> resolve_mode_datasets REFUSES (no fallback to the recorded list)"         "odmowilo, ale nie tym powodem: $got"
fi

# 68g. CONTROL for 68f -- a real "no sidecar here" must still continue on the
#      recorded list, or 68f would pass for the wrong reason (everything dies).
got=$(resolve_case 'return 1')
if printf '%s' "$got" | grep -q "rc=0"; then
    ok "68g: no sidecar (a real answer) -> still continues on the recorded list"
else
    bad "68g: no sidecar (a real answer) -> still continues on the recorded list" "$got"
fi

# 68d. and the callers must REFUSE rather than pick a default. The behaviour is
#      a die() inside a long command, so "every call site handles it" is the one
#      thing a source-grep is the right instrument for.
# Three consumers refuse outright -- the emit-time passivity decision and the
# two seed sites (seed, final-catchup) -- and the activation rehearsal reports
# its own UNKNOWN rather than reusing the "no snapshot reachable" wording, since
# the two need different fixes. Counted, so adding a consumer without an
# unknown branch fails here rather than at 3am on someone's chain middle.
n_die=$(grep -c 'die_probe_unknown "\$' "$ZFSBACKUP")
n_rehearsal=$(grep -c 'UNKNOWN (passive)' "$ZFSBACKUP")
n_scope=$(grep -c 'has signed a scope for this relationship' "$ZFSBACKUP")
if [ "$n_die" -eq 3 ] && [ "$n_rehearsal" -eq 1 ] && [ "$n_scope" -eq 1 ]; then
    ok "68d: all five consumers (3 refusals, rehearsal, committed-scope) branch on unknown"
else
    bad "68d: all five consumers (3 refusals, rehearsal, committed-scope) branch on unknown"         "die=$n_die rehearsal=$n_rehearsal scope=$n_scope"
fi

# ---------------------------------------------------------------------------
# THE GATE. Everything that asserts must appear ABOVE this line.
#
# Section 68 was appended BELOW it (2026-08-22) and the reviewer caught what
# that cost: the runner has `set -u` but not `set -e`, and bad() ends in
# FAIL=$((FAIL+1)), an arithmetic assignment that succeeds. So an assertion
# placed after the gate could raise FAIL and the process would still exit 0 --
# CI green, test failing, nobody the wiser. The test that was written to stop a
# fail-open was itself failing open.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# A PROMPT AFTER AN ssh CALL MUST STILL BE ANSWERABLE.
#
# ssh without -n reads its stdin to EOF and hands it to the remote command. No
# call in zfs-backup.sh wants that, but every one of them ATE whatever the
# operator's stdin held -- so `seed` and `activate`, which both resolve the
# peer's scope over ssh before asking for confirmation, could never be answered
# from a pipe. They refused with "not confirmed" no matter what was fed in.
# On a terminal it works, so it only ever appeared once something was scripted.
# Found running issue #9's four-command trial, 2026-08-23; measured on pve9:
#
#     printf 'ZOSTALO\n' | { ssh root@peer true; read -r x; echo "[${x:-PUSTO}]"; }
#       -> [PUSTO]
#
# Two checks, because neither alone is enough:
#   1. behavioural -- drive a real function that calls ssh, then read. The ssh
#      stub reproduces the documented behaviour (drain stdin unless -n), which
#      is what the live measurement above showed;
#   2. completeness -- every ssh invocation in the file carries -n. Deliberately
#      syntactic: the property IS the flag, and case 1 can only ever cover the
#      one call site it drives.
# ---------------------------------------------------------------------------
ssh_stdin_probe=$( printf 'ODPOWIEDZ\n' | (
    source "$ZFSBACKUP" 2>/dev/null
    # Stands in for ssh(1): consumes stdin exactly when -n is absent.
    ssh() {
        local a keep_stdin=1
        for a in "$@"; do [ "$a" = "-n" ] && keep_stdin=0; done
        [ "$keep_stdin" -eq 1 ] && cat >/dev/null
        return 0
    }
    load_ssh_opts() { LOAD_SSH_OPTS=(-o BatchMode=yes); }
    LOAD_ACCOUNT=acct; LOAD_HOST=peer; COLLECTOR_LABEL=x
    peer_scope_granted_hash_path() { echo /tmp/nic; }
    has_committed_scope >/dev/null 2>&1
    read -r answer
    printf '%s' "${answer:-PUSTO}"
) )
if [ "$ssh_stdin_probe" = "ODPOWIEDZ" ]; then
    ok "ssh: a prompt after an ssh call still receives the operator's answer"
else
    bad "ssh: a prompt after an ssh call still receives the operator's answer" \
        "przeczytano: ${ssh_stdin_probe:-NIC} -- ssh zjadl stdin, monit bedzie nieodpowiadalny"
fi

# ONE exemption, keyed on an explicit marker, not on judgement: the
# stdin-carrier variant exists because --grant-remotely pipes the scope stanza
# into `cat > file` on the source, and -n there writes an EMPTY scope -- the
# 2026-08-23 sweep did exactly that and killed the automatic enrolment for a
# few hours (the empty-scope grammar guard kept it fail-closed). The marker
# must appear on the offending line itself; an unmarked -n-less ssh still fails.
ssh_no_n=$(grep -nE '(^|[^a-z_])ssh ' "$ZFSBACKUP" \
           | grep -v '^\s*[0-9]*:\s*#' \
           | grep -vE 'ssh -n ' \
           | grep -vE '\.ssh|ssh_opts|ssh_flags|SSH_OPTS|known_hosts|ssh-keygen|root-ssh|ssh\(1\)|stdin-carrier|# ')
if [ -z "$ssh_no_n" ]; then
    ok "ssh: every invocation in zfs-backup.sh passes -n"
else
    bad "ssh: every invocation in zfs-backup.sh passes -n" \
        "bez -n:" "$(printf '%s' "$ssh_no_n" | cut -c1-140)"
fi
# The carrier itself must exist and must NOT have -n -- a future sweep that
# "fixes" it recreates the empty-scope breakage, so its shape is pinned.
if grep -q 'rux_root_ssh_in()' "$ZFSBACKUP"    && ! product_fn "$ZFSBACKUP" rux_root_ssh_in | grep -qE 'ssh -n '; then
    ok "ssh: the stdin-carrier variant exists and does NOT pass -n"
else
    bad "ssh: the stdin-carrier variant exists and does NOT pass -n"         "$(product_fn "$ZFSBACKUP" rux_root_ssh_in | grep 'ssh ' | head -1)"
fi

# 96 (migrate-profile) removed with the verb, X27 (owner 2026-10-14): a collector moved to
# a profile is "Uzyj szablonu" on each relationship now.

# ===========================================================================
# TWO ROOTS: what we ship, and what this host decided.
#
#   <package>/profiles/            factory. Replaced wholesale by `git pull`,
#                                  so a host must never edit it -- the next
#                                  update would take the edit away in silence.
#   /etc/zfs-snapshot-all/profiles local. Sits beside clients/, peers/ and the
#                                  config these profiles generate, and survives
#                                  every update because nothing in the checkout
#                                  points at it.
#
# "Never carried to GitHub" is a consequence of the LOCATION, not a rule anyone
# has to remember: /etc is not in the checkout, so no gesture -- not `git add
# .`, not a stray commit -- can take a local profile upstream.
#
# The fleet decided this rather than convention: pve1 carries FOUR copies of the
# package (root's, the delegated account's, and two in /tmp). A profiles.local/
# beside the checkout would exist once per copy, and "where are this host's
# profiles" would depend on which account ran the command.
UR="$WORK/userroot"; rm -rf "$UR"; mkdir -p "$UR"
sed 's/^\tkeep           = 7$/\tkeep           = 99/' "$REPO/profiles/prod.conf" > "$UR/prod.conf"

pr_file() { ( PROFILE_USER_ROOT="$UR"; profile_file "$1" 2>/dev/null ); }

# Owner note 24 (2026-10-09): an own template may NOT carry a factory name -- a
# local file of that name used to replace the factory profile in silence. The
# factory name now resolves to the factory file; the local one is ignored
# (list-profiles shows it as "shadow", save-profile refuses to write one).
if [ "$(pr_file prod)" = "$PROFILE_ROOT/prod.conf" ]; then
    ok "96A roots: a name present in BOTH resolves to the FACTORY profile (the local file of that name is ignored)"
else
    bad "96A roots: a name present in both resolves to the factory profile" "got '$(pr_file prod)'"
fi

# CONTROL: a name the host does NOT override still resolves to the factory one.
# Without this, the assertion above would pass against a build that always
# answered with the user root, override or not.
if [ "$(pr_file default)" = "$PROFILE_ROOT/default.conf" ]; then
    ok "96A roots control: a name the host does not override still comes from the package"
else
    bad "96A roots control: a name the host does not override comes from the package" "got '$(pr_file default)'"
fi

# A PROFILE IS A FILE, SO ITS NAME IS A FILE NAME.
#
# The first resolver appended `.conf` to any argument without a '/', so
# `--profile=firma.conf` went looking for firma.conf.conf and only the
# extension-less shorthand worked. That is the opposite of the instruction it
# was written for -- "profil to plik, mozemy podac jego nazwe" -- and the
# shorthand is the alias, not the interface.
cp "$REPO/profiles/prod.conf" "$UR/firma.conf"
nm_case() { ( PROFILE_USER_ROOT="$UR"; profile_file "$1" ); }

if [ "$(nm_case firma.conf)" = "$UR/firma.conf" ]; then
    ok "96B name: a FILE NAME from the host's directory resolves to that file"
else
    bad "96B name: a file name from the host's directory resolves to that file" "got '$(nm_case firma.conf)'"
fi

if [ "$(nm_case default.conf)" = "$PROFILE_ROOT/default.conf" ]; then
    ok "96B name: a FILE NAME from the package resolves to that file"
else
    bad "96B name: a file name from the package resolves to that file" "got '$(nm_case default.conf)'"
fi

if [ "$(nm_case /tmp/somewhere/else.conf)" = "/tmp/somewhere/else.conf" ]; then
    ok "96B name: an explicit path is taken as given, with nothing searched"
else
    bad "96B name: an explicit path is taken as given" "got '$(nm_case /tmp/somewhere/else.conf)'"
fi

# CONTROL: the extension-less shorthand still works, because every existing
# client record, test and habit says --profile=default. Without this the three
# above would pass against a build that simply stopped resolving names.
if [ "$(nm_case default)" = "$PROFILE_ROOT/default.conf" ]; then
    ok "96B control: the extension-less shorthand still resolves"
else
    bad "96B control: the extension-less shorthand still resolves" "got '$(nm_case default)'"
fi

# ...and the NAME used for namespacing drops the extension either way, or a
# profile addressed by file name would namespace its templates as
# profile__firma.conf__hourly.
if [ "$(profile_name_of "$UR/firma.conf")" = "firma" ] && [ "$(profile_name_of firma)" = "firma" ]; then
    ok "96B name: the template namespace is the bare name, however the profile was addressed"
else
    bad "96B name: the template namespace is the bare name" \
        "path='$(profile_name_of "$UR/firma.conf")' bare='$(profile_name_of firma)'"
fi

# A local profile under its OWN name resolves to the local file -- the control
# that the user root is still read. (The digest half of this test went with
# profile_digest and migrate-profile, X27 2026-10-14.)
cp "$UR/prod.conf" "$UR/prod-moj.conf"
if [ "$(pr_file prod-moj)" = "$UR/prod-moj.conf" ]; then
    ok "96A roots: an own name still resolves locally"
else
    bad "96A roots: own-name resolution" "own='$(pr_file prod-moj)'"
fi
rm -f "$UR/prod-moj.conf"


# ===========================================================================
# THIS HOST'S DEFAULTS: settings.ini
#
# For the handful of things that are neither policy nor topology. A profile says
# what to keep; a relationship says where from and where to; neither can say "on
# this machine a catch-up older than half an hour is too stale to reuse" -- that
# is a property of the host and its link.
#
# Until now such values lived only in environment variables with built-in
# defaults, which means they were settable by whoever remembered to export them
# and by nobody else.
#
# NOT a second place to say what a profile already says. The tier holds a
# decision, this file holds the default for when a tier is silent -- the same
# layering server.conf's DEFAULT_TARGET already uses. A per-profile settings
# file would rebuild the two-sources-of-truth problem this tree spent a day
# removing from the bandwidth manifest; the profile IS the per-profile file.
# ===========================================================================
SI="$WORK/settings"; rm -rf "$SI"; mkdir -p "$SI"
printf '# komentarz\ncatchup_max_age = 3600   # i komentarz w linii\npusty =\n' > "$SI/settings.ini"

si_read() { ( SETTINGS_FILE="$1"; settings_get "$2" "$3" ); }

if [ "$(si_read "$SI/settings.ini" catchup_max_age 1800)" = "3600" ]; then
    ok "settings: a value is read from the file, and a trailing comment is not part of it"
else
    bad "settings: a value is read from the file without its trailing comment" \
        "got '$(si_read "$SI/settings.ini" catchup_max_age 1800)'"
fi

# A key written with nothing after it means "I meant to set this" and getting
# the built-in silently would hide the mistake -- the same rule the config
# grammar already applies to blank fields. Falling back is what it does; the
# point of pinning it is that the behaviour is CHOSEN, not accidental.
if [ "$(si_read "$SI/settings.ini" pusty 1800)" = "1800" ]; then
    ok "settings: a key present but blank falls back rather than resolving to nothing"
else
    bad "settings: a key present but blank falls back" "got '$(si_read "$SI/settings.ini" pusty 1800)'"
fi

if [ "$(si_read "$SI/settings.ini" nie_ma 1800)" = "1800" ] \
   && [ "$(si_read "$SI/nie-ma-pliku.ini" catchup_max_age 1800)" = "1800" ]; then
    ok "settings control: an absent key and an absent FILE both give the built-in default"
else
    bad "settings control: an absent key and an absent file give the built-in default" \
        "key='$(si_read "$SI/settings.ini" nie_ma 1800)' file='$(si_read "$SI/nie-ma-pliku.ini" catchup_max_age 1800)'"
fi

# PRECEDENCE, end to end through the real assignment rather than through the
# reader alone: environment, then file, then built-in. The environment wins
# because that is what the suites use to pin a value -- a host file that could
# override a test would make the test a liar.
# unset FIRST: this suite sources zfs-backup.sh at the top, so CATCHUP_MAX_AGE
# is already 1800 in the parent and a subshell inherits it. ${VAR:-...} then
# keeps the inherited value -- correct behaviour, since an inherited variable IS
# the environment layer, but it left the test unable to observe the file layer
# it was written for.
si_env() { ( unset CATCHUP_MAX_AGE; export SETTINGS_FILE="$1"; [ -n "$2" ] && export CATCHUP_MAX_AGE="$2"
             . "$ZFSBACKUP" >/dev/null 2>&1 || true; printf '%s' "${CATCHUP_MAX_AGE:-BRAK}" ) }
si_a="$(si_env "$SI/settings.ini" 99)"
si_b="$(si_env "$SI/settings.ini" "")"
si_c="$(si_env "$SI/nie-ma-pliku.ini" "")"
if [ "$si_a" = "99" ] && [ "$si_b" = "3600" ] && [ "$si_c" = "1800" ]; then
    ok "settings: precedence is environment, then the host file, then the built-in"
else
    bad "settings: precedence is environment, then the host file, then the built-in" \
        "env='$si_a' file='$si_b' builtin='$si_c'"
fi

# NOTE ON WHERE THIS LIVES: test/linkfields lifts code fragments out of the
# files under test and runs them in a temp script -- it never sources
# zfs-backup.sh. Written there, every assertion below "passed" because
# cmd_set_bandwidth did not exist: rc was 127, the config was untouched, and the
# control read that as correct refusal. A test that cannot call the thing it
# names is not a weak test, it is a false one.
# --- 15. ONE TRANSACTION FOR THE WHOLE PAIR ---------------------------------
#
# REV F4b, owner's choice between the two shapes: the cap change becomes a
# single previewed transaction over every relationship of the pair, rather than
# the runtime learning to read the manifest (which would have meant CONFIG is no
# longer the runtime truth).
#
# The defect being closed: the cap belongs to the PAIR and lives in the pairing
# manifest, but an ACTIVE relationship carries it MATERIALISED in its [dataset:]
# section and in the installed cron line. Rewriting the manifest alone left the
# two disagreeing until somebody re-activated each relationship by hand,
# remembering to, one at a time.
SB="$WORK/setbw"; rm -rf "$SB"; mkdir -p "$SB/clients" "$SB/peerstate" "$SB/dir" "$SB/bin"
printf '#!/bin/sh\ncase " $* " in *" -l "*) printf "# BEGIN zfs-backup-managed\n# END zfs-backup-managed\n";; esac\nexit 0\n' > "$SB/bin/crontab"
chmod +x "$SB/bin/crontab"
printf 'PEER_SAVED_LOCAL_USER=root\nPEER_SAVED_BANDWIDTH=2M\n' > "$SB/peerstate/10.5.5.5.conf"
printf 'DEFAULT_TARGET=tank/backups\nCRON_CONFIG=%s/dir/jobs.conf\n' "$SB" > "$SB/server.conf"

# TWO relationships across ONE link -- the shape the whole finding is about.
{ printf '[defaults]\n\thost_label = sbtest\n\n'
  printf '[template:hourly]\n\tsend_schedule  = 7 * * * *\n\tprefix         = automated_hourly_\n'
  printf '\tnotify_word    = snapshot\n\tprune_schedule = 27 * * * *\n\tpattern        = automated_hourly\n\tkeep           = 24\n\n'
  for n in one two; do
    printf '[dataset:tank/backups/%s/tank/src]\n' "$n"
    printf '\t# managed-by: zfs-backup.sh client=%s\n' "$n"
    printf '\tuse_template = hourly\n\tsrc          = acct@10.5.5.5:tank/src\n'
    printf '\tbandwidth    = 2M\n\trecursive    = flat\n\tpair_label   = %s\n\tnotify       = %s-at\n\n' "$n" "$n"
  done
} > "$SB/dir/jobs.conf"
for n in one two; do
  { printf 'CLIENT_NAME=%s\nPEER_HOST=10.5.5.5\nSTATE=active\n' "$n"
    printf 'MANAGED_DATASETS=tank/backups/%s/tank/src\n' "$n"
    printf 'CRON_CONFIG=%s/dir/jobs.conf\n' "$SB"
  } > "$SB/clients/$n.conf"
done

sb_run() {   # <rate or -> -> rc
    local arg="--bandwidth=$1"; [ "$1" = "-" ] && arg="--bandwidth="
    ( PATH="$SB/bin:$PATH"
      atomic_replace_and_install() { mv -f "$2" "$1"; }
      assert_cron_config_matches_installed() { :; }; assert_no_foreign_managed_block() { :; }
      assert_target_block_not_clobbered() { :; }; assert_config_readable_by_target() { :; }
      show_activation_proposal() { :; }
      CLIENTS_DIR="$SB/clients" PEER_STATE_DIR="$SB/peerstate" SERVER_CONF="$SB/server.conf" \
      cmd_set_bandwidth --peer=10.5.5.5 "$arg" --config="$SB/dir/jobs.conf" --yes ) >/dev/null 2>&1
}
# Either spelling: the fixture writes an ALIGNED `bandwidth    = 2M`, while a
# field this tool INSERTS is single-spaced (`bandwidth = 8M`). Pinning one of
# them made two assertions fail for a reason unrelated to what they test.
sb_capn()     { grep -cE "^	bandwidth[ 	]*= $1\$" "$SB/dir/jobs.conf"; }
sb_caps()     { sb_capn 8M; }
sb_manifest() { grep -m1 '^PEER_SAVED_BANDWIDTH=' "$SB/peerstate/10.5.5.5.conf" | cut -d= -f2-; }

sb_run 8M
{ [ "$(sb_caps)" -eq 2 ] && [ "$(sb_manifest)" = "8M" ]; } \
    && ok "pair-tx: one command moves BOTH relationships and the manifest together" \
    || bad "pair-tx: one command moves both relationships and the manifest" \
           "sections at 8M=$(sb_caps) manifest='$(sb_manifest)'"

# Removing a cap must take the LINE with it, not leave a stale one throttling
# the link -- set_or_remove, not update.
sb_run -
{ [ "$(grep -c '^	bandwidth' "$SB/dir/jobs.conf")" -eq 0 ] && [ -z "$(sb_manifest)" ]; } \
    && ok "pair-tx: an empty rate removes the field from every section and empties the manifest" \
    || bad "pair-tx: an empty rate removes the field everywhere" \
           "bandwidth lines left=$(grep -c '^	bandwidth' "$SB/dir/jobs.conf") manifest='$(sb_manifest)'"

# (a) A MANIFEST THAT DOES NOT CARRY THE KEY YET.
#
# The first cut only REWROTE an existing PEER_SAVED_BANDWIDTH= line. A manifest
# predating the field -- or written by an older deploy.sh -- kept no cap at all
# while the CONFIG got one, and `mv` reported success either way. My own test
# could not see it, because its fixture always started with the key present.
# That is the more useful half of this assertion: a fixture that always contains
# the thing under test cannot fail.
printf 'PEER_SAVED_LOCAL_USER=root\n' > "$SB/peerstate/10.5.5.5.conf"
sb_run 8M
{ [ "$(sb_caps)" -eq 2 ] && [ "$(sb_manifest)" = "8M" ]; } \
    && ok "pair-tx: the cap is APPENDED to a manifest that had no such key" \
    || bad "pair-tx: the cap is appended to a manifest that had no such key" \
           "sections at 8M=$(sb_caps) manifest='$(sb_manifest)'"

# (b) A FORCED FAILURE OF THE MANIFEST PUBLISH.
#
# The first cut warned and exited zero, leaving the jobs on the new cap and the
# manifest on the old -- the exact divergence this command exists to end, moved
# later in the sequence. "One transaction" has to mean the failure case too.
printf 'PEER_SAVED_LOCAL_USER=root\nPEER_SAVED_BANDWIDTH=2M\n' > "$SB/peerstate/10.5.5.5.conf"
rm -f "$SB/reinstalled-from"
sb_run 2M
sb_out="$( ( PATH="$SB/bin:$PATH"
             # Fail ONLY the manifest rename, by its destination. Matching the
             # last argument, because atomic_replace_and_install's own mv is
             # stubbed below and must keep working.
             mv() { local last="${!#}"; case "$last" in *peerstate*) return 1 ;; esac; command mv "$@"; }
             atomic_replace_and_install() { command mv -f "$2" "$1"; }
             assert_cron_config_matches_installed() { :; }; assert_no_foreign_managed_block() { :; }
             assert_target_block_not_clobbered() { :; }; assert_config_readable_by_target() { :; }
             show_activation_proposal() { :; }
             # The CRONTAB is the third element of the declared transaction and
             # the first version of this control did not look at it -- it checked
             # config and manifest and stubbed this to a bare `return 0`, so
             # "everything agrees" was asserted about two thirds of the claim.
             # Record what the reinstall would have rendered FROM: the rollback
             # restores the config first and reinstalls from it, so this file
             # ends up holding the OLD cap if, and only if, both steps ran.
             gencron_as_target() {
                 case " $* " in
                     *" --install "*) grep -m1 "^	bandwidth" "$SB/dir/jobs.conf" > "$SB/reinstalled-from" 2>/dev/null || : ;;
                 esac
                 return 0
             }
             CLIENTS_DIR="$SB/clients" PEER_STATE_DIR="$SB/peerstate" SERVER_CONF="$SB/server.conf" \
             cmd_set_bandwidth --peer=10.5.5.5 --bandwidth=8M --config="$SB/dir/jobs.conf" --yes ) 2>&1 )"
sb_rc=$?
{ [ "$sb_rc" -ne 0 ] \
  && [ "$(sb_capn 2M)" -eq 2 ] \
  && [ "$(sb_manifest)" = "2M" ] \
  && grep -q '2M' "$SB/reinstalled-from" 2>/dev/null; } \
    && ok "pair-tx: a manifest publish failure ROLLS BACK -- config, crontab and manifest all stay on the old cap, rc is non-zero" \
    || bad "pair-tx: a manifest publish failure rolls back" \
           "rc=$sb_rc sections at 2M=$(sb_capn 2M) manifest='$(sb_manifest)' crontab-from='$(cat "$SB/reinstalled-from" 2>/dev/null | tr -d "\t")'" \
           "$(printf '%s' "$sb_out" | tail -1)"

# CONTROL: a peer with no pairing manifest is refused, and nothing moves --
# without it the assertions above would pass against a build that rewrites
# sections for any string at all.
cp "$SB/dir/jobs.conf" "$SB/before.conf"
( PATH="$SB/bin:$PATH"
  CLIENTS_DIR="$SB/clients" PEER_STATE_DIR="$SB/peerstate" SERVER_CONF="$SB/server.conf" \
  cmd_set_bandwidth --peer=10.9.9.9 --bandwidth=4M --config="$SB/dir/jobs.conf" --yes ) >/dev/null 2>&1
sb_rc=$?
{ [ "$sb_rc" -ne 0 ] && cmp -s "$SB/before.conf" "$SB/dir/jobs.conf"; } \
    && ok "pair-tx control: an unpaired peer is refused and the config is untouched" \
    || bad "pair-tx control: an unpaired peer is refused and the config is untouched" "rc=$sb_rc"


# 122 (migrate-profile by path) removed with the verb, X27 (owner 2026-10-14).

# THE INSTALLED BLOCK'S SOURCE IS CHECKED BEFORE IT IS REPLACED.
#
# There is one managed block per crontab, so whichever config last rendered it
# owns the whole thing -- and a command resolving to a different config replaces
# every job the first one installed, including ones it has never heard of.
#
# Measured on pve9, 2026-08-29: three replica jobs installed from
# /root/replab.conf vanished when remove-client ran and resolved elsewhere.
# Nothing said a word; they were noticed only because a hash in an unrelated
# audit line was the one from before they existed.
#
# Asserted structurally -- the guard is wired into the single door every writer
# goes through -- and that is what this can honestly claim. Its runtime behaviour
# was checked on the lab: installing from /root/other.conf over a block rendered
# from /root/replab.conf printed both paths and what would be lost.
if grep -q '^warn_if_block_has_other_source()' "$ZFSBACKUP"; then
    ok "block-source guard: the check exists"
else
    bad "block-source guard: the check exists"
fi
_air="$(product_fn "$ZFSBACKUP" atomic_replace_and_install)"
case "$_air" in
    *warn_if_block_has_other_source*)
        ok "BLOCK-SOURCE GUARD: CALLED FROM THE ONE DOOR EVERY WRITER USES" ;;
    *)  bad "BLOCK-SOURCE GUARD: CALLED FROM THE ONE DOOR EVERY WRITER USES" \
            "atomic_replace_and_install does not call it, so a writer could replace a foreign block silently" ;;
esac
# It must compare with the SAME normaliser the missing-config guard uses, or the
# two would disagree about what "a different file" means.
case "$(product_fn "$ZFSBACKUP" warn_if_block_has_other_source)" in
    *normalize_cron_source*) ok "block-source guard: shares the path normaliser" ;;
    *) bad "block-source guard: shares the path normaliser" ;;
esac


# --- LEGACY EXCLUSION FIELDS IN A CLIENT RECORD ------------------------------
#
# The exclusion fields were renamed on 2026-09-01. The CLI and CONFIG halves of
# that rename fail LOUDLY on the old spelling -- unknown option, unknown field.
# The RECORD half would not have: the readers look the new names up by name, so
# an old record comes back with no exclusions at all and the next re-activation
# drops every -X and -E the relationship was enrolled with, silently.
#
# Zero such records existed on any of the five hosts when the rename landed, so
# this refusal should never fire in practice. That is precisely why it is
# asserted rather than argued: "should never" is a claim about a measurement
# somebody took once, not a property of the code.
LEG="$WORK/legacy"; mkdir -p "$LEG"
leg_load() {   # <record lines...> -> the loader's output
    local f="$LEG/rec.conf"; : > "$f"
    printf 'PEER_HOST=10.0.0.1\n' > "$f"
    local l; for l in "$@"; do printf '%s\n' "$l" >> "$f"; done
    ( peer_label() { echo lab; }; peer_manifest_path() { echo /nonexistent; }
      load_client_and_connection "$f" ) 2>&1
}
for spec in 'EXCLUDE_SNAP_1=vzdump|EXCLUDE_FAMILY_1' 'EXCLUDE_1=-swap$|EXCLUDE_CHILD_1'; do
    fld="${spec%%|*}"; want="${spec##*|}"
    out="$(leg_load "$fld")"
    if case "$out" in *"legacy field '${fld%%=*}'"*) true ;; *) false ;; esac \
       && case "$out" in *"$want"*) true ;; *) false ;; esac; then
        ok "legacy record field ${fld%%=*} is refused, naming its replacement"
    else
        bad "legacy record field ${fld%%=*} is refused, naming its replacement" "$out"
    fi
done

# The control the two negatives above cannot give: a guard that refused every
# EXCLUDE_* would pass both and break every record written since the rename.
# These must reach the manifest check, i.e. get PAST the guard.
for fld in 'EXCLUDE_FAMILY_1=vzdump' 'EXCLUDE_CHILD_1=-swap$'; do
    out="$(leg_load "$fld")"
    case "$out" in
        *"legacy field"*) bad "control: ${fld%%=*} is NOT refused" "the guard is too wide: $out" ;;
        *) ok "control: ${fld%%=*} passes the guard" ;;
    esac
done

# ...and a record with no exclusions at all, the commonest shape on the estate.
out="$(leg_load)"
case "$out" in
    *"legacy field"*) bad "control: a record with no exclusions passes the guard" "$out" ;;
    *) ok "control: a record with no exclusions passes the guard" ;;
esac



# --- --source-profile: asymmetric retention ---------------------------------
#
# Owner, 2026-09-03: a source short of disk under a collector with plenty --
# "jestem zmuszony przycinac retencje w zrodle szybciej, ale na celu chce
# utrzymac pelny profil, bo to backup w koncu".
#
# Two SHIPPED profiles, not fixtures, and they are the owner's own case:
# d7h24 and d30h24 keep the SAME families (automated_hourly, automated_daily)
# for different lengths, while d30 keeps daily ONLY. So the legitimate
# asymmetry and the refused one are both real files a person could name.
SP="$WORK/sourceprofile"
rm -rf "$SP"; mkdir -p "$SP/root"
cp "$REPO"/profiles/d7h24.conf "$REPO"/profiles/d30h24.conf "$REPO"/profiles/d30.conf \
   "$REPO"/profiles/d30h24-gfs.conf "$REPO"/profiles/d7h24-gfs.conf "$SP/root/"

sp_run() {   # <target-profile> <source-profile or ""> <extra shell>
    PROFILE_ROOT="$SP/root" bash -c "
        source '$ZFSBACKUP'
        PROFILE_ROOT='$SP/root'
        PROFILE_ACTIVE='$1'; load_active_profile
        SRC_PROFILE_NAME='$2'
        source_profile_prepare '$1'
        $3
    " 2>&1
}

# 1. THE OWNER'S CASE RENDERS, and renders something DIFFERENT from the target.
#    A run that merely exits 0 proves nothing here: the whole feature is that
#    the two sides stop being copies of each other, so the discriminator is
#    that the two fragments differ.
out=$(sp_run d30h24 d7h24 'diff -q "$(profile_retention_fragment)" "$(source_retention_fragment)" >/dev/null && echo SAME || echo DIFFERENT'); rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "DIFFERENT" ]; then
    ok "--source-profile: a shorter source ladder under a longer target renders a DIFFERENT source fragment"
else
    bad "--source-profile: a shorter source ladder under a longer target renders a DIFFERENT source fragment" "rc=$rc" "$out"
fi

# 2. POSITIVE CONTROL FOR 1. Without the flag the two are the SAME file --
#    the owner's stated condition, and the behaviour every existing
#    relationship depends on. If this said DIFFERENT, test 1 would be
#    measuring nothing but its own noise.
out=$(sp_run d30h24 '' 'diff -q "$(profile_retention_fragment)" "$(source_retention_fragment)" >/dev/null && echo SAME || echo DIFFERENT')
if [ "$out" = "SAME" ]; then
    ok "--source-profile omitted: the source fragment IS the target fragment, unchanged"
else
    bad "--source-profile omitted: the source fragment IS the target fragment, unchanged" "$out"
fi

# 3. NAMING THE SAME PROFILE ON BOTH SIDES collapses to that same path rather
#    than staging a needless second copy of it.
out=$(sp_run d30h24 d30h24 'printf "[%s]" "$SRC_PROFILE_NAME"')
if [ "$out" = "[]" ]; then
    ok "--source-profile equal to --profile collapses to the no-asymmetry path"
else
    bad "--source-profile equal to --profile collapses to the no-asymmetry path" "$out"
fi

# 4. A DIFFERENT FAMILY IS REFUSED. d30 prunes automated_daily only; against a
#    target that also carries hourly, the source's hourly snapshots would never
#    be pruned -- and because delsnaps matching nothing exits 0, the nightly
#    job would report success while the disk filled. Fail-open, silently. This
#    refusal is the reason the feature is safe to ship at all.
out=$(sp_run d30h24 d30 'echo REACHED'); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'different snapshot FAMILY' \
   && ! printf '%s' "$out" | grep -q 'REACHED'; then
    ok "--source-profile: a profile pruning a different FAMILY is refused before anything renders"
else
    bad "--source-profile: a profile pruning a different FAMILY is refused before anything renders" "rc=$rc" "$out"
fi

# 5. THE REMOTE HALF IS CREATE-TIME, like --profile beside it.
#    REV-20260811-107 preserves a source retention the admin edited by hand.
#    If a re-activation restaged the recorded preset, it would render straight
#    over that edit -- the operator would lose their change to a re-activation
#    performed for some unrelated reason. is_new=0 must stage nothing.
out=$(PROFILE_ROOT="$SP/root" bash -c "
    source '$ZFSBACKUP'
    PROFILE_ROOT='$SP/root'; PROFILE_ACTIVE=d30h24; load_active_profile
    SOURCE_PROFILE=d7h24
    apply_client_profile_choice 0 d30h24
    printf '[%s]' \"\$SRC_PROFILE_NAME\"" 2>&1)
if [ "$out" = "[]" ]; then
    ok "activate-client: a RE-activation does not restage the recorded source profile"
else
    bad "activate-client: a RE-activation does not restage the recorded source profile" "$out"
fi

# 6. POSITIVE CONTROL FOR 5: the FIRST activation does stage it. Otherwise 5
#    would pass just as well against a feature that never works at all.
out=$(PROFILE_ROOT="$SP/root" bash -c "
    source '$ZFSBACKUP'
    PROFILE_ROOT='$SP/root'; PROFILE_ACTIVE=d30h24; load_active_profile
    SOURCE_PROFILE=d7h24
    apply_client_profile_choice 1 d30h24
    printf '[%s]' \"\$SRC_PROFILE_NAME\"" 2>&1)
if [ "$out" = "[d7h24]" ]; then
    ok "activate-client: the FIRST activation stages the recorded source profile"
else
    bad "activate-client: the FIRST activation stages the recorded source profile" "$out"
fi

# 7. add-client RECORDS the field...
mkdir -p "$SP/clients"
printf '#!/bin/bash\nexit 0\n' > "$SP/deploy_marker.sh"; chmod +x "$SP/deploy_marker.sh"
printf 'DEFAULT_TARGET=tank/backups\nCRON_CONFIG=%s/jobs.conf\n' "$SP" > "$SP/server.conf"
( SERVER_CONF="$SP/server.conf" CLIENTS_DIR="$SP/clients" DEPLOY="$SP/deploy_marker.sh" \
  PROFILE_ROOT="$SP/root"
  cmd_add_client "spc"  --lan=10.0.0.1 --datasets="tank/x" --profile=d30h24 --source-profile=d7h24
  cmd_add_client "spc2" --lan=10.0.0.2 --datasets="tank/x" --profile=d30h24 ) >/dev/null 2>&1
if grep -q '^SOURCE_PROFILE=d7h24$' "$SP/clients/spc.conf"; then
    ok "add-client: --source-profile is recorded in the client record"
else
    bad "add-client: --source-profile is recorded in the client record" "$(cat "$SP/clients/spc.conf" 2>&1)"
fi

# 8. ...and writes NO field at all without it. An empty SOURCE_PROFILE= would
#    read the same to the code, but a record that grew a line it never had is
#    a record whose meaning has to be re-derived by whoever reads it next. The
#    absent field IS the contract: same preset on both sides.
#
#    RUN IN THE SAME PROCESS AS 7, deliberately. SRC_PROFILE_NAME is a global,
#    and the first cut of this test used a fresh subshell -- which passed while
#    a second add-client in one process was in fact inheriting the first one's
#    --source-profile. A subshell per call tests the shell, not the code.
if [ -f "$SP/clients/spc2.conf" ] && ! grep -q 'SOURCE_PROFILE' "$SP/clients/spc2.conf"; then
    ok "add-client without --source-profile writes no SOURCE_PROFILE line at all"
else
    bad "add-client without --source-profile writes no SOURCE_PROFILE line at all" "$(cat "$SP/clients/spc2.conf" 2>&1)"
fi

# 9. A TYPO DIES AT ENROLMENT, before any pairing or key exchange -- the same
#    boundary --profile rides, and for the reason written above it: an
#    operator who mistypes one of two profile names on one line should not
#    find out at the first activate-client on a live host.
#    The refusal must NAME THE FLAG. load_active_profile's own message says
#    "profile 'x': ..." which is true and useless when two were passed.
out=$( SERVER_CONF="$SP/server.conf" CLIENTS_DIR="$SP/clients" DEPLOY="$SP/deploy_marker.sh" \
       PROFILE_ROOT="$SP/root" \
       cmd_add_client "sptypo" --lan=10.0.0.3 --datasets="tank/x" --profile=d30h24 --source-profile=nosuchprofile 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "source-profile='nosuchprofile'" \
   && [ ! -f "$SP/clients/sptypo.conf" ]; then
    ok "add-client: a typo'd --source-profile is refused by name and leaves no record"
else
    bad "add-client: a typo'd --source-profile is refused by name and leaves no record" "rc=$rc" "$out"
fi

# 10. ...and so does a FAMILY mismatch. This is the mistake most likely to
#     follow a typo -- a real profile, wrong ladder -- and the one that fails
#     OPEN if it survives to the source's nightly prune.
out=$( SERVER_CONF="$SP/server.conf" CLIENTS_DIR="$SP/clients" DEPLOY="$SP/deploy_marker.sh" \
       PROFILE_ROOT="$SP/root" \
       cmd_add_client "spfam" --lan=10.0.0.4 --datasets="tank/x" --profile=d30h24 --source-profile=d30 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'different snapshot FAMILY' \
   && [ ! -f "$SP/clients/spfam.conf" ]; then
    ok "add-client: a source profile of a different FAMILY is refused at enrolment"
else
    bad "add-client: a source profile of a different FAMILY is refused at enrolment" "rc=$rc" "$out"
fi

# 11. A FAMILY IS THE PATTERN **AND HOW IT IS COUNTED**.
#
#     d30h24 and d30h24-gfs carry the same two families and differ by one line,
#     `gfs = yes`. The first keeps the 30 newest daily snapshots; the second
#     keeps one per daily bucket. Compared on pattern alone this passed -- both
#     sides "keep 30", and a different 30, so the two copies diverge in WHICH
#     snapshots survive and nobody reasoned about which.
out=$(sp_run d30h24 d30h24-gfs 'echo REACHED'); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'different snapshot FAMILY' \
   && ! printf '%s' "$out" | grep -q 'REACHED'; then
    ok "--source-profile: a LADDER source under a FLAT target is refused"
else
    bad "--source-profile: a LADDER source under a FLAT target is refused" "rc=$rc" "$out"
fi

# 12. ...and the refusal says which shape each side has, because "different
#     family" printed over two identical pattern lists would read like a bug.
if printf '%s' "$out" | grep -q 'automated_daily(flat)' \
   && printf '%s' "$out" | grep -q 'automated_daily(ladder)'; then
    ok "--source-profile: the refusal names the counting shape, not just the pattern"
else
    bad "--source-profile: the refusal names the counting shape, not just the pattern" "$out"
fi

# 13. POSITIVE CONTROL FOR 11, and the one that stops this becoming "refuse
#     every GFS profile": two LADDERS differing only in how much they keep are
#     the legitimate asymmetry, exactly as two flat profiles are.
out=$(sp_run d30h24-gfs d7h24-gfs 'echo REACHED'); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'REACHED'; then
    ok "--source-profile: two LADDERS differing only in counts still pair"
else
    bad "--source-profile: two LADDERS differing only in counts still pair" "rc=$rc" "$out"
fi

# 14. A PRUNE-ONLY PROFILE IS A SUPPORTED SHAPE. Owner, 2026-09-03: a profile
#     carries far more than retention, and naming a whole one to move a single
#     number is what made this feature awkward. A profile with no [dataset] --
#     it creates nothing, it only says how much to keep -- is the answer, and
#     it needs no code: with no creation half there is nothing to leak.
#
#     profiles/README.md documents this as THE way to say "the source keeps
#     less", so it is a promise and it gets a test.
cat > "$SP/root/pruneonly.conf" <<'PRUNEONLYEOF'
[profile]
	description = tylko retencja -- 7 dobowych, 24 godzinowe
	version     = 1
[template:keep_hourly]
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	keep           = 24
	notify_word    = prune
[template:keep_daily]
	prune_schedule = 31 1 * * *
	pattern        = automated_daily
	keep           = 7
	notify_word    = prune
[prune]
	use_template = keep_hourly,keep_daily
PRUNEONLYEOF
out=$(sp_run d30h24 pruneonly 'for id in $(profile_prune_ref_ids "$(source_retention_fragment)"); do profile_template_section "$id" "$SRC_PROFILE_TPL_FILE"; done'); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -qE 'retain[[:space:]]*=[[:space:]]*-D7'; then
    ok "--source-profile: a profile with no [dataset] section pairs and renders its retention"
else
    bad "--source-profile: a profile with no [dataset] section pairs and renders its retention" "rc=$rc" "$out"
fi

# 15. ...and the whole point of that shape: no creation half, nothing to leak.
#     A FLAT profile's tiers are self-contained, so naming one as the source
#     drags quiesce into a prune template where delsnaps has no such flag --
#     dead weight that validates cleanly. A prune-only profile cannot do that.
if ! printf '%s' "$out" | grep -qE 'quiesce|send_schedule|prefix|monitor_'; then
    ok "--source-profile: a prune-only profile carries no creation-half field at all"
else
    bad "--source-profile: a prune-only profile carries no creation-half field at all" "$out"
fi


fi   # --- koniec sekcji retention ---
if want records; then
# ============================================================================
# RECORDS ARE DATA (2026-09-03). Self-contained; always eligible, also under
# `--section records`. Until this change every reader of a client record, a
# pairing manifest or the pause marker `.`-sourced the file -- executed it --
# and a field the file did not carry kept the previous record's value. The
# readers are now record_get/record_load in lib-backup-common.sh. Discriminating
# control against main: the first two assertions FAIL there (the substitution
# runs; nothing refuses the field name), the last two pin the mechanism that
# replaced four hand-rolled copies of the clearing.
# ============================================================================
RD="$WORK/records"; rm -rf "$RD"; mkdir -p "$RD/clients" "$RD/rel"
cat > "$RD/clients/pve2.conf" <<EOF
CLIENT_NAME=pve2
PEER_HOST=192.168.28.8
ACTIVE_ENDPOINT=192.168.28.8:22
STATE=active
CLIENT_TARGET=\$(touch "$RD/EXECUTED")
EOF
out=$(CLIENTS_DIR="$RD/clients" RELATIONSHIPS_DIR="$RD/rel" bash "$ZFSBACKUP" status 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$RD/EXECUTED" ] && printf '%s' "$out" | grep -q '^pve2 .*state=active'; then
    ok "records: a command substitution inside a record field is data -- status lists the record and runs nothing"
else
    bad "records: a command substitution inside a record field is data -- status lists the record and runs nothing" \
        "rc=$rc executed=$([ -e "$RD/EXECUTED" ] && echo YES || echo no)" "$out"
fi

cat > "$RD/clients/evil.conf" <<'EOF'
CLIENT_NAME=evil
PATH=/nonexistent
STATE=active
EOF
# The refusal is a die, and since the fatal-die change below it ends the
# program even from the list view's per-record subshell: an inventory that
# silently skipped the file it could not trust would be the fail-open shape.
out=$(CLIENTS_DIR="$RD/clients" RELATIONSHIPS_DIR="$RD/rel" bash "$ZFSBACKUP" status 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "evil.conf: 'PATH' is not a field name"; then
    ok "records: a record naming a shell variable as a field is refused by name, and status stops there"
else
    bad "records: a record naming a shell variable as a field is refused by name, and status stops there" "rc=$rc" "$out"
fi
rm -f "$RD/clients/evil.conf"

# The unquoter must read back exactly what write_client_field (printf %q) and
# deploy.sh's manifest heredoc write, under both locales a host runs in: cron's
# C locale turns every non-ASCII byte of a dataset name into $'\NNN'.
rt_out=$(bash -c '
    set -u; . "$1"; fail=0
    vals=("" "hdd/a b" "it'"'"'s" "\$HOME" "a=b" "~x" "2026-09-03 12:00:00" "ssh-ed25519 AAAAC3Nz root@pve9" "q\"q" "\`id\`" "\$(id)" "back\\slash" "#hash" "!bang" "{brace}" "$(printf "\305\202\303\263d\305\272")" "$(printf "tab\there")" "$(printf "nl\nhere")")
    for loc in C.UTF-8 C; do for v in "${vals[@]}"; do
        w=$(LC_ALL=$loc printf "%q" "$v"); record_unquote "$w"
        [ "$REPLY" = "$v" ] || { echo "MISMATCH [$loc] $w -> $(printf %q "$REPLY")"; fail=1; }
    done; done
    for w in "hdd/backups" "\"hdd/a hdd/b\"" "'"'"'ssh-ed25519 AAAA root@x'"'"'" "\"\"" "'"'"''"'"'"; do
        eval "want=$w"; record_unquote "$w"
        [ "$REPLY" = "$want" ] || { echo "MISMATCH heredoc $w -> $(printf %q "$REPLY")"; fail=1; }
    done
    record_unquote "\"\$HOME\"";  [ "$REPLY" = "\$HOME" ] || { echo "EXPANDED \$HOME inside double quotes"; fail=1; }
    record_unquote "a b";        [ "$REPLY" = "a" ]      || { echo "bare value did not stop at the blank"; fail=1; }
    [ "$fail" -eq 0 ] && echo ROUNDTRIP-OK
' _ "$REPO/lib-backup-common.sh" 2>&1)
if [ "$rt_out" = "ROUNDTRIP-OK" ]; then
    ok "records: record_unquote reads back every shape printf %q and the manifest heredoc write, in C and UTF-8 locales"
else
    bad "records: record_unquote reads back every shape printf %q and the manifest heredoc write, in C and UTF-8 locales" "$rt_out"
fi

# Two records in one shell: the second carries no BANDWIDTH and no EXCLUDE_CHILD_1,
# so after loading it both must read as absent -- and a manifest loaded into
# its own set must not clear the client's fields.
printf 'CLIENT_NAME=a\nSTATE=active\nBANDWIDTH=2M\nEXCLUDE_CHILD_1=hdd/a\\ b\n' > "$RD/a.conf"
printf 'CLIENT_NAME=b\nSTATE=active\n' > "$RD/b.conf"
printf 'PEER_SAVED_TARGET=hdd/x\nPEER_SAVED_DATASETS="hdd/a hdd/b"\n' > "$RD/m.conf"
lk_out=$(bash -c '
    set -u; . "$1"
    record_load client "$2"; a="[$BANDWIDTH][$EXCLUDE_CHILD_1]"
    record_load client "$3"; b="[${BANDWIDTH:-}][${EXCLUDE_CHILD_1:-}][$CLIENT_NAME]"
    record_load manifest "$4"; m="[$CLIENT_NAME][$PEER_SAVED_DATASETS]"
    printf "%s %s %s" "$a" "$b" "$m"
' _ "$REPO/lib-backup-common.sh" "$RD/a.conf" "$RD/b.conf" "$RD/m.conf" 2>&1)
if [ "$lk_out" = "[2M][hdd/a b] [][][b] [b][hdd/a hdd/b]" ]; then
    ok "records: the second record in one shell does not inherit the first one's fields; a manifest load leaves the client's fields alone"
else
    bad "records: the second record in one shell does not inherit the first one's fields; a manifest load leaves the client's fields alone" "$lk_out"
fi


# server.conf goes through the same reader. read_server_conf kept `.`-sourcing
# the file after the 2026-09-03 change (its own comment explains why it must
# not clear fields it does not own; record_load meets that by construction),
# so a DEFAULT_TARGET carrying a command substitution ran on every add-client
# that consulted the default. Now it reaches add-client as text and nothing
# runs. Discriminating control: on main the touch fires and this fails.
SV="$RD/server"; mkdir -p "$SV/clients"
printf 'DEFAULT_TARGET=$(touch "%s/SRV-EXECUTED")\nCRON_CONFIG=%s/jobs.conf\n' "$RD" "$SV" > "$SV/server.conf"
printf '#!/bin/bash\nexit 0\n' > "$SV/deploy_marker.sh"; chmod +x "$SV/deploy_marker.sh"
out=$(SERVER_CONF="$SV/server.conf" CLIENTS_DIR="$SV/clients" RELATIONSHIPS_DIR="$RD/rel" DEPLOY="$SV/deploy_marker.sh" \
      bash "$ZFSBACKUP" add-client srvtest --host=10.0.0.1 --datasets=tank/x 2>&1); rc=$?
if [ ! -e "$RD/SRV-EXECUTED" ]; then
    ok "records: a command substitution in server.conf's DEFAULT_TARGET is data -- add-client runs nothing"
else
    bad "records: a command substitution in server.conf's DEFAULT_TARGET is data -- add-client runs nothing" "rc=$rc" "$out"
fi

# ----------------------------------------------------------------------------
# THE FIELD GATE IS A LIST OF WHAT THE PACKAGE WRITES (REV-20260904-134).
# record_load assigns by NAME into the reader's own shell, so any uppercase
# name a record carries lands on whatever variable of the reader has that
# name. The reviewer's reproducer: DIE_MAIN_PID= in a client record cleared
# the pid the fatal die kills, so `bad host` FATAL-ed inside the substitution
# and set-endpoint carried on to a second refusal. A deny-list of shell
# variables cannot close that; a per-set list of what the package WRITES can,
# and record_field_allowed is that list. Four assertions: the reproducer
# verbatim; the class (a reader global, a field of ANOTHER set, a malformed
# numbered field -- refused in every set); every listed name round-trips; and
# the writers, derived from the program text, are all listed. Discriminating
# control on ac05727 (the reviewed head): the reproducer prints two FATALs,
# every negative probe loads, and there is no per-set list to derive from.
# ----------------------------------------------------------------------------
RG="$RD/fieldgate"; rm -rf "$RG"; mkdir -p "$RG/clients" "$RG/rel"
printf '%s\n' 'CLIENT_NAME=pve2' 'PEER_HOST=192.168.28.8' 'ACTIVE_ENDPOINT=192.168.28.8:22' \
    'STATE=seed_complete' 'DIE_MAIN_PID=' > "$RG/clients/pve2.conf"
before=$(cat "$RG/clients/pve2.conf")
out=$(CLIENTS_DIR="$RG/clients" RELATIONSHIPS_DIR="$RG/rel" bash "$ZFSBACKUP" set-endpoint pve2 --host='bad host' 2>&1); rc=$?
nfatal=$(printf '%s\n' "$out" | grep -c '^FATAL:')
# The record is refused at the load, which in set-endpoint comes BEFORE the
# host is parsed -- so the one FATAL names the field, not the host; the
# property the review asked for (status 1, one message, nothing after it ran,
# the record untouched) is what is asserted.
if [ "$rc" -eq 1 ] && [ "$nfatal" -eq 1 ] \
        && printf '%s' "$out" | grep -q "pve2.conf: 'DIE_MAIN_PID' is not a field name this package writes in a client record" \
        && ! printf '%s' "$out" | grep -q 'refusing to switch' \
        && ! printf '%s' "$out" | grep -q 'invalid endpoint host' \
        && [ "$(cat "$RG/clients/pve2.conf")" = "$before" ]; then
    ok "field gate: a client record carrying DIE_MAIN_PID= is refused before the name is assigned -- one FATAL, status 1, nothing after it ran, record untouched"
else
    bad "field gate: a client record carrying DIE_MAIN_PID= is refused before the name is assigned -- one FATAL, status 1, nothing after it ran, record untouched" \
        "rc=$rc fatals=$nfatal" "$out"
fi

# The class. Each probe is one record with one field, loaded into the named
# set through the real reader; the positives prove the probe can load at all.
# The numbered families are probed one by one (REV-134 follow-up: a check on
# the last underscore-separated component alone admitted EXCLUDE_FOO_1).
fg_probe() {   # <set> <KEY=value> -> loaded | refused
    printf '%s\n' "$2" > "$RG/probe.conf"
    ( . "$REPO/lib-backup-common.sh"; die() { exit 9; }; record_load "$1" "$RG/probe.conf" >/dev/null 2>&1 )
    case $? in 9) echo refused ;; 0) echo loaded ;; *) echo "rc=$?" ;; esac
}
fg_got=""; fg_want=""
while read -r set line want; do
    [ -n "$set" ] || continue
    fg_got="$fg_got $set:${line%%=*}=$(fg_probe "$set" "$line")"
    fg_want="$fg_want $set:${line%%=*}=$want"
done <<'EOF'
client   CLIENT_NAME=x            loaded
client   EXCLUDE_FAMILY_2=x       loaded
client   EXCLUDE_CHILD_1=x        loaded
client   EXCLUDE_SNAP_1=x         loaded
client   EXCLUDE_1=x              loaded
manifest PEER_SAVED_TARGET=x      loaded
pause    PAUSED_AT=x              loaded
server   DEFAULT_TARGET=x         loaded
client   DIE_MAIN_PID=            refused
client   SRC_PROFILE_NAME=x       refused
client   PEER_SAVED_TARGET=x      refused
client   EXCLUDE_FAMILY_=x        refused
client   EXCLUDE_FOO=x            refused
client   EXCLUDE_FOO_1=x          refused
client   EXCLUDE_FOO_BAR_1=x      refused
client   EXCLUDE_FAMILY_1_2=x     refused
client   EXCLUDE_SNAP_1A=x        refused
manifest PEER_MODE=x              refused
manifest CLIENT_NAME=x            refused
manifest DIE_MAIN_PID=            refused
pause    STATE=x                  refused
server   DIE_MAIN_PID=            refused
EOF
if [ "$fg_got" = "$fg_want" ]; then
    ok "field gate: every set refuses an uppercase name it does not write -- a reader global, another set's field, a malformed numbered field -- and loads its own"
else
    bad "field gate: every set refuses an uppercase name it does not write -- a reader global, another set's field, a malformed numbered field -- and loads its own" \
        "got: $fg_got" "want:$fg_want"
fi

# Every listed name round-trips, and every writer is listed. The list is read
# from the reader's own text (numbered patterns stand in with index 1); the
# writers are read from the programs' text: write_client_field's first
# argument, the manifest-family keys of deploy.sh's heredocs and printf
# stamps, the stamps zfs-backup.sh appends, and setup-server's echo lines.
RECLIB="$REPO/lib-record.sh"; [ -r "$RECLIB" ] || RECLIB="$REPO/lib-backup-common.sh"   # where the reader lived before the split
if grep -q '^record_field_allowed()' "$RECLIB"; then
    gate_body=$(product_range "$RECLIB" '^record_field_allowed\(\)' '^}')
    fg_names() {   # <set> -> the names listed for that set, one per line
        printf '%s\n' "$gate_body" | awk -v want="$1" '
            /^[[:space:]]*(client|manifest|pause|server)\)/ { cur=$0; sub(/^[[:space:]]*/,"",cur); sub(/\).*/,"",cur); next }
            cur==want { s=$0; sub(/#.*/,"",s)
                while (match(s, /[A-Z][A-Z0-9_]*\*?/)) { t=substr(s,RSTART,RLENGTH); s=substr(s,RSTART+RLENGTH)
                    if (t ~ /_\*$/) { sub(/\*$/,"",t); print t "1" } else if (t ~ /_$/) print t "1"; else if (t !~ /\*/) print t } }' | sort -u
    }
    fg_rt_bad=""; fg_counts=""
    for set in client manifest pause server; do
        names=$(fg_names "$set"); n=$(printf '%s\n' "$names" | grep -c .)
        fg_counts="$fg_counts $set=$n"
        # RUX_MODE is a VALUE-checked field since REV-20261017-152 F1.2 (record_load
        # refuses a kind this package does not write), so it round-trips with a
        # legal kind; every other field keeps its marker value.
        printf '%s\n' "$names" | awk '{ v = ($1 == "RUX_MODE") ? "sync" : "v-" $1; printf "%s=%s\n", $1, v }' > "$RG/all-$set.conf"
        want=$(printf '%s\n' "$names" | awk '{ v = ($1 == "RUX_MODE") ? "sync" : "v-" $1; printf "%s=%s\n", $1, v }')
        got=$( . "$REPO/lib-backup-common.sh"; die() { echo "DIE: $*"; exit 9; }
               record_load "$set" "$RG/all-$set.conf" || echo "record_load rc=$?"
               for k in $names; do printf '%s=%s\n' "$k" "${!k-<unset>}"; done )
        [ "$got" = "$want" ] || fg_rt_bad="$fg_rt_bad $set"
    done
    # The floors are the 2026-09-04 measurement; a list may only grow.
    # pause: 2 -> 3 on 2026-10-15 (PAUSED_BY_GRANT, written by pause-writers).
    # pause: 3 -> 4 on 2026-10-18 (PAUSED_DISABLED, written by disable-client).
    fg_n() { printf '%s\n' "$fg_counts" | tr ' ' '\n' | sed -n "s/^$1=//p"; }
    if [ -z "$fg_rt_bad" ] && [ "$(fg_n client)" -ge 43 ] && [ "$(fg_n manifest)" -ge 30 ] && [ "$(fg_n pause)" = 4 ] && [ "$(fg_n server)" = 3 ]; then
        ok "field gate: every name each set lists round-trips through record_load ($fg_counts)"
    else
        bad "field gate: every name each set lists round-trips through record_load ($fg_counts)" "mismatched sets:${fg_rt_bad:-none}"
    fi

    fg_missing=$( . "$REPO/lib-backup-common.sh"; die() { exit 9; }
        chk() { record_field_allowed "$1" "$2" || printf ' %s:%s' "$1" "$2"; }
        for n in $(grep -ohE 'write_client_field +"?[A-Z][A-Z0-9_]*' "$ZFSBACKUP" "$REPO/zfs-restore.sh" "$REPO/deploy.sh" \
                   | sed -E 's/write_client_field +"?//' | sort -u); do
            case "$n" in *_) n="${n}1" ;; esac; chk client "$n"
        done
        for n in $( { awk '/<<-?["'"'"']?[A-Z_0-9]+["'"'"']?[[:space:]]*$/ { t=$0; sub(/.*<<-?["'"'"']?/,"",t); sub(/["'"'"']?[[:space:]]*$/,"",t); term=t; inh=1; next }
                            inh && $0 ~ "^[[:space:]]*"term"[[:space:]]*$" { inh=0; next }
                            inh && /^[A-Z][A-Z0-9_]*=/ { k=$0; sub(/=.*/,"",k); print k }' "$REPO/deploy.sh"
                     grep -ohE "printf +['\"][A-Z][A-Z0-9_]*=" "$REPO/deploy.sh" "$ZFSBACKUP" | grep -oE '[A-Z][A-Z0-9_]*'
                   } | grep -E '^(PEER_(SAVED|JOIN|ROTATING|CURRENT|PREVIOUS)|GRANTED_REMOTELY_BY)' | sort -u); do
            chk manifest "$n"
        done
        for n in $(grep -oE "printf +'PAUSED_[A-Z_]*=" "$ZFSBACKUP" | grep -oE 'PAUSED_[A-Z_]*' | sort -u); do chk pause "$n"; done
        # the stamps zfs-backup.sh appends go to three different files; each must be a field of SOME set
        for n in $(grep -oE "printf +'[A-Z][A-Z0-9_]*=" "$ZFSBACKUP" | grep -oE '[A-Z][A-Z0-9_]*' | sort -u); do
            record_field_allowed client "$n" || record_field_allowed manifest "$n" || record_field_allowed pause "$n" \
                || record_field_allowed server "$n" || printf ' stamp:%s' "$n"
        done )
    if [ -z "$fg_missing" ]; then
        ok "field gate: every field the programs write today is on its set's list (derived from write_client_field, the manifest heredocs and stamps, setup-server)"
    else
        bad "field gate: every field the programs write today is on its set's list (derived from write_client_field, the manifest heredocs and stamps, setup-server)" \
            "not listed:$fg_missing"
    fi
else
    bad "field gate: every name each set lists round-trips through record_load" "$RECLIB has no record_field_allowed -- the reader has no per-set list"
    bad "field gate: every field the programs write today is on its set's list (derived from write_client_field, the manifest heredocs and stamps, setup-server)" \
        "$RECLIB has no record_field_allowed -- nothing to derive against"
fi


fi   # --- koniec sekcji records ---
if want fataldie; then
# ============================================================================
# `die` INSIDE A `$( )` ENDS THE PROGRAM (2026-09-03). Self-contained; always
# eligible, also under `--section fataldie`. set-endpoint parses --host through
# `read ... <<< "$(parse_endpoint_arg "$host")"`: an invalid host makes the
# parser die INSIDE the substitution. On main that FATAL ended the subshell
# only, `read` got an empty host:port, and the command carried on to refuse
# the switch a second time for an unrelated reason ("no final catch-up has
# been run") -- two FATALs for one mistake, the first of which changed nothing.
# Discriminating control: on main the second FATAL is printed and this fails.
# Proven by RUNNING the program, not by sourcing it: a sourced harness cannot
# observe the property (lib-backup-common.sh says why).
# ============================================================================
FD="$WORK/fataldie"; rm -rf "$FD"; mkdir -p "$FD/clients" "$FD/rel"
cat > "$FD/clients/pve2.conf" <<'EOF'
CLIENT_NAME=pve2
PEER_HOST=192.168.28.8
ACTIVE_ENDPOINT=192.168.28.8:22
STATE=seed_complete
EOF
before=$(cat "$FD/clients/pve2.conf")
out=$(CLIENTS_DIR="$FD/clients" RELATIONSHIPS_DIR="$FD/rel" bash "$ZFSBACKUP" set-endpoint pve2 --host='bad host' 2>&1); rc=$?
nfatal=$(printf '%s\n' "$out" | grep -c '^FATAL:')
if [ "$rc" -eq 1 ] && [ "$nfatal" -eq 1 ] && printf '%s' "$out" | grep -q 'invalid endpoint host' \
        && ! printf '%s' "$out" | grep -q 'refusing to switch' \
        && [ "$(cat "$FD/clients/pve2.conf")" = "$before" ]; then
    ok "fatal die: a die inside a \$( ) ends set-endpoint at that FATAL -- one message, status 1, nothing after it ran"
else
    bad "fatal die: a die inside a \$( ) ends set-endpoint at that FATAL -- one message, status 1, nothing after it ran" \
        "rc=$rc fatals=$nfatal" "$out"
fi

# The opt-out is a name at the site, and it has to keep working: `status NAME`
# on a record with no pairing manifest reports the peer as unknown instead of
# aborting the view (the loader dies inside the probe's substitution).
out=$(CLIENTS_DIR="$FD/clients" RELATIONSHIPS_DIR="$FD/rel" bash "$ZFSBACKUP" status pve2 2>&1); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '^Client: *pve2' && ! printf '%s' "$out" | grep -q '^FATAL:'; then
    ok "fatal die: the status view's confined probe still reports a manifest-less record instead of dying"
else
    bad "fatal die: the status view's confined probe still reports a manifest-less record instead of dying" "rc=$rc" "$out"
fi


fi   # --- koniec sekcji fataldie ---
if want invocation; then
# ============================================================================
# PER-INVOCATION STATE IS RESET AT ENTRY (2026-09-03). Self-contained; always
# eligible, also under `--section invocation`. SRC_PROFILE_NAME is a global
# read by the source-profile resolver; a stale value from an earlier command
# in the same process must be gone by the time any consumer of it runs. The
# harness sources the program, plants a stale value, and reads it back at the
# moment the command dies on its bad arguments -- which is after the entry
# reset and before anything else. Discriminating control: activate-client had
# no reset on main and reports the stale value there; add-client and
# local-backup carried their own copies and pin the consolidated helper.
# ============================================================================
inv_probe() {   # <command function> <args...> -> what SRC_PROFILE_NAME held when the command died
    CLIENTS_DIR="$WORK/nonexistent-clients" bash -c '
        . "$1"; shift
        die() { printf "[%s]" "$SRC_PROFILE_NAME"; exit 1; }
        SRC_PROFILE_NAME=stale
        "$@"
        printf "[%s]" "$SRC_PROFILE_NAME"
    ' _ "$ZFSBACKUP" "$@" 2>/dev/null
}
for probe in "cmd_activate_client no-such-client" "cmd_add_client bad/name" "cmd_local_backup --no-such-flag"; do
    # shellcheck disable=SC2086
    got=$(inv_probe $probe)
    if [ "$got" = "[]" ]; then
        ok "invocation: ${probe%% *} clears SRC_PROFILE_NAME before it does anything else"
    else
        bad "invocation: ${probe%% *} clears SRC_PROFILE_NAME before it does anything else" "read back: ${got:-<nothing>}"
    fi
done


fi   # --- koniec sekcji invocation ---
if want flags; then
# ============================================================================
# ONE GRAMMAR PER SHARED FLAG (2026-09-03). Self-contained; always eligible,
# also under `--section flags`. Every command that takes --local-user refuses
# a value outside LOCAL_USER_GRAMMAR at parse time, with the SAME sentence,
# prefixed by the command that was typed; every command that takes --profile
# refuses a name that is not a plain identifier the same way. Run through the
# real CLI so the dispatcher, the parse loop and the refusal are all the
# program's. Discriminating control on main: rux refused neither at parse (a
# typo'd account reached deploy.sh --backup-user; a bad profile name reached
# add-client), and add-client / migrate-profile explained a path separator
# through profile_validate_file's own wording.
# ============================================================================
FL="$WORK/flags"; rm -rf "$FL"; mkdir -p "$FL/clients" "$FL/rel"
flag_run() {   # <args...> -> stderr+stdout; rc in $?
    SERVER_CONF="$FL/server.conf" CLIENTS_DIR="$FL/clients" RELATIONSHIPS_DIR="$FL/rel" \
    PROFILE_ROOT="$REPO/profiles" bash "$ZFSBACKUP" "$@" 2>&1
}
while IFS='|' read -r cmd args; do
    # shellcheck disable=SC2086
    out=$(flag_run $args); rc=$?
    want="$cmd: --local-user='BadName' is not a valid account name ("
    if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF "$want"; then
        ok "flags: $cmd refuses --local-user='BadName' (uppercase) at parse time, naming the command and the grammar"
    else
        bad "flags: $cmd refuses --local-user='BadName' (uppercase) at parse time, naming the command and the grammar" "rc=$rc" "$out"
    fi
done <<'EOF'
local-backup|local-backup --local-user=BadName --source=tank/x --target=tank/b
add-client|add-client flagtest --local-user=BadName --host=10.0.0.1 --datasets=tank/x
set-bandwidth|set-bandwidth --local-user=BadName --peer=10.0.0.1 --bandwidth=2M
audit-source-retention|audit-source-retention --local-user=BadName
rux|--source=10.0.0.1:tank/x --local-user=BadName --target=tank/b
EOF
while IFS='|' read -r cmd args; do
    # shellcheck disable=SC2086
    out=$(flag_run $args); rc=$?
    want="$cmd: --profile='-x' is not a valid profile name"
    if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF "$want"; then
        ok "flags: $cmd refuses a flag-shaped --profile='-x' at parse time, naming the command"
    else
        bad "flags: $cmd refuses a flag-shaped --profile='-x' at parse time, naming the command" "rc=$rc" "$out"
    fi
done <<'EOF'
local-backup|local-backup --profile=-x --source=tank/x --target=tank/b
add-client|add-client flagtest --profile=-x --host=10.0.0.1 --datasets=tank/x
rux|--source=10.0.0.1:tank/x --profile=-x --target=tank/b
EOF
# The grammar is the resolver's, not local-backup's old one: a profile FILE
# NAME (`default.conf`, exactly what profile_file documents) passes the parse
# in local-backup too. On main that command alone refused it as "not a valid
# profile name" -- a rule the other three commands never had.
out=$(flag_run local-backup --profile=default.conf --source=tank/x --target=tank/b); rc=$?
if ! printf '%s' "$out" | grep -q 'is not a valid profile name'; then
    ok "flags: local-backup accepts --profile=default.conf at parse time, like every other command"
else
    bad "flags: local-backup accepts --profile=default.conf at parse time, like every other command" "rc=$rc" "$out"
fi
# The grammar's one legal non-account answer survives the move: 'root' is not
# refused by the commands that take it (U39: setup-server, which once checked this, is gone).
out=$(flag_run local-backup --local-user=root --source=tank/x --target=tank/b); rc=$?
if ! printf '%s' "$out" | grep -q 'is not a valid account name'; then
    ok "flags: --local-user=root is still a legal answer at parse time"
else
    bad "flags: --local-user=root is still a legal answer at parse time" "rc=$rc" "$out"
fi


fi   # --- koniec sekcji flags ---
if want noeval; then
# ============================================================================
# NO COMMAND COMPOSED FROM TEXT (2026-09-03). Self-contained; always eligible,
# also under `--section noeval`. The program's last two `eval` sites read the
# numbered exclusion fields (`eval "v=\${EXCLUDE_CHILD_$i:-}"`): a command
# assembled from a string for a job bash does directly with indirect expansion
# (`n=EXCLUDE_CHILD_$i; v=${!n:-}`). Nothing observable changes -- the number
# was the only thing that varied and the value was never re-parsed either way
# -- so the discriminator is the mechanism itself: the eval count, red on
# main (2). The rest pins the contract the form change must keep: every
# numbered field is read in order, numbering stops at the first gap, and a
# value that LOOKS like a command stays a string.
# ============================================================================
# $REPO, not $SCRIPT_DIR: an earlier section re-points SCRIPT_DIR at its own
# fixture and never restores it.
. "$REPO/test/harness.sh"
n_eval=$(grep -c '^[[:space:]]*eval[[:space:]]' "$ZFSBACKUP")
if [ "$n_eval" -eq 0 ]; then
    ok "noeval: zfs-backup.sh composes no command from text (0 eval sites)"
else
    bad "noeval: zfs-backup.sh composes no command from text (0 eval sites)" "$n_eval site(s):" "$(grep -n '^[[:space:]]*eval[[:space:]]' "$ZFSBACKUP")"
fi
NE="$WORK/noeval"; rm -rf "$NE"; mkdir -p "$NE"
cat > "$NE/probe.sh" <<'EOF'
set -u
eval "$FN_X"; eval "$FN_P"; eval "$FN_L"; eval "$FN_G"
EXCLUDE_CHILD_1='-swap$'
EXCLUDE_CHILD_2='a b$(touch "$NE_MARK")'
EXCLUDE_CHILD_4='never reached: numbering stops at the first gap'
PASSIVE=1
EXCLUDE_FAMILY_1=vzdump
EXCLUDE_FAMILY_2='$(touch "$NE_MARK")'
printf '[%s][%s]' "$(client_exclude_flags)" "$(client_passive_flags)"
EOF
got=$(FN_X="$(product_fn "$ZFSBACKUP" client_exclude_flags)" FN_P="$(product_fn "$ZFSBACKUP" client_passive_flags)" \
      FN_L="$(product_fn "$ZFSBACKUP" client_family_list)" FN_G="$(product_fn "$ZFSBACKUP" client_family_exclude_flags)" \
      NE_MARK="$NE/marker" bash "$NE/probe.sh" 2>&1)
want='[ -X -swap$ -X a b$(touch "$NE_MARK")][ -e -E vzdump -E $(touch "$NE_MARK")]'
if [ "$got" = "$want" ]; then
    ok "noeval: numbered exclusion fields are read in order up to the first gap, as engine flags"
    # Only meaningful once the render above ran: an absent marker after a
    # probe that never called the functions would be a pass for no reason.
    if [ ! -e "$NE/marker" ]; then
        ok "noeval: a field value shaped like a command is rendered as text, never run"
    else
        bad "noeval: a field value shaped like a command is rendered as text, never run" "$NE/marker exists"
    fi
else
    bad "noeval: numbered exclusion fields are read in order up to the first gap, as engine flags" "want: $want" "got:  $got"
    bad "noeval: a field value shaped like a command is rendered as text, never run" "not measured: the render above did not run"
fi
got=$(FN_X="$(product_fn "$ZFSBACKUP" client_exclude_flags)" FN_P="$(product_fn "$ZFSBACKUP" client_passive_flags)" \
      bash -c 'set -u; eval "$FN_X"; eval "$FN_P"; printf "[%s][%s]" "$(client_exclude_flags)" "$(client_passive_flags)"' 2>&1)
if [ "$got" = "[][]" ]; then
    ok "noeval: no fields and no PASSIVE render nothing, under set -u"
else
    bad "noeval: no fields and no PASSIVE render nothing, under set -u" "$got"
fi


fi   # --- koniec sekcji noeval ---
if want passivepick; then
# ============================================================================
# A PASSIVE PICKUP TAKES EVERY FAMILY EXCEPT THE EXCLUDED ONES (R5-2, owner
# 2026-10-04). Self-contained; always eligible, also under `--section
# passivepick`.
#
# Measured on pve9 -> pve10 (pve9-synchro, 2026-09-25): the sync-chain section
# always carried 'prefix = automated_', snapget -m narrowed the pickup to that
# family, and a manual snapshot newer than the last automated_ one was never
# copied -- rc=0, nothing said. The owner's model is the one --passive already
# had: the newest snapshot of ANY family, minus the excluded ones, and by
# default those are Proxmox's three reserved families.
#
# Driven through the SHIPPED emit_client_sections, with the source probe stubbed
# to report an existing automated_ family -- the condition that makes a sync
# dataset passive in the first place.
# ============================================================================
PK="$WORK/passivepick"; rm -rf "$PK"; mkdir -p "$PK/clients"
pk_emit() {   # <profile> [EXCLUDE_FAMILY_1] -> the [dataset:] section, rc of the emit
    local prof="$1" fam="${2-}" wf="$PK/$1.conf"
    [ -n "${PK_KEEP:-}" ] || : > "$wf"
    ( unset PASSIVE EXCLUDE_FAMILY_1 EXCLUDE_FAMILY_2
      [ -n "$fam" ] && EXCLUDE_FAMILY_1="$fam"
      CLIENTS_DIR="$PK/clients" PEER_SAVED_MODE="${PK_MODE:-sync}" PEER_SAVED_TARGET="${PK_TARGET:-}"
      LOAD_LABEL=pk LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.4.4.4 LOAD_FLAGS="-K /dev/null"
      PEER_SAVED_DATASETS="rpool/data/vm-101" PROFILE_GFS="${PK_GFS:-1}"
      CREATED_AT="${PK_CREATED:-}" FAMILY_BORN_AT="${PK_BORN:-}"
      PROFILE_ACTIVE="$prof" PROFILE_LOADED=""
      ssh() { printf 'rpool/data/vm-101@automated_hourly_x\t100\n'; }
      load_ssh_opts() { LOAD_SSH_OPTS=(); }
      emit_client_sections "$wf" pk ${PK_NEW:+1} || exit 1
      [ -n "${PK_NEW:-}" ] && [ -f "${PROFILE_TPL_FILE:-}" ] && cat "$PROFILE_TPL_FILE" >> "$wf"
      exit 0 ) > "$PK/$prof.log" 2>&1 || return 1
    cp "$wf" "$PK/last.conf"
    sed -n '/^\[dataset:/,/^$/p' "$wf"
}
pk_def='vzdump -E __replicate_ -E __migration__'

# FAMILY_BORN_AT (variant campaign, pve10 2026-10-22). The stub's family is from epoch
# 100. A relationship born TODAY sees it as older -- someone else's -- and goes passive;
# the same relationship whose FIRST birth (carried by export/import) is epoch 10 sees
# its own family and keeps stamping. That is the import of a mirror that went passive.
PK_CREATED="2026-10-22 14:00:00" pk_emit default >/dev/null; rc=$?
PK_CREATED="2026-10-22 14:00:00" PK_BORN="@10" pk_emit d7h24 >/dev/null; rc2=$?
if [ "$rc" -eq 0 ] && grep -q 'PASSIVE consumption' "$PK/default.log" \
   && [ "$rc2" -eq 0 ] && ! grep -q 'PASSIVE consumption' "$PK/d7h24.log"; then
    ok "passivepick: FAMILY_BORN_AT decides -- born today: the older family is foreign (passive); first birth before it: the family is our own (not passive)"
else
    bad "passivepick: FAMILY_BORN_AT decides" "rc=$rc rc2=$rc2" "$(grep -h 'sync:' "$PK/default.log" "$PK/d7h24.log")"
fi
# ...and a GENUINE passive sync on a two-tier family-stamping profile (d7h24) is a
# config gen-cron accepts: its tiers pick up (-e) and create nothing, so the
# "creates automated_... but prunes automated_hourly" lint must not refuse it.
PK_NEW=1 PK_CREATED="2026-10-22 14:00:00" pk_emit d7h24 >/dev/null; rc=$?
{ printf '[defaults]\n\thost_label = x\n\n'; cat "$PK/last.conf"; } > "$PK/gc.conf"
gc_out=$(bash "$REPO/gen-cron.sh" -c "$PK/gc.conf" 2>&1); gc_rc=$?
if [ "$rc" -eq 0 ] && grep -q 'PASSIVE consumption' "$PK/d7h24.log" && [ "$gc_rc" -eq 0 ]; then
    ok "passivepick: a passive sync on d7h24 (two tiers, prefix = automated_) passes gen-cron -- an -e tier creates nothing"
else
    bad "passivepick: passive sync on d7h24 refused by gen-cron" "rc=$rc gc_rc=$gc_rc" "$(printf '%s' "$gc_out" | tail -3)"
fi

sec=$(pk_emit passive-flat); rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$sec" | grep -q 'PASSIVE consumption\|use_template' \
   && ! printf '%s\n' "$sec" | grep -qE '^[[:space:]]*prefix[[:space:]]*=' \
   && printf '%s\n' "$sec" | grep -qE "^[[:space:]]*flags[[:space:]]*= .* -e -E $pk_def -M\$" \
   && printf '%s\n' "$sec" | grep -qE '^[[:space:]]*monitor_exclude = vzdump,__replicate_,__migration__$'; then
    ok "passivepick: a sync-chain dataset on a PREFIXLESS profile (passive-flat) adopts any family -- no prefix line, -e plus the default -E list, and the monitor blind to the same families"
else
    bad "passivepick: a sync-chain dataset on a prefixless profile still narrows the pickup" "rc=$rc" "$sec" "$(tail -3 "$PK/passive-flat.log")"
fi

sec=$(pk_emit passive-flat smiec_); rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$sec" | grep -qE '^[[:space:]]*flags[[:space:]]*= .* -e -E smiec_ -M$' \
   && printf '%s\n' "$sec" | grep -qE '^[[:space:]]*monitor_exclude = smiec_$'; then
    ok "passivepick: ...a RECORDED exclusion list replaces the default rather than adding to it -- the record is the relationship's own decision"
else
    bad "passivepick: a recorded exclusion list is not what the section carries" "rc=$rc" "$sec"
fi

sec=$(pk_emit default); rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$sec" | grep -qE '^[[:space:]]*prefix[[:space:]]*= automated_$' \
   && printf '%s\n' "$sec" | grep -qE '^[[:space:]]*flags[[:space:]]*= -K /dev/null -e -M$' \
   && ! printf '%s\n' "$sec" | grep -q 'monitor_exclude' \
   && sed -n '/^\[prune:/,/^$/p' "$PK/last.conf" | grep -qE '^[[:space:]]*prune[[:space:]]*= no$'; then
    ok "passivepick control: a FAMILY-stamping profile (default) keeps adopting that family -- prefix automated_, bare -e -- because its ladder and its monitor know only that family"
else
    bad "passivepick control: the family-profile shape changed" "rc=$rc" "$sec"
fi
# OWN_SNAPSHOTS=1 (add-client --own-snapshots, 2026-10-24): the SAME fixture as the control
# above (the source carries an automated_ family), but the record says it is leftovers --
# the probe is skipped, the section stamps its own family (no -e), the log says why.
sec=$(OWN_SNAPSHOTS=1 pk_emit default); rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$sec" | grep -qE '^[[:space:]]*flags[[:space:]]*= -K /dev/null -M$' \
   && ! printf '%s\n' "$sec" | grep -qE '^[[:space:]]*flags[[:space:]]*=.* -e( |$)' \
   && grep -q 'OWN snapshots declared' "$PK/default.log" && ! grep -q 'PASSIVE consumption' "$PK/default.log"; then
    ok "passivepick: OWN_SNAPSHOTS=1 -- the family on the source is leftovers: no probe, flags without -e, the log says 'OWN snapshots declared'"
else
    bad "passivepick: OWN_SNAPSHOTS=1 must skip the passive probe" "rc=$rc" "$sec" "$(grep -h 'sync:' "$PK/default.log")"
fi

# SYNC IS A MIRROR (owner 2026-10-06): every sync pull above ends in -M, and
# the ladder profile's target [prune:] says prune = no (checked in the default
# case). The control: a BACKUP relationship keeps its own retention -- no -M,
# no prune = no.
sec=$(PK_MODE=backup PK_TARGET=tank/backups pk_emit default); rc=$?
if [ "$rc" -eq 0 ] && ! grep -qE -- ' -M( |$)' "$PK/last.conf" \
   && ! grep -qE '^[[:space:]]*prune[[:space:]]*= no$' "$PK/last.conf"; then
    ok "passivepick: control -- a BACKUP relationship gets no -M and keeps its own target prune (only sync mirrors)"
else
    bad "passivepick: control -- a BACKUP relationship gets no -M and keeps its own target prune (only sync mirrors)" "rc=$rc" "$(cat "$PK/last.conf" 2>/dev/null | head -40)" "$(tail -5 "$PK/default.log")"
fi

# RE-ACTIVATION GIVES AN INSTALLED SYNC SECTION THE SAME SHAPE (2026-10-06).
# Measured re-activating pve9-synchro on pve10 to give it the mirror: the
# PRESERVED section's flags were refreshed from the transport flags, -X and the
# DECLARED passive only, so the sync-chain pickup lost -e -E ... (its empty
# prefix the next pull would then have tried to stamp a snapshot on the
# source) and never got -M.
# The installed shape before the mirror is rebuilt here by taking -M (and the
# ladder's prune = no) back out of a fresh emit; the second emit runs over that
# file, so every section is PRESERVED, not regenerated.
# PK_GFS=0 for the flat profile: with PROFILE_GFS=1 and no ladder to own, the
# plan regenerates the section, and the case would test the create path again.
pk_strip_mirror() {   # <conf>
    sed -i -e '/^[[:space:]]*flags[[:space:]]*=/s/ -M$//' -e '/^[[:space:]]*prune[[:space:]]*= no$/d' "$1"
}
PK_GFS=0 pk_emit passive-flat >/dev/null; pk_strip_mirror "$PK/passive-flat.conf"
sec=$(PK_GFS=0 PK_KEEP=1 pk_emit passive-flat); rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$sec" | grep -qE "^[[:space:]]*flags[[:space:]]*= -K /dev/null -e -E $pk_def -M\$" \
   && [ "$(grep -c '^\[dataset:' "$PK/last.conf")" -eq 1 ]; then
    ok "passivepick: RE-ACTIVATION of an installed prefixless sync section keeps -e -E and adds -M -- the preserved refresh no longer knows only the declared passive"
else
    bad "passivepick: re-activation of an installed prefixless sync section lost its pickup or its mirror" "rc=$rc" "$sec" "$(tail -3 "$PK/passive-flat.log")"
fi
pk_emit default >/dev/null; pk_strip_mirror "$PK/default.conf"
sec=$(PK_KEEP=1 pk_emit default); rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$sec" | grep -qE '^[[:space:]]*flags[[:space:]]*= -K /dev/null -e -M$' \
   && [ "$(sed -n '/^\[prune:/,/^$/p' "$PK/last.conf" | grep -cE '^[[:space:]]*prune[[:space:]]*= no$')" -eq 1 ]; then
    ok "passivepick: ...a family-stamping section keeps its bare -e (its prefix line says so), gains -M, and its preserved ladder gets exactly one prune = no"
else
    bad "passivepick: re-activation of an installed family-profile sync section" "rc=$rc" "$sec" "$(sed -n '/^\[prune:/,/^$/p' "$PK/last.conf")" "$(tail -3 "$PK/default.log")"
fi
PK_KEEP=1 pk_emit default >/dev/null
if [ "$(grep -cE -- ' -M( |$)' "$PK/last.conf")" -eq 1 ] \
   && [ "$(grep -cE '^[[:space:]]*prune[[:space:]]*= no$' "$PK/last.conf")" -eq 1 ]; then
    ok "passivepick: ...and a THIRD activation over the mirrored file changes nothing -- one -M, one prune = no"
else
    bad "passivepick: repeated re-activation duplicates the mirror shape" "$(grep -nE -- ' -M|prune *= *no' "$PK/last.conf")"
fi

# U4 (owner 2026-10-06): a BACKUP landing prunes foreign snapshots like its
# own -- prune_foreign = yes on its [dataset:] (and on its ladder, when the
# profile has one). Sync is a mirror and gets none. A re-activation over an
# installed backup section that predates the field adds it, once.
sec=$(PK_MODE=backup PK_TARGET=tank/backups pk_emit default); rc=$?
pf_b=$(grep -cE '^[[:space:]]*prune_foreign[[:space:]]*= yes$' "$PK/last.conf")
sec=$(pk_emit default); rc2=$?
pf_s=$(grep -cE '^[[:space:]]*prune_foreign' "$PK/last.conf")
if [ "$rc" -eq 0 ] && [ "$rc2" -eq 0 ] && [ "$pf_b" -ge 1 ] && [ "$pf_s" -eq 0 ]; then
    ok "passivepick: U4 -- a backup landing carries prune_foreign = yes ($pf_b section(s)), a sync landing none"
else
    bad "passivepick: U4 -- prune_foreign on backup only" "rc=$rc/$rc2 backup=$pf_b sync=$pf_s"
fi
PK_MODE=backup PK_TARGET=tank/backups pk_emit default >/dev/null
sed -i '/^[[:space:]]*prune_foreign[[:space:]]*=/d' "$PK/default.conf"
PK_MODE=backup PK_TARGET=tank/backups PK_KEEP=1 pk_emit default >/dev/null; rc=$?
pf_r=$(grep -cE '^[[:space:]]*prune_foreign[[:space:]]*= yes$' "$PK/last.conf")
PK_MODE=backup PK_TARGET=tank/backups PK_KEEP=1 pk_emit default >/dev/null
pf_r2=$(grep -cE '^[[:space:]]*prune_foreign[[:space:]]*= yes$' "$PK/last.conf")
if [ "$rc" -eq 0 ] && [ "$pf_r" -eq "$pf_b" ] && [ "$pf_r2" -eq "$pf_b" ]; then
    ok "passivepick: U4 -- re-activating an installed backup section gives it prune_foreign, and a second re-activation does not duplicate it"
else
    bad "passivepick: U4 -- re-activation and prune_foreign" "rc=$rc want=$pf_b got=$pf_r then=$pf_r2" "$(cat "$PK/last.conf" | head -60)"
fi

# The declared half: --passive with no --exclude-family used to render a bare
# -e, which adopts a vzdump or pvesr snapshot whenever one is the newest.
got=$(unset EXCLUDE_FAMILY_1; PASSIVE=1 client_passive_flags)
if [ "$got" = " -e -E $pk_def" ]; then
    ok "passivepick: a DECLARED passive relationship with no recorded exclusions gets the same default -E list"
else
    bad "passivepick: declared passive without exclusions renders a bare -e" "got=[$got]"
fi

# The seed must adopt what the installed line will: on a prefixless profile the
# sync seed takes the same -e -E pickup, not -m automated_ -e. Both transfer
# sites; source-read like 67d, because the seed needs a live source to run.
for fn in cmd_seed cmd_final_catchup; do
    body=$(awk -v F="$fn" 'index($0, F "() {")==1{f=1} f{print} f&&/^\}$/{exit}' "$ZFSBACKUP")
    if printf '%s\n' "$body" | grep -q 'PEER_SAVED_MODE:-}" = sync \] && profile_is_prefixless; then' \
       && printf '%s\n' "$body" | grep -q 'read -r -a seed_flags <<< "-e$(client_family_exclude_flags)"'; then
        ok "passivepick: $fn seeds a prefixless sync pickup with the same -e -E flags as the cron line"
    else
        bad "passivepick: $fn still seeds a prefixless sync pickup narrower than its cron line" "$(printf '%s\n' "$body" | grep -n 'seed_flags' | head -5)"
    fi
done

fi   # --- koniec sekcji passivepick ---
if want probehistory; then
# ============================================================================
# verify-endpoint: LONGER RETENTION HERE IS NOT A DEAD ENDPOINT (2026-10-04).
# Self-contained; always eligible, also under `--section probehistory`.
#
# Measured on pve10 re-activating pve9-synchro: `snapget -n` printed
# PLAN=INCREMENTAL for every dataset and exited 1 because pve10 still held 144
# hourlies pve9 had already pruned -- its list of "conflicts". The probe read
# rc=1 as "none of the known endpoints answered", so every relationship whose
# collector keeps longer than its source could not be re-activated. The
# shipped probe_conflicts_are_history is driven here with `zfs` stubbed to the
# createtxg listing of the target; live, the same function accepted 145 and
# refused the moment one target-only snapshot NEWER than the base existed.
# ============================================================================
ph_run() {   # <snapget -n stdout> -> "rc count"
    ( zfs() { printf 't/x@old1\t10\nt/x@old2\t20\nt/x@b2\t30\nt/x@eq\t30\nt/x@new\t40\n'; }
      if probe_conflicts_are_history "$1"; then echo "0 $PROBE_HISTORY_COUNT"; else echo "1 -"; fi )
}
ph_plan='PLAN=INCREMENTAL base=b2 src=s/x tgt=t/x'

got=$(ph_run "$ph_plan"$'\n''t/x@old1'$'\n''t/x@old2')
[ "$got" = "0 2" ] \
    && ok "probehistory: target-only snapshots all OLDER than the common base are history -- accepted, and counted" \
    || bad "probehistory: target-only snapshots all OLDER than the common base are history -- accepted, and counted" "got=$got"

got=$(ph_run "$ph_plan"$'\n''t/x@old1'$'\n''t/x@new')
[ "$got" = "1 -" ] \
    && ok "probehistory: ONE target-only snapshot NEWER than the base is divergence -- still refused" \
    || bad "probehistory: ONE target-only snapshot NEWER than the base is divergence -- still refused" "got=$got"

got=$(ph_run "$ph_plan"$'\n''t/x@eq')
[ "$got" = "1 -" ] \
    && ok "probehistory: a target-only snapshot with the SAME txg as the base is not history either -- strictly older only" \
    || bad "probehistory: a target-only snapshot with the SAME txg as the base is not history either -- strictly older only" "got=$got"

got=$(ph_run 'PLAN=FULL base=null src=s/x tgt=t/x'$'\n''t/x@old1')
[ "$got" = "1 -" ] \
    && ok "probehistory: a dataset with NO common base is never excused by this rule" \
    || bad "probehistory: a dataset with NO common base is never excused by this rule" "got=$got"

got=$(ph_run "$ph_plan"$'\n''t/x@old1'$'\n''some other line')
[ "$got" = "1 -" ] \
    && ok "probehistory: any stdout line that is neither a verdict nor a snapshot name keeps the failure" \
    || bad "probehistory: any stdout line that is neither a verdict nor a snapshot name keeps the failure" "got=$got"

got=$(ph_run 't/x@old1')
[ "$got" = "1 -" ] \
    && ok "probehistory: no PLAN= verdict at all keeps the failure -- there is no base to compare against" \
    || bad "probehistory: no PLAN= verdict at all keeps the failure -- there is no base to compare against" "got=$got"

# The probe ITSELF, executed (REV-20261004-146 criterion 4): the shipped
# probe_snapget_endpoint with a stub engine that prints the same history-only
# output and exits with a chosen status. Exit 1 enters the history rule and the
# probe passes; exit 2 with byte-identical output must fail exactly as before --
# the rule is about snapget's conflict exit, not about any nonzero status.
PHB="$WORK/probehistory"; rm -rf "$PHB"; mkdir -p "$PHB"
cat > "$PHB/snapget" <<'EOS'
#!/bin/bash
printf 'PLAN=INCREMENTAL base=b2 src=s/x tgt=t/x\nt/x@old1\nt/x@old2\n'
exit "$PH_RC"
EOS
chmod +x "$PHB/snapget"
ph_probe() {   # <engine exit status> -> "rc|detail"
    ( SNAPGET="$PHB/snapget" PH_RC="$1"; export PH_RC
      PEER_SAVED_DATASETS="s/x" LOAD_LABEL=ph LOAD_ALIAS=a LOAD_KEYFILE=/k LOAD_ACCOUNT=u
      unset LOAD_BANDWIDTH PEER_SAVED_RECURSIVE_ROOTS
      ensure_alias_known_hosts() { echo /kh; }
      snapget_local_base() { echo t; }
      client_recursive_args() { REC_ARGS=(); }
      zfs() { printf 't/x@old1\t10\nt/x@old2\t20\nt/x@b2\t30\n'; }
      probe_snapget_endpoint h 22 > "$PHB/log" 2>&1; r=$?
      printf '%s|%s' "$r" "$(printf '%s' "$PROBE_DETAIL" | tr '\n' ' ')" )
}
got=$(ph_probe 1)
if [ "${got%%|*}" = 0 ] && grep -q 's/x: 2 older snapshot(s) exist only on this host' "$PHB/log"; then
    ok "probehistory: the EXECUTED probe passes an exit-1 history-only answer and says how many snapshots it excused (criterion 5)"
else
    bad "probehistory: the executed probe refused an exit-1 history-only answer" "got=$got" "$(cat "$PHB/log")"
fi
got=$(ph_probe 2)
case "$got" in
    1\|*"FAILED (rc=2): s/x"*)
        ok "probehistory: ...and the SAME output with exit 2 still fails as 'FAILED (rc=2)' -- only snapget's conflict exit enters the history rule" ;;
    *)
        bad "probehistory: a non-1 exit was excused by the history rule" "got=$got" "$(cat "$PHB/log")" ;;
esac

# ACTIVATE-CLIENT'S REHEARSAL, the same rule (2026-10-06). Re-activating
# pve9-synchro to give it the mirror shape died in activate-client's own
# dry-run: 164 older snapshots per dataset, rc=1, "9 dataset(s) failed the
# dry-run" -- the rule above lived only in verify-endpoint. The shipped
# activate_dryrun_snapget on the same stub engine: exit 1 history-only passes,
# exit 2 and a NEWER target-only snapshot still fail.
ph_act() {   # <engine exit status> <extra stdout line or ""> -> "rc"
    ( SNAPGET="$PHB/snapget" PH_RC="$1" PH_EXTRA="$2"; export PH_RC PH_EXTRA
      PEER_SAVED_MODE=sync
      zfs() { printf 't/x@old1\t10\nt/x@old2\t20\nt/x@b2\t30\nt/x@new\t40\n'; }
      activate_dryrun_snapget s/x -n u@h:s/x t > "$PHB/act.log" 2>&1; echo "$?" )
}
cat > "$PHB/snapget" <<'EOS'
#!/bin/bash
printf 'PLAN=INCREMENTAL base=b2 src=s/x tgt=t/x\nt/x@old1\nt/x@old2\n'
[ -n "$PH_EXTRA" ] && printf '%s\n' "$PH_EXTRA"
exit "$PH_RC"
EOS
got=$(ph_act 1 "")
if [ "$got" = 0 ] && grep -q 's/x: 2 older snapshot(s) exist only on this host -- history, not a conflict (the sync mirror' "$PHB/act.log"; then
    ok "probehistory: activate-client's rehearsal passes an exit-1 history-only answer and names the mirror that removes it"
else
    bad "probehistory: activate-client's rehearsal refused an exit-1 history-only answer" "got=$got" "$(cat "$PHB/act.log")"
fi
got=$(ph_act 2 "")
[ "$got" = 2 ] \
    && ok "probehistory: ...the same output with exit 2 still fails the rehearsal, with the engine's own status" \
    || bad "probehistory: a non-1 exit was excused in the rehearsal" "got=$got" "$(cat "$PHB/act.log")"
got=$(ph_act 1 "t/x@new")
[ "$got" = 1 ] \
    && ok "probehistory: ...and one target-only snapshot NEWER than the base still fails the rehearsal -- divergence" \
    || bad "probehistory: the rehearsal excused a NEWER target-only snapshot" "got=$got" "$(cat "$PHB/act.log")"

# Owner note 5 (2026-10-08): the rehearsal's own arguments (no -m, a trimmed root's
# children as their own lines) made the engine warn once per dataset about nothing
# installed. Those two are dropped; any OTHER engine warning still reaches the admin,
# and the rc and the history rule are untouched.
cat > "$PHB/snapget" <<'EOS'
#!/bin/bash
echo "2026-10-08 10:00:00 - WARNING: no -m given -- the new snapshot will be named with a bare timestamp" >&2
echo "2026-10-08 10:00:00 - WARNING: s/x has 2 child dataset(s) but neither -r nor -R was given -- only s/x" >&2
echo "2026-10-08 10:00:00 - WARNING: something else entirely" >&2
printf 'PLAN=INCREMENTAL base=b2 src=s/x tgt=t/x\n'
exit 0
EOS
got=$(ph_act 0 "")
if [ "$got" = 0 ] && ! grep -q -e 'no -m given' -e 'neither -r nor -R' "$PHB/act.log" \
   && grep -q 'something else entirely' "$PHB/act.log" && grep -q '^PLAN=INCREMENTAL' "$PHB/act.log"; then
    ok "probehistory: the rehearsal drops its own 'no -m' and 'neither -r nor -R' warnings, keeps any other warning and the plan"
else
    bad "probehistory: rehearsal warning filter" "got=$got" "$(cat "$PHB/act.log")"
fi

fi   # --- koniec sekcji probehistory ---

if want mirrorguard; then
# ============================================================================
# THE INSTALL GUARD AND THE MIRROR (2026-10-06). Self-contained; always
# eligible, also under `--section mirrorguard`.
#
# Measured on pve10 re-activating pve9-synchro to give it the mirror shape:
# "18 job line(s) would be DELETED" -- nine pulls whose only change was -M, and
# nine target prunes the mirror replaces. The shipped
# assert_target_block_not_clobbered on stub crontabs: the conversion passes and
# says what it excused; each way of reaching for the exemption without being
# the conversion is still refused.
# ============================================================================
MG="$WORK/mirrorguard"; rm -rf "$MG"; mkdir -p "$MG/bin"; : > "$MG/new.conf"
mg_pull='31 * * * * /root/x/zfs-job.sh "h p backup (r-a)" --log=/root/cron.log -- /root/x/snapget.sh -m "" -e -E vzdump'
mg_tprune='21 * * * * /root/x/zfs-job.sh "h p prune (r-a)" --log=/root/cron.log -- /root/x/delsnaps.sh -L r -P "vzdump:2" "tank/a" "" -H168'
mg_sprune='41 * * * * /root/x/zfs-job.sh "h p prune (r-src-a)" --log=/root/cron.log -- /root/x/delsnaps.sh -L r -P "vzdump:2" "u@h:tank/a" "" -H24'
{ echo '# BEGIN zfs-backup-managed'
  echo "$mg_pull -A -L r \"u@h:tank/a\""
  echo "$mg_tprune"
  echo "$mg_sprune"
  echo '# END zfs-backup-managed'; } > "$MG/target.cron"
printf '#!/bin/bash\ncat "%s"\nexit 0\n' "$MG/target.cron" > "$MG/bin/crontab"; chmod +x "$MG/bin/crontab"
# TMPDIR of its own (not sticky /tmp): run as root on a host that HAS a zfsbackup account,
# the guard chowns its report file to that account, and fs.protected_regular=2 then refuses
# root's append to it in /tmp -- the stub below is root, the real gen-cron runs as the
# account. Measured on pve9 2026-11-15 (CI has no such account, so the chown failed there).
mkdir -p "$MG/tmp"
mg_guard() {   # <proposal file> <MIRRORED_LANDINGS words> -> "rc" ; output in $MG/out
    TMPDIR="$MG/tmp" PATH="$MG/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
        "source '$ZFSBACKUP'; MIRRORED_LANDINGS=($2); gencron_as_target() { cat '$1'; [ -f '$1.report' ] && cat '$1.report' >> \"\$GEN_CRON_FOREIGN_REPORT\"; true; }; assert_target_block_not_clobbered '$MG/new.conf'" > "$MG/out" 2>&1
    echo "$?"
}
# the conversion: the pull gains -M, the target prune goes, the SOURCE prune stays
{ echo '# BEGIN zfs-backup-managed'
  echo "$mg_pull -M -A -L r \"u@h:tank/a\""
  echo "$mg_sprune"
  echo '# END zfs-backup-managed'; } > "$MG/conv.txt"
got=$(mg_guard "$MG/conv.txt" "tank/a")
if [ "$got" = 0 ] && grep -q 'the pull now mirrors its source (-M)' "$MG/out" \
   && grep -q 'target retention replaced by the mirror (-M)' "$MG/out"; then
    ok "mirrorguard: a pull gaining -M and its landing's prune going are the conversion -- installed, and both named"
else
    bad "mirrorguard: the mirror conversion was refused or passed silently" "rc=$got" "$(cat "$MG/out")"
fi
got=$(mg_guard "$MG/conv.txt" "")
if [ "$got" != 0 ] && grep -q '1 job line(s) would be DELETED' "$MG/out" && grep -q 'prune (r-a)' "$MG/out"; then
    ok "mirrorguard: ...the same proposal from a caller that mirrored NOTHING still refuses the vanished target prune"
else
    bad "mirrorguard: the target-prune exemption applies without this run having mirrored the landing" "rc=$got" "$(cat "$MG/out")"
fi
{ echo '# BEGIN zfs-backup-managed'
  echo "$mg_sprune"
  echo '# END zfs-backup-managed'; } > "$MG/nopull.txt"
got=$(mg_guard "$MG/nopull.txt" "tank/a")
if [ "$got" != 0 ] && grep -q '1 job line(s) would be DELETED' "$MG/out" && grep -q 'backup (r-a)' "$MG/out"; then
    ok "mirrorguard: ...a pull that VANISHES is still a deletion, mirrored landing or not"
else
    bad "mirrorguard: a vanished pull was excused" "rc=$got" "$(cat "$MG/out")"
fi
{ echo '# BEGIN zfs-backup-managed'
  echo "$mg_pull -M -A -L r \"u@h:tank/a\""
  echo '# END zfs-backup-managed'; } > "$MG/nosrc.txt"
got=$(mg_guard "$MG/nosrc.txt" "tank/a")
if [ "$got" != 0 ] && grep -q '1 job line(s) would be DELETED' "$MG/out" && grep -q 'prune (r-src-a)' "$MG/out"; then
    ok "mirrorguard: ...the SOURCE's prune (u@h:...) is not the landing's retention -- its loss is still refused"
else
    bad "mirrorguard: a remote source prune was excused as mirrored target retention" "rc=$got" "$(cat "$MG/out")"
fi
{ echo '# BEGIN zfs-backup-managed'
  echo "$mg_pull -M -A -L r \"u@h:tank/b\""
  echo "$mg_sprune"
  echo '# END zfs-backup-managed'; } > "$MG/other.txt"
got=$(mg_guard "$MG/other.txt" "tank/a")
if [ "$got" != 0 ] && grep -q 'backup (r-a)' "$MG/out"; then
    ok "mirrorguard: ...a -M pull of ANOTHER dataset does not stand in for this one"
else
    bad "mirrorguard: a -M pull of another dataset excused this one's pull" "rc=$got" "$(cat "$MG/out")"
fi

# U4: re-activation gives the finest tier its foreign protections -- the same
# job with an empty pattern and -P "<other family>:all". Excused, and named;
# a changed count or a different (non-empty) pattern is still a deletion.
mg_hp='21 * * * * /root/x/zfs-job.sh "h p prune (r-a)" --log=/root/cron.log -- /root/x/delsnaps.sh -L r'
{ echo '# BEGIN zfs-backup-managed'
  echo "$mg_hp \"tank/a\" \"automated_hourly\" -H24"
  echo '# END zfs-backup-managed'; } > "$MG/target.cron"
for _v in 'fg:"" -H24:-P "automated_daily:all" -P "replica_:2" ' 'cnt:"" -H12:-P "automated_daily:all" ' 'pat:"automated_h" -H24:-P "automated_daily:all" '; do
    _n="${_v%%:*}"; _r="${_v#*:}"; _tail="${_r%%:*}"; _pp="${_r#*:}"
    { echo '# BEGIN zfs-backup-managed'
      echo "$mg_hp ${_pp}\"tank/a\" ${_tail}"
      echo '# END zfs-backup-managed'; } > "$MG/$_n.txt"
done
printf 'tank/a\t-P "automated_daily:all" -P "replica_:2" \n' > "$MG/fg.txt.report"
got=$(mg_guard "$MG/fg.txt" "")
if [ "$got" = 0 ] && grep -q 'foreign snapshots on this landing are now pruned with this tier' "$MG/out"; then
    ok "mirrorguard: U4 -- the finest tier gaining foreign protections (empty pattern, -P :all) is the same job -- installed, and named"
else
    bad "mirrorguard: U4 -- the foreign rewrite of the finest tier was refused or silent" "rc=$got" "$(cat "$MG/out")"
fi
got=$(mg_guard "$MG/cnt.txt" "")
[ "$got" != 0 ] && ok "mirrorguard: U4 -- ...the same rewrite with a different COUNT is still refused" \
                || bad "mirrorguard: U4 -- a changed count was excused as the foreign rewrite" "$(cat "$MG/out")"
got=$(mg_guard "$MG/pat.txt" "")
[ "$got" != 0 ] && ok "mirrorguard: U4 -- ...and a different non-empty pattern is still a deletion" \
                || bad "mirrorguard: U4 -- a changed pattern was excused as the foreign rewrite" "$(cat "$MG/out")"
# REV-20261024-174 F1: an EXISTING floor (-P "vzdump:2", an [excluded:] section) must
# survive the rewrite unchanged. The identity drops every -P, so a weakened or removed
# floor used to ride along with the empty-pattern rewrite and pass.
{ echo '# BEGIN zfs-backup-managed'
  echo "$mg_hp -P \"vzdump:2\" \"tank/a\" \"automated_hourly\" -H24"
  echo '# END zfs-backup-managed'; } > "$MG/target.cron"
for _v in 'keep:-P "vzdump:2" -P "automated_daily:all" ' 'zero:-P "vzdump:0" -P "automated_daily:all" ' 'gone:-P "automated_daily:all" ' 'other:-P "vzdump:2" -P "automated_daily:5" '; do
    _n="${_v%%:*}"; _pp="${_v#*:}"
    { echo '# BEGIN zfs-backup-managed'
      echo "$mg_hp ${_pp}\"tank/a\" \"\" -H24"
      echo '# END zfs-backup-managed'; } > "$MG/f174-$_n.txt"
done
printf 'tank/a\t-P "automated_daily:all" \n' > "$MG/f174-keep.txt.report"
got=$(mg_guard "$MG/f174-keep.txt" "")
if [ "$got" = 0 ] && grep -q 'foreign snapshots on this landing are now pruned with this tier' "$MG/out"; then
    ok "mirrorguard: REV-174 -- the U4 rewrite that KEEPS the existing -P \"vzdump:2\" and adds :all is still the same job (positive control)"
else
    bad "mirrorguard: REV-174 -- the U4-only rewrite with a kept floor was refused" "rc=$got" "$(cat "$MG/out")"
fi
got=$(mg_guard "$MG/f174-zero.txt" "")
[ "$got" != 0 ] && grep -q 'would be DELETED' "$MG/out" \
    && ok "mirrorguard: REV-174 -- ...vzdump:2 -> vzdump:0 beside the rewrite is refused (fail closed)" \
    || bad "mirrorguard: REV-174 -- a weakened floor rode along with the foreign rewrite" "rc=$got" "$(cat "$MG/out")"
got=$(mg_guard "$MG/f174-gone.txt" "")
[ "$got" != 0 ] && grep -q 'would be DELETED' "$MG/out" \
    && ok "mirrorguard: REV-174 -- ...the floor REMOVED during the rewrite is refused" \
    || bad "mirrorguard: REV-174 -- a removed floor rode along with the foreign rewrite" "rc=$got" "$(cat "$MG/out")"
printf 'tank/a\t-P "automated_daily:all" \n' > "$MG/f174-other.txt.report"
got=$(mg_guard "$MG/f174-other.txt" "")
[ "$got" != 0 ] && ok "mirrorguard: REV-174 -- ...an added protection gen-cron did not report (automated_daily:5) is refused" \
    || bad "mirrorguard: REV-174 -- a non-generated added protection was excused" "rc=$got" "$(cat "$MG/out")"
# Round 2 (reviewer's counterexample): the SHAPE is not provenance. Kept floor, the
# reported :all, and an UNRELATED token of a generated shape -- refused, for :all and :2.
for _v in 'mall:-P "vzdump:2" -P "automated_daily:all" -P "manual:all" ' 'm2:-P "vzdump:2" -P "automated_daily:all" -P "manual_:2" '; do
    _n="${_v%%:*}"; _pp="${_v#*:}"
    { echo '# BEGIN zfs-backup-managed'
      echo "$mg_hp ${_pp}\"tank/a\" \"\" -H24"
      echo '# END zfs-backup-managed'; } > "$MG/f174-$_n.txt"
    printf 'tank/a\t-P "automated_daily:all" \n' > "$MG/f174-$_n.txt.report"
done
got=$(mg_guard "$MG/f174-mall.txt" "")
[ "$got" != 0 ] && grep -q 'would be DELETED' "$MG/out" \
    && ok "mirrorguard: REV-174 -- ...an unrelated -P \"manual:all\" beside the reported set is refused (shape is not provenance)" \
    || bad "mirrorguard: REV-174 -- an ungenerated :all token was excused" "rc=$got" "$(cat "$MG/out")"
got=$(mg_guard "$MG/f174-m2.txt" "")
[ "$got" != 0 ] && grep -q 'would be DELETED' "$MG/out" \
    && ok "mirrorguard: REV-174 -- ...an unrelated -P \"manual_:2\" beside the reported set is refused" \
    || bad "mirrorguard: REV-174 -- an ungenerated :2 token was excused" "rc=$got" "$(cat "$MG/out")"
# No report at all (a gen-cron from before the report): nothing is provably generated,
# so the exact U4 rewrite is refused -- fail-closed, never fail-open.
rm -f "$MG/f174-keep.txt.report"
got=$(mg_guard "$MG/f174-keep.txt" "")
[ "$got" != 0 ] && ok "mirrorguard: REV-174 -- ...without gen-cron's report the rewrite is refused (fail closed)" \
    || bad "mirrorguard: REV-174 -- the rewrite passed with no provenance at all" "rc=$got" "$(cat "$MG/out")"

fi   # --- koniec sekcji mirrorguard ---

if want k4grant; then
# ============================================================================
# K4 (lab campaign, 2026-10-06): A SYNC ACCOUNT GETS ITS LANDINGS, NOT THEIR
# PARENT. Self-contained; always eligible, also under `--section k4grant`.
#
# Measured on pve9: the account of sync g3-bc created and destroyed a snapshot
# on root's backup landing k2-ab next door -- the receive set sat on the shared
# parent, Local+Descendent. The shipped helpers, with `zfs` stubbed: it answers
# `zfs list` from K4_EXIST, prints a legacy full grant for every dataset in
# K4_GRANT, and records every allow/unallow it is asked for.
# ============================================================================
K4="$WORK/k4grant"; rm -rf "$K4"; mkdir -p "$K4/clients"
k4_full="snapshot,destroy,send,receive,create,mount,rollback,hold,release,canmount,bookmark"
k4_run() {   # <function> <args...> -> calls in $K4/calls, output in $K4/out
    : > "$K4/calls"
    ( CLIENTS_DIR="$K4/clients"
      zfs() {
          case "$1" in
              list) local x; for x in $K4_EXIST; do [ "$x" = "${@: -1}" ] && return 0; done; return 1 ;;
              allow)
                  if [ "$2" = "--" ]; then
                      case " $K4_GRANT " in *" $3 "*)
                          printf -- '---- Permissions on %s --------\nLocal+Descendent permissions:\n\tuser zfsbackup %s\n' "$3" "$k4_full" ;;
                      esac
                      return 0
                  fi
                  echo "$*" >> "$K4/calls"; return 0 ;;
              unallow|create) echo "$*" >> "$K4/calls"; return 0 ;;
          esac
      }
      "$@" ) > "$K4/out" 2>&1
}
K4_EXIST="p p/a p/a/l" K4_GRANT="" k4_run sync_delegate_landings zfsbackup p/a/l
if [ "$(cat "$K4/calls")" = "allow -u zfsbackup $k4_full -- p/a/l" ]; then
    ok "k4grant: the receive set goes on the LANDING, and nothing on its parent"
else
    bad "k4grant: delegation target" "$(cat "$K4/calls")" "$(cat "$K4/out")"
fi
K4_EXIST="p p/a" K4_GRANT="" k4_run sync_delegate_landings zfsbackup p/a/l
if [ "$(cat "$K4/calls")" = "allow -l -u zfsbackup create,mount,receive -- p/a" ] && grep -q 're-activate after the first receive' "$K4/out"; then
    ok "k4grant: a landing that does not exist yet gets only create/mount/receive on its parent, LOCAL (no descendants), and says re-activate"
else
    bad "k4grant: missing landing" "$(cat "$K4/calls")" "$(cat "$K4/out")"
fi
K4_EXIST="p p/a p/a/l" K4_GRANT="p/a p" k4_run sync_narrow_legacy_grants zfsbackup me p/a/l
if [ "$(sort "$K4/calls" | tr '\n' '|')" = "unallow -u zfsbackup $k4_full -- p|unallow -u zfsbackup $k4_full -- p/a|" ]; then
    ok "k4grant: the old full grants on EVERY ancestor of the landing (the pool included) are taken back"
else
    bad "k4grant: legacy narrowing" "$(cat "$K4/calls")" "$(cat "$K4/out")"
fi
printf '[dataset:p/a]\n\tsrc = x\n' > "$K4/jobs.test.conf"
K4_EXIST="p p/a p/a/l" K4_GRANT="p/a p" k4_run sync_narrow_legacy_grants zfsbackup me p/a/l
rm -f "$K4/jobs.test.conf"
if [ "$(cat "$K4/calls")" = "unallow -u zfsbackup $k4_full -- p" ] && grep -q 'a config section names it -- left alone' "$K4/out"; then
    ok "k4grant: ...but not one a config section names (a local backup delegates its own source roots the same way) -- reported, with the command"
else
    bad "k4grant: config-named ancestor" "$(cat "$K4/calls")" "$(cat "$K4/out")"
fi
printf 'CLIENT_NAME=bk\nSTATE=active\nLOCAL_USER=zfsbackup\nCLIENT_TARGET=p\nMANAGED_DATASETS=p/h/x\n' > "$K4/clients/bk.conf"
K4_EXIST="p p/a p/a/l" K4_GRANT="p" k4_run sync_narrow_legacy_grants zfsbackup me p/a/l
rm -f "$K4/clients/bk.conf"
if [ ! -s "$K4/calls" ] && grep -q 'backup relationship(s) bk of the same account land under it -- left alone' "$K4/out"; then
    ok "k4grant: ...nor one a BACKUP relationship of the same account lands under (its base grant may be exactly that)"
else
    bad "k4grant: backup under ancestor" "$(cat "$K4/calls")" "$(cat "$K4/out")"
fi
printf 'CLIENT_NAME=s2\nSTATE=active\nLOCAL_USER=zfsbackup\nCLIENT_TARGET=\nMANAGED_DATASETS=p/a/other\n' > "$K4/clients/s2.conf"
printf 'CLIENT_NAME=r\nSTATE=active\nLOCAL_USER=\nCLIENT_TARGET=p\nMANAGED_DATASETS=p/a/root-owned\n' > "$K4/clients/r.conf"
K4_EXIST="p p/a p/a/l p/a/other" K4_GRANT="p/a" k4_run sync_narrow_legacy_grants zfsbackup me p/a/l
rm -f "$K4/clients/s2.conf" "$K4/clients/r.conf"
if [ "$(cat "$K4/calls" | tr '\n' '|')" = "allow -u zfsbackup $k4_full -- p/a/other|unallow -u zfsbackup $k4_full -- p/a|" ]; then
    ok "k4grant: another SYNC landing of the same account under that parent gets its own grant FIRST; a root-owned relationship there does not block (it is what the grant exposed)"
else
    bad "k4grant: sibling sync re-grant" "$(cat "$K4/calls")" "$(cat "$K4/out")"
fi

fi   # --- koniec sekcji k4grant ---
if want statusjson; then
# ============================================================================
# status --json: THE FIRST READER OF THE GUI DATA LAYER (V1, 2026-09-07).
# Self-contained; always eligible, also under `--section statusjson`.
#
# Why an EXACT match rather than a handful of greps: the deliverable here is a
# CONTRACT, and the things a front end breaks on -- a renamed field, a boolean
# that became a string, a field that silently stopped being emitted, two
# records that ran together without a comma -- are all invisible to a grep for
# the field you happened to think of. The pin is the whole line. A future
# additive field is then a deliberate edit here, which is the point.
#
# Two things this suite deliberately does NOT do: parse the JSON with a real
# parser (this tree is bash + coreutils by decision, and test/join already pays
# for the one python dependency it could not avoid), and assert anything about
# the peer probe's SUCCESS path -- that needs a second host and is named as a
# manual obligation, not faked here.
# ============================================================================
. "$REPO/test/harness.sh"

SJ="$WORK/statusjson"; rm -rf "$SJ"; mkdir -p "$SJ/clients" "$SJ/rel" "$SJ/cwd"
# Decoys in the working directory. They exist for exactly one assertion: a
# record field of `*` must stay the string `*`, and the only way to see the
# difference is to have something for it to expand INTO.
touch "$SJ/cwd/decoy-a" "$SJ/cwd/decoy-b"

cat > "$SJ/clients/alpha.conf" <<'SJEOF'
CLIENT_NAME=alpha
STATE=active
PEER_HOST=pve9.example
ACTIVE_ENDPOINT=10.0.0.1:22
INSTALLED_ENDPOINT=10.0.0.9:22
PROFILE=default
SOURCE_PROFILE=d7h24-gfs
CLIENT_TARGET=tank/backup/alpha
MANAGED_DATASETS='tank/backup/alpha/vm-100 tank/backup/alpha/vm-101'
MANAGED_PRUNE_SCOPE=tank/backup/alpha
REQUESTED_DATASETS=rpool/data/vm-100
LOCAL_USER=zfsbackup
BANDWIDTH=20M
RECURSION=atomic
CREATED_AT=2026-09-01T10:00:00Z
ACTIVATED_AT=2026-09-01T11:00:00Z
SJEOF
# beta carries the two values a reader gets wrong: a glob, and characters that
# have to be escaped before they can be JSON.
cat > "$SJ/clients/beta.conf" <<'SJEOF'
CLIENT_NAME=beta
STATE=seed_complete
ACTIVE_ENDPOINT=10.0.0.2:22
MANAGED_DATASETS='*'
CLIENT_TARGET='tank/a"b\c'
SJEOF
# The config deliberately DISAGREES with the record on the label, and carries a
# second section belonging to nobody this program manages. Both are
# discriminators: the label must come from the config (it is what the cron line
# passes as -L, so it is the join key against progress/stats), and a section
# without an ownership marker must not have its fields attributed to whichever
# relationship happened to be named just above it.
cat > "$SJ/cron.conf" <<'SJEOF'
[dataset:tank/backup/alpha/vm-100]
	# managed-by: zfs-backup.sh client=alpha
	src          = root@10.0.0.1:rpool/data/vm-100
	pair_label   = alpha-renamed
	use_template = hourly

[dataset:tank/other]
	pair_label   = somebody-else
	src          = root@10.0.0.5:rpool/x
SJEOF

sj_run() {   # <status args...> -- output to $WORK/sj.out, returns cmd_status's rc
    ( id() { echo 0; }
      CLIENTS_DIR="$SJ/clients"
      RELATIONSHIPS_DIR="$SJ/rel"
      CRON_CONFIG="$SJ/cron.conf"
      STATS_LOG="$SJ/stats.log"
      cd "$SJ/cwd" || exit 9
      cmd_status "$@" ) >"$WORK/sj.out" 2>&1
}
sj_show() { sed 's/},{/},\n  {/g' "$WORK/sj.out"; }

sj_alpha='{"name":"alpha","state":"active","pair_label":"alpha-renamed","peer_host":"pve9.example","active_endpoint":"10.0.0.1:22","installed_endpoint":"10.0.0.9:22","endpoint_diverged":true,"paused_local":false,"disabled":false,"peer_pair_state":"NOT_ASKED","profile":"default","source_profile":"d7h24-gfs","client_target":"tank/backup/alpha","landing":"","mode":"backup","local_user":"zfsbackup","bandwidth":"20M","recursion":"atomic","passive":"","created_at":"2026-09-01T10:00:00Z","activated_at":"2026-09-01T11:00:00Z","seed_completed_at":"","removed_at":"","sources":["root@10.0.0.1:rpool/data/vm-100"],"managed_datasets":["tank/backup/alpha/vm-100","tank/backup/alpha/vm-101"],"managed_prune_scope":["tank/backup/alpha"]}'
sj_beta='{"name":"beta","state":"seed_complete","pair_label":"beta","peer_host":"","active_endpoint":"10.0.0.2:22","installed_endpoint":"","endpoint_diverged":false,"paused_local":false,"disabled":false,"peer_pair_state":"NOT_ASKED","profile":"","source_profile":"","client_target":"tank/a\"b\\c","landing":"","mode":"backup","local_user":"","bandwidth":"","recursion":"","passive":"","created_at":"","activated_at":"","seed_completed_at":"","removed_at":"","sources":[],"managed_datasets":["*"],"managed_prune_scope":[]}'

# TRYB RELACJI JEST W KONTRAKCIE (2026-09-21). GUI nie mialo skad go wziac i
# kazda relacje rysowalo jako "backup" -- lacznie z synchro, ktora nie ma celu.
# Pole jest wprost z rekordu (RUX_MODE), a gdy rekord milczy, wynika z pustego
# CLIENT_TARGET: to drugi, niezalezny swiadek tego samego faktu.
sj_run --json
sj_got="$(cat "$WORK/sj.out")"
( cd "$SJ" 2>/dev/null || exit 0 )
printf 'CLIENT_NAME=gamma
STATE=active
PEER_HOST=10.0.0.3
RUX_MODE=sync
CLIENT_TARGET=
' > "$SJ/clients/gamma.conf" 2>/dev/null || true
sj_run --json
if printf '%s' "$(cat "$WORK/sj.out")" | grep -q '"name":"gamma"[^}]*"mode":"sync"'; then
    ok "statusjson: relacja synchro raportuje mode=sync -- ekran nie musi zgadywac z linii crona"
else
    bad "statusjson: mode dla synchro" "$(sj_show | grep gamma | cut -c1-200)"
fi
rm -f "$SJ/clients/gamma.conf" 2>/dev/null || true
# Owner note 6 (2026-10-08): a relationship whose activation did not finish has no
# section in the config, so its sources come from REQUESTED_DATASETS -- a COMMA list,
# written by write_client_field as "a\,b". F3 showed it as ONE pair.
cat > "$SJ/clients/delta.conf" <<'SJEOF'
CLIENT_NAME=delta
STATE=endpoint_verified
PEER_HOST=10.0.0.4
REQUESTED_DATASETS=hdd/vm\,hdd/ct
SJEOF
sj_run --json
got=$("$PY_OR_PYTHON" -c '
import json,sys
d=json.load(open(sys.argv[1]))
print([r["sources"] for r in d["relations"] if r["name"]=="delta"][0])' "$WORK/sj.out" 2>&1 | tr -d '\r')
if [ "$got" = "['hdd/vm', 'hdd/ct']" ]; then
    ok "statusjson: a relationship without config sections reports its REQUESTED datasets as separate sources"
else
    bad "statusjson: sources from the request" "$got"
fi
rm -f "$SJ/clients/delta.conf" 2>/dev/null || true
sj_run --json
sj_got="$(cat "$WORK/sj.out")"
if [ "$sj_got" = "{\"relations\":[$sj_alpha,$sj_beta]}" ]; then
    ok "statusjson: the LIST form is the pinned contract, field for field"
else
    bad "statusjson: the LIST form is the pinned contract, field for field" \
        "want:" "  {\"relations\":[" "  $sj_alpha," "  $sj_beta" "  ]}" "got:" "$(sj_show)"
fi

# POPULATION CONTROL. Every assertion above is about the CONTENT of the array;
# none of them notices an array that lost a member, and an emitter that skipped
# a record would still match a `want` built from the same emitter. Counted
# against the directory, which is the fact the emitter is supposed to reflect.
sj_files=$(ls "$SJ/clients"/*.conf | wc -l)
sj_recs=$(grep -o '"name":"' "$WORK/sj.out" | wc -l)
if [ "$sj_recs" -eq "$sj_files" ] && [ "$sj_recs" -eq 2 ]; then
    ok "statusjson: one record per client record file (2 files, 2 records)"
else
    bad "statusjson: one record per client record file (2 files, 2 records)" \
        "files=$sj_files records=$sj_recs" "$(sj_show)"
fi

# The three properties the pinned line proves, named one by one so a failure
# says WHICH invariant went, not just that a long string differs.
case "$sj_got" in
    *'"pair_label":"alpha-renamed"'*)
        ok "statusjson: pair_label is read from the CONFIG, not assumed equal to the client name" ;;
    *) bad "statusjson: pair_label is read from the CONFIG, not assumed equal to the client name" "$(sj_show)" ;;
esac
case "$sj_got" in
    *somebody-else*)
        bad "statusjson: an unmarked section's fields are not attributed to the relationship above it" \
            "the stranger's pair_label reached the output" "$(sj_show)" ;;
    *)  ok "statusjson: an unmarked section's fields are not attributed to the relationship above it" ;;
esac
case "$sj_got" in
    *decoy-a*|*decoy-b*)
        bad "statusjson: a record field of '*' stays a string, it is not globbed against the cwd" "$(sj_show)" ;;
    *'"managed_datasets":["*"]'*)
        ok "statusjson: a record field of '*' stays a string, it is not globbed against the cwd" ;;
    *)  bad "statusjson: a record field of '*' stays a string, it is not globbed against the cwd" "$(sj_show)" ;;
esac

# PAUSE. The one live piece of state in the list form, and the reason the text
# view has a PAUSED_LOCAL column at all.
mkdir -p "$SJ/rel/alpha"
printf 'PAUSED_AT="2026-09-07T08:00:00Z"\nPAUSED_REASON="disk swap"\n' > "$SJ/rel/alpha/paused"
sj_run --json
if grep -q '"name":"alpha".*"paused_local":true' "$WORK/sj.out" \
   && grep -q '"name":"beta".*"paused_local":false' "$WORK/sj.out"; then
    ok "statusjson: paused_local is true for the paused relationship and false for the other"
else
    bad "statusjson: paused_local is true for the paused relationship and false for the other" "$(sj_show)"
fi
# WYŁĄCZONA (2026-10-18): disable-client marks its pause PAUSED_DISABLED, and the list
# form says so without asking the peer -- the GUI's F8 then offers enable-client.
if grep -q '"name":"alpha".*"paused_local":true,"disabled":false' "$WORK/sj.out"; then
    printf 'PAUSED_DISABLED="1"\n' >> "$SJ/rel/alpha/paused"
    sj_run --json
    if grep -q '"name":"alpha".*"paused_local":true,"disabled":true' "$WORK/sj.out" \
       && grep -q '"name":"beta".*"disabled":false' "$WORK/sj.out"; then
        ok "statusjson: disabled is true for a pause disable-client marked, false otherwise"
    else
        bad "statusjson: disabled flag" "$(sj_show)"
    fi
else
    bad "statusjson: a plain pause is not disabled" "$(sj_show)"
fi
rm -rf "$SJ/rel/alpha"

# THE NAMED FORM. Two things only it does: it asks the peer, and it reports the
# last run. The global ssh stub answers 255, so the peer cannot be asked -- and
# the answer to "could not ask" must be UNKNOWN, never the NOT_ASKED the list
# form reports and never a silent absence. This is the whole reason the two
# tokens exist.
cat > "$SJ/stats.log" <<'SJEOF'
{"time":"2026-09-06T22:10:03Z","script":"snapget.sh","label":"alpha","dataset":"tank/backup/alpha/vm-100","target":"x","status":"success","duration_s":41,"resumed":false}
SJEOF
sj_run alpha --json
sj_got="$(cat "$WORK/sj.out")"
case "$sj_got" in
    *'"peer_pair_state":"UNKNOWN"'*)
        ok "statusjson: a peer that cannot be asked is UNKNOWN in the named form, not NOT_ASKED" ;;
    *) bad "statusjson: a peer that cannot be asked is UNKNOWN in the named form, not NOT_ASKED" "$(sj_show)" ;;
esac
case "$sj_got" in
    *'"last_result":{"time":"2026-09-06T22:10:03Z","status":"success","duration_s":41}'*)
        ok "statusjson: the named form carries last_result from the stats log" ;;
    *) bad "statusjson: the named form carries last_result from the stats log" "$(sj_show)" ;;
esac
# ...and NOTHING in the history is null, not an invented success. The text view
# spends two lines saying "this is not 'no failures', it is 'nobody knows'";
# null is the only token that carries that distinction to a reader.
: > "$SJ/stats.log"
sj_run alpha --json
case "$(cat "$WORK/sj.out")" in
    *'"last_result":null'*)
        ok "statusjson: an empty history is last_result:null, never an invented success" ;;
    *) bad "statusjson: an empty history is last_result:null, never an invented success" "$(sj_show)" ;;
esac
# The list form must NOT carry last_result at all: it does not read the stats
# log per relationship, and emitting null there would say "no history" about a
# question nobody asked.
sj_run --json
case "$(cat "$WORK/sj.out")" in
    *last_result*) bad "statusjson: the LIST form carries no last_result -- it never asked" "$(sj_show)" ;;
    *)             ok "statusjson: the LIST form carries no last_result -- it never asked" ;;
esac

# NO CLIENTS AT ALL is an empty array, not an empty file and not a refusal: a
# front end starting on a fresh collector must get a parseable answer.
SJE="$WORK/statusjson-empty"; rm -rf "$SJE"; mkdir -p "$SJE"
if [ "$( ( CLIENTS_DIR="$SJE"; cmd_status --json ) 2>&1 )" = '{"relations":[]}' ]; then
    ok "statusjson: a collector with no relationships answers {\"relations\":[]}"
else
    bad "statusjson: a collector with no relationships answers {\"relations\":[]}" \
        "$( ( CLIENTS_DIR="$SJE"; cmd_status --json ) 2>&1 )"
fi

# REFUSALS. --json was accepted before this change only in the sense that
# `status --json` died with "no client '--json'" -- the negative control for
# this whole section against the prior SHA. Now the option is real, so the
# grammar has to refuse what it does not know rather than treat it as a name.
if ! sj_run --nope && grep -q "unknown option" "$WORK/sj.out"; then
    ok "statusjson: an unknown option is refused by name, not taken for a client"
else
    bad "statusjson: an unknown option is refused by name, not taken for a client" "$(cat "$WORK/sj.out")"
fi
if ! sj_run alpha beta && grep -q "at most one client name" "$WORK/sj.out"; then
    ok "statusjson: two client names are refused"
else
    bad "statusjson: two client names are refused" "$(cat "$WORK/sj.out")"
fi

# THE TEXT VIEW IS UNTOUCHED. --json is an addition; the operator's `status`
# has to print exactly what it printed before, including for a name.
sj_run
if grep -q '^alpha .*state=active .*endpoint=10.0.0.1:22' "$WORK/sj.out" \
   && grep -q '^beta .*state=seed_complete' "$WORK/sj.out"; then
    ok "statusjson: the text list is unchanged by the new option"
else
    bad "statusjson: the text list is unchanged by the new option" "$(cat "$WORK/sj.out")"
fi
sj_run alpha
if grep -q '^Client: *alpha' "$WORK/sj.out" && grep -q '^State: *active' "$WORK/sj.out"; then
    ok "statusjson: the text detail view is unchanged by the new option"
else
    bad "statusjson: the text detail view is unchanged by the new option" "$(cat "$WORK/sj.out")"
fi



# RELATION = ITS CONFIG (owner 2026-10-25): relation_sources reads what a relationship covers from
# its sections, the same way for every kind -- pull (src), mirror (src), local copy and local
# snapshots (header), remote snapshots ([snaponly:] header); prune sections are not coverage;
# legacy exclusions (-X in flags, exclude_child_N) are reported.
RS="$WORK/relsrc"; rm -rf "$RS"; mkdir -p "$RS"
cat > "$RS/c.conf" <<'CONF'
[dataset:hdd/backups/10.0.0.2/hdd/data]
	relation     = bk
	src          = acc@10.0.0.2:hdd/data
	flags        = -K /k -X ^hdd/data/tmp$ -X ^hdd/data/tmp/
	recursive    = flat
	pair_label   = bk
[prune:acc@10.0.0.2:hdd/data]
	recursive    = yes
	pair_label   = bk
[dataset:hdd/lab]
	src          = acc@10.0.0.3:hdd/lab
	recursive    = flat
	pair_label   = mir
[dataset:hdd/vm/a]
	side         = source
	dst          = hdd/backups/x
	exclude_child_1 = ^hdd/vm/a/scratch$
	pair_label   = lc
[prune:hdd/backups/x/hdd/vm/a]
	pair_label   = lc
[dataset:rpool/ROOT/pve-1]
	side         = source
	pair_label   = ls
[snaponly:acc@10.0.0.9:hdd/vm-disks]
	recursive    = flat
	pair_label   = so
[prune:acc@10.0.0.9:hdd/vm-disks]
	recursive    = yes
	pair_label   = so
[snaponly:acc@10.0.0.9:rpool/ROOT/pve-1]
	pair_label   = so
[replica:usb1]
	recursive    = yes
CONF
rs_fn=$(sed -n '/^relation_sources() {/,/^}/p' "$ZFSBACKUP")
got=$(bash -c "$rs_fn
for n in bk mir lc ls so none; do printf '%s=' \"\$n\"; relation_sources \"\$n\" '$RS/c.conf' | tr '\t\n' '|;'; echo; done" 2>&1 | tr '\n' ' ')
want="bk=acc@10.0.0.2:hdd/data|flat|hdd/data/tmp; mir=acc@10.0.0.3:hdd/lab|flat|; lc=hdd/vm/a|no|hdd/vm/a/scratch; ls=rpool/ROOT/pve-1|no|; so=acc@10.0.0.9:hdd/vm-disks|flat|;acc@10.0.0.9:rpool/ROOT/pve-1|no|; none= "
if [ "$got" = "$want" ]; then
    ok "relation_sources: one reading for every kind (pull, mirror, local copy, local snapshots, remote snapshots); prune is not coverage; legacy -X/exclude_child reported"
else
    bad "relation_sources" "got:  $got" "want: $want"
fi


# SET-DATASETS -- the one writer (design: relation = its config). relation_rewrite_sections
# rewrites the sections of ONE relationship to the target list, the same for every kind; other
# relationships and foreign sections stay byte for byte; legacy exclusions are dropped; the
# result reads back (relation_sources) as exactly the target and gen-cron accepts it.
SD="$WORK/setds"; rm -rf "$SD"; mkdir -p "$SD"
cat > "$SD/c.conf" <<'CONF'
[template:hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	keep           = 24
	monitor_warn   = 90m
	monitor_crit   = 150m
[dataset:hdd/backups/10.0.0.2/hdd/data]
	# managed-by: zfs-backup.sh client=bk
	use_template = hourly
	src          = acc@10.0.0.2:hdd/data
	flags        = -X ^hdd/data/tmp$
	recursive    = flat
	pair_label   = bk
	notify       = bk-data
[prune:acc@10.0.0.2:hdd/data]
	# managed-by: zfs-backup.sh client=bk
	use_template = hourly
	side         = source
	recursive    = yes
	pair_label   = bk
[dataset:hdd/vm/a]
	# managed-by: zfs-backup.sh local-backup source=hdd/vm/a
	use_template = hourly
	exclude_child_1 = ^hdd/vm/a/scratch$
	pair_label   = ls
[snaponly:acc@10.0.0.9:hdd/vm-disks]
	# managed-by: zfs-backup.sh client=so
	use_template = hourly
	recursive    = flat
	pair_label   = so
[dataset:tank/other]
	use_template = hourly
	pair_label   = somebody-else
CONF
sd_fn=$(sed -n '/^relation_sources() {/,/^}/p; /^relation_rewrite_sections() {/,/^}/p' "$ZFSBACKUP")
printf 'hdd/data\tno\nhdd/data/db\tflat\nhdd/media\tflat\n' > "$SD/bk.tsv"
printf 'hdd/vm/a\tflat\nhdd/vm/b\tno\n' > "$SD/ls.tsv"
got=$(bash -c "$sd_fn
relation_rewrite_sections '$SD/c.conf' bk '$SD/bk.tsv' > '$SD/c1.conf' || exit 9
relation_rewrite_sections '$SD/c1.conf' ls '$SD/ls.tsv' > '$SD/c2.conf' || exit 9
for n in bk ls so somebody-else; do printf '%s=' \"\$n\"; relation_sources \"\$n\" '$SD/c2.conf' | cut -f1,2 | tr '\t\n' ':;'; echo; done" 2>&1 | tr '\n' ' ')
want="bk=acc@10.0.0.2:hdd/data:no;acc@10.0.0.2:hdd/data/db:flat;acc@10.0.0.2:hdd/media:flat; ls=hdd/vm/a:flat;hdd/vm/b:no; so=acc@10.0.0.9:hdd/vm-disks:flat; somebody-else=tank/other:no; "
landing=$(grep -c '^\[dataset:hdd/backups/10.0.0.2/hdd/data/db\]' "$SD/c2.conf")
prunes=$(grep -A6 '^\[prune:acc@10.0.0.2:hdd/media\]' "$SD/c2.conf" | grep -c 'recursive    = yes')
legacy=$(grep -cE -- '-X |exclude_child_' "$SD/c2.conf")
other=$(sed -n '/^\[dataset:tank\/other\]/,$p' "$SD/c.conf" | diff - <(sed -n '/^\[dataset:tank\/other\]/,$p' "$SD/c2.conf") >/dev/null && echo same || echo changed)
if [ "$got" = "$want" ] && [ "$landing" = 1 ] && [ "$prunes" = 1 ] && [ "$legacy" = 0 ] && [ "$other" = same ]; then
    ok "set-datasets: one rewrite for every kind -- target list reads back exactly, landing and prune follow each entry, legacy exclusions dropped, other sections untouched"
else
    bad "set-datasets: relation_rewrite_sections" "got:  $got" "want: $want" "landing=$landing prunes=$prunes legacy=$legacy other=$other"
fi
out=$(bash "$ZFSBACKUP" set-datasets 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'usage: zfs-backup.sh set-datasets NAME --dataset=DS:flat|no'; then
    ok "set-datasets: without a target list it refuses with its usage, nothing read"
else
    bad "set-datasets: usage" "rc=$rc" "$out"
fi
out=$(bash "$ZFSBACKUP" set-datasets r --dataset=hdd/x:maybe 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "the recursion is flat"; then
    ok "set-datasets: a recursion other than flat|no is refused before anything is read"
else
    bad "set-datasets: recursion word" "rc=$rc" "$out"
fi

fi   # --- koniec sekcji statusjson ---
if want showconfig; then
# ============================================================================
# show-config: THE SECOND READER, AND THE FIRST TEST section_owned_by HAS EVER
# HAD (V3, 2026-09-07). Self-contained; always eligible, also under
# `--section showconfig`.
#
# The pinned line is the contract, for the reasons the statusjson section
# gives. What is NOT in that line and matters more: this section is where the
# claim in section_owned_by's own comment -- "the two tests are deliberately
# identical" to the one remove_managed_sections applies -- is measured for the
# first time. It was written in 2026-08 and nothing in the tree checked it, so
# a screen built on it could have shown a different set of sections than
# teardown removes, and neither side would have said so.
# ============================================================================
. "$REPO/test/harness.sh"

SC="$WORK/showconfig"; rm -rf "$SC"; mkdir -p "$SC/clients"
cat > "$SC/cron.conf" <<'SCEOF'
[defaults]
	host_label   = pve2
	repo_dir     = /root/scripts

[dataset:tank/backup/alpha/vm-100]
	# managed-by: zfs-backup.sh client=alpha
	src          = root@10.0.0.1:rpool/data/vm-100
	use_template = profile__default__standard_hourly
	pair_label   = alpha
	bandwidth    = 20M
	exclude_child_1 = -swap$
	prefix       =

[dataset:tank/backup/alpha/vm-101]
	use_template = profile__default__standard_hourly
	pair_label   = alpha

[prune:tank/backup/alpha]
	# managed-by: zfs-backup.sh client=alpha
	use_template = profile__default__keep_hourly,missing_tier
	gfs          = yes

[dataset:tank/other]
	src          = root@10.0.0.5:rpool/x
	use_template = profile__default__standard_hourly

[template:profile__default__standard_hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_

[template:profile__default__keep_hourly]
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	keep           = 24

[excluded:__replicate_]
	keep = 2
SCEOF
# vm-100 carries the MARKER. vm-101 carries none and is owned only through the
# record -- the pre-marker shape every relationship enrolled before
# REV-20260802-033 U11 still has on disk. tank/other is a stranger at a path
# this relationship never recorded: neither test may claim it.
{
  echo "CLIENT_NAME=alpha"
  echo "STATE=active"
  echo "MANAGED_DATASETS='tank/backup/alpha/vm-100 tank/backup/alpha/vm-101'"
  echo "MANAGED_PRUNE_SCOPE=tank/backup/alpha"
  echo "CRON_CONFIG=$SC/cron.conf"
} > "$SC/clients/alpha.conf"
printf 'CLIENT_NAME=beta\nSTATE=created\n' > "$SC/clients/beta.conf"

sc_run() {   # <show-config args...> -- output to $WORK/sc.out, returns the rc
    ( CLIENTS_DIR="$SC/clients"
      SERVER_CONF="$SC/no-such-server-conf"
      cmd_show_config "$@" ) >"$WORK/sc.out" 2>&1
}

sc_want='{"client":"alpha","config":"CONFIGPATH","config_readable":true,"sections":[{"kind":"dataset","name":"tank/backup/alpha/vm-100","managed_marker":true,"fields":{"src":"root@10.0.0.1:rpool/data/vm-100","use_template":"profile__default__standard_hourly","pair_label":"alpha","bandwidth":"20M","exclude_child_1":"-swap$","prefix":""}},{"kind":"dataset","name":"tank/backup/alpha/vm-101","managed_marker":false,"fields":{"use_template":"profile__default__standard_hourly","pair_label":"alpha"}},{"kind":"prune","name":"tank/backup/alpha","managed_marker":true,"fields":{"use_template":"profile__default__keep_hourly,missing_tier","gfs":"yes"}}],"templates":[{"name":"profile__default__standard_hourly","present":true,"fields":{"send_schedule":"1 * * * *","prefix":"automated_hourly_"}},{"name":"profile__default__keep_hourly","present":true,"fields":{"prune_schedule":"21 * * * *","pattern":"automated_hourly","keep":"24"}},{"name":"missing_tier","present":false,"fields":{}}],"host":{"defaults":{"host_label":"pve2","repo_dir":"/root/scripts"},"excluded":[{"prefix":"__replicate_","fields":{"keep":"2"}}]}}'

sc_run alpha --json
sc_got="$(sed "s|$SC/cron.conf|CONFIGPATH|" "$WORK/sc.out")"
if [ "$sc_got" = "$sc_want" ]; then
    ok "showconfig: the pinned contract, section for section and field for field"
else
    bad "showconfig: the pinned contract, section for section and field for field" \
        "want: $sc_want" "got:  $sc_got"
fi

# THE EMPTY FIELD. `prefix =` with no value is a documented state in this
# grammar, and it is exactly what a separator made of TAB destroys: tab is IFS
# whitespace, so `IFS=$'\t' read` collapses a run of separators and the empty
# value disappears together with the field. Measured while writing this, before
# it shipped; SOH is not IFS whitespace, so the field survives. Asserted by
# NAME rather than by the pinned line above, because in that line a missing
# field looks like any other diff.
case "$sc_got" in
    *'"prefix":""'*) ok "showconfig: a field with an empty value survives the parse and is reported as empty" ;;
    *) bad "showconfig: a field with an empty value survives the parse and is reported as empty" "$sc_got" ;;
esac

# OWNERSHIP, ONE CASE AT A TIME.
case "$sc_got" in
    *'"name":"tank/other"'*)
        bad "showconfig: a stranger's section at an unrecorded path is not claimed" "$sc_got" ;;
    *)  ok "showconfig: a stranger's section at an unrecorded path is not claimed" ;;
esac
case "$sc_got" in
    *'"name":"tank/backup/alpha/vm-101","managed_marker":false'*)
        ok "showconfig: a pre-marker section is owned through the record, and says it has no marker" ;;
    *) bad "showconfig: a pre-marker section is owned through the record, and says it has no marker" "$sc_got" ;;
esac
case "$sc_got" in
    *'"name":"missing_tier","present":false'*)
        ok "showconfig: a tier named by a dataset and defined nowhere is reported present:false, not omitted" ;;
    *) bad "showconfig: a tier named by a dataset and defined nowhere is reported present:false, not omitted" "$sc_got" ;;
esac
case "$sc_got" in
    *'"host":{"defaults":{"host_label":"pve2"'*)
        ok "showconfig: collector-wide [defaults]/[excluded:] are under host, not among the relationship's sections" ;;
    *) bad "showconfig: collector-wide [defaults]/[excluded:] are under host, not among the relationship's sections" "$sc_got" ;;
esac

# ---------------------------------------------------------------------------
# THE PARITY THAT MATTERS: what this screen SHOWS is what teardown REMOVES.
#
# section_owned_by's comment says its test is "deliberately identical" to the
# one remove_managed_sections applies. Nothing measured that until now. Here the
# two are run over the SAME fixture with the SAME record, and the sections
# remove_managed_sections actually deletes are compared with the sections
# show-config reports. A drift in either direction is a defect: showing less
# than teardown removes hides a deletion, showing more promises one that will
# not happen.
# ---------------------------------------------------------------------------
sc_shown=$(printf '%s' "$sc_got" | grep -o '"kind":"[a-z-]*","name":"[^"]*"' \
           | sed 's/"kind":"\([a-z-]*\)","name":"\([^"]*\)"/[\1:\2]/' | sort)
cp "$SC/cron.conf" "$SC/teardown.conf"
sc_before=$(grep -c '^\[' "$SC/teardown.conf")
(
  MANAGED_DATASETS='tank/backup/alpha/vm-100 tank/backup/alpha/vm-101'
  MANAGED_PRUNE_SCOPE='tank/backup/alpha'
  remove_managed_sections "$SC/teardown.conf" alpha \
      tank/backup/alpha/vm-100 tank/backup/alpha/vm-101 tank/backup/alpha
) >"$WORK/sc.teardown" 2>&1
sc_removed=$(comm -23 <(grep '^\[' "$SC/cron.conf" | sort) <(grep '^\[' "$SC/teardown.conf" | sort))
if [ "$sc_shown" = "$sc_removed" ]; then
    ok "showconfig: the sections shown are exactly the sections remove_managed_sections removes"
else
    bad "showconfig: the sections shown are exactly the sections remove_managed_sections removes" \
        "shown:   $(printf '%s' "$sc_shown"   | tr '\n' ' ')" \
        "removed: $(printf '%s' "$sc_removed" | tr '\n' ' ')" \
        "$(cat "$WORK/sc.teardown")"
fi
# ...and the comparison above is only worth anything if teardown removed
# SOMETHING. Population control: three sections in, three sections fewer out.
sc_after=$(grep -c '^\[' "$SC/teardown.conf")
if [ "$sc_before" -eq $((sc_after + 3)) ]; then
    ok "showconfig: the parity control actually ran -- teardown removed three sections"
else
    bad "showconfig: the parity control actually ran -- teardown removed three sections" \
        "before=$sc_before after=$sc_after" "$(cat "$WORK/sc.teardown")"
fi

# A RELATIONSHIP WITH NOTHING INSTALLED is a state, not a refusal: rc 0, a
# parseable empty answer, config_readable false. A front end opening the policy
# tab on a freshly created relationship must not get an error dialog.
if sc_run beta --json && [ "$(cat "$WORK/sc.out")" = '{"client":"beta","config":"","config_readable":false,"sections":[],"templates":[],"host":{"defaults":{},"excluded":[]}}' ]; then
    ok "showconfig: a relationship with no installed config answers empty with rc 0, not a refusal"
else
    bad "showconfig: a relationship with no installed config answers empty with rc 0, not a refusal" "$(cat "$WORK/sc.out")"
fi

# REFUSALS.
if ! sc_run --json && grep -q "requires a client name" "$WORK/sc.out"; then
    ok "showconfig: --json without a client name is refused"
else
    bad "showconfig: --json without a client name is refused" "$(cat "$WORK/sc.out")"
fi
if ! sc_run alpha --nope && grep -q "unknown option" "$WORK/sc.out"; then
    ok "showconfig: an unknown option is refused by name"
else
    bad "showconfig: an unknown option is refused by name" "$(cat "$WORK/sc.out")"
fi
if ! sc_run alpha beta && grep -q "exactly one client name" "$WORK/sc.out"; then
    ok "showconfig: two client names are refused"
else
    bad "showconfig: two client names are refused" "$(cat "$WORK/sc.out")"
fi
if ! sc_run nosuch --json && grep -q "no client 'nosuch'" "$WORK/sc.out"; then
    ok "showconfig: an unknown relationship is refused by name"
else
    bad "showconfig: an unknown relationship is refused by name" "$(cat "$WORK/sc.out")"
fi

# THE TEXT FORM carries the same three sections and names the missing tier.
sc_run alpha
if grep -q '^\[dataset:tank/backup/alpha/vm-100\]' "$WORK/sc.out" \
   && grep -q 'no marker' "$WORK/sc.out" \
   && grep -q 'template:missing_tier.*MISSING' "$WORK/sc.out" \
   && ! grep -q 'tank/other' "$WORK/sc.out"; then
    ok "showconfig: the text form shows the same set, marks the unmarked one and names the missing tier"
else
    bad "showconfig: the text form shows the same set, marks the unmarked one and names the missing tier" "$(cat "$WORK/sc.out")"
fi


fi   # --- koniec sekcji showconfig ---
if want listprofiles; then
# ============================================================================
# list-profiles: THE CATALOGUE, AND THE TWO WAYS A PROFILE CAN BE BROKEN
# (V4, 2026-09-07). Self-contained; always eligible, also under
# `--section listprofiles`.
#
# Fixtures rather than the shipped catalogue, for cost: every row renders a
# profile through the real pipeline (validate, split, render templates, read
# gen-cron's tier-letter table), so sixteen rows is sixteen of those. Two
# assertions do reach into profiles/ -- for `default` and `Y5M12D31H24` -- and
# they are there because those two are the shapes a fixture is least likely to
# reproduce by accident: the ladder declared ONCE on [prune] instead of per
# tier. A per-tier read alone called Y5M12D31H24 "flat", measured, which is
# what those two assertions exist to keep from coming back.
# ============================================================================
. "$REPO/test/harness.sh"

LP="$WORK/listprofiles"; rm -rf "$LP"; mkdir -p "$LP/pkg" "$LP/user"

lp_mk() {   # <path> <body...>  -- a profile file from stdin
    cat > "$1"
}

# 1. FLAT: two families, counted in pieces.
lp_mk "$LP/pkg/t-flat.conf" <<'LPEOF'
[profile]
	description = fixture: flat, two families
	version     = 1
[template:hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	keep           = 24
[template:daily]
	send_schedule  = 11 1 * * *
	prefix         = automated_daily_
	prune_schedule = 31 1 * * *
	pattern        = automated_daily
	keep           = 7
[dataset]
	use_template = hourly,daily
LPEOF

# 2. LADDER DECLARED ONCE ON [prune], not per tier -- the shape that broke the
# first cut of the mechanism read. One family, four counters over it.
lp_mk "$LP/pkg/t-ladder.conf" <<'LPEOF'
[profile]
	description = fixture: one family, ladder declared on the fragment
	version     = 1
[template:standard_hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
[template:keep_hourly]
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	keep           = 24
[template:keep_daily]
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	keep           = 7
[dataset]
	use_template = standard_hourly
[prune]
	use_template = keep_hourly,keep_daily
	gfs          = yes
	gfs_pattern  = automated_
LPEOF

# 3. AGE: a threshold, not a count.
lp_mk "$LP/pkg/t-age.conf" <<'LPEOF'
[profile]
	description = fixture: age thresholds
	version     = 1
[template:hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	retain         = -h24
[dataset]
	use_template = hourly
LPEOF

# 4. BROKEN AT VALIDATION: a profile may not own pair_label (it belongs to the
# relationship). profile_validate_file refuses it, and the row says so.
lp_mk "$LP/pkg/t-forbidden.conf" <<'LPEOF'
[profile]
	description = fixture: carries a field a profile may not own
	version     = 1
[template:hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	keep           = 24
	pair_label     = mine
[dataset]
	use_template = hourly
LPEOF

# 5. BROKEN AT RENDER, WHICH IS A DIFFERENT THING. `keep = xyz` VALIDATES --
# measured -- and dies inside load_active_profile. Before the row was buffered
# that die left half an object in the middle of the array and the whole
# catalogue stopped parsing. This fixture is the reason the buffer exists.
lp_mk "$LP/pkg/t-badkeep.conf" <<'LPEOF'
[profile]
	description = fixture: validates, does not render
	version     = 1
[template:hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	keep           = xyz
[dataset]
	use_template = hourly
LPEOF

# 6. THE USER COPY SHADOWS THE PACKAGE ONE, because profile_file resolves that
# way: the catalogue must show the file that would actually be used.
cp "$LP/pkg/t-flat.conf" "$LP/user/t-flat.conf"
sed -i 's/fixture: flat, two families/fixture: the OPERATOR copy/' "$LP/user/t-flat.conf"

lp_run() {   # <args...> -> output in $WORK/lp.out, returns the rc
    ( PROFILE_ROOT="$LP/pkg"
      PROFILE_USER_ROOT="$LP/user"
      cmd_list_profiles "$@" ) >"$WORK/lp.out" 2>"$WORK/lp.err"
}

lp_run --json
lp_got="$(cat "$WORK/lp.out")"

# POPULATION CONTROL FIRST. Every assertion below is about the CONTENT of rows;
# none of them notices a row that is missing, and a catalogue that quietly lost
# the broken profiles would pass all of them.
# Every FILE is a row since 2026-10-09 (owner note 24): the operator's t-flat no
# longer replaces the package one -- it is a row of its own, source "shadow".
lp_files=$(ls "$LP/pkg"/*.conf "$LP/user"/*.conf | wc -l)
lp_rows=$(printf '%s' "$lp_got" | grep -o '"valid":' | wc -l)
if [ "$lp_rows" -eq "$lp_files" ] && [ "$lp_rows" -eq 6 ]; then
    ok "listprofiles: one row per profile file, broken ones and the shadow included (6 files, 6 rows)"
else
    bad "listprofiles: one row per profile file, broken ones and the shadow included (6 files, 6 rows)" \
        "files=$lp_files rows=$lp_rows" "$lp_got"
fi

# The answer is ONE object. A half-rendered row used to break exactly this.
case "$lp_got" in
    '{"rendered":true,"profiles":['*']}') ok "listprofiles: the answer is one closed object, even with two broken profiles in the directory" ;;
    *) bad "listprofiles: the answer is one closed object, even with two broken profiles in the directory" "$lp_got" ;;
esac

# ---------------------------------------------------------------------------
# --no-render: THE PICKER'S FORM. Measured on pve10 -- validating and rendering
# one profile is ~500 ms of the ~700 ms a row costs, and a list of seventeen
# profiles is exactly the screen that cannot afford it. What the picker needs
# (name, description, mechanism, shape, tiers) is all in the SOURCE file.
#
# The keys that need a render are ABSENT, not blanked. `retain_rendered` blank
# would be indistinguishable from a tier that renders to no flag at all, and
# `valid` blank would be indistinguishable from invalid. The document says which
# form it is ONCE, at the top.
# ---------------------------------------------------------------------------
lp_run --json --no-render
lp_fast="$(cat "$WORK/lp.out")"
case "$lp_fast" in
    '{"rendered":false,"profiles":['*']}')
        ok "listprofiles: --no-render answers one closed object and declares itself at the top" ;;
    *) bad "listprofiles: --no-render answers one closed object and declares itself at the top" "$lp_fast" ;;
esac
lp_bad=""
for lp_k in '"valid":' '"families":' '"retain_rendered":'; do
    case "$lp_fast" in *"$lp_k"*) lp_bad="$lp_bad $lp_k" ;; esac
done
if [ -z "$lp_bad" ]; then
    ok "listprofiles: --no-render omits every key that would need a render, rather than blanking it"
else
    bad "listprofiles: --no-render omits every key that would need a render, rather than blanking it"         "still present:$lp_bad"
fi
# THE DISCRIMINATOR FOR THE OPTIMISATION ITSELF: the cheap form must reach the
# SAME mechanism and shape as the rendered one. shape is now counted from the
# source patterns instead of from the rendered family signature -- if that
# rewrite changed the answer for any shipped shape, this fails.
# Compared only over the profiles the RENDERED form calls VALID. For a profile
# it calls invalid the two forms MUST differ, and that difference is the next
# assertion rather than a hole in this one.
lp_valid=$(printf '%s' "$lp_got" | grep -o '"name":"[^"]*"[^}]*"valid":true' | grep -o '^"name":"[^"]*"' | sort)
lp_pick() {   # <document> -> "name mechanism shape" for the valid ones, sorted
    printf '%s' "$1" | grep -o '"name":"[^"]*","file[^}]*"mechanism":"[a-z]*","shape":"[a-z-]*"' | sed 's/"file[^}]*"mechanism"/ /' | while IFS= read -r row; do
        case "$lp_valid" in *"${row%%,*}"*) printf '%s\n' "$row" ;; esac
    done | sort
}
lp_m1=$(lp_pick "$lp_got")
lp_m0=$(lp_pick "$lp_fast")
if [ -n "$lp_m1" ] && [ "$lp_m1" = "$lp_m0" ]; then
    ok "listprofiles: --no-render reaches the SAME mechanism and shape for every VALID profile"
else
    bad "listprofiles: --no-render reaches the SAME mechanism and shape for every VALID profile" \
        "rendered: $(printf '%s' "$lp_m1" | tr '\n' ' ')" "fast: $(printf '%s' "$lp_m0" | tr '\n' ' ')"
fi
# THE TRADE-OFF, NAMED. Without a render there is no way to know a profile is
# broken, so --no-render reports what the SOURCE says and claims no validity at
# all. A picker on this form will therefore offer a profile that add-client will
# later refuse -- the refusal moves to creation, which is where it can be acted
# on. It must never claim the profile is fine: no `valid` key at all.
case "$lp_fast" in
    *'"name":"t-badkeep"'*) ok "listprofiles: --no-render still LISTS a profile it could not check" ;;
    *) bad "listprofiles: --no-render still LISTS a profile it could not check" "$lp_fast" ;;
esac
lp_run --json
lp_got="$(cat "$WORK/lp.out")"

lp_has() {   # <fragment> <assertion name>
    case "$lp_got" in
        *"$1"*) ok "$2" ;;
        *)      bad "$2" "missing: $1" "$lp_got" ;;
    esac
}
# Owner note 24 (2026-10-09): a factory name IS the factory profile. The operator's
# file of the same name no longer shadows it; it is listed as "shadow" so the GUI
# can say it is ignored (profile_file resolves the package first, too).
lp_has '"name":"t-flat","file":"'"$LP/pkg"'/t-flat.conf","source":"package"' \
       "listprofiles: a factory name is the factory profile, as profile_file resolves it"
lp_has '"name":"t-flat","file":"'"$LP/user"'/t-flat.conf","source":"shadow"' \
       "listprofiles: the operator's file of that name is listed as shadow (ignored), not hidden"
lp_has '"description":"fixture: the OPERATOR copy"' \
       "listprofiles: the shadow row still carries its own description (so the GUI can show which file it is)"
lp_has '"mechanism":"flat","shape":"family-per-tier"' \
       "listprofiles: two families counted in pieces read as flat / family-per-tier"
lp_has '"name":"t-age"' "listprofiles: the age fixture is listed"
case "$lp_got" in
    *'"name":"t-age"'*'"mechanism":"age"'*) ok "listprofiles: a retain threshold reads as age, not as flat" ;;
    *) bad "listprofiles: a retain threshold reads as age, not as flat" "$lp_got" ;;
esac

# THE DISCRIMINATOR for the bug this section was written around: a ladder
# declared once on [prune], with the tiers silent, must still read as gfs.
case "$lp_got" in
    *'"name":"t-ladder"'*'"mechanism":"gfs","shape":"one-family"'*)
        ok "listprofiles: a ladder declared on [prune] with silent tiers reads as gfs / one-family" ;;
    *) bad "listprofiles: a ladder declared on [prune] with silent tiers reads as gfs / one-family" "$lp_got" ;;
esac

# TWO KINDS OF BROKEN, TWO DIFFERENT PATHS, BOTH ISOLATED TO THEIR ROW.
case "$lp_got" in
    *'"name":"t-forbidden"'*'"valid":false'*)
        ok "listprofiles: a profile carrying a relationship-owned field is a row saying so, not a fatal" ;;
    *) bad "listprofiles: a profile carrying a relationship-owned field is a row saying so, not a fatal" "$lp_got" ;;
esac
case "$lp_got" in
    *'"name":"t-badkeep"'*'cannot be rendered'*)
        ok "listprofiles: a profile that validates but cannot be rendered is a row saying so, not half an object" ;;
    *) bad "listprofiles: a profile that validates but cannot be rendered is a row saying so, not half an object" "$lp_got" ;;
esac

# THE FAMILY SIGNATURE IS THE REFUSAL'S OWN FUNCTION, not a copy. Compared
# against a direct call to profile_fragment_patterns on the same profile: if
# this reader ever grew its own derivation, a front end would offer choices the
# product then refuses.
lp_direct=$( PROFILE_ROOT="$LP/pkg"; PROFILE_USER_ROOT="$LP/user"
             PROFILE_ACTIVE="$LP/pkg/t-ladder.conf"; PROFILE_LOADED=""
             load_active_profile >/dev/null 2>&1
             profile_fragment_patterns "$(profile_retention_fragment)" "$PROFILE_TPL_FILE" | tr '\n' ' ' )
lp_direct_json=""
for _f in $lp_direct; do lp_direct_json="$lp_direct_json${lp_direct_json:+,}\"$_f\""; done
case "$lp_got" in
    *"\"families\":[$lp_direct_json]"*)
        ok "listprofiles: the family signature is profile_fragment_patterns' own output, verbatim" ;;
    *) bad "listprofiles: the family signature is profile_fragment_patterns' own output, verbatim" \
           "direct: [$lp_direct_json]" "$lp_got" ;;
esac

# retain_rendered is the tier-letter translation, which a front end cannot do
# for itself: `keep = 24` on an hourly tier becomes -H24.
case "$lp_got" in
    *'"keep":"24","retain":"","retain_rendered":"-H24"'*)
        ok "listprofiles: keep = 24 on an hourly tier reports the rendered flag -H24 beside it" ;;
    *) bad "listprofiles: keep = 24 on an hourly tier reports the rendered flag -H24 beside it" "$lp_got" ;;
esac

# REAL FILES, because the fixture cannot prove the catalogue. Since X27
# (2026-10-14) the shipped default is "every tier its own family"; the old
# ladder-over-one-family profiles live in test/fixtures/profiles-ladder, and
# Y5M12D31H24 there is the one that read as "flat" before the fragment-level
# gfs was honoured.
_real=$( PROFILE_ROOT="$REPO/profiles"; PROFILE_USER_ROOT="$LP/empty-user"
         list_profiles_record "$REPO/profiles/default.conf" package 2>/dev/null )
case "$_real" in
    *'"mechanism":"flat","shape":"family-per-tier"'*)   # flat since 2026-10-22 (owner)
        ok "listprofiles: the shipped default reads as flat, every tier its own family" ;;
    *)  bad "listprofiles: the shipped default reads as flat, every tier its own family" \
            "$(printf '%s' "$_real" | cut -c1-400)" ;;
esac
for _p in default Y5M12D31H24; do
    _real=$( PROFILE_ROOT="$REPO/test/fixtures/profiles-ladder"; PROFILE_USER_ROOT="$LP/empty-user"
             list_profiles_record "$REPO/test/fixtures/profiles-ladder/$_p.conf" package 2>/dev/null )
    case "$_real" in
        *'"mechanism":"gfs","shape":"one-family"'*)
            ok "listprofiles: the ladder fixture $_p reads as gfs over one family, as its own header says" ;;
        *)  bad "listprofiles: the ladder fixture $_p reads as gfs over one family, as its own header says" \
                "$(printf '%s' "$_real" | cut -c1-400)" ;;
    esac
done

# REFUSALS.
if ! lp_run --nope && grep -q "unknown option" "$WORK/lp.err" "$WORK/lp.out"; then
    ok "listprofiles: an unknown option is refused by name"
else
    bad "listprofiles: an unknown option is refused by name" "$(cat "$WORK/lp.out" "$WORK/lp.err")"
fi
if ! lp_run somearg && grep -q "no positional arguments" "$WORK/lp.err" "$WORK/lp.out"; then
    ok "listprofiles: a positional argument is refused"
else
    bad "listprofiles: a positional argument is refused" "$(cat "$WORK/lp.out" "$WORK/lp.err")"
fi

# The text form lists every profile with its source, and needs no rendering to
# do it -- that is what makes it the cheap form.
lp_run
if [ "$(grep -c . "$WORK/lp.out")" -ge 5 ] \
   && grep -q '^t-flat *package' "$WORK/lp.out" && grep -q '^t-flat *shadow' "$WORK/lp.out" \
   && grep -q '^t-badkeep *package' "$WORK/lp.out"; then
    ok "listprofiles: the text form lists every profile with the source it resolves from"
else
    bad "listprofiles: the text form lists every profile with the source it resolves from" "$(cat "$WORK/lp.out")"
fi


fi   # --- koniec sekcji listprofiles ---
if want monitorjson; then
# ============================================================================
# monitor: THE VERDICT FOR THE WHOLE HOST, AND THE FOUR WAYS IT COULD LIE
# (V2, 2026-09-07). Self-contained; always eligible, also under
# `--section monitorjson`.
#
# The engine is stubbed, deliberately and completely. What is under test here is
# NOT whether check-snap-age.sh dates a snapshot correctly -- it has its own
# suite for that and it is frozen -- but everything between the installed
# crontab and the verdict: which lines are monitor lines, what their arguments
# actually are, which account they live in, which binary gets run, and what is
# reported when the line cannot be read. Every one of those is a place where a
# reader can quietly answer OK about a question it never asked.
# ============================================================================
. "$REPO/test/harness.sh"

MN="$WORK/monitorjson"; rm -rf "$MN"; mkdir -p "$MN/bin" "$MN/clients" "$MN/rel" "$MN/peers" "$MN/spool"

# A crontab per account. root carries three monitor lines and one send line;
# the delegated account carries one. Production on this fleet runs its jobs from
# a delegated account, so a root-only reader would report a clean nothing on
# exactly the hosts that matter -- hence the second account.
cat > "$MN/crontab.root" <<'MNEOF'
# BEGIN zfs-backup-managed (generated by gen-cron.sh -- do not hand-edit, re-run gen-cron.sh instead)
# Source: /etc/zfs-snapshot-all/cron.conf -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead
1 * * * * /root/scripts/snapget.sh -m "root@10.0.0.1:rpool/data/vm-100" "tank/backup/alpha" >>/root/scripts/cron.log 2>&1
21 * * * * d=$(/root/scripts/check-snap-age.sh -R -L alpha "tank/backup/alpha" "automated_hourly" 90m 150m 2>&1); rc=$?; [ $rc -eq 1 ] && /root/scripts/notify-warn.sh "alpha late" "$d" 2>>/root/scripts/cron.log
31 1 * * * d=$(/root/scripts/check-snap-age.sh -x vzdump -L beta "tank/b1,tank/b2" "automated_daily" 30h 48h 2>&1); rc=$?
41 2 * * * d=$(/root/scripts/check-snap-age.sh --nonsense "tank/c" "automated_daily" 30h 48h 2>&1); rc=$?
# END zfs-backup-managed
MNEOF
cat > "$MN/crontab.zfsbackup" <<'MNEOF'
# BEGIN zfs-backup-managed (generated by gen-cron.sh -- do not hand-edit, re-run gen-cron.sh instead)
# Source: /etc/zfs-snapshot-all/cron.conf -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead
51 3 * * * d=$(/home/zfsbackup/scripts/check-snap-age.sh -L gamma "tank/g" "automated_hourly" 90m 150m 2>&1); rc=$?
# END zfs-backup-managed
MNEOF
# Outside any managed block: a monitor line this verb must NOT claim. It is
# somebody else's cron entry and reporting on it would be this tool speaking
# for a job it does not own.
cat > "$MN/crontab.other" <<'MNEOF'
9 9 * * * d=$(/opt/theirs/check-snap-age.sh "tank/theirs" "automated_hourly" 90m 150m 2>&1); rc=$?
MNEOF

cat > "$MN/bin/crontab" <<'MNEOF'
#!/bin/sh
# crontab -l | crontab -u USER -l
who=root
[ "$1" = "-u" ] && who="$2"
if [ -f "$MNX/crontab.$who" ]; then cat "$MNX/crontab.$who"; else echo "no crontab for $who" >&2; exit 1; fi
MNEOF
chmod +x "$MN/bin/crontab"

# The engine stub LOGS every invocation with its exact argv. That log is what
# turns "the reader said OK" into "the reader asked this exact question".
cat > "$MN/engine.sh" <<'MNEOF'
#!/bin/bash
printf '%s\n' "$*" >> "$MNX/engine.log"
case "$*" in
    *automated_hourly*) echo "OK: tank ok"; exit 0 ;;
    *automated_daily*)  echo "CRITICAL: tank/b1 stale"; echo "CRITICAL: tank/b2 stale"; exit 2 ;;
    *)                  echo "UNKNOWN"; exit 3 ;;
esac
MNEOF
chmod +x "$MN/engine.sh"

printf 'CLIENT_NAME=gammaclient\nSTATE=active\nLOCAL_USER=zfsbackup\n' > "$MN/clients/gammaclient.conf"

mn_run() {   # <args...> -> output in $WORK/mn.out, returns the rc
    : > "$MN/engine.log"
    ( export PATH="$MN/bin:$PATH" MNX="$MN"
      CLIENTS_DIR="$MN/clients"
      RELATIONSHIPS_DIR="$MN/rel"
      PEER_STATE_DIR="$MN/peers"
      CRON_SPOOL_DIRS=("$MN/spool")
      CHECKSNAPAGE="$MN/engine.sh"
      cmd_monitor "$@" ) >"$WORK/mn.out" 2>&1
}

mn_run --json; mn_rc=$?
mn_got="$(cat "$WORK/mn.out")"

# POPULATION CONTROL, and it is the assertion most likely to catch a rewrite:
# four monitor lines exist across two managed blocks, one of them unreadable.
# A reader that silently dropped what it did not understand would still pass
# every content assertion below.
mn_count=$(printf '%s' "$mn_got" | grep -o '"verdict":' | wc -l)
if [ "$mn_count" -eq 4 ]; then
    ok "monitorjson: four monitor lines across two accounts, all four reported"
else
    bad "monitorjson: four monitor lines across two accounts, all four reported" "counted $mn_count" "$mn_got"
fi

# The send line in the same block is not a monitor line, and the monitor line
# OUTSIDE a managed block belongs to somebody else.
case "$mn_got" in
    *snapget*) bad "monitorjson: a send line in the same block is not mistaken for a monitor" "$mn_got" ;;
    *)         ok "monitorjson: a send line in the same block is not mistaken for a monitor" ;;
esac
case "$mn_got" in
    *theirs*) bad "monitorjson: a monitor line outside any managed block is not claimed" "$mn_got" ;;
    *)        ok "monitorjson: a monitor line outside any managed block is not claimed" ;;
esac

mn_has() {   # <fragment> <name>
    case "$mn_got" in *"$1"*) ok "$2" ;; *) bad "$2" "missing: $1" "$mn_got" ;; esac
}
mn_has '"account":"zfsbackup"' \
       "monitorjson: the delegated account's block is read too, not just root's"
mn_has '"label":"alpha","paused_local":false,"datasets":["tank/backup/alpha"],"pattern":"automated_hourly","warn":"90m","crit":"150m","recursive":true' \
       "monitorjson: flags and the four positionals are lifted out of the cron line exactly"
mn_has '"datasets":["tank/b1","tank/b2"]' \
       "monitorjson: a comma list of datasets becomes an array"
mn_has '"exclude":["vzdump"]' \
       "monitorjson: -x exclusions are carried"

# THE ENGINE THAT RUNS IS THIS CHECKOUT'S, NOT THE PATH IN THE FILE. pve9 keeps
# three clones of this repo, so "which copy does that line run" has a wrong
# answer available -- and a reader that executed the path out of a crontab would
# be running whatever that file names.
mn_has '"engine_in_cron":"/root/scripts/check-snap-age.sh"' \
       "monitorjson: the path the cron line names is reported"
mn_has '"engine_path_differs":true' \
       "monitorjson: a difference between the line's engine and the one that ran is stated, not hidden"
# U6 (2026-10-06): a delegated account runs its OWN clone, so the path differs
# on every such relationship; F3 warned on all of them. Different now means a
# different path whose file is not byte-identical, or is not readable.
ED="$WORK/enginediff"; rm -rf "$ED"; mkdir -p "$ED/a" "$ED/b"
printf 'engine v1\n' > "$ED/a/check-snap-age.sh"; cp "$ED/a/check-snap-age.sh" "$ED/b/check-snap-age.sh"
ed_got=""
for _c in "$ED/a/check-snap-age.sh|$ED/a/check-snap-age.sh" "$ED/b/check-snap-age.sh|$ED/a/check-snap-age.sh" \
          "$ED/nope/check-snap-age.sh|$ED/a/check-snap-age.sh"; do
    ( engine_differs "${_c%%|*}" "${_c#*|}" ) && ed_got="${ed_got}D" || ed_got="${ed_got}s"
done
printf 'engine v2\n' > "$ED/b/check-snap-age.sh"
( engine_differs "$ED/b/check-snap-age.sh" "$ED/a/check-snap-age.sh" ) && ed_got="${ed_got}D" || ed_got="${ed_got}s"
if [ "$ed_got" = "ssDD" ]; then
    ok "monitorjson: U6 -- the same file under another clone's path is NOT a different engine; an unreadable or changed one is"
else
    bad "monitorjson: U6 -- engine_differs (same path, identical copy, missing, changed)" "got=$ed_got want=ssDD"
fi
if [ "$(grep -c . "$MN/engine.log")" -eq 3 ]; then
    ok "monitorjson: the engine ran exactly three times -- the unreadable line was NOT run"
else
    bad "monitorjson: the engine ran exactly three times -- the unreadable line was NOT run" \
        "$(cat "$MN/engine.log")"
fi
if grep -qx -- '-R -L alpha tank/backup/alpha automated_hourly 90m 150m' "$MN/engine.log"; then
    ok "monitorjson: the engine receives the line's arguments as argv, in full"
else
    bad "monitorjson: the engine receives the line's arguments as argv, in full" "$(cat "$MN/engine.log")"
fi

# FAIL CLOSED. A line whose arguments cannot be read is UNKNOWN with the reason
# in words -- never skipped, never OK. check-snap-age.sh's own header exists
# around this distinction; a reader that lost it would put the defect back.
mn_has '"parsed":false' "monitorjson: an unreadable line is marked unparsed"
case "$mn_got" in
    *"unknown flag '--nonsense'"*) ok "monitorjson: the refusal names the flag it would have had to guess at" ;;
    *) bad "monitorjson: the refusal names the flag it would have had to guess at" "$mn_got" ;;
esac
case "$mn_got" in
    *'"parsed":false,"rc":3,"verdict":"UNKNOWN"'*) ok "monitorjson: an unreadable line is UNKNOWN, not OK" ;;
    *) bad "monitorjson: an unreadable line is UNKNOWN, not OK" "$mn_got" ;;
esac

# THE PASSIVE SHAPE (pve9 gui-bc, 2026-10-06). A passive monitor watches "any
# snapshot" -- PATTERN '-' -- minus its excluded families. The reader took the
# lone '-' for an unknown flag, refused the line, and the GUI said "nie
# odpowiada" about a healthy relation. Added to the account's block AFTER the
# assertions above, so their counts stay what they pin.
cp "$MN/crontab.zfsbackup" "$MN/crontab.zfsbackup.orig"
sed -i '/^# END zfs-backup-managed/i 7 * * * * d=$(/home/zfsbackup/scripts/check-snap-age.sh -R -L delta -x vzdump -x __replicate_ "hdd/x" "-" 3h 5h 2>&1); rc=$?' "$MN/crontab.zfsbackup"
mn_run --json
mn_got="$(cat "$WORK/mn.out")"
mn_has '"label":"delta","paused_local":false,"datasets":["hdd/x"],"pattern":"-","warn":"3h","crit":"5h","recursive":true' \
       "monitorjson: a passive line's lone '-' is its PATTERN positional, not a flag -- the line is read"
if grep -qx -- '-R -L delta -x vzdump -x __replicate_ hdd/x - 3h 5h' "$MN/engine.log"; then
    ok "monitorjson: ...and the engine receives it as the pattern, with the exclusions"
else
    bad "monitorjson: ...and the engine receives it as the pattern, with the exclusions" "$(cat "$MN/engine.log")"
fi
case "$mn_got" in
    *"unknown flag '-'"*) bad "monitorjson: '-' no longer reported as an unknown flag" "$mn_got" ;;
    *"unknown flag '--nonsense'"*) ok "monitorjson: '-' no longer reported as an unknown flag, while '--nonsense' still is" ;;
    *) bad "monitorjson: the --nonsense refusal disappeared with the fix" "$mn_got" ;;
esac
# Put the fixture back and re-read, so every assertion below sees exactly the
# four lines it was written against.
mv -f "$MN/crontab.zfsbackup.orig" "$MN/crontab.zfsbackup"
mn_run --json; mn_rc=$?
mn_got="$(cat "$WORK/mn.out")"


# CRITICAL outranks UNKNOWN in the host-wide worst, which is the engine's own
# rule for the same question.
# THE ENGINE PRINTS ONE LINE PER DATASET, and a raw newline inside a JSON
# string is invalid JSON. Every monitor line covering more than one dataset hit
# that -- measured on pve10 AFTER 69 assertions of this suite passed, because
# the stub above used to print a single line and therefore agreed with the bug.
# The stub now prints two, which is what the real engine does, and these two
# assertions are the ones that would have caught it.
mn_nl=$(printf '%s' "$mn_got" | tr -cd '\n' | wc -c)
if [ "$mn_nl" -eq 0 ]; then
    ok "monitorjson: the answer carries no raw newline -- multi-line engine output stays JSON"
else
    bad "monitorjson: the answer carries no raw newline -- multi-line engine output stays JSON"         "found $mn_nl raw newline(s) inside the object" "$mn_got"
fi
case "$mn_got" in
    *'CRITICAL: tank/b1 stale\nCRITICAL: tank/b2 stale'*)
        ok "monitorjson: both engine lines survive, joined by an escaped newline" ;;
    *) bad "monitorjson: both engine lines survive, joined by an escaped newline" "$mn_got" ;;
esac

mn_has '"worst":"CRITICAL"' "monitorjson: the host-wide worst ranks CRITICAL above UNKNOWN"
if [ "$mn_rc" -eq 2 ]; then
    ok "monitorjson: the exit status is the engine's own vocabulary (2 = CRITICAL)"
else
    bad "monitorjson: the exit status is the engine's own vocabulary (2 = CRITICAL)" "rc=$mn_rc"
fi

# A CRON LINE IS DATA. The dataset value below is shaped like a command
# substitution; it must arrive at the engine as those literal characters and
# must not run. The marker file is the whole assertion: if anything eval'd or
# sourced this line, it exists.
cat > "$MN/crontab.root" <<MNEOF
# BEGIN zfs-backup-managed
21 * * * * d=\$($MN/check-snap-age.sh -L alpha "tank/\$(touch $MN/PWNED)" "automated_hourly" 90m 150m 2>&1); rc=\$?
# END zfs-backup-managed
MNEOF
rm -f "$MN/PWNED"
mn_run --json
if [ ! -e "$MN/PWNED" ]; then
    ok "monitorjson: a cron line is DATA -- a value shaped like a command substitution does not run"
else
    bad "monitorjson: a cron line is DATA -- a value shaped like a command substitution does not run" \
        "the marker exists: something evaluated the line"
fi
if grep -qF -- 'tank/$(touch' "$MN/engine.log"; then
    ok "monitorjson: ...and it reaches the engine as those literal characters"
else
    bad "monitorjson: ...and it reaches the engine as those literal characters" "$(cat "$MN/engine.log")"
fi

# THE PAUSE. A paused relationship is reported as paused, from the marker the
# pause verbs write -- not by asking the engine a second time.
mkdir -p "$MN/rel/alpha"
printf 'PAUSED_AT="2026-09-07T08:00:00Z"\n' > "$MN/rel/alpha/paused"
mn_run --json
case "$(cat "$WORK/mn.out")" in
    *'"label":"alpha","paused_local":true'*) ok "monitorjson: a paused relationship is reported paused" ;;
    *) bad "monitorjson: a paused relationship is reported paused" "$(cat "$WORK/mn.out")" ;;
esac
rm -rf "$MN/rel/alpha"

# NOTHING WATCHING IS NOT HEALTH. This is the assertion that would have caught
# the first cut, which returned OK for a host with no managed block at all.
printf '# nothing managed here\n' > "$MN/crontab.root"
rm -f "$MN/crontab.zfsbackup"
mn_run --json; mn_rc=$?
if [ "$(cat "$WORK/mn.out")" = '{"checked_epoch":'"$(printf '%s' "$(cat "$WORK/mn.out")" | sed -n 's/.*"checked_epoch":\([0-9]*\).*/\1/p')"',"monitors":[],"count":0,"worst":"UNKNOWN"}' ] \
   && [ "$mn_rc" -eq 3 ]; then
    ok "monitorjson: zero monitor lines is UNKNOWN with rc 3, never OK"
else
    bad "monitorjson: zero monitor lines is UNKNOWN with rc 3, never OK" "rc=$mn_rc" "$(cat "$WORK/mn.out")"
fi
mn_run
if grep -q "nobody is watching this" "$WORK/mn.out"; then
    ok "monitorjson: the text form says nobody is watching, rather than printing nothing"
else
    bad "monitorjson: the text form says nobody is watching, rather than printing nothing" "$(cat "$WORK/mn.out")"
fi

# REFUSALS.
if ! mn_run --nope && grep -q "unknown option" "$WORK/mn.out"; then
    ok "monitorjson: an unknown option is refused by name"
else
    bad "monitorjson: an unknown option is refused by name" "$(cat "$WORK/mn.out")"
fi
if ! mn_run somearg && grep -q "no positional arguments" "$WORK/mn.out"; then
    ok "monitorjson: a positional argument is refused"
else
    bad "monitorjson: a positional argument is refused" "$(cat "$WORK/mn.out")"
fi

# THREE LINES TAKEN VERBATIM OFF A PRODUCTION COLLECTOR (pve2, account
# zfsbackup, 2026-09-07). Fixtures are written by the person writing the
# parser and therefore agree with it by construction; these were not. They
# carry the shapes the hand-made ones above do not: no -L, no -R, no -x, a
# three-element dataset list, and a notify message full of quotes and
# parentheses sitting AFTER the region this parser must stop at.
mn_real() {   # <line> <expected argv, newline separated>
    local got; got=$(monitor_split_args "$(monitor_arg_region "$1")")
    if [ "$got" = "$2" ]; then ok "monitorjson: real production line parsed exactly -- $3"
    else bad "monitorjson: real production line parsed exactly -- $3" "want:" "$2" "got:" "$got"; fi
}
mn_real '*/15 * * * * d=$(/home/zfsbackup/zfs-snapshot-all/check-snap-age.sh "rpool/ROOT/pve-1,hdd/backups/pve2/rpool/data/vm-106-disk-0,hdd/backups/pve2/rpool/ROOT/pve-1" "automated_daily" 30h 48h 2>&1); rc=$?; [ -n "$d" ] && echo "$d" >>/home/zfsbackup/cron.log; [ $rc -eq 1 ] && /home/zfsbackup/notify-warn.sh "pve2 daily getting stale (root)" "$d" 2>>/home/zfsbackup/cron.log' \
'rpool/ROOT/pve-1,hdd/backups/pve2/rpool/data/vm-106-disk-0,hdd/backups/pve2/rpool/ROOT/pve-1
automated_daily
30h
48h' 'three datasets, no flags'
mn_real '*/15 * * * * d=$(/home/zfsbackup/zfs-snapshot-all/check-snap-age.sh "hdd/vm-disks/subvol-103-disk-0,hdd/backups/pve2/hdd/vm-disks/subvol-103-disk-0" "automated_weekly" 9d 12d 2>&1); rc=$?; [ $rc -ge 3 ] && /home/zfsbackup/notify-fail.sh "pve2 weekly monitor BROKEN (urbackup)" "$d" 2>>/home/zfsbackup/cron.log' \
'hdd/vm-disks/subvol-103-disk-0,hdd/backups/pve2/hdd/vm-disks/subvol-103-disk-0
automated_weekly
9d
12d' 'a notify message with quotes and parens after the region'
mn_real '*/15 * * * * d=$(/home/zfsbackup/zfs-snapshot-all/check-snap-age.sh "hdd/backups/pve2/hdd/vm-disks/subvol-107-disk-0" "automated_hourly" 300m 420m 2>&1); rc=$?' \
'hdd/backups/pve2/hdd/vm-disks/subvol-107-disk-0
automated_hourly
300m
420m' 'a single dataset and minute thresholds'


fi   # --- koniec sekcji monitorjson ---
if want rev136; then
# ============================================================================
# REV-20260907-136 F1: A REFUSED RECORD MUST NOT BECOME AN ANSWER
# (2026-09-07). Self-contained; always eligible, also under `--section rev136`.
#
# RUN THROUGH THE REAL ENTRYPOINT, as a subprocess, and that is not a style
# choice. This suite SOURCES zfs-backup.sh, so `die` is a bare `exit 1` here --
# the fatal-die machinery is armed only when the file is the program. The
# defect's worst form is a record that makes record_load DIE mid-publication,
# and only the real entrypoint shows what that does to stdout. The reviewer's
# reproduction used the entrypoint for the same reason.
#
# WHY THE ORIGINAL FIXTURES MISSED IT: they contained only valid records. They
# proved the readers' output shape and never asked what the readers do with an
# input the package itself refuses.
# ============================================================================
. "$REPO/test/harness.sh"

RV="$WORK/rev136"; rm -rf "$RV"; mkdir -p "$RV/clients"
rv_run() {   # <args...> -> stdout to $WORK/rv.out, stderr to $WORK/rv.err, returns rc
    ( CLIENTS_DIR="$RV/clients"
      SERVER_CONF="$RV/no-server-conf"
      CRON_CONFIG="$RV/no-such-config"
      export CLIENTS_DIR SERVER_CONF CRON_CONFIG
      bash "$ZFSBACKUP" "$@" ) >"$WORK/rv.out" 2>"$WORK/rv.err"
}
rv_bytes() { wc -c < "$WORK/rv.out" | tr -d ' '; }

# THE POSITIVE CONTROL FIRST. Without it every assertion below is satisfied by a
# command that refuses everything, which would be a fix that broke the feature.
printf 'CLIENT_NAME=good\nSTATE=active\n'        > "$RV/clients/good.conf"
printf 'CLIENT_NAME=other\nSTATE=seed_complete\n' > "$RV/clients/other.conf"
if rv_run status --json; then
    rv_out="$(cat "$WORK/rv.out")"
    rv_n=$(printf '%s' "$rv_out" | grep -o '"name":"' | wc -l)
    case "$rv_out" in
        '{"relations":['*']}')
            if [ "$rv_n" -eq 2 ]; then
                ok "rev136 control: two VALID records still publish one complete answer with both rows"
            else
                bad "rev136 control: two VALID records still publish one complete answer with both rows" "rows=$rv_n" "$rv_out"
            fi ;;
        *) bad "rev136 control: two VALID records still publish one complete answer with both rows" "$rv_out" ;;
    esac
else
    bad "rev136 control: two VALID records still publish one complete answer with both rows" "rc=$?" "$(cat "$WORK/rv.err")"
fi

# FORM 1: a field OUTSIDE the per-record allowlist, in the SECOND record.
# record_load dies on it. On the reviewed head this printed the array prefix and
# the first complete object followed by a comma -- 448 bytes of unparseable
# document from a command that had already decided to refuse.
printf 'CLIENT_NAME=broken\nDIE_MAIN_PID=payload\n' > "$RV/clients/broken.conf"
if ! rv_run status --json; then
    ok "rev136: a disallowed field in the second record makes status --json fail"
else
    bad "rev136: a disallowed field in the second record makes status --json fail" "$(cat "$WORK/rv.out")"
fi
if [ "$(rv_bytes)" -eq 0 ]; then
    ok "rev136: ...and NOTHING is left on stdout -- no prefix, no delimiter, no partial object"
else
    bad "rev136: ...and NOTHING is left on stdout -- no prefix, no delimiter, no partial object" \
        "$(rv_bytes) bytes: $(cat "$WORK/rv.out")"
fi
if grep -q "is not a field name this package writes" "$WORK/rv.err"; then
    ok "rev136: ...and the record parser's own refusal is on stderr"
else
    bad "rev136: ...and the record parser's own refusal is on stderr" "$(cat "$WORK/rv.err")"
fi

# FORM 2: an allowlisted field with a MALFORMED value. record_load returns
# non-zero rather than dying, which is the half a `|| exit` catches and a bare
# call does not. On the reviewed head this produced rc=0 and a plausible row.
printf "CLIENT_NAME=broken\nSTATE='unterminated\n" > "$RV/clients/broken.conf"
if ! rv_run status --json; then
    ok "rev136: an unterminated quoted value makes status --json fail, not answer"
else
    bad "rev136: an unterminated quoted value makes status --json fail, not answer" "$(cat "$WORK/rv.out")"
fi
if [ "$(rv_bytes)" -eq 0 ]; then
    ok "rev136: ...and that form leaves stdout empty too"
else
    bad "rev136: ...and that form leaves stdout empty too" "$(rv_bytes) bytes: $(cat "$WORK/rv.out")"
fi

# show-config, same input. The reviewed head answered rc=0 with a plausible
# config_readable built from the assignments that happened to precede the bad
# line.
if ! rv_run show-config broken --json; then
    ok "rev136: show-config refuses the same record instead of describing it"
else
    bad "rev136: show-config refuses the same record instead of describing it" "$(cat "$WORK/rv.out")"
fi
if [ "$(rv_bytes)" -eq 0 ]; then
    ok "rev136: ...and prints no object at all"
else
    bad "rev136: ...and prints no object at all" "$(cat "$WORK/rv.out")"
fi

# THE ORDERING DISCRIMINATOR, taken straight from the review: moving a valid
# field above or below the malformed line changed the answer, which is the
# parser's PARTIAL state leaking into the contract. Both orderings must now
# refuse identically -- if one of them still answers, the reader is still
# reporting whatever the parser managed to assign before it gave up.
printf "CLIENT_NAME=broken\nCRON_CONFIG=%s/x.conf\nSTATE='unterminated\n" "$RV" > "$RV/clients/broken.conf"
rv_run show-config broken --json; rv_rc_a=$?; rv_b_a=$(rv_bytes)
printf "CLIENT_NAME=broken\nSTATE='unterminated\nCRON_CONFIG=%s/x.conf\n" "$RV" > "$RV/clients/broken.conf"
rv_run show-config broken --json; rv_rc_b=$?; rv_b_b=$(rv_bytes)
if [ "$rv_rc_a" -ne 0 ] && [ "$rv_rc_b" -ne 0 ] && [ "$rv_b_a" -eq 0 ] && [ "$rv_b_b" -eq 0 ]; then
    ok "rev136: the answer no longer depends on WHERE the malformed line sits in the record"
else
    bad "rev136: the answer no longer depends on WHERE the malformed line sits in the record" \
        "before: rc=$rv_rc_a bytes=$rv_b_a   after: rc=$rv_rc_b bytes=$rv_b_b"
fi

# ...and the good relationship is still readable while a broken one sits beside
# it. A named read must not be collateral damage of a neighbour's bad file.
if rv_run show-config good --json && [ "$(rv_bytes)" -gt 0 ]; then
    ok "rev136 control: a NAMED read of a valid relationship still works with a broken record present"
else
    bad "rev136 control: a NAMED read of a valid relationship still works with a broken record present" \
        "rc=$? $(cat "$WORK/rv.out" "$WORK/rv.err")"
fi


fi   # --- koniec sekcji rev136 ---
if want exportrel; then
# ============================================================================
# export-relation: THE ANSWERS, NOT THE STATE (2026-09-07). Self-contained;
# always eligible, also under `--section exportrel`.
#
# The assertion this whole verb rests on is the FIRST one below: every flag the
# mapping names must be a flag cmd_add_client actually parses. The document's
# only promise is "these arguments rebuild this relationship", and a mapping
# that drifted from the parser would make that promise fiction while every other
# assertion here still passed. Same discipline as the FIELD_OK scrape, one layer
# out: the list is not transcribed into the test either -- it is read out of the
# program.
# ============================================================================
. "$REPO/test/harness.sh"

EX="$WORK/exportrel"; rm -rf "$EX"; mkdir -p "$EX/clients"

# ---------------------------------------------------------------------------
# THE DERIVATION CONTROL.
# ---------------------------------------------------------------------------
ex_parser=$(sed -n '/^cmd_add_client() {/,/^}/p' "$ZFSBACKUP" \
            | grep -oE '^\s+--[a-z-]+[=|)]' | sed 's/^ *--//; s/[=|)]$//' | sort -u)
ex_missing=""
for ex_pair in $EXPORT_RELATION_MAP; do
    ex_flag="${ex_pair#*:}"
    printf '%s\n' "$ex_parser" | grep -qxF "$ex_flag" || ex_missing="$ex_missing $ex_flag"
done
for ex_flag in passive exclude-child exclude-family requested datasets; do
    printf '%s\n' "$ex_parser" | grep -qxF "$ex_flag" || ex_missing="$ex_missing $ex_flag"
done
if [ -z "$ex_missing" ]; then
    ok "exportrel: every flag the mapping names is one cmd_add_client actually parses"
else
    bad "exportrel: every flag the mapping names is one cmd_add_client actually parses" \
        "not in the parser:$ex_missing" "parser has: $(printf '%s' "$ex_parser" | tr '\n' ' ')"
fi
# ...and the control itself saw something. A scrape that matched nothing would
# make the loop above vacuous -- the failure mode this tree keeps meeting.
if [ "$(printf '%s\n' "$ex_parser" | grep -c .)" -ge 8 ]; then
    ok "exportrel: the parser scrape found the create flags (population control)"
else
    bad "exportrel: the parser scrape found the create flags (population control)" \
        "found: $(printf '%s' "$ex_parser" | tr '\n' ' ')"
fi

# ---------------------------------------------------------------------------
cat > "$EX/cron.conf" <<'EXEOF'
[defaults]
	host_label = pve2
	repo_dir   = /root/scripts

[template:profile__d7h24__hourly]
	send_schedule  = 1 * * * *
	prefix         = automated_hourly_
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	retain         = -H24

[dataset:hdd/backups/ksiegowosc/rpool/data/vm-101]
	# managed-by: zfs-backup.sh client=ksiegowosc
	src          = root@10.0.0.11:rpool/data/vm-101
	use_template = profile__d7h24__hourly
	pair_label   = ksiegowosc
	bandwidth    = 20M

[dataset:hdd/backups/obcy/rpool/data/vm-999]
	src          = root@10.0.0.99:rpool/data/vm-999
	use_template = profile__d7h24__hourly
	pair_label   = obcy
EXEOF
# EXCLUDE_CHILD_1 and _3, with 2 MISSING on purpose: the program stops at the
# first gap everywhere else, and an export that reached past one would promise
# an exclusion no run would honour.
{
  echo "CLIENT_NAME=ksiegowosc"
  echo "STATE=active"
  echo "PEER_HOST=10.0.0.11"
  echo "ACTIVE_ENDPOINT=10.0.0.11:22"
  echo "INSTALLED_ENDPOINT=10.0.0.11:22"
  echo "ENDPOINT_VPN_HOST=10.99.0.11"
  echo "CLIENT_TARGET=hdd/backups/ksiegowosc"
  echo "REQUESTED_DATASETS=rpool/data/vm-101"
  echo "MANAGED_DATASETS=hdd/backups/ksiegowosc/rpool/data/vm-101"
  echo "MANAGED_PRUNE_SCOPE=hdd/backups/ksiegowosc"
  echo "PROFILE=d7h24"
  echo "PROFILE_DIGEST_RECORDED=deadbeef"
  echo "SOURCE_PROFILE=d7h24-lite"
  echo "LOCAL_USER=zfsbackup"
  echo "BANDWIDTH=20M"
  echo "RECURSION=flat"
  echo "EXCLUDE_CHILD_1=-swap"
  echo "EXCLUDE_CHILD_3=-never-reached"
  echo "CREATED_AT=2026-09-01T10:00:00Z"
  echo "ACTIVATED_AT=2026-09-01T11:00:00Z"
  echo "CRON_CONFIG=$EX/cron.conf"
} > "$EX/clients/ksiegowosc.conf"

ex_run() {   # <args...> -> stdout $WORK/ex.out, stderr $WORK/ex.err, returns rc
    ( export CLIENTS_DIR="$EX/clients" SERVER_CONF="$EX/no-server-conf"
      bash "$ZFSBACKUP" "$@" ) >"$WORK/ex.out" 2>"$WORK/ex.err"
}

ex_run export-relation ksiegowosc --json; ex_rc=$?
ex_out="$(cat "$WORK/ex.out")"
if [ "$ex_rc" -eq 0 ] && [ -n "$ex_out" ]; then
    ok "exportrel: a valid relationship exports with rc 0"
else
    bad "exportrel: a valid relationship exports with rc 0" "rc=$ex_rc" "$(cat "$WORK/ex.err")"
fi

# ---------------------------------------------------------------------------
# DERIVED, HISTORICAL AND HOST-LOCAL FACTS MUST NOT BE IN THE DECLARATIONS.
# This is the property that makes the file safe to carry: everything in it is
# still true after it moves. Asserted per field, by name, because a single
# "looks right" check would not notice one of them creeping back.
# ---------------------------------------------------------------------------
ex_decl="${ex_out#*\"declarations\":\{}"; ex_decl="${ex_decl%%\}*}"
ex_leaked=""
for ex_f in $EXPORT_RELATION_DROPPED; do
    case "$ex_decl" in *"\"$ex_f\""*) ex_leaked="$ex_leaked $ex_f" ;; esac
done
if [ -z "$ex_leaked" ]; then
    ok "exportrel: no derived, historical or host-local field reaches the declarations"
else
    bad "exportrel: no derived, historical or host-local field reaches the declarations" \
        "leaked:$ex_leaked" "$ex_decl"
fi
# ...and the declarations are not empty, so the check above is not vacuous.
case "$ex_decl" in
    *'"PEER_HOST":"10.0.0.11"'*'"PROFILE":"d7h24"'*)
        ok "exportrel: the declarations carry the answers a person gave" ;;
    *) bad "exportrel: the declarations carry the answers a person gave" "$ex_decl" ;;
esac

# THE REPLAY ARGV, exactly.
ex_argv="${ex_out#*\"argv\":\[}"; ex_argv="${ex_argv%%\]*}"
# `--datasets=`, NOT `--requested=`: this record has no RUX_MODE, so the list
# IS the request and add-client refuses --requested without --mode. The first
# export wrote --requested for every record; the lab's import found it.
ex_want='"--host=10.0.0.11","--target=hdd/backups/ksiegowosc","--datasets=rpool/data/vm-101","--landing=10.0.0.11","--recursive=flat","--profile=d7h24","--source-profile=d7h24-lite","--local-user=zfsbackup","--bandwidth=20M","--family-born=2026-09-01T10:00:00Z","--exclude-child=-swap"'
if [ "$ex_argv" = "$ex_want" ]; then
    ok "exportrel: the replay argv is exactly the flags the declarations map to"
else
    bad "exportrel: the replay argv is exactly the flags the declarations map to" "want: $ex_want" "got:  $ex_argv"
fi
# FAMILY_BORN_AT (variant campaign, pve10 2026-10-22): an imported relationship
# carries its FIRST birth, and the next export passes that on, not its own new
# CREATED_AT -- otherwise a second export/import round makes the mirror passive again.
sed 's/^CLIENT_NAME=.*/CLIENT_NAME=ksiegborn/; $a FAMILY_BORN_AT=2026-08-01T09:00:00Z' "$EX/clients/ksiegowosc.conf" > "$EX/clients/ksiegborn.conf"
ex_run export-relation ksiegborn --json; ex_brc=$?
ex_bout="$(cat "$WORK/ex.out")"
case "$ex_brc:$ex_bout" in
    0:*'"--family-born=2026-08-01T09:00:00Z"'*) case "$ex_bout" in *'--family-born=2026-09-01'*) bad "exportrel: FAMILY_BORN_AT wins over CREATED_AT" "$ex_bout" ;; *) ok "exportrel: a recorded FAMILY_BORN_AT is exported, not the record's own CREATED_AT" ;; esac ;;
    *) bad "exportrel: FAMILY_BORN_AT wins over CREATED_AT" "rc=$ex_brc" "$ex_bout" ;;
esac
# WITH A MODE the same list replays as --requested= (it narrows the DRAFT the
# source writes), and --mode= rides along; without one (above) it is --datasets=.
# One field, two flags, chosen by the record -- the pair is the discriminator.
sed 's/^CLIENT_NAME=ksiegowosc$/CLIENT_NAME=ksiegowosc/; $a RUX_MODE=backup' "$EX/clients/ksiegowosc.conf" > "$EX/clients/ksiegmode.conf"
sed -i 's/^CLIENT_NAME=.*/CLIENT_NAME=ksiegmode/' "$EX/clients/ksiegmode.conf"
ex_run export-relation ksiegmode --json; ex_mrc=$?
ex_margv="$(cat "$WORK/ex.out")"; ex_margv="${ex_margv#*\"argv\":\[}"; ex_margv="${ex_margv%%\]*}"
case "$ex_mrc:$ex_margv" in
    0:*'"--requested=rpool/data/vm-101"'*'"--mode=backup"'*) ok "exportrel: with RUX_MODE the list replays as --requested= and --mode= rides along" ;;
    *) bad "exportrel: with RUX_MODE the list replays as --requested= and --mode= rides along" "rc=$ex_mrc" "$ex_margv" ;;
esac
case "$ex_margv" in
    *'--datasets='*) bad "exportrel: ...and NOT as --datasets= (add-client refuses both at once)" "$ex_margv" ;;
    *) ok "exportrel: ...and NOT as --datasets= (add-client refuses both at once)" ;;
esac
rm -f "$EX/clients/ksiegmode.conf"
# THE CONTROL THAT WOULD HAVE CAUGHT IT: the replay argv through add-client's
# REAL parser, up to its first refusal. Anything about the flags is refused at
# the command line before any host is touched; the first non-flag refusal this
# record can reach is the endpoint (no pairing, no host) -- so "got past the
# flag checks" is exactly "the refusal names the endpoint, not a flag".
ex_probe="$( ( export CLIENTS_DIR="$EX/probe-clients" SERVER_CONF="$EX/no-server-conf"; mkdir -p "$EX/probe-clients"
    bash -c 'source "$1"; shift; cmd_add_client "$@"' ex probe-import $(printf '%s' "$ex_argv" | tr -d '"' | tr ',' '\n' | tr '\n' ' ') ) 2>&1 )"
case "$ex_probe" in
    *"--requested= only means something"*|*"unknown option"*|*"alternative ways"*) bad "exportrel: the replay argv passes add-client's REAL flag checks" "$ex_probe" ;;
    *) ok "exportrel: the replay argv passes add-client's REAL flag checks (refusal, if any, is past the flags)" ;;
esac
rm -rf "$EX/probe-clients"

# THE LIFECYCLE AFTER add-client IS seed THEN activate. ["activate"] alone was
# the first version; activate refuses an unseeded record, so an import that
# obeyed the file died one step in (pve10, 2026-09-09).
case "$ex_out" in
    *'"then":["seed","activate"]'*) ok "exportrel: replay.then is the documented lifecycle, seed then activate" ;;
    *) bad "exportrel: replay.then is the documented lifecycle, seed then activate" "$ex_out" ;;
esac

# THE GAP RULE, called out on its own: EXCLUDE_CHILD_3 exists in the record and
# must NOT be exported, because numbering stops at the first gap everywhere else
# in this program and an export that reached past one would promise an exclusion
# no run would honour.
case "$ex_argv" in
    *never-reached*) bad "exportrel: numbered exclusions stop at the first gap, as everywhere else" "$ex_argv" ;;
    *)               ok "exportrel: numbered exclusions stop at the first gap, as everywhere else" ;;
esac

# WHAT CANNOT BE REPLAYED IS NAMED, not dropped.
case "$ex_out" in
    *'"field":"ENDPOINT_VPN_HOST"'*'"field":"ACTIVE_ENDPOINT"'*)
        ok "exportrel: declarations with no create flag are listed under not_replayable" ;;
    *) bad "exportrel: declarations with no create flag are listed under not_replayable" "$ex_out" ;;
esac

# THE INSTALLED SECTIONS are this relationship's, and only this one's.
case "$ex_out" in
    *'"name":"hdd/backups/ksiegowosc/rpool/data/vm-101"'*)
        ok "exportrel: the installed sections of this relationship ride along verbatim" ;;
    *) bad "exportrel: the installed sections of this relationship ride along verbatim" "$ex_out" ;;
esac
case "$ex_out" in
    *obcy*) bad "exportrel: a stranger's section is not exported" "$ex_out" ;;
    *)      ok "exportrel: a stranger's section is not exported" ;;
esac

# ---------------------------------------------------------------------------
# THE REV-136 GATE, APPLIED HERE FROM THE START. E41's rule says a defect found
# once is a question about the whole tree -- so this reader asks record_load's
# status too, and the control ships with the verb rather than after a review.
# ---------------------------------------------------------------------------
printf "CLIENT_NAME=broken\nSTATE='unterminated\n" > "$EX/clients/broken.conf"
if ! ex_run export-relation broken --json && [ "$(wc -c < "$WORK/ex.out" | tr -d ' ')" -eq 0 ]; then
    ok "exportrel: a refused record produces no document at all, and a non-zero status"
else
    bad "exportrel: a refused record produces no document at all, and a non-zero status" \
        "$(cat "$WORK/ex.out")"
fi
rm -f "$EX/clients/broken.conf"

# A relationship with almost nothing declared must not emit empty flags: an
# `--profile=` with no value is a different request from not passing it.
printf 'CLIENT_NAME=chudy\nSTATE=created\nPEER_HOST=10.0.0.12\n' > "$EX/clients/chudy.conf"
ex_run export-relation chudy --json
case "$(cat "$WORK/ex.out")" in
    *'"argv":["--host=10.0.0.12"]'*)
        ok "exportrel: an absent declaration produces no flag at all, never an empty one" ;;
    *) bad "exportrel: an absent declaration produces no flag at all, never an empty one" "$(cat "$WORK/ex.out")" ;;
esac
# ...and with no config in reach, installed says so rather than inventing.
case "$(cat "$WORK/ex.out")" in
    *'"installed":{"config":"","config_readable":false,"sections":[]}'*)
        ok "exportrel: no reachable config is reported as such, not as an empty relationship" ;;
    *) bad "exportrel: no reachable config is reported as such, not as an empty relationship" "$(cat "$WORK/ex.out")" ;;
esac

# U62 (owner 2026-10-21): a relation moved to another address (the "Adres hosta" window
# / set-endpoint changed ACTIVE_ENDPOINT, PEER_HOST stays the pairing address) exports
# the address it USES. Measured on pve10: 'ab' on the VPN exported its LAN address and
# the import died in ssh-keyscan.
printf 'CLIENT_NAME=przen\nSTATE=active\nPEER_HOST=192.168.28.98\nACTIVE_ENDPOINT=10.98.0.2:22\nENDPOINT_KNOWN=192.168.28.98:22\n' > "$EX/clients/przen.conf"
ex_run export-relation przen --json
case "$(cat "$WORK/ex.out")" in
    *'"argv":["--host=10.98.0.2"]'*) ok "exportrel U62: a relation moved to the VPN exports --host = the address in use (10.98.0.2), not the pairing one" ;;
    *) bad "exportrel U62: moved relation exports the active address" "$(cat "$WORK/ex.out")" ;;
esac
printf 'CLIENT_NAME=przenp\nSTATE=active\nPEER_HOST=192.168.28.98\nACTIVE_ENDPOINT=10.98.0.2:2222\n' > "$EX/clients/przenp.conf"
ex_run export-relation przenp --json
case "$(cat "$WORK/ex.out")" in
    *'"argv":["--host=10.98.0.2:2222"]'*) ok "exportrel U62: a non-22 active port rides with the host (--host=10.98.0.2:2222)" ;;
    *) bad "exportrel U62: active port" "$(cat "$WORK/ex.out")" ;;
esac
rm -f "$EX/clients/przen.conf" "$EX/clients/przenp.conf"
# ...with a target: the copies' directory travels too -- the old pairing label for a record
# from before LANDING_LABEL, the recorded one otherwise.
printf 'CLIENT_NAME=przt\nSTATE=active\nPEER_HOST=192.168.28.98\nACTIVE_ENDPOINT=10.98.0.2:22\nCLIENT_TARGET=hdd/backups\n' > "$EX/clients/przt.conf"
ex_run export-relation przt --json
case "$(cat "$WORK/ex.out")" in
    *'"argv":["--host=10.98.0.2","--target=hdd/backups","--landing=192.168.28.98"]'*) ok "exportrel landing: a record from before LANDING_LABEL exports its pairing label as --landing (where its copies are)" ;;
    *) bad "exportrel landing: old record" "$(cat "$WORK/ex.out")" ;;
esac
printf 'CLIENT_NAME=przl\nSTATE=active\nPEER_HOST=10.98.0.2\nACTIVE_ENDPOINT=10.98.0.2:22\nCLIENT_TARGET=hdd/backups\nLANDING_LABEL=stary-katalog\n' > "$EX/clients/przl.conf"
ex_run export-relation przl --json
case "$(cat "$WORK/ex.out")" in
    *'"--landing=stary-katalog"'*) ok "exportrel landing: the recorded LANDING_LABEL is exported as is" ;;
    *) bad "exportrel landing: recorded label" "$(cat "$WORK/ex.out")" ;;
esac
rm -f "$EX/clients/przt.conf" "$EX/clients/przl.conf"

# THE TEXT FORM carries the same command, ready to paste.
ex_run export-relation ksiegowosc
if grep -q 'add-client ksiegowosc' "$WORK/ex.out" \
   && grep -q -- '--source-profile=d7h24-lite' "$WORK/ex.out" \
   && grep -q 'activate ksiegowosc' "$WORK/ex.out" \
   && grep -q 'NOT restored from' "$WORK/ex.out"; then
    ok "exportrel: the text form prints the ready command and names what it cannot replay"
else
    bad "exportrel: the text form prints the ready command and names what it cannot replay" "$(cat "$WORK/ex.out")"
fi

# REFUSALS.
# --- import-relation: THE FILE'S replay, REPRODUCED VERBATIM (2026-09-09) ------
# Owner: "zrob import zapisanej relacji z pliku, skoro mamy eksport." The
# discriminator is argv EQUALITY against a stub that records what add-client
# was handed: a byte off in one flag is a different relationship.
IM="$WORK/importrel"; rm -rf "$IM"; mkdir -p "$IM/clients"
ex_run export-relation ksiegowosc --json; cp "$WORK/ex.out" "$IM/ksiegowosc.json"
# a flag value carrying every character a naive splitter would trip on
sed -i 's/"argv":\["--host=10.0.0.11"/"argv":["--host=10.0.0.11","--exclude-child=(a|b)[0-9]\\\\,x\\"y"/' "$IM/ksiegowosc.json"
im_run() {   # <args...> with add-client/activate STUBBED to record argv -> rc; stdout/err in $WORK/im.*
    ( export CLIENTS_DIR="$IM/clients" SERVER_CONF="$IM/no-server-conf" IM_LOG="$IM/calls.log"
      : > "$IM_LOG"; : > "$IM_LOG.ssh"
      bash -c '
        # $1, not $0: sourced under $0 == its own path the program would take the
        # BASH_SOURCE guard for a direct run and dispatch our argv as a command.
        source "$1"; shift
        cmd_add_client() { printf "add-client|%s" "$1"; shift; for a in "$@"; do printf "|%s" "$a"; done; printf "\n"; } >> "$IM_LOG"
        cmd_activate()   { printf "activate|%s" "$1"; shift; for a in "$@"; do printf "|%s" "$a"; done; printf "\n"; } >> "$IM_LOG"
        cmd_seed()       { printf "seed|%s" "$1"; shift; for a in "$@"; do printf "|%s" "$a"; done; printf "\n"; } >> "$IM_LOG"
        # U24: no root channel to the source unless IM_ROOT says so (the stub never
        # connects). IM_ROOT=fresh: channel up, no account of this collector there.
        # REV-20261021-166: the stub checks ALL THREE arguments -- a hostname (never HOST:PORT),
        # a numeric port, a known command -- and, with IM_ROOT_AT="HOST PORT", that root is
        # reachable only there. Every call is logged to $IM_LOG.ssh.
        rux_root_ssh() { printf "root-ssh|%s|%s|%s\n" "$1" "$2" "$3" >> "$IM_LOG.ssh"
                         [ -n "${IM_ROOT:-}" ] || return 255
                         case "$1" in ""|*:*) return 255 ;; esac
                         case "$2" in ""|*[!0-9]*) return 255 ;; esac
                         [ -z "${IM_ROOT_AT:-}" ] || [ "$1 $2" = "$IM_ROOT_AT" ] || return 255
                         case "$3" in true) return 0 ;; "id "*zfsbackup-*) [ "$IM_ROOT" = joined ] ;; *) return 255 ;; esac; }
        rux_entry()      { printf "rux"; for a in "$@"; do printf "|%s" "$a"; done; printf "\n"; } >> "$IM_LOG"
        # The [relation:] restore writes a config -- here only WHEN it is called, to its own log.
        import_restore_relblock() { [ -n "${3:-}" ] && return 0; printf "restore|%s\n" "$1" >> "$IM_LOG.r"; }
        # IM_ZFS: datasets that "exist" here, one per line (landing lookup); unset = none.
        zfs() { local last="${*: -1}"
                case " $* " in
                    *" -d 1 "*) awk -v t="$last" '\''$0==t || (index($0, t "/")==1 && index(substr($0, length(t)+2), "/")==0)'\'' "${IM_ZFS:-/dev/null}" ;;
                    *) grep -qxF -- "$last" "${IM_ZFS:-/dev/null}" ;;
                esac; }
        cmd_import_relation "$@"' im "$ZFSBACKUP" "$@" ) >"$WORK/im.out" 2>"$WORK/im.err"
}
# NO PROFILE FILE ON THIS COLLECTOR (owner 2026-10-22: the template is a helper for
# creating, nothing after). The relationship is built from its own exported block: a
# hidden helper profile with the block's tiers, and add-client is handed THAT; without
# a block in the file the import refuses and says what to copy. Measured before on
# pve10: import of cb with d7h24.conf absent died in add-client.
IM_TAB=$(printf '\t')
ihp_fn=$(sed -n '/^json_value_of() {/,/^}/p; /^json_unquote() {/,/^}/p; /^import_helper_profile() {/,/^}/p' "$ZFSBACKUP")
ihp=$(bash -c "$ihp_fn
import_helper_profile '{\"tiers\":\"hourly, daily\",\"hourly.target_send_schedule\":\"1 * * * *\",\"hourly.target_prefix\":\"automated_hourly_\",\"hourly.pattern\":\"automated_hourly\",\"hourly.prune_schedule\":\"21 * * * *\",\"hourly.retain\":\"-H24\",\"hourly.target_monitor\":\"90m 150m\",\"daily.target_send_schedule\":\"11 1 * * *\",\"daily.target_prefix\":\"automated_daily_\",\"daily.target_retain\":\"-D30\",\"daily.source_retain\":\"-D5\",\"daily.quiesce\":\"auto,degrade\"}' cb" 2>&1)
if printf '%s\n' "$ihp" | grep -qxF "${IM_TAB}hidden      = yes" \
   && printf '%s\n' "$ihp" | grep -qxF "${IM_TAB}use_template = hourly,daily" \
   && printf '%s\n' "$ihp" | sed -n '/^\[template:hourly\]/,/^\[/p' | grep -qxF "${IM_TAB}monitor_crit   = 150m" \
   && printf '%s\n' "$ihp" | sed -n '/^\[template:daily\]/,/^\[/p' | grep -qxF "${IM_TAB}retain         = -D30" \
   && printf '%s\n' "$ihp" | sed -n '/^\[template:daily\]/,/^\[/p' | grep -qxF "${IM_TAB}quiesce        = auto,degrade"; then
    ok "importrel: import_helper_profile builds a hidden profile from the exported block -- tiers, target retention, quiesce, monitor"
else
    bad "importrel: import_helper_profile" "$ihp"
fi
mkdir -p "$IM/noprof"
sed 's/"replay":/"relation":{"tiers":"hourly","hourly.target_send_schedule":"1 * * * *","hourly.target_prefix":"automated_hourly_","hourly.retain":"-H24"},"replay":/' "$IM/ksiegowosc.json" > "$IM/withblock.json"
PROFILE_ROOT="$IM/noprof" PROFILE_USER_ROOT="$IM/noprof" im_run "$IM/withblock.json" --yes; im_rc=$?
im_np_calls="$(cat "$IM/calls.log")"; im_np_out="$(cat "$WORK/im.out")"
PROFILE_ROOT="$IM/noprof" PROFILE_USER_ROOT="$IM/noprof" im_run "$IM/ksiegowosc.json" --yes; im_rc2=$?
if [ "$im_rc" -eq 0 ] && printf '%s' "$im_np_calls" | grep -q '|--profile=import-ksiegowosc' \
   && ! printf '%s' "$im_np_calls" | grep -q '|--profile=d7h24' \
   && printf '%s' "$im_np_out" | grep -q "template 'd7h24' is not on this host" \
   && [ "$im_rc2" -ne 0 ] && grep -q 'carries no relation block' "$WORK/im.err"; then
    ok "importrel: no profile file here -> add-client gets the helper built from the file's block; no block in the file -> a clear refusal"
else
    bad "importrel: import without the profile file" "rc=$im_rc rc2=$im_rc2" "$im_np_calls" "$(tail -3 "$WORK/im.err")"
fi
im_run "$IM/ksiegowosc.json"; im_rc=$?
if [ "$im_rc" -eq 0 ] && grep -q 'zfs-backup.sh add-client ksiegowosc' "$WORK/im.out" \
        && grep -q 'zfs-backup.sh seed ksiegowosc --yes' "$WORK/im.out" && grep -q 'zfs-backup.sh activate ksiegowosc --yes' "$WORK/im.out" \
        && grep -q 'Nothing was changed' "$WORK/im.out" && [ ! -s "$IM/calls.log" ]; then
    ok "importrel: without --yes the two commands are shown, and NOTHING is called"
else
    bad "importrel: without --yes the two commands are shown, and NOTHING is called" "rc=$im_rc" "$(cat "$WORK/im.out" "$WORK/im.err" "$IM/calls.log")"
fi
# ENDPOINT_VPN_HOST is still a manual step; ACTIVE_ENDPOINT is not any more -- it is
# what --host connects through (U62).
if grep -q 'ENDPOINT_VPN_HOST *= 10.99.0.11' "$WORK/im.out" && ! grep -q 'ACTIVE_ENDPOINT *=' "$WORK/im.out"; then
    ok "importrel: the export's not_replayable fields come back as the manual step, not silently (ACTIVE_ENDPOINT excepted: it is replayed)"
else
    bad "importrel: not_replayable fields shown" "$(cat "$WORK/im.out")"
fi
# U62: a file written BEFORE the fix -- argv carries the pairing address, the address in
# use only under not_replayable. The import connects where the relation worked.
sed -e 's/"argv":\["--host=10.0.0.11"/"argv":["--host=192.168.28.98"/' \
    -e 's/"field":"ACTIVE_ENDPOINT","value":"10.0.0.11:22"/"field":"ACTIVE_ENDPOINT","value":"10.98.0.2:22"/' \
    "$IM/ksiegowosc.json" > "$IM/stary.json"
im_run "$IM/stary.json" --yes; im_rc=$?
if [ "$im_rc" -eq 0 ] && grep -q '^add-client|ksiegowosc|--host=10.98.0.2|' "$IM/calls.log" \
        && ! grep -q '192.168.28.98' "$IM/calls.log" && grep -q 'connecting through 10.98.0.2' "$WORK/im.out"; then
    ok "importrel U62: an older export (argv = pairing address) connects through the ACTIVE_ENDPOINT it carries, and says so"
else
    bad "importrel U62: older export uses the active address" "rc=$im_rc" "$(cat "$IM/calls.log")" "$(grep -i 'address\|host' "$WORK/im.out" | head -5)"
fi
# LANDING (owner 2026-10-21): an older file has no --landing; the import takes the label of
# the pairing address from its declarations -- the directory the copies are in.
sed -e 's/,"--landing=10.0.0.11"//' "$IM/ksiegowosc.json" > "$IM/bezland.json"
im_run "$IM/bezland.json" --yes; im_rc=$?
if [ "$im_rc" -eq 0 ] && grep -q '^add-client|ksiegowosc|.*|--landing=10.0.0.11' "$IM/calls.log" && grep -q "the relation's directory from the file" "$WORK/im.out"; then
    ok "importrel landing: a file without --landing lands under the pairing address's label from its declarations"
else
    bad "importrel landing: old file" "rc=$im_rc" "$(cat "$IM/calls.log")" "$(grep -i katalog "$WORK/im.out")"
fi
# The expected directory is missing, ONE directory under the target holds all the datasets:
# taken, and said. TWO: refused, both listed, nothing called.
printf '%s\n' hdd/backups/ksiegowosc hdd/backups/ksiegowosc/przeniesione hdd/backups/ksiegowosc/przeniesione/rpool/data/vm-101 > "$IM/zfs1"
IM_ZFS="$IM/zfs1" im_run "$IM/ksiegowosc.json" --yes; im_rc=$?
if [ "$im_rc" -eq 0 ] && grep -q '^add-client|.*|--landing=przeniesione' "$IM/calls.log" && grep -q "holds all the relation's datasets" "$WORK/im.out"; then
    ok "importrel landing: expected directory missing, one directory holds all the datasets -> the copies go there, said"
else
    bad "importrel landing: one candidate" "rc=$im_rc" "$(cat "$IM/calls.log")" "$(tail -3 "$WORK/im.out")"
fi
printf '%s\n' hdd/backups/ksiegowosc hdd/backups/ksiegowosc/a hdd/backups/ksiegowosc/a/rpool/data/vm-101 hdd/backups/ksiegowosc/b hdd/backups/ksiegowosc/b/rpool/data/vm-101 > "$IM/zfs2"
IM_ZFS="$IM/zfs2" im_run "$IM/ksiegowosc.json" --yes; im_rc=$?
if [ "$im_rc" -ne 0 ] && [ ! -s "$IM/calls.log" ] && grep -q 'SEVERAL directories' "$WORK/im.err"; then
    ok "importrel landing: two directories hold the datasets -> refused, both named, nothing called"
else
    bad "importrel landing: two candidates" "rc=$im_rc" "$(cat "$IM/calls.log")" "$(tail -2 "$WORK/im.err")"
fi
sed -e 's/"field":"ACTIVE_ENDPOINT","value":"10.0.0.11:22"/"field":"ACTIVE_ENDPOINT","value":"10.98.0.2:22;rm -rf"/' \
    "$IM/ksiegowosc.json" > "$IM/zly.json"
im_run "$IM/zly.json" --yes; im_rc=$?
if [ "$im_rc" -ne 0 ] && [ ! -s "$IM/calls.log" ]; then
    ok "importrel U62: an ACTIVE_ENDPOINT that is not a host:port is refused, nothing called"
else
    bad "importrel U62: bad ACTIVE_ENDPOINT refused" "rc=$im_rc" "$(cat "$IM/calls.log")"
fi
# Kampania 3 (2026-10-23, punkt 5): plan importu wypisywal argumenty bez cudzyslowow --
# skopiowana linia z regexem (a|b) i cudzyslowem nie dawala tego samego polecenia. Teraz %q.
im_run "$IM/ksiegowosc.json"; im_rc=$?
im_q="$(printf '%q' '--exclude-child=(a|b)[0-9]\,x"y')"
if grep -qF -- "$im_q" "$WORK/im.out" && ! grep -qF -- '      --exclude-child=(a|b)' "$WORK/im.out"; then
    ok "importrel: the plan prints each argument shell-quoted (%q), so a copied line is the same command"
else
    bad "importrel: plan argv quoted" "want: $im_q" "$(grep -- 'exclude-child' "$WORK/im.out" "$WORK/im.err" 2>/dev/null | head -3)"
fi
# ...and no plan or export reconstruction loop is left on %s (local-backup import, export
# text for both verbs): each "      <arg>" continuation line is printed with %q.
im_left="$(grep -c "      %s' \"\$x\"" "$ZFSBACKUP")"
if [ "$im_left" = 0 ] && [ "$(grep -c "      %q' \"\$x\"" "$ZFSBACKUP")" -ge 6 ]; then
    ok "importrel/exportrel: every printed reconstruction line (import plans, export text) quotes its argument with %q"
else
    bad "importrel/exportrel: reconstruction loops on %q" "left on %s: $im_left"
fi
im_run "$IM/ksiegowosc.json" --yes; im_rc=$?
im_want='add-client|ksiegowosc|--host=10.0.0.11|--exclude-child=(a|b)[0-9]\,x"y'
if [ "$im_rc" -eq 0 ] && grep -qF -- "$im_want" "$IM/calls.log" \
        && [ "$(sed -n 2p "$IM/calls.log")" = 'seed|ksiegowosc|--yes' ] \
        && [ "$(sed -n 3p "$IM/calls.log")" = 'activate|ksiegowosc|--yes' ] \
        && [ "$(grep -c . "$IM/calls.log")" -eq 3 ]; then
    ok "importrel: --yes hands add-client the file's argv VERBATIM (regex, backslash, quote, comma survive), then seed --yes, then activate --yes -- the lifecycle, in order"
else
    bad "importrel: --yes replays argv verbatim" "rc=$im_rc" "want: $im_want" "$(cat "$IM/calls.log" "$WORK/im.err")"
fi
# the rest of the argv (target, requested, profile...) must be there too, in order
if awk -F'|' 'NR==1 { for (i=1;i<=NF;i++) if ($i ~ /^--target=/) t=i; for (i=1;i<=NF;i++) if ($i ~ /^--profile=d7h24$/) p=i; exit !(t && p && t < p) }' "$IM/calls.log"; then
    ok "importrel: ...with the remaining create flags present and in the export's order"
else
    bad "importrel: remaining flags in order" "$(cat "$IM/calls.log")"
fi
# U24 (owner, pve10 2026-10-19: export -> delete -> import failed): delete-relation now
# also leaves the source, so the replayed add-client stopped at "carry the package".
# With root to the source and no account of this collector there, the import goes the
# one-command way: --source=HOST:<the file's datasets>, --install --yes --grant-remotely.
# --bandwidth is not a one-command flag, so that export keeps the ordinary replay.
sed 's/,"--bandwidth=20M"//' "$IM/ksiegowosc.json" > "$IM/nobw.json"
IM_ROOT=fresh im_run "$IM/nobw.json" --yes; im_rc1=$?; im_c1="$(cat "$IM/calls.log")"
IM_ROOT=joined im_run "$IM/nobw.json" --yes; im_c2="$(cat "$IM/calls.log")"
IM_ROOT=fresh im_run "$IM/ksiegowosc.json" --yes; im_c3="$(cat "$IM/calls.log")"
if [ "$im_rc1" -eq 0 ] && printf '%s' "$im_c1" | grep -q '^rux|--source=10.0.0.11:rpool/data/vm-101|--name=ksiegowosc|' \
   && printf '%s' "$im_c1" | grep -q '|--install|--yes|--grant-remotely$' && ! printf '%s' "$im_c1" | grep -q 'add-client\||--host=\||--datasets=' \
   && printf '%s' "$im_c2" | grep -q '^add-client|ksiegowosc|' && ! printf '%s' "$im_c2" | grep -q '^rux' \
   && printf '%s' "$im_c3" | grep -q '^add-client|ksiegowosc|' && ! printf '%s' "$im_c3" | grep -q '^rux'; then
    ok "importrel: source without this collector's account + root channel -> one command (join, the file's datasets granted, seed, activate); account still there, or a flag the one-command form lacks -> the ordinary replay (U24)"
else
    bad "importrel: rejoin path" "rc=$im_rc1" "fresh: $im_c1" "joined: $im_c2" "bandwidth: $im_c3" "$(cat "$WORK/im.err")"
fi
# U38 pair-snapshots: a reader with a plain contract -- usage, and an unknown relation
# refused in words, nothing listed (the remote half is proved live on pve10).
_ps1=$(bash "$ZFSBACKUP" pair-snapshots 2>&1); _r1=$?
_ps2=$( CLIENTS_DIR="$IM/clients" bash "$ZFSBACKUP" pair-snapshots nieistnieje hdd/x --json 2>&1); _r2=$?
if [ "$_r1" -ne 0 ] && printf '%s' "$_ps1" | grep -q 'usage: pair-snapshots NAME SOURCE_DATASET' \
   && [ "$_r2" -ne 0 ] && printf '%s' "$_ps2" | grep -q "no relationship 'nieistnieje'"; then
    ok "pair-snapshots: usage and an unknown relationship are refused in words (U38)"
else
    bad "pair-snapshots refusals (U38)" "rc=$_r1 $_ps1" "rc=$_r2 $_ps2"
fi
# U45 (owner 2026-10-20: "niech wywola join"): the ordinary replay (source still has
# this collector's account) joins the source itself when this host has root there --
# add-client gets --join-remotely; without root (the first run above) it does not.
im_j0="$(grep '^add-client|' "$IM/calls.log" 2>/dev/null)"
if printf '%s' "$im_c2" | grep -q '^add-client|ksiegowosc|.*|--join-remotely$' \
   && printf '%s' "$im_c3" | grep -q '^add-client|ksiegowosc|.*|--join-remotely$'; then
    ok "importrel: ordinary replay with root on the source -> add-client --join-remotely (U45)"
else
    bad "importrel: ordinary replay joins the source (U45)" "joined: $im_c2" "bandwidth: $im_c3"
fi
im_run "$IM/ksiegowosc.json" --yes
if grep -q '^add-client|ksiegowosc|' "$IM/calls.log" && ! grep -q -- '--join-remotely' "$IM/calls.log"; then
    ok "importrel: no root on the source -> no --join-remotely (manual --join stays the way)"
else
    bad "importrel: no root -> no --join-remotely" "$(cat "$IM/calls.log")"
fi
# REV-20261021-166: since U62 the replayed --host may be HOST:PORT. The root probe must get
# the host and the port apart (canonical parse_endpoint_arg); the replayed --host stays as in
# the file. Root reachable ONLY at (source.example, 2222) -> exactly one --join-remotely.
sed -e 's/"argv":\["--host=10.0.0.11"/"argv":["--host=source.example:2222"/' \
    -e 's/"value":"10.0.0.11:22"/"value":"source.example:2222"/' "$IM/ksiegowosc.json" > "$IM/port.json"
IM_ROOT=joined IM_ROOT_AT="source.example 2222" im_run "$IM/port.json" --yes; im_rc=$?
im_pj="$(grep '^add-client|' "$IM/calls.log")"
if [ "$im_rc" -eq 0 ] && printf '%s' "$im_pj" | grep -q '^add-client|ksiegowosc|--host=source.example:2222|' \
   && [ "$(printf '%s' "$im_pj" | grep -o -- '--join-remotely' | wc -l)" -eq 1 ] \
   && grep -qx 'root-ssh|source.example|2222|true' "$IM/calls.log.ssh" && ! grep -q '^root-ssh|[^|]*:' "$IM/calls.log.ssh"; then
    ok "importrel REV-166: --host=HOST:PORT -> root probe on (HOST, PORT), --host replayed as in the file, one --join-remotely"
else
    bad "importrel REV-166: non-default port" "rc=$im_rc" "$im_pj" "$(cat "$IM/calls.log.ssh")"
fi
# ...and the port matters: root only on port 22 of the same host is NOT the file's endpoint.
IM_ROOT=joined IM_ROOT_AT="source.example 22" im_run "$IM/port.json" --yes; im_rc=$?
if [ "$im_rc" -eq 0 ] && grep -q '^add-client|ksiegowosc|--host=source.example:2222|' "$IM/calls.log" && ! grep -q -- '--join-remotely' "$IM/calls.log"; then
    ok "importrel REV-166: root on another port of that host -> no --join-remotely (the manual join stays the way)"
else
    bad "importrel REV-166: wrong port must not join" "rc=$im_rc" "$(cat "$IM/calls.log")" "$(cat "$IM/calls.log.ssh")"
fi
# Default port, the oracle now strict: (10.0.0.11, 22).
IM_ROOT=joined IM_ROOT_AT="10.0.0.11 22" im_run "$IM/ksiegowosc.json" --yes; im_rc=$?
if [ "$im_rc" -eq 0 ] && grep -q '^add-client|ksiegowosc|--host=10.0.0.11|.*|--join-remotely$' "$IM/calls.log" \
   && grep -qx 'root-ssh|10.0.0.11|22|true' "$IM/calls.log.ssh"; then
    ok "importrel REV-166: default port -- probe on (10.0.0.11, 22), --join-remotely (positive control under the strict stub)"
else
    bad "importrel REV-166: default port positive control" "rc=$im_rc" "$(cat "$IM/calls.log")" "$(cat "$IM/calls.log.ssh")"
fi
# An OLDER export (argv = pairing address) whose ACTIVE_ENDPOINT is HOST:PORT: U62 replays the
# active endpoint, and the probe takes its host and port the same way.
sed -e 's/"argv":\["--host=10.0.0.11"/"argv":["--host=192.168.28.98"/' \
    -e 's/"field":"ACTIVE_ENDPOINT","value":"10.0.0.11:22"/"field":"ACTIVE_ENDPOINT","value":"10.98.0.2:2222"/' \
    "$IM/ksiegowosc.json" > "$IM/staryport.json"
IM_ROOT=joined IM_ROOT_AT="10.98.0.2 2222" im_run "$IM/staryport.json" --yes; im_rc=$?
if [ "$im_rc" -eq 0 ] && grep -q '^add-client|ksiegowosc|--host=10.98.0.2:2222|.*|--join-remotely$' "$IM/calls.log" \
   && grep -qx 'root-ssh|10.98.0.2|2222|true' "$IM/calls.log.ssh"; then
    ok "importrel REV-166: older export with ACTIVE_ENDPOINT=HOST:PORT -- same endpoint/port contract, --join-remotely"
else
    bad "importrel REV-166: older export, non-default port" "rc=$im_rc" "$(cat "$IM/calls.log")" "$(cat "$IM/calls.log.ssh")"
fi
# The one-command path (source no longer knows this collector) on a non-default port:
# --source takes the HOST only, the port goes as --port=.
sed -e 's/"--host=10.0.0.11"/"--host=source.example:2222"/' -e 's/"value":"10.0.0.11:22"/"value":"source.example:2222"/' \
    "$IM/nobw.json" > "$IM/nobwport.json"
IM_ROOT=fresh IM_ROOT_AT="source.example 2222" im_run "$IM/nobwport.json" --yes; im_rc=$?
im_rp="$(grep '^rux|' "$IM/calls.log")"
if [ "$im_rc" -eq 0 ] && printf '%s' "$im_rp" | grep -q '^rux|--source=source.example:[^|:]*|' \
   && printf '%s' "$im_rp" | grep -q '|--port=2222|' && ! grep -q '^add-client|' "$IM/calls.log"; then
    ok "importrel REV-166: one-command path on a non-default port -- --source=HOST:DATASETS and --port=2222"
else
    bad "importrel REV-166: one-command path, non-default port" "rc=$im_rc" "$(cat "$IM/calls.log")" "$(cat "$IM/calls.log.ssh")"
fi
# Campaign 2026-10-19 (pve10): export -> delete -> import came back with the template's
# numbers. The file's [relation:] block is restored AFTER the relationship is created,
# on every create path; the preview says so. Without a block in the file -- no call.
sed 's/"relation":null/"relation":{"tiers":"daily","daily.source_retain":"-D5","history":"newest"}/' "$IM/nobw.json" > "$IM/relblk.json"
rm -f "$IM/calls.log.r"; IM_ROOT=fresh im_run "$IM/relblk.json"; im_p="$(cat "$WORK/im.out")"; im_r0="$(cat "$IM/calls.log.r" 2>/dev/null)"
IM_ROOT=fresh im_run "$IM/relblk.json" --yes; im_rc=$?; im_r1="$(cat "$IM/calls.log.r" 2>/dev/null)"; rm -f "$IM/calls.log.r"
im_run "$IM/relblk.json" --yes; im_r2="$(cat "$IM/calls.log.r" 2>/dev/null)"; im_c2="$(cat "$IM/calls.log")"; rm -f "$IM/calls.log.r"
IM_ROOT=fresh im_run "$IM/nobw.json" --yes; im_r3="$(cat "$IM/calls.log.r" 2>/dev/null)"; rm -f "$IM/calls.log.r"
if grep -q '"relation":{' "$IM/relblk.json" && [ "$im_rc" -eq 0 ] && printf '%s' "$im_p" | grep -q "Then: the relation's own settings from the file" && [ -z "$im_r0" ] \
   && [ "$im_r1" = 'restore|ksiegowosc' ] && [ "$im_r2" = 'restore|ksiegowosc' ] && printf '%s' "$im_c2" | grep -q '^activate|' \
   && [ "$im_r3" = 'restore|ksiegowosc' ]; then
    ok "importrel: the file's [relation:] block is restored after the create (one-command and ordinary path); the preview says so and calls nothing"
else
    bad "importrel: [relation:] block restored after create" "rc=$im_rc" "preview restore: $im_r0" "rux: $im_r1" "ordinary: $im_r2" "$(grep -c '"relation":{' "$IM/relblk.json")" "$(cat "$WORK/im.err")"
fi
# F-2 (campaign 2026-10-21): on the one-command path the [relation:] note was printed in
# the MIDDLE of the sentence "zakres (dokladnie ... lista datasetow z pliku)". A file with a
# relation block and no --bandwidth takes that path; the sentence must stay whole.
sed 's/,"--bandwidth=20M"//' "$IM/relblk.json" > "$IM/relblk1.json"
IM_ROOT=fresh im_run "$IM/relblk1.json"; im_f2="$(cat "$WORK/im.out")"
if printf '%s' "$im_f2" | grep -q 'THE SOURCE NO LONGER KNOWS THIS COLLECTOR' && printf '%s' "$im_f2" | grep -q "Then: the relation's own settings" \
   && [ "$(printf '%s\n' "$im_f2" | grep -A1 'scope (exactly the$' | tail -1)" = "  dataset list from the file), seed, activation." ]; then
    ok "importrel F-2: the [relation:] note follows the one-command sentence, not in the middle of it"
else
    bad "importrel F-2: interleaved note" "$(printf '%s\n' "$im_f2" | grep -B1 -A3 'scope (exactly the')"
fi
rm -f "$IM/relblk1.json"
# a name that exists here refuses BEFORE anything is called. This bare record
# (CLIENT_NAME + STATE only) exports without dying (rc 0, empty argv, since
# record_load only checks field names, not completeness) -- so the verdict
# reached is DIFFERS (verdict 2), not "could not be exported".
mkdir -p "$IM/clients"; printf 'CLIENT_NAME=ksiegowosc\nSTATE=active\n' > "$IM/clients/ksiegowosc.conf"
im_run "$IM/ksiegowosc.json" --yes; im_rc=$?
if [ "$im_rc" -ne 0 ] && grep -q "DIFFERS" "$WORK/im.err" && [ ! -s "$IM/calls.log" ]; then
    ok "importrel: an existing, different relationship refuses before add-client is called"
else
    bad "importrel: existing, different relationship refuses" "rc=$im_rc" "$(cat "$WORK/im.err" "$IM/calls.log")"
fi

# --- IDENTICAL: the same relationship imported back onto its own host is a
# no-op (verdict 1: here_argv == file_argv), owner 2026-09-23. A FRESH export
# of the same record, without the doctoring sed above -- $IM/clients gets the
# record ex_run exported ksiegowosc.json FROM in the first place.
cp "$EX/clients/ksiegowosc.conf" "$IM/clients/ksiegowosc.conf"
ex_run export-relation ksiegowosc --json; cp "$WORK/ex.out" "$IM/same.json"
im_run "$IM/same.json" --yes; im_rc=$?
if [ "$im_rc" -eq 0 ] && grep -q "Nothing to do" "$WORK/im.out" && [ ! -s "$IM/calls.log" ]; then
    ok "importrel: the same relationship imported back onto its own host is a no-op success -- 'already here, identical', nothing called (owner, pve10 2026-09-23)"
else
    bad "importrel: same relationship imported back is a no-op" "rc=$im_rc" "$(cat "$WORK/im.out" "$WORK/im.err" "$IM/calls.log")"
fi
rm -f "$IM/clients/ksiegowosc.conf"

# --- SAME PEER: a second mode-based relationship to a peer already covered by
# a RUX_MODE record refuses BEFORE add-client (verdict 3), pve10 2026-09-23.
# --mode=sync inserted right after --host=10.0.0.11 in the file's argv (the
# JSON text there is literally '"--host=10.0.0.11",' -- checked above at the
# sed that built $IM/ksiegowosc.json).
sed 's/"--host=10.0.0.11",/"--host=10.0.0.11","--mode=sync",/' "$IM/ksiegowosc.json" > "$IM/samepeer.json"
printf 'CLIENT_NAME=inna\nPEER_HOST=10.0.0.11\nRUX_MODE=sync\nSTATE=active\n' > "$IM/clients/inna.conf"
im_run "$IM/samepeer.json" --name=nowa --yes; im_rc=$?
if [ "$im_rc" -ne 0 ] && grep -q "already has relationship 'inna'" "$WORK/im.err" \
        && [ ! -s "$IM/calls.log" ] && [ ! -f "$IM/clients/nowa.conf" ]; then
    ok "importrel: a second mode-based relationship to the same peer is refused BEFORE add-client -- one scope per collector (pve10 2026-09-23)"
else
    bad "importrel: second mode-based relationship to same peer refused" "rc=$im_rc" "$(cat "$WORK/im.err" "$IM/calls.log")"
fi
# REV-20261022-167: verdict 3 compares the file's durable PEER_HOST (declarations), not the
# replayed transport endpoint. The same peer through HOST:PORT, and through another address
# with a port (U62: argv carries ACTIVE_ENDPOINT, declarations keep PEER_HOST), are refused
# before anything is called; a different peer is not.
im_nocalls() { ! grep -qE '^(add-client|seed|activate|rux)\|' "$IM/calls.log"; }
# The file's ACTIVE_ENDPOINT carries the same endpoint (as a current export does), so U62's
# replacement of an older file's --host does not change it back to 10.0.0.11.
sed -e 's/"--host=10.0.0.11",/"--host=10.0.0.11:2222","--mode=sync",/' \
    -e 's/"field":"ACTIVE_ENDPOINT","value":"10.0.0.11:22"/"field":"ACTIVE_ENDPOINT","value":"10.0.0.11:2222"/' "$IM/ksiegowosc.json" > "$IM/samepeer-port.json"
sed -e 's/"--host=10.0.0.11",/"--host=10.98.0.2:2222","--mode=sync",/' \
    -e 's/"field":"ACTIVE_ENDPOINT","value":"10.0.0.11:22"/"field":"ACTIVE_ENDPOINT","value":"10.98.0.2:2222"/' "$IM/ksiegowosc.json" > "$IM/samepeer-u62.json"
grep -q '"--host=10.0.0.11:2222"' "$IM/samepeer-port.json" && grep -q '"value":"10.98.0.2:2222"' "$IM/samepeer-u62.json" \
    || echo "fixture: REV-167 endpoints not substituted" >&2
IM_ROOT=joined im_run "$IM/samepeer-port.json" --name=nowaport --yes; im_rc1=$?; im_e1="$(cat "$WORK/im.err")"; im_nocalls; im_n1=$?
IM_ROOT=joined im_run "$IM/samepeer-u62.json" --name=nowau62 --yes; im_rc2=$?; im_e2="$(cat "$WORK/im.err")"; im_nocalls; im_n2=$?
if [ "$im_rc1" -ne 0 ] && printf '%s' "$im_e1" | grep -q "already has relationship 'inna' with 10.0.0.11 " && [ "$im_n1" -eq 0 ] \
   && [ "$im_rc2" -ne 0 ] && printf '%s' "$im_e2" | grep -q "already has relationship 'inna' with 10.0.0.11" && [ "$im_n2" -eq 0 ] \
   && [ ! -f "$IM/clients/nowaport.conf" ] && [ ! -f "$IM/clients/nowau62.conf" ]; then
    ok "importrel REV-167: the same peer through HOST:PORT and through another address:port is refused before any call (identity = the file's PEER_HOST)"
else
    bad "importrel REV-167: same peer through HOST:PORT" "rc=$im_rc1 $im_e1" "rc=$im_rc2 $im_e2" "$(cat "$IM/calls.log")"
fi
# A genuinely different peer whose record merely shares the transport address text is not a
# duplicate: inna is now paired as 10.0.0.99, the file's peer is 10.0.0.11.
printf 'CLIENT_NAME=inna\nPEER_HOST=10.0.0.99\nRUX_MODE=sync\nSTATE=active\n' > "$IM/clients/inna.conf"
im_run "$IM/samepeer-port.json" --name=nowaport --yes; im_rc=$?
if ! grep -q "already has relationship" "$WORK/im.err" && grep -q '^add-client|nowaport|--host=10.0.0.11:2222|' "$IM/calls.log"; then
    ok "importrel REV-167: a different peer (record 10.0.0.99, file 10.0.0.11) reaches add-client with --host=10.0.0.11:2222 unchanged"
else
    bad "importrel REV-167: different peer must not be refused" "rc=$im_rc" "$(cat "$WORK/im.err")" "$(cat "$IM/calls.log")"
fi
rm -f "$IM/clients/nowaport.conf"
# Fail closed: a mode-based file whose declarations have no PEER_HOST cannot be checked.
sed 's/"PEER_HOST":"10.0.0.11",//' "$IM/samepeer-port.json" > "$IM/nopeer.json"
grep -q '"declarations":{[^}]*"PEER_HOST"' "$IM/nopeer.json" && echo "fixture: PEER_HOST still in declarations" >&2
im_run "$IM/nopeer.json" --name=bezpeer --yes; im_rc=$?
if [ "$im_rc" -ne 0 ] && grep -q 'no valid PEER_HOST in its declarations' "$WORK/im.err" && [ ! -s "$IM/calls.log" ] && [ ! -f "$IM/clients/bezpeer.conf" ]; then
    ok "importrel REV-167: a mode-based file without PEER_HOST in its declarations is refused before anything (fail closed)"
else
    bad "importrel REV-167: no PEER_HOST -> refuse" "rc=$im_rc" "$(cat "$WORK/im.err")" "$(cat "$IM/calls.log")"
fi
rm -f "$IM/samepeer-port.json" "$IM/samepeer-u62.json" "$IM/nopeer.json"
rm -f "$IM/clients/inna.conf" "$IM/samepeer.json"

# --- 2026-09-23, pve10: a refused seed's cleanup depends on whether the peer was
# already paired BEFORE this import (import_relation_undo_record) -- a stub
# cmd_seed that dies, like the real one, so die_confine_to_subshell is what
# stops the process, not a `return 1`.
im_run_refused() {   # <args...> -> rc; stdout/err in $WORK/im.*
    ( export CLIENTS_DIR="$IM/clients" SERVER_CONF="$IM/no-server-conf" IM_LOG="$IM/calls.log"
      export PEER_STATE_DIR="$IM/peerstate" IM_KEYS="$IM/keys"
      : > "$IM_LOG"
      bash -c '
        source "$1"; shift
        PEER_KEY_DIR="$IM_KEYS"   # AFTER source: lib-pairing.sh sets it unconditionally, an export is overwritten
        cmd_add_client() {
            local nm="$1"
            { printf "add-client|%s" "$nm"; shift; for a in "$@"; do printf "|%s" "$a"; done; printf "\n"; } >> "$IM_LOG"
            printf "CLIENT_NAME=%s\nPEER_HOST=10.0.0.11\nSTATE=pending_enroll\n" "$nm" > "$CLIENTS_DIR/$nm.conf"
        }
        cmd_seed() {
            local nm="$1"
            { printf "seed|%s" "$nm"; shift; for a in "$@"; do printf "|%s" "$a"; done; printf "\n"; } >> "$IM_LOG"
            die "refusing to add $nm: it would take coverage another relationship already owns."
        }
        cmd_activate()   { printf "activate|%s" "$1"; shift; for a in "$@"; do printf "|%s" "$a"; done; printf "\n"; } >> "$IM_LOG"
        cmd_import_relation "$@"' im "$ZFSBACKUP" "$@" ) >"$WORK/im.out" 2>"$WORK/im.err"
}
mkdir -p "$IM/peerstate" "$IM/keys"
im_alias_two_lines() {
    printf 'zfs-client-sibling ssh-ed25519 AAAAsibling\nzfs-client-kopia ssh-ed25519 AAAAkopia\n' > "$IM/keys/10.0.0.11_alias_known_hosts"
}
# 2a. peer already paired -- the record and ONLY its alias line are removed.
rm -f "$IM/clients/kopia.conf"
printf 'PEER_SAVED_ACCOUNT=zfsbackup\n' > "$IM/peerstate/10.0.0.11.conf"
im_alias_two_lines
im_run_refused "$IM/ksiegowosc.json" --name=kopia --yes; im_rc=$?
if [ "$im_rc" -ne 0 ] && [ ! -f "$IM/clients/kopia.conf" ] \
        && [ "$(grep -c . "$IM/keys/10.0.0.11_alias_known_hosts")" -eq 1 ] \
        && grep -q '^zfs-client-sibling ' "$IM/keys/10.0.0.11_alias_known_hosts" \
        && grep -q "were removed" "$WORK/im.err" \
        && ! grep -q '^activate|' "$IM/calls.log"; then
    ok "importrel: seed refused on an already-paired peer -> the import's record and ONLY its alias line are removed, sibling line kept, activate never called (pve10 2026-09-23)"
else
    bad "importrel: seed refused on an already-paired peer" "rc=$im_rc" \
        "$(cat "$WORK/im.out" "$WORK/im.err" "$IM/calls.log" "$IM/keys/10.0.0.11_alias_known_hosts" 2>/dev/null)"
fi
# 2b. new peer (no pre-existing manifest) -- the record stays, resumable.
rm -f "$IM/peerstate/10.0.0.11.conf" "$IM/clients/kopia.conf"
im_alias_two_lines
im_run_refused "$IM/ksiegowosc.json" --name=kopia --yes; im_rc=$?
if [ "$im_rc" -ne 0 ] && [ -f "$IM/clients/kopia.conf" ] \
        && [ "$(grep -c . "$IM/keys/10.0.0.11_alias_known_hosts")" -eq 2 ] \
        && grep -q "resumable" "$WORK/im.err"; then
    ok "importrel: seed failing on a NEW peer keeps the record -- the join-then-seed lifecycle stays resumable"
else
    bad "importrel: seed failing on a NEW peer keeps the record" "rc=$im_rc" \
        "$(cat "$WORK/im.out" "$WORK/im.err" "$IM/calls.log" "$IM/keys/10.0.0.11_alias_known_hosts" 2>/dev/null)"
fi
rm -f "$IM/clients/kopia.conf"; rm -rf "$IM/peerstate" "$IM/keys"

im_run "$IM/ksiegowosc.json" --name=ksiegowosc2 --yes; im_rc=$?
if [ "$im_rc" -eq 0 ] && grep -q '^add-client|ksiegowosc2|' "$IM/calls.log"; then
    ok "importrel: --name=NEW imports the same file under another name"
else
    bad "importrel: --name=NEW" "rc=$im_rc" "$(cat "$WORK/im.err" "$IM/calls.log")"
fi
rm -f "$IM/clients/ksiegowosc.conf"
# NEGATIVE CONTROLS: the text export, a doctored positional, a foreign verb
ex_run export-relation ksiegowosc; cp "$WORK/ex.out" "$IM/text.txt"
im_run "$IM/text.txt" --yes; im_rc=$?
if [ "$im_rc" -ne 0 ] && grep -q "not a relation export" "$WORK/im.err" && [ ! -s "$IM/calls.log" ]; then
    ok "importrel: the TEXT export is refused by schema, nothing called"
else
    bad "importrel: text export refused" "rc=$im_rc" "$(cat "$WORK/im.err" "$IM/calls.log")"
fi
sed 's/"argv":\["--host=10.0.0.11"/"argv":["--host=10.0.0.11","evil-second-name"/' "$IM/ksiegowosc.json" > "$IM/doctored.json"
im_run "$IM/doctored.json" --yes; im_rc=$?
if [ "$im_rc" -ne 0 ] && grep -q "is not a flag" "$WORK/im.err" && [ ! -s "$IM/calls.log" ]; then
    ok "importrel: a positional smuggled into argv is refused by shape, nothing called"
else
    bad "importrel: smuggled positional refused" "rc=$im_rc" "$(cat "$WORK/im.err" "$IM/calls.log")"
fi
sed 's/"verb":"add-client"/"verb":"remove-client"/' "$IM/ksiegowosc.json" > "$IM/verb.json"
im_run "$IM/verb.json" --yes; im_rc=$?
if [ "$im_rc" -ne 0 ] && grep -q "not one this build reproduces" "$WORK/im.err" && [ ! -s "$IM/calls.log" ]; then
    ok "importrel: a replay verb other than add-client is refused, nothing called"
else
    bad "importrel: foreign verb refused" "rc=$im_rc" "$(cat "$WORK/im.err" "$IM/calls.log")"
fi
# --- REV-20260909-142: PASSIVE IS A SWITCH ONLY FOR "1" -----------------------
# The reviewer's fixture: an ordinary record (add-client writes PASSIVE=0)
# exported as --passive, and import replayed it -- a copy that adopts instead
# of stamping. The boolean the program reads is exactly "1"; the export must
# read the same one. Judged END TO END through the import stubs, both ways.
im_rec() {   # <name> <PASSIVE line or ''> -> a record in $IM/clients
    { sed '/^CLIENT_NAME=/d; /^PASSIVE=/d' "$EX/clients/ksiegowosc.conf"; echo "CLIENT_NAME=$1"; [ -n "$2" ] && echo "$2"; } > "$EX/clients/$1.conf"
}
im_rec zwykla "PASSIVE=0"
ex_run export-relation zwykla --json; cp "$WORK/ex.out" "$IM/zwykla.json"
im_run "$IM/zwykla.json" --name=zwykla2 --yes
if ! grep -q -- '--passive' "$IM/zwykla.json" && ! grep -q -- '"PASSIVE"' "$IM/zwykla.json" \
        && grep -q '^add-client|zwykla2|' "$IM/calls.log" && ! grep -q -- '--passive' "$IM/calls.log"; then
    ok "importrel/142: an ORDINARY record (PASSIVE=0) exports without --passive and imports without it -- the copy keeps stamping its own family"
else
    bad "importrel/142: PASSIVE=0 must not become --passive" "$(grep -o '"argv":\[[^]]*\]' "$IM/zwykla.json")" "$(cat "$IM/calls.log")"
fi
for v in "PASSIVE=" "PASSIVE=no"; do
    im_rec zwykla "$v"
    ex_run export-relation zwykla --json
    if ! grep -q -- '--passive' "$WORK/ex.out"; then
        ok "importrel/142: ...and '$v' is not a switch either"
    else
        bad "importrel/142: '$v' exported as --passive" "$(grep -o '"argv":\[[^]]*\]' "$WORK/ex.out")"
    fi
done
# POSITIVE CONTROL: a genuinely passive record carries exactly ONE --passive, both ways.
im_rec pasywna "PASSIVE=1"
ex_run export-relation pasywna --json; cp "$WORK/ex.out" "$IM/pasywna.json"
im_run "$IM/pasywna.json" --name=pasywna2 --yes
if [ "$(grep -o -- '"--passive"' "$IM/pasywna.json" | wc -l | tr -d ' ')" -eq 1 ] && grep -q '"PASSIVE":"1"' "$IM/pasywna.json" \
        && [ "$(grep '^add-client|pasywna2|' "$IM/calls.log" | grep -o -- '|--passive' | wc -l | tr -d ' ')" -eq 1 ]; then
    ok "importrel/142: a PASSIVE=1 record exports and imports with exactly one --passive (control -- the switch still exists)"
else
    bad "importrel/142: passive control" "$(grep -o '"argv":\[[^]]*\]' "$IM/pasywna.json")" "$(cat "$IM/calls.log")"
fi
# OWN_SNAPSHOTS=1 (--own-snapshots, 2026-10-24) rides the same way: exactly one
# --own-snapshots in the argv, the declaration in the JSON, replayed on import;
# an ordinary record (the ZWYKLA one above has no such field) exports without it.
im_rec wlasne "OWN_SNAPSHOTS=1"
ex_run export-relation wlasne --json; cp "$WORK/ex.out" "$IM/wlasne.json"
im_run "$IM/wlasne.json" --name=wlasne2 --yes
im_rec zwykla "PASSIVE=0"
ex_run export-relation zwykla --json; cp "$WORK/ex.out" "$IM/zwykla.json"
if [ "$(grep -o -- '"--own-snapshots"' "$IM/wlasne.json" | wc -l | tr -d ' ')" -eq 1 ] && grep -q '"OWN_SNAPSHOTS":"1"' "$IM/wlasne.json" \
        && [ "$(grep '^add-client|wlasne2|' "$IM/calls.log" | grep -o -- '|--own-snapshots' | wc -l | tr -d ' ')" -eq 1 ] \
        && ! grep -q -- '--own-snapshots' "$IM/zwykla.json" && ! grep -q 'OWN_SNAPSHOTS' "$IM/zwykla.json"; then
    ok "importrel/own: an OWN_SNAPSHOTS=1 record exports with exactly one --own-snapshots + the declaration and imports with it; an ordinary record carries neither"
else
    bad "importrel/own: OWN_SNAPSHOTS export/import" "$(grep -o '"argv":\[[^]]*\]' "$IM/wlasne.json")" "$(cat "$IM/calls.log")" "$(grep -o '"argv":\[[^]]*\]' "$IM/zwykla.json")"
fi
# RAW (pve10, 2026-10-29): set-transfer --raw writes only `raw = yes` in the relation's
# [dataset:] sections, not RAW_SEND in the record. The export must still replay --raw, or the
# import seeds non-raw and the encrypted target refuses it (pve9: "Refusing non-raw send").
{ sed '/^CLIENT_NAME=/d; /^CRON_CONFIG=/d; /^PASSIVE=/d' "$EX/clients/ksiegowosc.conf"; echo "CLIENT_NAME=szyfr"; echo "CRON_CONFIG=$EX/cron-raw.conf"; } > "$EX/clients/szyfr.conf"
cat > "$EX/cron-raw.conf" <<'EXRAW'
[dataset:hdd/backups/szyfr/rpool/enc]
	# managed-by: zfs-backup.sh client=szyfr
	src          = root@10.0.0.11:rpool/enc
	pair_label   = szyfr
	raw          = yes

[dataset:hdd/backups/obcy/rpool/enc]
	src          = root@10.0.0.99:rpool/enc
	pair_label   = obcy
	raw          = yes
EXRAW
ex_run export-relation szyfr --json; cp "$WORK/ex.out" "$IM/szyfr.json"
im_run "$IM/szyfr.json" --name=szyfr2 --yes
ex_run export-relation ksiegowosc --json; cp "$WORK/ex.out" "$IM/ksieg-raw.json"
if [ "$(grep -o -- '"--raw"' "$IM/szyfr.json" | wc -l | tr -d ' ')" -eq 1 ] && grep -q '"RAW_SEND":"1"' "$IM/szyfr.json" \
        && [ "$(grep '^add-client|szyfr2|' "$IM/calls.log" | grep -o -- '|--raw' | wc -l | tr -d ' ')" -eq 1 ] \
        && ! grep -q -- '"--raw"' "$IM/ksieg-raw.json"; then
    ok "importrel/raw: a relation made raw by set-transfer (raw = yes in ITS [dataset:], no RAW_SEND) exports with one --raw and imports with it; one without raw carries none"
else
    bad "importrel/raw: raw export/import" "$(grep -o '"argv":\[[^]]*\]' "$IM/szyfr.json")" "$(cat "$IM/calls.log")" "$(grep -o '"argv":\[[^]]*\]' "$IM/ksieg-raw.json")" "$(cat "$WORK/ex.err")"
fi
# ...and a file written BEFORE that fix (argv without --raw, sections documented raw = yes)
# is replayed with --raw too -- the pve9 file on pve10 was one.
sed -e 's/,"--raw"//' -e 's/"--raw",//' -e 's/,"RAW_SEND":"1"//' -e 's/"RAW_SEND":"1",//' "$IM/szyfr.json" > "$IM/szyfr-old.json"
im_run "$IM/szyfr-old.json" --name=szyfr3 --yes
if ! grep -q -- '"--raw"' "$IM/szyfr-old.json" && grep -q '"raw":"yes"' "$IM/szyfr-old.json" \
        && [ "$(grep '^add-client|szyfr3|' "$IM/calls.log" | grep -o -- '|--raw' | wc -l | tr -d ' ')" -eq 1 ] \
        && grep -q 'replaying with --raw' "$WORK/im.out"; then
    ok "importrel/raw: an old file (argv without --raw, installed sections raw = yes) is imported with --raw, and says so"
else
    bad "importrel/raw: old file without --raw" "$(grep -o '"argv":\[[^]]*\]' "$IM/szyfr-old.json")" "$(cat "$IM/calls.log")" "$(tail -5 "$WORK/im.out" 2>/dev/null)"
fi
rm -f "$EX/clients/zwykla.conf" "$EX/clients/pasywna.conf" "$EX/clients/wlasne.conf" "$EX/clients/szyfr.conf" "$EX/cron-raw.conf"

# usage says so
if bash "$ZFSBACKUP" 2>&1 | grep -q 'import-relation FILE'; then
    ok "importrel: the verb is in the usage text"
else
    bad "importrel: usage" ""
fi

# --- THE SCOPE (2026-09-23): a mode-based relationship's export carries the
# COMMITTED scope (active stanzas only, read the way seed reads it), not the
# source's default draft -- pve11 2026-09-23: without this an import onto a
# new collector got 15 datasets offered for a relationship of 9.
mkdir -p "$IM/scope/clients"
{
    echo "CLIENT_NAME=scoped"
    echo "PEER_HOST=10.0.0.11"
    echo "STATE=active"
    echo "PROFILE=passive-flat"
    echo "RUX_MODE=sync"
} > "$IM/scope/clients/scoped.conf"
{
    echo "CLIENT_NAME=unscoped"
    echo "PEER_HOST=10.0.0.11"
    echo "STATE=active"
    echo "PROFILE=passive-flat"
} > "$IM/scope/clients/unscoped.conf"
scope_run() {   # <name> -> $WORK/scope.out / $WORK/scope.err, returns rc
    ( export CLIENTS_DIR="$IM/scope/clients" SERVER_CONF="$IM/no-server-conf"
      bash -c '
        source "$1"; shift
        load_client_and_connection() { :; }
        fetch_committed_scope() { printf "%s\n" "# header comment" "[dataset:hdd/lab]" "include_parent = no" "" "include_children = yes" "exclude = hdd/lab/x" "# ====== inventory" "# hdd/lab/y  filesystem" > "$1"; }
        cmd_export_relation "$@"' x "$ZFSBACKUP" "$@" ) >"$WORK/scope.out" 2>"$WORK/scope.err"
}
scope_run scoped --json
got_scope=$(printf '%s' "$(cat "$WORK/scope.out")" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(json.dumps(d["scope"]))' 2>/dev/null)
if [ "$got_scope" = '["[dataset:hdd/lab]", "include_parent = no", "include_children = yes", "exclude = hdd/lab/x"]' ]; then
    ok "exportrel: a mode-based relationship exports its COMMITTED scope, active stanzas only (pve11 2026-09-23: without it a new collector got the source's default draft)"
else
    bad "exportrel: a mode-based relationship exports its COMMITTED scope, active stanzas only (pve11 2026-09-23: without it a new collector got the source's default draft)" \
        "got: $got_scope" "$(cat "$WORK/scope.out" "$WORK/scope.err")"
fi
scope_run unscoped --json
got_scope2=$(printf '%s' "$(cat "$WORK/scope.out")" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(d["scope"])' 2>/dev/null)
if [ "$got_scope2" = "None" ]; then
    ok "exportrel: a relationship without a mode exports scope null"
else
    bad "exportrel: a relationship without a mode exports scope null" "got: $got_scope2" "$(cat "$WORK/scope.out" "$WORK/scope.err")"
fi
rm -rf "$IM/scope"

# --- NEW COLLECTOR WITH A SCOPE (2026-09-23): a file whose replay names a
# --host/--mode pair and carries a non-null scope replays through the
# one-command form (--source=HOST:ROOTS --install --yes --grant-remotely),
# with the file's scope EXACTLY -- add-client alone would stop at "carry this
# package" and let the source offer its own default draft.
NC="$IM/newcol"; rm -rf "$NC"; mkdir -p "$NC/clients"
"$PY_OR_PYTHON" -c '
import json, sys
d = json.load(open(sys.argv[1]))
d["name"] = "nowy"
d["replay"]["name"] = "nowy"
d["replay"]["argv"] = ["--host=10.0.0.11", "--mode=sync", "--profile=d7h24"]
d["scope"] = ["[dataset:hdd/lab]", "include_parent = no", "include_children = yes", "exclude = hdd/lab/x"]
json.dump(d, open(sys.argv[2], "w"))
' "$IM/ksiegowosc.json" "$NC/nowy.json"
nc_run() {   # <args...> -> rc; stdout/err in $WORK/nc.out/.err; rux_entry's call captured
    ( export CLIENTS_DIR="$NC/clients" SERVER_CONF="$IM/no-server-conf" \
             RUX_ARGV_OUT="$NC/rux.argv" RUX_SCOPE_OUT="$NC/rux.scope"
      bash -c '
        source "$1"; shift
        rux_entry() { printf "%s\n" "$@" > "$RUX_ARGV_OUT"; printf "%s" "$RUX_EXACT_SCOPE" > "$RUX_SCOPE_OUT"; }
        cmd_import_relation "$@"' x "$ZFSBACKUP" "$@" ) >"$WORK/nc.out" 2>"$WORK/nc.err"
}
rm -f "$NC/rux.argv" "$NC/rux.scope"
nc_run "$NC/nowy.json"; nc_rc=$?
if [ "$nc_rc" -eq 0 ] && grep -q "NEW COLLECTOR" "$WORK/nc.out" && grep -q "exclude = hdd/lab/x" "$WORK/nc.out" \
        && [ ! -f "$NC/rux.argv" ]; then
    ok "importrel: new collector -- plan shows the scope and calls nothing without --yes"
else
    bad "importrel: new collector -- plan shows the scope and calls nothing without --yes" \
        "rc=$nc_rc" "$(cat "$WORK/nc.out" "$WORK/nc.err")"
fi
nc_run "$NC/nowy.json" --yes; nc_rc=$?
nc_want_argv=$(printf '%s\n' --source=10.0.0.11:hdd/lab --mode=sync --name=nowy --profile=d7h24 --install --yes --grant-remotely)
nc_want_scope=$(printf '%s\n' '[dataset:hdd/lab]' 'include_parent = no' 'include_children = yes' 'exclude = hdd/lab/x')
if [ "$nc_rc" -eq 0 ] && [ -f "$NC/rux.argv" ] && [ "$(cat "$NC/rux.argv")" = "$nc_want_argv" ] \
        && [ "$(cat "$NC/rux.scope")" = "$nc_want_scope" ]; then
    ok "importrel: new collector -- --yes replays through the one-command form with --grant-remotely and the file's scope EXACTLY (pve11 2026-09-23)"
else
    bad "importrel: new collector -- --yes replays through the one-command form with --grant-remotely and the file's scope EXACTLY (pve11 2026-09-23)" \
        "rc=$nc_rc" "argv: $(cat "$NC/rux.argv" 2>/dev/null)" "want: $nc_want_argv" \
        "scope: $(cat "$NC/rux.scope" 2>/dev/null)" "want: $nc_want_scope" "$(cat "$WORK/nc.err")"
fi

# --- an existing record that IS the same relationship (here_argv == file_argv)
# but not yet finished (STATE != active) is not "done" -- refused, naming the
# seed/activate it needs, not silently re-run.
rm -f "$NC/rux.argv" "$NC/rux.scope"
printf 'CLIENT_NAME=nowy\nPEER_HOST=10.0.0.11\nSTATE=pending_enroll\n' > "$NC/clients/nowy.conf"
nc_run_unfinished() {   # <args...> -> rc; cmd_export_relation stubbed to echo the SAME argv as the file
    ( export CLIENTS_DIR="$NC/clients" SERVER_CONF="$IM/no-server-conf" \
             RUX_ARGV_OUT="$NC/rux.argv" RUX_SCOPE_OUT="$NC/rux.scope"
      bash -c '
        source "$1"; shift
        cmd_export_relation() { printf "%s" "{\"replay\":{\"argv\":[\"--host=10.0.0.11\",\"--mode=sync\",\"--profile=d7h24\"]}}"; }
        rux_entry() { printf "%s\n" "$@" > "$RUX_ARGV_OUT"; printf "%s" "$RUX_EXACT_SCOPE" > "$RUX_SCOPE_OUT"; }
        cmd_import_relation "$@"' x "$ZFSBACKUP" "$@" ) >"$WORK/nc.out" 2>"$WORK/nc.err"
}
nc_run_unfinished "$NC/nowy.json" --yes; nc_rc=$?
if [ "$nc_rc" -ne 0 ] && grep -q "NOT finished" "$WORK/nc.err" && [ ! -f "$NC/rux.argv" ]; then
    ok "importrel: an identical but unfinished relationship is not 'done' -- refused with seed/activate named"
else
    bad "importrel: an identical but unfinished relationship is not 'done' -- refused with seed/activate named" \
        "rc=$nc_rc" "$(cat "$WORK/nc.out" "$WORK/nc.err")"
fi
rm -rf "$NC"

if ! ex_run export-relation && grep -q "requires a relationship name" "$WORK/ex.err" "$WORK/ex.out"; then
    ok "exportrel: no name is refused"
else
    bad "exportrel: no name is refused" "$(cat "$WORK/ex.out" "$WORK/ex.err")"
fi
if ! ex_run export-relation a b && grep -q "exactly one relationship name" "$WORK/ex.err" "$WORK/ex.out"; then
    ok "exportrel: two names are refused"
else
    bad "exportrel: two names are refused" "$(cat "$WORK/ex.out" "$WORK/ex.err")"
fi
if ! ex_run export-relation nosuch && grep -q "no relationship 'nosuch'" "$WORK/ex.err" "$WORK/ex.out"; then
    ok "exportrel: an unknown relationship is refused by name"
else
    bad "exportrel: an unknown relationship is refused by name" "$(cat "$WORK/ex.out" "$WORK/ex.err")"
fi

# LOCAL RELATIONSHIPS ROUND-TRIP (owner, pve9 2026-10-18): lab-migawki (snapshots,
# no copy) exported as `add-client --mode=local` with NO sources and no --host;
# the import then died in add-client. A local relationship is local-backup's.
{
  echo "CLIENT_NAME=migi"; echo "STATE=active"; echo "RUX_MODE=local"; echo "CLIENT_TARGET="
  echo "REQUESTED_DATASETS=hdd/lab/a,hdd/lab/b"; echo "PROFILE=default"; echo "RECURSION=flat"
  echo "LOCAL_USER=zfsbackup"; echo "CRON_CONFIG=$EX/cron.conf"
} > "$EX/clients/migi.conf"
{ grep -v '^CLIENT_TARGET=\|^CLIENT_NAME=' "$EX/clients/migi.conf"; echo "CLIENT_NAME=kopl"; echo "CLIENT_TARGET=hdd/kopie"; } > "$EX/clients/kopl.conf"
ex_run export-relation migi --json; cp "$WORK/ex.out" "$EX/migi.json"
ex_run export-relation kopl --json; cp "$WORK/ex.out" "$EX/kopl.json"
if grep -qF '"replay":{"verb":"local-backup","name":"migi","argv":["--name=migi","--source=hdd/lab/a,hdd/lab/b","--target=","--recursive=flat","--profile=default","--local-user=zfsbackup"],"then":[]}' "$EX/migi.json" \
   && grep -qF '"argv":["--name=kopl","--source=hdd/lab/a,hdd/lab/b","--target=hdd/kopie",' "$EX/kopl.json" \
   && ! grep -q -- '--mode=local' "$EX/migi.json" "$EX/kopl.json"; then
    ok "exportrel: a local relationship replays as local-backup with its sources and target (blank target = snapshots only)"
else
    bad "exportrel: local relationship replay" "$(grep -o '"replay":{[^}]*}' "$EX/migi.json" "$EX/kopl.json")"
fi
lb_im_run() {   # <args...> with local-backup/add-client STUBBED to record argv
    ( export CLIENTS_DIR="$EX/imclients" SERVER_CONF="$EX/no-server-conf" IM_LOG="$EX/lbcalls.log"
      mkdir -p "$CLIENTS_DIR"; : > "$IM_LOG"
      bash -c '
        source "$1"; shift
        cmd_local_backup() { printf "local-backup[%s]" "${LB_TARGET_FROM_FILE:-0}"; for a in "$@"; do printf "|%s" "$a"; done; printf "\n"; } >> "$IM_LOG"
        cmd_add_client()   { printf "add-client|%s\n" "$*"; } >> "$IM_LOG"
        cmd_import_relation "$@"' im "$ZFSBACKUP" "$@" ) >"$WORK/im.out" 2>"$WORK/im.err"
}
lb_im_run "$EX/migi.json"; lb_rc=$?
if [ "$lb_rc" -eq 0 ] && grep -q 'LOCAL RELATION' "$WORK/im.out" && grep -q 'Nothing was changed' "$WORK/im.out" && [ ! -s "$EX/lbcalls.log" ]; then
    ok "importrel: a local relationship without --yes shows the local-backup command and calls nothing"
else
    bad "importrel: local preview" "rc=$lb_rc" "$(cat "$WORK/im.out" "$WORK/im.err" "$EX/lbcalls.log")"
fi
lb_im_run "$EX/migi.json" --name=migi2 --yes; lb_rc=$?
if [ "$lb_rc" -eq 0 ] && [ "$(cat "$EX/lbcalls.log")" = 'local-backup[1]|--name=migi2|--source=hdd/lab/a,hdd/lab/b|--target=|--recursive=flat|--profile=default|--local-user=zfsbackup|--install|--yes' ] \
   && grep -q 'is EMPTY in the file' "$WORK/im.out"; then
    ok "importrel: a local relationship is reproduced by ONE local-backup call, --name=NEW applied, the file's blank target confirmed by import, no add-client/seed/activate"
else
    bad "importrel: local reproduce" "rc=$lb_rc" "$(cat "$WORK/im.out" "$WORK/im.err" "$EX/lbcalls.log")"
fi
# ...and the guard import relaxes stays whole for everyone else: a typed
# `--target=''` (or an unset "$VAR") never installs under --yes.
lb_g=$( ( export CLIENTS_DIR="$EX/imclients" SERVER_CONF="$EX/no-server-conf"
          bash "$ZFSBACKUP" local-backup --name=g --source=hdd/lab/a --target= --install --yes ) 2>&1 ); lb_grc=$?
if [ "$lb_grc" -ne 0 ] && printf '%s' "$lb_g" | grep -q "will not install under --yes"; then
    ok "localbackup: --target='' --install --yes is still refused outside import (confirmed by eye)"
else
    bad "localbackup: blank-target --yes guard" "rc=$lb_grc" "$lb_g"
fi
# --no-copy says "snapshots only" in words (the GUI wizard sends it after its own
# WYKONAJ, owner 2026-10-19): the blank target then passes the guard. With a real
# target it is a contradiction and refused.
lb_n=$( ( export CLIENTS_DIR="$EX/imclients" SERVER_CONF="$EX/no-server-conf"
          bash "$ZFSBACKUP" local-backup --name=g --source=hdd/lab/a --target= --no-copy --install --yes ) 2>&1 )
lb_c=$( ( export CLIENTS_DIR="$EX/imclients" SERVER_CONF="$EX/no-server-conf"
          bash "$ZFSBACKUP" local-backup --name=g --source=hdd/lab/a --target=tank/x --no-copy --install --yes ) 2>&1 ); lb_crc=$?
if ! printf '%s' "$lb_n" | grep -q "will not install under --yes" && [ "$lb_crc" -ne 0 ] && printf '%s' "$lb_c" | grep -q -- "--no-copy means snapshots only"; then
    ok "localbackup: --no-copy lets the blank target install under --yes (GUI); with a real target it is refused"
else
    bad "localbackup: --no-copy" "$lb_n" "rc=$lb_crc" "$lb_c"
fi


# REV-20261022-168 F1: the [relation:] restore must be the exact inverse of the export.
# Real export, then the REAL import_restore_relblock (only record-to-cron resolution and
# the final install stubbed, as in the reviewer's evidence script), on values carrying a
# double quote and a backslash. relblock_dump before == after; --check says "same" for
# the unchanged block and "differs" for a changed one; a document whose relation block
# is not a flat object of strings is refused BEFORE anything is installed.
RT="$WORK/rev168"; rm -rf "$RT"; mkdir -p "$RT/clients"
printf 'CLIENT_NAME=q\nSTATE=active\nRUX_MODE=local\nREQUESTED_DATASETS=tank/data\nCLIENT_TARGET=\nPROFILE=default\n' > "$RT/clients/q.conf"
sed -e 's/\[relation:L\]/[relation:q]/' -e 's/relation     = L/relation     = q/g' \
    -e '0,/hourly.notify_word    = snapshot/s//hourly.notify_word    = snap"shot/' \
    -e '0,/daily.notify_word     = snapshot/s//daily.notify_word     = back\\slash/' \
    "$REPO/test/fixtures/relation-local.conf" > "$RT/jobs.conf"
rt_dump() { ( export CLIENTS_DIR="$RT/clients"; bash -c 'source "$1"; relblock_dump "$2" q' x "$ZFSBACKUP" "$1" ); }
rt_restore() {   # <config to restore into> <doc file> [--check] -> rc
    ( export CLIENTS_DIR="$RT/clients" CFG="$1" DOCFILE="$2" GEN="$REPO/gen-cron.sh"
      bash -c '
        source "$1"; shift
        cron_context_resolve() { CRON_CTX_FILE="$CFG"; }
        assert_cron_config_matches_installed() { :; }
        gencron_as_target() { bash "$GEN" "$@"; }
        atomic_replace_and_install() { cp "$2" "$1"; }
        import_restore_relblock q "$(cat "$DOCFILE")" "${@:3}"' x "$ZFSBACKUP" "$@" ) >"$RT/out" 2>&1
}
( export CLIENTS_DIR="$RT/clients" SERVER_CONF="$RT/no-server"
  bash -c 'source "$1"; cmd_export_relation q --json --config="$2"' x "$ZFSBACKUP" "$RT/jobs.conf" ) > "$RT/q.json" 2>"$RT/export.err"
rt_before="$(rt_dump "$RT/jobs.conf")"
rt_restore "$RT/jobs.conf" "$RT/q.json" --check; rt_same=$?
sed 's/"hourly.notify_word":"[^"]*\(\\"[^"]*\)*"/"hourly.notify_word":"zmienione"/' "$RT/q.json" > "$RT/changed.json"
rt_restore "$RT/jobs.conf" "$RT/changed.json" --check; rt_diff=$?
cp "$RT/jobs.conf" "$RT/wiped.conf"
sed -i 's/^\(\s*hourly\.notify_word\s*=\).*/\1 snapshot/; s/^\(\s*daily\.notify_word\s*=\).*/\1 snapshot/' "$RT/wiped.conf"
rt_restore "$RT/wiped.conf" "$RT/q.json"; rt_rc=$?
rt_after="$(rt_dump "$RT/wiped.conf")"
if grep -qF '"hourly.notify_word":"snap\"shot"' "$RT/q.json" && grep -qF '"daily.notify_word":"back\\slash"' "$RT/q.json" \
   && [ "$rt_same" -eq 0 ] && [ "$rt_diff" -eq 1 ] && [ "$rt_rc" -eq 0 ] && [ "$rt_after" = "$rt_before" ] \
   && printf '%s\n' "$rt_after" | grep -qxF "hourly.notify_word	snap\"shot" && printf '%s\n' "$rt_after" | grep -qxF 'daily.notify_word	back\slash'; then
    ok "importrel (REV-168): export -> real restore keeps \" and \\ byte for byte; --check: same block = equal, changed value = differs"
else
    bad "importrel (REV-168): exact round trip" "same=$rt_same diff=$rt_diff restore=$rt_rc" "before: $rt_before" "after:  $rt_after" "$(tail -3 "$RT/out")"
fi
# U137 C2: a tier's start is this host's history. The file's monitor_since is dropped, this
# host's is kept, and --check does not call two blocks different for it.
cp "$RT/wiped.conf" "$RT/since.conf"
sed -i 's/^\(\s*hourly\.monitor\s*=.*\)$/\1\n\thourly.monitor_since = 111/' "$RT/since.conf"
sed 's/"hourly.monitor":"\([^"]*\)"/"hourly.monitor":"\1","hourly.monitor_since":"999"/' "$RT/q.json" > "$RT/since.json"
rt_restore "$RT/since.conf" "$RT/since.json" --check; rt_sc=$?
sed -i 's/^\(\s*hourly\.notify_word\s*=\).*/\1 zmienione/' "$RT/since.conf"
rt_restore "$RT/since.conf" "$RT/since.json"; rt_sr=$?
rt_sv=$(rt_dump "$RT/since.conf" | awk -F'\t' '$1=="hourly.monitor_since"{print $2}')
if grep -q '"hourly.monitor_since":"999"' "$RT/since.json" && [ "$rt_sc" -eq 0 ] && [ "$rt_sr" -eq 0 ] && [ "$rt_sv" = 111 ]; then
    ok "importrel U137 C2: the file's monitor_since is ignored -- --check calls the blocks equal, a restore keeps this host's start (111, not 999)"
else
    bad "importrel U137 C2: monitor_since" "check=$rt_sc restore=$rt_sr kept=[$rt_sv]" "$(tail -3 "$RT/out")"
fi
# malformed: an escape json_escape never writes (\n) and a non-string value -- refused,
# config untouched
cp "$RT/wiped.conf" "$RT/mal.conf"; rt_mal_before="$(cat "$RT/mal.conf")"
sed 's/"hourly.notify_word":"/"hourly.notify_word":"a\\nb/' "$RT/q.json" > "$RT/mal1.json"
sed 's/"tiers":"[^"]*"/"tiers":5/' "$RT/q.json" > "$RT/mal2.json"
sed -i 's/^\(\s*hourly\.notify_word\s*=\).*/\1 snapshot/' "$RT/mal.conf"; rt_mal_before="$(cat "$RT/mal.conf")"
rt_restore "$RT/mal.conf" "$RT/mal1.json"; rt_m1=$?; rt_m1o="$(cat "$RT/out")"
rt_restore "$RT/mal.conf" "$RT/mal2.json"; rt_m2=$?; rt_m2o="$(cat "$RT/out")"
rt_restore "$RT/mal.conf" "$RT/mal1.json" --check; rt_m3=$?; rt_m3o="$(cat "$RT/out")"
if [ "$rt_m1" -ne 0 ] && [ "$rt_m2" -ne 0 ] && [ "$rt_m3" -ne 0 ] && [ "$(cat "$RT/mal.conf")" = "$rt_mal_before" ] \
   && printf '%s' "$rt_m1o" | grep -q 'not a flat object of strings' \
   && printf '%s' "$rt_m2o" | grep -q 'not a flat object of strings' \
   && printf '%s' "$rt_m3o" | grep -q 'not a flat object of strings'; then
    ok "importrel (REV-168): a relation block with an unsupported escape or a non-string value is refused (also under --check) and nothing is installed"
else
    bad "importrel (REV-168): malformed relation block" "rc1=$rt_m1 rc2=$rt_m2 rc3=$rt_m3" "$rt_m1o" "$rt_m2o" "$rt_m3o"
fi

fi   # --- koniec sekcji exportrel ---
if want saveprof; then
# ============================================================================
# save-profile: OPEN A TEMPLATE, CHANGE IT, SAVE IT AS YOUR OWN
# (2026-09-07). Self-contained; always eligible, also under `--section saveprof`.
#
# The assertion that matters most is the plainest one -- a valid modification is
# ACCEPTED. It is here because the first run of this verb refused one: the
# working copy was a mktemp file, load_active_profile derives the profile
# identity from the FILE NAME, and the render gate rejected a perfectly good
# profile because of the temp file it was sitting in. A suite that only tested
# refusals would have called that a pass.
# ============================================================================
. "$REPO/test/harness.sh"

PF="$WORK/saveprof"; rm -rf "$PF"; mkdir -p "$PF/user" "$PF/pkg"
cp "$REPO/profiles/d7h24.conf" "$PF/pkg/d7h24.conf"
# A config that must be byte-identical afterwards: this verb touches files in
# the profile directory and NOTHING installed.
printf '[defaults]\n\thost_label = pve2\n' > "$PF/cron.conf"
cp "$PF/cron.conf" "$PF/cron.orig"

pf_run() {   # <args...> -> $WORK/pf.out / $WORK/pf.err, returns rc
    ( export PROFILE_USER_ROOT="$PF/user" PROFILE_ROOT="$PF/pkg"
      export CRON_CONFIG="$PF/cron.conf" SERVER_CONF="$PF/no-server-conf"
      bash "$ZFSBACKUP" save-profile "$@" ) >"$WORK/pf.out" 2>"$WORK/pf.err"
}
pf_files() { ls "$PF/user" 2>/dev/null | tr '\n' ' '; }

# ---------------------------------------------------------------------------
# Owner note 24 (2026-10-09): an own template may not carry a factory name, one
# call may change several tiers (each field goes to the --tier= before it), and
# delete-profile removes own templates only, saying how many relationships use it.
# ---------------------------------------------------------------------------
if ! pf_run --from=d7h24 --as=d7h24 --tier=hourly --keep=4 && grep -q 'is the name of a FACTORY template' "$WORK/pf.err" && [ -z "$(pf_files)" ]; then
    ok "saveprof: an own template under a factory name is refused, nothing written"
else
    bad "saveprof: factory name" "$(cat "$WORK/pf.err")" "$(pf_files)"
fi
if pf_run --from=d7h24 --as=d14h48 --tier=hourly --keep=48 --tier=daily --keep=14 \
   && [ "$(awk '/^\[template:hourly\]/{f=1;next} /^\[/{f=0} f && /keep/{gsub(/[^0-9]/,"");print}' "$PF/user/d14h48.conf")" = 48 ] \
   && [ "$(awk '/^\[template:daily\]/{f=1;next} /^\[/{f=0} f && /keep/{gsub(/[^0-9]/,"");print}' "$PF/user/d14h48.conf")" = 14 ]; then
    ok "saveprof: two --tier= in one call -- each field lands in the tier named before it"
else
    bad "saveprof: several tiers" "$(cat "$WORK/pf.err")" "$(grep -n 'template\|keep' "$PF/user/d14h48.conf" 2>&1)"
fi
if ! pf_run --from=d7h24 --as=x1 --keep=4 && grep -q 'comes before any --tier=' "$WORK/pf.err" \
   || ! pf_run --from=d7h24 --as=x1 --keep=4 && grep -q -- '--tier=NAME is required' "$WORK/pf.err"; then
    ok "saveprof: a field with no --tier= before it is refused"
else
    bad "saveprof: field without tier" "$(cat "$WORK/pf.err")"
fi
dp_run() { ( export PROFILE_USER_ROOT="$PF/user" PROFILE_ROOT="$PF/pkg" CLIENTS_DIR="$PF/clients"
             bash "$ZFSBACKUP" delete-profile "$@" ) 2>&1; }
mkdir -p "$PF/clients"; printf 'CLIENT_NAME=r1\nSTATE=active\nPROFILE=d14h48\n' > "$PF/clients/r1.conf"
o1=$(dp_run d7h24); o2=$(dp_run d14h48); o3=$(dp_run d14h48 --yes)
if printf '%s' "$o1" | grep -q 'is a FACTORY template' && printf '%s' "$o2" | grep -q 'built from it: 1 relationship' \
   && printf '%s' "$o2" | grep -q 'plan only' && printf '%s' "$o3" | grep -q 'deleted' && [ ! -f "$PF/user/d14h48.conf" ]; then
    ok "saveprof: delete-profile -- a factory one is refused, an own one is planned (with its 1 relationship) and deleted on --yes"
else
    bad "saveprof: delete-profile" "$o1" "$o2" "$o3"
fi
# --if-unused (first install, 2026-11-04): the wizard's clean-up deleted its draft
# relacja-<NAME> although add-client had already left a PENDING relationship naming
# it, and the retry died "profile not found". A named one is kept, a free one goes.
pf_run --from=d7h24 --as=relacja-pve0 --tier=hourly --keep=4 >/dev/null 2>&1
pf_run --from=d7h24 --as=relacja-free --tier=hourly --keep=4 >/dev/null 2>&1
printf 'CLIENT_NAME=pve0\nSTATE=pending_enroll\nPROFILE=relacja-pve0\n' > "$PF/clients/pve0.conf"
o4=$(dp_run relacja-pve0 --yes --if-unused); o5=$(dp_run relacja-free --yes --if-unused)
if [ -f "$PF/user/relacja-pve0.conf" ] && printf '%s' "$o4" | grep -q "'relacja-pve0' kept -- 1 relationship" \
   && [ ! -f "$PF/user/relacja-free.conf" ] && printf '%s' "$o5" | grep -q 'deleted'; then
    ok "saveprof: delete-profile --if-unused keeps a template a PENDING relationship names, deletes a free one"
else
    bad "saveprof: delete-profile --if-unused" "$o4" "$o5" "$(ls "$PF/user")"
fi
rm -rf "$PF/clients"

# --add-tier (owner, 2026-10-09: the F5 table shows all five tiers, an absent one
# unchecked -- checking it adds the tier). Family-per-tier base: a new
# [template:<tier>] on its own family, counted like the others, listed in
# [dataset]. Ladder base: a new rung on the ladder's family, listed in [prune],
# and the --keep after --add-tier lands in that rung. An existing tier is refused.
cp "$REPO/test/fixtures/profiles-ladder/default.conf" "$PF/pkg/default.conf"   # the LADDER default (X27: the shipped one is family-per-tier)
pf_sec() { awk -v h="[template:$2]" '$0 == h {f=1; next} /^\[/ {f=0} f' "$PF/user/$1.conf" 2>/dev/null; }
if pf_run --from=d7h24 --as=at1 --add-tier=weekly \
   && pf_sec at1 weekly | grep -qE 'send_schedule += 21 2 \* \* 0' && pf_sec at1 weekly | grep -qE 'pattern += automated_weekly$' \
   && pf_sec at1 weekly | grep -qE 'keep += 4$' && pf_sec at1 weekly | grep -qE 'quiesce += auto,degrade$' \
   && grep -qE 'use_template = hourly,daily,weekly$' "$PF/user/at1.conf"; then
    ok "saveprof: --add-tier on a family-per-tier base -- own family, shipped schedule, default keep, listed in [dataset]"
else
    bad "saveprof: --add-tier family-per-tier" "$(cat "$WORK/pf.err")" "$(pf_sec at1 weekly)"
fi
if pf_run --from=default --as=at2 --add-tier=yearly --keep=3 \
   && pf_sec at2 keep_yearly | grep -qE 'pattern += automated_hourly$' && pf_sec at2 keep_yearly | grep -qE 'keep += 3$' \
   && grep -qE 'use_template = keep_hourly,keep_daily,keep_weekly,keep_monthly,keep_yearly$' "$PF/user/at2.conf"; then
    ok "saveprof: --add-tier on a ladder -- a rung on the ladder's family, --keep after it lands there"
else
    bad "saveprof: --add-tier ladder" "$(cat "$WORK/pf.err")" "$(pf_sec at2 keep_yearly)"
fi
if ! pf_run --from=d7h24 --as=at3 --add-tier=daily && grep -q "already has the tier 'daily'" "$WORK/pf.err" && [ ! -f "$PF/user/at3.conf" ]; then
    ok "saveprof: --add-tier of a tier the base already has is refused, nothing written"
else
    bad "saveprof: --add-tier existing" "$(cat "$WORK/pf.err")"
fi
# --method (owner, 2026-10-09: "(*) GFS () AGE () FLAT"): every counting tier is
# re-counted the chosen way with its number kept; an --add-tier after it follows
# the new way; a ladder on one family counts only GFS (age/flat refused, gfs a no-op).
if pf_run --from=d7h24 --as=mt1 --method=age --add-tier=weekly \
   && pf_sec mt1 hourly | grep -qE 'retain += -h24$' && pf_sec mt1 daily | grep -qE 'retain += -d7$' \
   && pf_sec mt1 weekly | grep -qE 'retain += -w4$' && ! grep -qE '^[[:space:]]*(keep|gfs)[[:space:]]*=' <(pf_sec mt1 hourly; pf_sec mt1 daily; pf_sec mt1 weekly); then
    ok "saveprof: --method=age -- each tier keeps its number as an age in its own period, an added tier follows"
else
    bad "saveprof: --method=age" "$(cat "$WORK/pf.err")" "$(pf_sec mt1 hourly; pf_sec mt1 daily; pf_sec mt1 weekly)"
fi
if pf_run --from=d7h24 --as=mt2 --method=gfs && pf_sec mt2 daily | grep -qE 'gfs += yes$' && pf_sec mt2 daily | grep -qE 'keep += 7$'; then
    ok "saveprof: --method=gfs -- flat keep becomes a GFS ladder per family, same number"
else
    bad "saveprof: --method=gfs" "$(cat "$WORK/pf.err")" "$(pf_sec mt2 daily)"
fi
if ! pf_run --from=default --as=mt3 --method=flat && grep -q 'counts only GFS' "$WORK/pf.err" && [ ! -f "$PF/user/mt3.conf" ] \
   && pf_run --from=default --as=mt4 --method=gfs; then
    ok "saveprof: --method on a one-family ladder -- flat refused (nothing written), gfs accepted as it is"
else
    bad "saveprof: --method ladder" "$(cat "$WORK/pf.err")"
fi
rm -f "$PF/user/mt1.conf" "$PF/user/mt2.conf" "$PF/user/mt4.conf"
# --hidden (owner 2026-10-09, P4: "ukryty szablon relacji"): [profile] hidden = yes,
# list-profiles --json says "hidden":"yes"; a copy WITHOUT --hidden is an ordinary
# template (the mark is never inherited).
pf_lp() { ( export PROFILE_USER_ROOT="$PF/user" PROFILE_ROOT="$PF/pkg" CRON_CONFIG="$PF/cron.conf" SERVER_CONF="$PF/no-server-conf"
            bash "$ZFSBACKUP" list-profiles --json --no-render ) 2>/dev/null; }
if pf_run --from=d7h24 --as=relacja-r1 --hidden --tier=daily --keep=9 \
   && grep -qE '^[[:space:]]*hidden[[:space:]]*=[[:space:]]*yes$' "$PF/user/relacja-r1.conf" \
   && pf_lp | tr -d '\n' | grep -qE '"name":"relacja-r1"[^}]*"hidden":"yes"' \
   && pf_run --from=relacja-r1 --as=r1-szablon \
   && ! grep -qE '^[[:space:]]*hidden[[:space:]]*=' "$PF/user/r1-szablon.conf" \
   && pf_sec r1-szablon daily | grep -qE 'keep += 9$'; then
    ok "saveprof: --hidden marks a relationship's own template (list-profiles: hidden); a copy without it is ordinary"
else
    bad "saveprof: --hidden" "$(cat "$WORK/pf.err")" "$(grep -n 'hidden' "$PF/user/relacja-r1.conf" "$PF/user/r1-szablon.conf" 2>&1)" "$(pf_lp | tr -d '\n' | grep -o '"name":"relacja-r1"[^}]*' | cut -c1-300)"
fi
rm -f "$PF/user/relacja-r1.conf" "$PF/user/r1-szablon.conf"
rm -f "$PF/user/at1.conf" "$PF/user/at2.conf" "$PF/pkg/default.conf"

# ---------------------------------------------------------------------------
# THE HAPPY PATH, first, because it is the one the first implementation broke.
# ---------------------------------------------------------------------------
if pf_run --from=d7h24 --as=d7h4 --tier=hourly --keep=4 --description="7 dobowych + 4 godzinowe"; then
    ok "saveprof: a valid modification is ACCEPTED and saved"
else
    bad "saveprof: a valid modification is ACCEPTED and saved" "$(cat "$WORK/pf.err")"
fi
if [ -f "$PF/user/d7h4.conf" ]; then
    ok "saveprof: ...into the operator's directory, under the name asked for"
else
    bad "saveprof: ...into the operator's directory, under the name asked for" "$(pf_files)"
fi
if [ "$(sed -n '/^\[template:hourly\]/,/^\[/p' "$PF/user/d7h4.conf" | grep -c 'keep *= *4$')" -eq 1 ] \
   && [ "$(sed -n '/^\[template:daily\]/,/^\[/p' "$PF/user/d7h4.conf" | grep -c 'keep *= *7$')" -eq 1 ]; then
    ok "saveprof: the named tier carries the new value and the other tier is untouched"
else
    bad "saveprof: the named tier carries the new value and the other tier is untouched" \
        "$(grep -n 'keep' "$PF/user/d7h4.conf")"
fi
if grep -q 'description = 7 dobowych + 4 godzinowe' "$PF/user/d7h4.conf"; then
    ok "saveprof: --description reaches the [profile] section"
else
    bad "saveprof: --description reaches the [profile] section" "$(grep -n description "$PF/user/d7h4.conf")"
fi
# NOTHING INSTALLED MOVED. The whole argument for allowing this verb at all,
# after the in-place writers were abandoned, is that it touches only a file in
# the profile directory.
if cmp -s "$PF/cron.orig" "$PF/cron.conf"; then
    ok "saveprof: the installed config is byte-identical -- this verb touches nothing installed"
else
    bad "saveprof: the installed config is byte-identical -- this verb touches nothing installed" \
        "$(diff "$PF/cron.orig" "$PF/cron.conf")"
fi

# ---------------------------------------------------------------------------
# THE RENDER GATE. `keep = xyz` PASSES profile_validate_file and dies inside
# load_active_profile -- measured 2026-09-07 while building list-profiles, where
# it left half a JSON object behind. A profile that validates and cannot render
# is a landmine with a date on it: accepted here, exploding at the next
# relationship built from it.
# ---------------------------------------------------------------------------
pf_before="$(pf_files)"
if ! pf_run --from=d7h24 --as=zepsuty --tier=hourly --keep=xyz; then
    ok "saveprof: a profile that validates but cannot RENDER is refused"
else
    bad "saveprof: a profile that validates but cannot RENDER is refused" "$(cat "$WORK/pf.out")"
fi
if [ ! -e "$PF/user/zepsuty.conf" ] && [ "$(pf_files)" = "$pf_before" ]; then
    ok "saveprof: ...and no file is left behind, not even a partial one"
else
    bad "saveprof: ...and no file is left behind, not even a partial one" "$(pf_files)"
fi
# The two gates are DIFFERENT gates, and the messages say which one fired.
if grep -q 'cannot be RENDERED' "$WORK/pf.err"; then
    ok "saveprof: the refusal names the render gate, not the validator"
else
    bad "saveprof: the refusal names the render gate, not the validator" "$(cat "$WORK/pf.err")"
fi

# THE VALIDATOR GATE, the other half: a field a profile may not own.
if ! pf_run --from=d7h24 --as=obcy --tier=hourly --pair_label=mine \
   && [ ! -e "$PF/user/obcy.conf" ]; then
    ok "saveprof: a relationship-owned field is refused by the validator, and nothing is written"
else
    bad "saveprof: a relationship-owned field is refused by the validator, and nothing is written" \
        "$(cat "$WORK/pf.out" "$WORK/pf.err")"
fi

# ---------------------------------------------------------------------------
# WHERE IT MAY WRITE. The package directory is a git checkout the hourly
# self-update pulls: a profile written there would evaporate on the hour,
# silently.
# ---------------------------------------------------------------------------
if ! pf_run --from=d7h24 --as=../pkg/podstepny --tier=hourly --keep=4 \
   && grep -q 'must be a NAME, not a path' "$WORK/pf.err"; then
    ok "saveprof: a path instead of a name is refused -- the copy always lands in the operator's directory"
else
    bad "saveprof: a path instead of a name is refused" "$(cat "$WORK/pf.out" "$WORK/pf.err")"
fi
if [ "$(ls "$PF/pkg" | tr '\n' ' ')" = "d7h24.conf " ]; then
    ok "saveprof: the package directory is untouched by every case above"
else
    bad "saveprof: the package directory is untouched by every case above" "$(ls "$PF/pkg")"
fi

# OVERWRITING is a decision, not a default.
if ! pf_run --from=d7h24 --as=d7h4 --tier=hourly --keep=6 && grep -q 'already exists' "$WORK/pf.err"; then
    ok "saveprof: an existing profile is not replaced without --force"
else
    bad "saveprof: an existing profile is not replaced without --force" "$(cat "$WORK/pf.out" "$WORK/pf.err")"
fi
if grep -q 'keep *= *4$' "$PF/user/d7h4.conf"; then
    ok "saveprof: ...and the refused overwrite left the old file exactly as it was"
else
    bad "saveprof: ...and the refused overwrite left the old file exactly as it was" "$(grep -n keep "$PF/user/d7h4.conf")"
fi
if pf_run --from=d7h24 --as=d7h4 --tier=hourly --keep=6 --force \
   && [ "$(sed -n '/^\[template:hourly\]/,/^\[/p' "$PF/user/d7h4.conf" | grep -c 'keep *= *6$')" -eq 1 ]; then
    ok "saveprof: --force replaces it"
else
    bad "saveprof: --force replaces it" "$(cat "$WORK/pf.err")" "$(grep -n keep "$PF/user/d7h4.conf")"
fi

# ---------------------------------------------------------------------------
# AIMING. A change aimed at the wrong tier is invisible in the result, so the
# tier is required rather than guessed.
# ---------------------------------------------------------------------------
if ! pf_run --from=d7h24 --as=bezszczebla --keep=4 && grep -q 'tier=NAME is required' "$WORK/pf.err"; then
    ok "saveprof: changing a field without --tier is refused rather than guessed at"
else
    bad "saveprof: changing a field without --tier is refused rather than guessed at" "$(cat "$WORK/pf.out" "$WORK/pf.err")"
fi
if ! pf_run --from=d7h24 --as=zlyszczebel --tier=weekly --keep=4 \
   && grep -q "has no tier 'weekly'" "$WORK/pf.err" && grep -q 'hourly' "$WORK/pf.err"; then
    ok "saveprof: an unknown tier is refused and the refusal lists the tiers that exist"
else
    bad "saveprof: an unknown tier is refused and the refusal lists the tiers that exist" "$(cat "$WORK/pf.out" "$WORK/pf.err")"
fi

# THE NAME IS THE RETENTION -- said, not enforced. profiles/README.md's rule is
# about the SHIPPED catalogue, and this directory is not that catalogue, so a
# mismatch is a warning and the file is still written.
if pf_run --from=d7h24 --as=d30h24 --tier=hourly --keep=4 \
   && [ -f "$PF/user/d30h24.conf" ] && grep -q "promises retention" "$WORK/pf.err"; then
    ok "saveprof: a name that contradicts the retention is WARNED about, and still saved"
else
    bad "saveprof: a name that contradicts the retention is WARNED about, and still saved" \
        "$(pf_files)" "$(cat "$WORK/pf.err")"
fi

# REFUSALS on the arguments themselves.
if ! pf_run --as=cos --tier=hourly --keep=4 && grep -q 'from=NAME is required' "$WORK/pf.err"; then
    ok "saveprof: --from is required -- this verb opens a template, it does not compose one from nothing"
else
    bad "saveprof: --from is required" "$(cat "$WORK/pf.out" "$WORK/pf.err")"
fi
if ! pf_run --from=d7h24 --tier=hourly --keep=4 && grep -q 'as=NAME is required' "$WORK/pf.err"; then
    ok "saveprof: --as is required"
else
    bad "saveprof: --as is required" "$(cat "$WORK/pf.out" "$WORK/pf.err")"
fi
if ! pf_run --from=nieistnieje --as=cos --tier=hourly --keep=4 \
   && grep -q "no profile 'nieistnieje'" "$WORK/pf.err"; then
    ok "saveprof: an unknown source profile is refused, naming both directories it looked in"
else
    bad "saveprof: an unknown source profile is refused" "$(cat "$WORK/pf.out" "$WORK/pf.err")"
fi

# AND THE LOOP CLOSES: what was saved is what list-profiles offers, rendered.
pf_cat=$( export PROFILE_USER_ROOT="$PF/user" PROFILE_ROOT="$PF/pkg"
          bash "$ZFSBACKUP" list-profiles --json 2>/dev/null )
case "$pf_cat" in
    *'"name":"d7h4"'*'"source":"user"'*) ok "saveprof: the catalogue offers the saved profile as the operator's" ;;
    *) bad "saveprof: the catalogue offers the saved profile as the operator's" "$pf_cat" ;;
esac
case "$pf_cat" in
    *'"keep":"6","retain":"","retain_rendered":"-H6"'*)
        ok "saveprof: and it renders the flag the saved value asks for (-H6)" ;;
    *) bad "saveprof: and it renders the flag the saved value asks for (-H6)" "$pf_cat" ;;
esac

# ---------------------------------------------------------------------------
# GATE 3 -- THE REAL GENERATOR (REV-20260907-137 F1). The two gates above prove
# that a profile validates and renders. Neither asked gen-cron.sh whether it
# ACCEPTS the rendered policy, and `send_schedule = not a cron` passes both:
# the renderer copies it through, and the file was published, listed as valid,
# and refused at the next add-client. Measured on 0fa5bcf by the reviewer, and
# again here before the gate existed: rc=0, file written.
#
# The discriminator is the generator's OWN wording in the refusal -- text that
# only gen-cron.sh emits -- so a hand-copied list of cron rules could not pass
# these assertions by accident.
# ---------------------------------------------------------------------------
pf_before="$(pf_files)"
if ! pf_run --from=d7h24 --as=badcron --tier=hourly --send_schedule='not a cron' \
   && grep -q 'gen-cron.sh REFUSES' "$WORK/pf.err" \
   && grep -q 'a crontab time specification is exactly 5 fields' "$WORK/pf.err"; then
    ok "saveprof: a schedule the GENERATOR refuses is refused, in the generator's own words"
else
    bad "saveprof: a schedule the GENERATOR refuses is refused, in the generator's own words" "$(cat "$WORK/pf.out" "$WORK/pf.err")"
fi
if [ ! -e "$PF/user/badcron.conf" ] && [ "$(pf_files)" = "$pf_before" ]; then
    ok "saveprof: ...and no destination profile was created"
else
    bad "saveprof: ...and no destination profile was created" "$(pf_files)"
fi
# --force over a KNOWN-GOOD profile with the same bad value: the reviewer's
# second reproduction replaced the operator's file. Byte-identical afterwards.
pf_hash_before="$(sha256sum "$PF/user/d7h4.conf" | cut -d' ' -f1)"
if ! pf_run --from=d7h24 --as=d7h4 --tier=hourly --send_schedule='not a cron' --force \
   && [ "$(sha256sum "$PF/user/d7h4.conf" | cut -d' ' -f1)" = "$pf_hash_before" ]; then
    ok "saveprof: --force with a generator-refused value leaves the existing profile byte-identical"
else
    bad "saveprof: --force with a generator-refused value leaves the existing profile byte-identical" \
        "$(cat "$WORK/pf.err")" "before=$pf_hash_before after=$(sha256sum "$PF/user/d7h4.conf" | cut -d' ' -f1)"
fi
# The positive form: a valid schedule edit is still saved, and the log says the
# generator accepted it -- the line exists only on gen-cron.sh's rc=0.
if pf_run --from=d7h24 --as=d7h24s --tier=hourly --send_schedule='7 * * * *' \
   && [ "$(sed -n '/^\[template:hourly\]/,/^\[/p' "$PF/user/d7h24s.conf" | grep -c 'send_schedule *= *7 \* \* \* \*$')" -eq 1 ] \
   && grep -q 'gen-cron.sh accepted' "$WORK/pf.out"; then
    ok "saveprof: a valid schedule edit is saved, and was accepted through the same generator"
else
    bad "saveprof: a valid schedule edit is saved, and was accepted through the same generator" \
        "$(cat "$WORK/pf.out" "$WORK/pf.err")" "$(grep -n send_schedule "$PF/user/d7h4s.conf" 2>/dev/null)"
fi
# A NON-schedule value, copied through by the renderer and judged only by the
# generator's own reasoning: monitor_warn=30m is a well-formed duration that
# gen-cron refuses because it is shorter than the hourly tier's own gap -- a
# rule no copied list of syntax checks would carry. Proves the boundary is
# general, not a cron-field parser.
pf_before="$(pf_files)"
if ! pf_run --from=d7h24 --as=badwarn --tier=hourly --monitor_warn=30m \
   && grep -q 'gen-cron.sh REFUSES' "$WORK/pf.err" \
   && grep -q "not longer than this tier's own longest gap" "$WORK/pf.err" \
   && [ ! -e "$PF/user/badwarn.conf" ] && [ "$(pf_files)" = "$pf_before" ]; then
    ok "saveprof: a well-formed value the generator refuses on its OWN reasoning (monitor_warn below the tier's cadence) is refused, nothing written"
else
    bad "saveprof: a well-formed value the generator refuses on its OWN reasoning is refused, nothing written" \
        "$(cat "$WORK/pf.out" "$WORK/pf.err")" "$(pf_files)"
fi
# Breadth: every shipped profile, copied unchanged, passes gate 3. This is what
# proves the candidate composer handles every shape in the catalogue -- flat,
# ladder (-gfs), age, and the uppercase one-family form -- not just d7h24.
PFALL="$WORK/saveprof-all"; rm -rf "$PFALL"; mkdir -p "$PFALL"
pf_all_fail=""
for pf_src in "$REPO"/profiles/*.conf; do
    pf_n="$(basename "$pf_src" .conf)"
    if ! ( export PROFILE_USER_ROOT="$PFALL" PROFILE_ROOT="$REPO/profiles"
           export CRON_CONFIG="$PF/cron.conf" SERVER_CONF="$PF/no-server-conf"
           bash "$ZFSBACKUP" save-profile --from="$pf_n" --as="${pf_n}_kopia" ) >/dev/null 2>"$WORK/pf-all.err"; then
        pf_all_fail="$pf_all_fail $pf_n($(tail -n 1 "$WORK/pf-all.err" | cut -c1-120))"
    fi
done
pf_n_src=$(ls "$REPO"/profiles/*.conf | wc -l); pf_n_out=$(ls "$PFALL"/*.conf 2>/dev/null | wc -l)
if [ -z "$pf_all_fail" ] && [ "$pf_n_out" -eq "$pf_n_src" ] && [ "$pf_n_src" -ge 15 ]; then
    ok "saveprof: every shipped profile ($pf_n_src) passes the generator gate unchanged"
else
    bad "saveprof: every shipped profile passes the generator gate unchanged" "shipped=$pf_n_src saved=$pf_n_out failed:$pf_all_fail"
fi
# The installed config is still untouched by all of the above.
if cmp -s "$PF/cron.conf" "$PF/cron.orig"; then
    ok "saveprof: the installed config is byte-identical after the gate-3 cases too"
else
    bad "saveprof: the installed config is byte-identical after the gate-3 cases too" "$(diff "$PF/cron.orig" "$PF/cron.conf")"
fi

# ---------------------------------------------------------------------------
# --drop-tier=NAME (2026-09-24, owner: "szczebel = 0 to po prostu brak
# szczebla"). Removes a [template:NAME] section and NAME from every
# use_template list; refused when the tier is the only one left pruning its
# family, and when the tier does not exist.
# ---------------------------------------------------------------------------
cp "$REPO/test/fixtures/profiles-ladder/default.conf" "$PF/pkg/default.conf"   # the LADDER default (X27: the shipped one is family-per-tier)
pf_use_template_prune() {   # <file> -> the [prune] use_template value, whitespace stripped
    awk '/^\[/ { cur = $0 } cur == "[prune]" && /^[[:space:]]*use_template[[:space:]]*=/ {
        v = $0; sub(/^[^=]*=[[:space:]]*/, "", v); print v }' "$1" | tr -d '[:space:]'
}

if pf_run --from=default --as=dropw --drop-tier=keep_weekly \
   && ! grep -q '^\[template:keep_weekly\]' "$PF/user/dropw.conf" \
   && [ "$(pf_use_template_prune "$PF/user/dropw.conf")" = "keep_hourly,keep_daily,keep_monthly" ]; then
    ok "saveprof: --drop-tier removes the tier and its use_template entry (owner 2026-09-24: 'szczebel = 0 to brak szczebla')"
else
    bad "saveprof: --drop-tier removes the tier and its use_template entry (owner 2026-09-24: 'szczebel = 0 to brak szczebla')" \
        "$(cat "$WORK/pf.err")" "$(grep -n 'template:\|use_template' "$PF/user/dropw.conf" 2>/dev/null)"
fi

if pf_run --from=default --as=dropwm --drop-tier=keep_weekly --drop-tier=keep_monthly \
   && [ "$(pf_use_template_prune "$PF/user/dropwm.conf")" = "keep_hourly,keep_daily" ]; then
    ok "saveprof: --drop-tier is repeatable"
else
    bad "saveprof: --drop-tier is repeatable" \
        "$(cat "$WORK/pf.err")" "$(grep -n 'template:\|use_template' "$PF/user/dropwm.conf" 2>/dev/null)"
fi

# Owner 2026-10-09 (note 3, "To moj szablon, moge go zmieniac jak chce"): a tier
# that MAKES its own family takes its snapshots and its pruning away together --
# accepted. Refused only when another tier still makes the family and nothing
# would prune it: the last rung of a ladder.
if pf_run --from=d30h24 --as=dropfam --drop-tier=hourly \
   && ! grep -q '^\[template:hourly\]' "$PF/user/dropfam.conf"; then
    ok "saveprof: dropping a tier that makes its own family is accepted (snapshots and pruning go together)"
else
    bad "saveprof: dropping a self-made family tier" "$(cat "$WORK/pf.out" "$WORK/pf.err")"
fi
pf_before="$(pf_files)"
if ! pf_run --from=default --as=dropall --drop-tier=keep_hourly --drop-tier=keep_daily --drop-tier=keep_weekly --drop-tier=keep_monthly \
   && grep -q 'another tier still makes its family' "$WORK/pf.err" \
   && [ ! -e "$PF/user/dropall.conf" ] && [ "$(pf_files)" = "$pf_before" ]; then
    ok "saveprof: dropping the last rung of a ladder is refused, nothing written (the family would be kept forever)"
else
    bad "saveprof: dropping the last rung of a ladder is refused, nothing written (the family would be kept forever)" \
        "$(cat "$WORK/pf.out" "$WORK/pf.err")" "$(pf_files)"
fi

pf_before="$(pf_files)"
if ! pf_run --from=default --as=dropnope --drop-tier=nope \
   && grep -q "has no tier 'nope'" "$WORK/pf.err" \
   && [ ! -e "$PF/user/dropnope.conf" ] && [ "$(pf_files)" = "$pf_before" ]; then
    ok "saveprof: --drop-tier of a tier that does not exist is refused"
else
    bad "saveprof: --drop-tier of a tier that does not exist is refused" \
        "$(cat "$WORK/pf.out" "$WORK/pf.err")" "$(pf_files)"
fi

fi   # --- koniec sekcji saveprof ---
if want listjobs; then
# ============================================================================
# list-jobs: WHAT THIS HOST DOES, AND WHICH SIDE OF THE RELATIONSHIP IT IS ON
# (2026-09-08). Self-contained; always eligible, also under `--section listjobs`.
#
# The verb exists because of a measurement, and the suite is built around the
# same one: on 2026-09-08 the estate had ZERO relationship records while pve2's
# delegated account ran an eleven-line managed block. So the fixture below has
# no records at all -- the account is discovered from the cron spool, exactly as
# it is on the fleet -- and every assertion is about deriving rows from the
# CONFIG THE BLOCK NAMES, never from a record.
#
# The four directions are the point of the verb. `dst` with a host is a push,
# `dst` without one is a copy to this same host (pve2's real shape), `src` is a
# pull, and a section with neither only stamps snapshots. Getting any of those
# backwards puts the operator on the wrong side of their own backup.
# ============================================================================
. "$REPO/test/harness.sh"

LJ="$WORK/listjobs"; rm -rf "$LJ"; mkdir -p "$LJ/bin" "$LJ/spool" "$LJ/clients" "$LJ/peers" "$LJ/rel"

cat > "$LJ/jobs.conf" <<'LJEOF'
[defaults]
	host_label = pve2
	repo_dir   = /home/zfsbackup/zfs-snapshot-all

[template:hourly]
	send_schedule  = 5 * * * *
	prune_schedule = 25 * * * *
	prefix         = automated_hourly_
	pattern        = automated_hourly
	keep           = 24
	monitor_warn   = 90m
	monitor_crit   = 150m

[template:daily]
	send_schedule  = 0 4 * * *
	prune_schedule = 41 0 * * *
	prefix         = automated_daily_
	pattern        = automated_daily
	keep           = 7
	quiesce        = auto,degrade

[dataset:rpool/ROOT/pve-1]
	use_template = daily
	dst          = hdd/backups/pve2

[dataset:hdd/vm-disks/subvol-107]
	use_template = hourly
	dst          = pve9:hdd/backups
	pair_label   = pve9

[dataset:pve1:rpool/data/vm-101]
	use_template = hourly
	src          = pve1:rpool/data/vm-101
	pair_label   = pve1

[dataset:rpool/data/vm-999]
	use_template = daily
	send_schedule = 17 3 * * *

[prune:hdd/backups/pve2]
	use_template = hourly
	recursive    = yes
LJEOF

# The delegated account carries the block. NO relationship record exists, on
# purpose: this is the estate's real shape, and a reader that needed a record
# would report an empty host here -- which is the defect this verb was written
# for. The account is found through the cron spool alone.
: > "$LJ/spool/zfsbackup"
cat > "$LJ/crontab.zfsbackup" <<LJEOF
# BEGIN zfs-backup-managed (generated by gen-cron.sh -- do not hand-edit, re-run gen-cron.sh instead)
# Source: $LJ/jobs.conf -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead
5 * * * * /r/zfs-job.sh "t" -- /r/snapsend.sh -m "automated_hourly_" "a" "b"
0 4 * * * /r/zfs-job.sh "t" -- /r/snapsend.sh -m "automated_daily_" "c" "d"
25 * * * * /r/zfs-job.sh "t" -- /r/delsnaps.sh -R "hdd/backups/pve2" "automated_hourly" -H24
# END zfs-backup-managed
LJEOF
# A SECOND account whose block names a config that is not there. Its lines are
# running; their declaration cannot be read from here. That is a different fact
# from "this account has nothing", and the two must not look alike.
: > "$LJ/spool/brokenacct"
cat > "$LJ/crontab.brokenacct" <<LJEOF
# BEGIN zfs-backup-managed (generated by gen-cron.sh -- do not hand-edit, re-run gen-cron.sh instead)
# Source: $LJ/nie-ma-takiego.conf -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead
9 9 * * * /r/zfs-job.sh "t" -- /r/snapsend.sh "e" "f"
# END zfs-backup-managed
LJEOF
# A THIRD account with a crontab that has no managed block at all, plus a line
# outside any block. Neither may be claimed.
: > "$LJ/spool/obcy"
cat > "$LJ/crontab.obcy" <<'LJEOF'
7 7 * * * /opt/theirs/snapsend.sh "ich/dataset" "ich:cel"
LJEOF

cat > "$LJ/bin/crontab" <<'LJEOF'
#!/bin/sh
who=root
[ "$1" = "-u" ] && who="$2"
if [ -f "$LJX/crontab.$who" ]; then cat "$LJX/crontab.$who"; else echo "no crontab for $who" >&2; exit 1; fi
LJEOF
chmod +x "$LJ/bin/crontab"

lj_run() {   # <args...> -> output in $WORK/lj.out, returns the rc
    ( export PATH="$LJ/bin:$PATH" LJX="$LJ"
      CLIENTS_DIR="$LJ/clients"
      RELATIONSHIPS_DIR="$LJ/rel"
      PEER_STATE_DIR="$LJ/peers"
      CRON_SPOOL_DIRS=("$LJ/spool")
      cmd_list_jobs "$@" ) >"$WORK/lj.out" 2>&1
}

lj_run --json; lj_rc=$?
lj_got="$(cat "$WORK/lj.out")"

if [ "$lj_rc" -eq 0 ]; then
    ok "listjobs: --json exits 0 -- this verb reports, it does not judge the host"
else
    bad "listjobs: --json exits 0" "rc=$lj_rc: $lj_got"
fi

# THE READER IS FED BY NO RECORD AT ALL. If this ever starts depending on one,
# every production host in this fleet goes blank and the window is a lie.
if [ -z "$(ls "$LJ/clients" 2>/dev/null)" ]; then
    ok "listjobs: the fixture has ZERO relationship records -- the estate's real shape"
else
    bad "listjobs: the fixture has ZERO relationship records" "$(ls "$LJ/clients")"
fi

# POPULATION CONTROL. Five sections, five jobs; a reader that dropped what it
# did not understand would still satisfy every content assertion below.
lj_n=$(printf '%s' "$lj_got" | grep -o '"scope":' | wc -l)
if [ "$lj_n" -eq 5 ]; then
    ok "listjobs: all five declared jobs are reported (population control)"
else
    bad "listjobs: all five declared jobs are reported" "policzono $lj_n: $lj_got"
fi

# THE CONTRACT A FRONT END LEANS ON: count is the length of jobs, and nothing
# that is not a job is inside that array.
case "$lj_got" in
    *'"count":5'*) ok "listjobs: count matches the number of job rows" ;;
    *) bad "listjobs: count matches the number of job rows" "$lj_got" ;;
esac

# --- THE FOUR DIRECTIONS ----------------------------------------------------
# Each one asserted with its scope, so a row cannot pass by carrying the right
# word about the wrong dataset.
if printf '%s' "$lj_got" | grep -q '"scope":"rpool/ROOT/pve-1","tier":"daily","direction":"local"'; then
    ok "listjobs: a dst WITHOUT a host is a copy to this same host (pve2's real shape)"
else
    bad "listjobs: a dst without a host is local" "$lj_got"
fi
if printf '%s' "$lj_got" | grep -q '"scope":"hdd/vm-disks/subvol-107","tier":"hourly","direction":"push","peer":"pve9"'; then
    ok "listjobs: a dst WITH a host is a push, and the peer is named"
else
    bad "listjobs: a dst with a host is a push naming the peer" "$lj_got"
fi
if printf '%s' "$lj_got" | grep -q '"direction":"pull","peer":"pve1"'; then
    ok "listjobs: a src is a pull, and the peer is named"
else
    bad "listjobs: a src is a pull naming the peer" "$lj_got"
fi
if printf '%s' "$lj_got" | grep -q '"scope":"rpool/data/vm-999","tier":"daily","direction":"snapshot"'; then
    ok "listjobs: a section with neither dst nor src only stamps snapshots, and says so"
else
    bad "listjobs: a section with neither dst nor src is snapshot-only" "$lj_got"
fi
if printf '%s' "$lj_got" | grep -q '"scope":"hdd/backups/pve2","tier":"hourly","direction":"prune"'; then
    ok "listjobs: a [prune:] section is HOUSEKEEPING, not a transfer with no destination"
else
    bad "listjobs: a [prune:] section reports as prune" "$lj_got"
fi

# Kampania 3 (2026-10-22): a relation block names its tier `profile__<rel>__<tier>`, while
# the dataset section staggers the schedule under the SHORT name -- and that is what cron
# runs. The panel read the block's 1 * * * * and showed "Następny 22:01" for a :15 job.
lj_short="$( declare -A JOB_F=(
        ["template:profile__relacja-ab__hourly|send_schedule"]="1 * * * *"
        ["dataset:hdd/data|send_schedule_hourly"]="15 * * * *" )
    jobs_field_v _o dataset hdd/data profile__relacja-ab__hourly send_schedule; printf '%s' "$_o" )"
if [ "$lj_short" = "15 * * * *" ]; then
    ok "listjobs: a relation tier's schedule comes from the dataset's staggered send_schedule_<tier>, not the block"
else
    bad "listjobs: relation tier schedule from the dataset section" "got '$lj_short'"
fi
# ...and a LOCAL relation's source tier carries gen-cron's side stem (`__lsrc_hourly`) while
# the override still says `send_schedule_hourly` (pve11, 2026-11-03: F2 at :01 for a :05 job).
lj_lsrc="$( declare -A JOB_F=(
        ["template:profile__relacja-ab__lsrc_hourly|send_schedule"]="1 * * * *"
        ["dataset:hdd/mt/vm-1|send_schedule_hourly"]="5 * * * *" )
    jobs_field_v _o dataset hdd/mt/vm-1 profile__relacja-ab__lsrc_hourly send_schedule; printf '%s' "$_o" )"
if [ "$lj_lsrc" = "5 * * * *" ]; then
    ok "listjobs: a local relation's lsrc_ tier reads the dataset's send_schedule_<tier> too"
else
    bad "listjobs: lsrc_ tier schedule from the dataset section" "got '$lj_lsrc'"
fi

# --- RESOLUTION: THE SECTION BEATS THE TEMPLATE -----------------------------
# vm-999 uses the daily template (0 4 * * *) and overrides the schedule itself.
# Reading the template here would show a cadence the host does not run.
if printf '%s' "$lj_got" | grep -q '"scope":"rpool/data/vm-999".*"schedule":"17 3 \* \* \*"'; then
    ok "listjobs: a section's own field beats the tier template's"
else
    bad "listjobs: a section's own field beats the template's" "$lj_got"
fi
if printf '%s' "$lj_got" | grep -q '"scope":"rpool/ROOT/pve-1".*"schedule":"0 4 \* \* \*"'; then
    ok "listjobs: ...and a section that overrides nothing inherits the template's"
else
    bad "listjobs: a section without an override inherits the template's" "$lj_got"
fi

# --- WHAT IS NOT CLAIMED ----------------------------------------------------
# An account with a crontab but no managed block, and a line outside every
# block, are somebody else's business.
if ! printf '%s' "$lj_got" | grep -q 'ich/dataset'; then
    ok "listjobs: a line outside every managed block is not claimed"
else
    bad "listjobs: a line outside every managed block is not claimed" "$lj_got"
fi
# AN ACCOUNT WITH NOTHING INSTALLED IS NOT A BROKEN ONE, and this is the
# assertion that keeps the window usable: cron_read reports "no crontab" as an
# EMPTY crontab, so every candidate account without cron reaches the reader with
# no header and no lines. Reporting those would paint a red row on every
# ordinary host. Measured while writing this verb -- root produced exactly such
# a row until it was fixed.
if ! printf '%s' "$lj_got" | grep -q '"account":"root"'; then
    ok "listjobs: an account with no managed block produces no row at all"
else
    bad "listjobs: an account with no managed block produces no row" "$lj_got"
fi
if ! printf '%s' "$lj_got" | grep -q '"account":"obcy"'; then
    ok "listjobs: ...and neither does an account whose crontab carries no block of ours"
else
    bad "listjobs: an account whose crontab carries no block of ours produces no row" "$lj_got"
fi

# --- A BLOCK RUNNING LINES NOBODY CAN EXPLAIN -------------------------------
# Different from "nothing installed", and it must not be silent: those lines
# ARE running.
case "$lj_got" in
    *'"unreadable":[{"account":"brokenacct"'*)
        ok "listjobs: a block whose config cannot be read is reported, in its own array" ;;
    *) bad "listjobs: a block whose config cannot be read is reported separately" "$lj_got" ;;
esac
if printf '%s' "$lj_got" | grep -q '"unreadable":\[{"account":"brokenacct".*"lines_in_block":1'; then
    ok "listjobs: ...carrying how many lines it is running unexplained"
else
    bad "listjobs: the unreadable entry carries its line count" "$lj_got"
fi
# ...and it is NOT among the jobs. A front end iterating `jobs` must be able to
# trust that every element is a job.
if ! printf '%s' "$lj_got" | sed 's/"unreadable":.*//' | grep -q 'brokenacct'; then
    ok "listjobs: ...and it is NOT mixed into the jobs array"
else
    bad "listjobs: the unreadable entry is not mixed into jobs" "$lj_got"
fi

# --- THE TEXT FORM ----------------------------------------------------------
lj_run
lj_txt="$(cat "$WORK/lj.out")"
lj_rows=$(printf '%s' "$lj_txt" | grep -cE '^zfsbackup ')
if [ "$lj_rows" -eq 5 ]; then
    ok "listjobs: the text form lists the same five jobs"
else
    bad "listjobs: the text form lists the same five jobs" "$lj_rows: $lj_txt"
fi
if printf '%s' "$lj_txt" | grep -q -- '-> pve9' && printf '%s' "$lj_txt" | grep -q -- '<- pve1'; then
    ok "listjobs: the text form draws the side we are on as an arrow around the peer"
else
    bad "listjobs: the text form draws the direction" "$lj_txt"
fi
# THE FAMILY IS NOT ONE FIELD: a transfer stamps with `prefix`, a prune matches
# with `pattern`, and they differ by a trailing underscore. Printing whichever
# was set would put a prefix under a column read as a pattern.
if printf '%s' "$lj_txt" | grep -qE '^zfsbackup .*-> pve9 .*automated_hourly_ ' \
   && printf '%s' "$lj_txt" | grep -qE '^zfsbackup .*prune .*automated_hourly '; then
    ok "listjobs: a transfer row shows its prefix and a prune row shows its pattern"
else
    bad "listjobs: transfer shows prefix, prune shows pattern" "$lj_txt"
fi


# --- THE PARSE IS THE READABILITY TEST (REV-20260908-138 F1) ----------------
# `-f` proves a path is a regular file; it does not prove it can be OPENED. The
# first implementation consumed config_section_dump through process
# substitution, where the producer's exit status is unreachable: awk's refusal
# went to stderr, the loop saw no lines, and the document went out as rc=0 with
# `"jobs":[],"count":0,"unreadable":[]` -- this verb recreating the very failure
# it was written to prevent, a host running lines while the window says there is
# no work.
#
# THE FIXTURE HAS TO BE REAL, and no single trick is portable. A mode-000 file
# is unopenable for an ordinary user (the CI runner) and readable for root and
# on Git Bash; /proc/1/mem is a regular file that refuses to open on Linux and
# does not exist elsewhere. So the route is CHOSEN BY MEASUREMENT -- the fixture
# is used only after this suite has confirmed, by trying, that opening it
# actually fails here -- and the environments that can offer neither still run
# the same assertion through a parser stubbed to fail, which is the exact
# condition the code checks.
lj_unopenable=""
printf 'x\n' > "$LJ/nieczytelny.conf"; chmod 000 "$LJ/nieczytelny.conf" 2>/dev/null
if [ -f "$LJ/nieczytelny.conf" ] && ! head -c 1 "$LJ/nieczytelny.conf" >/dev/null 2>&1; then
    lj_unopenable="$LJ/nieczytelny.conf"
elif [ -f /proc/1/mem ] && ! head -c 1 /proc/1/mem >/dev/null 2>&1; then
    lj_unopenable=/proc/1/mem
fi
chmod 644 "$LJ/nieczytelny.conf" 2>/dev/null

: > "$LJ/spool/zamkniety"
if [ -n "$lj_unopenable" ]; then
    [ "$lj_unopenable" = "$LJ/nieczytelny.conf" ] && chmod 000 "$LJ/nieczytelny.conf" 2>/dev/null
    cat > "$LJ/crontab.zamkniety" <<LJEOF
# BEGIN zfs-backup-managed (generated by gen-cron.sh -- do not hand-edit, re-run gen-cron.sh instead)
# Source: $lj_unopenable -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead
9 9 * * * /r/zfs-job.sh "t" -- /r/snapsend.sh "e" "f"
# END zfs-backup-managed
LJEOF
    lj_run --json
    lj_shut="$(cat "$WORK/lj.out")"
    chmod 644 "$LJ/nieczytelny.conf" 2>/dev/null
    if printf '%s' "$lj_shut" | grep -q '"account":"zamkniety".*"lines_in_block":1'; then
        ok "listjobs: a config that IS a regular file but cannot be opened is reported ($lj_unopenable)"
    else
        bad "listjobs: a config that is a regular file but cannot be opened is reported" "$lj_shut"
    fi
    if ! printf '%s' "$lj_shut" | sed 's/"unreadable":.*//' | grep -q 'zamkniety'; then
        ok "listjobs: ...and the failed-open block contributes no job row"
    else
        bad "listjobs: the failed-open block contributes no job row" "$lj_shut"
    fi
    # THE REST OF THE DOCUMENT SURVIVES. A refusal for one account must not cost
    # the five jobs the other account really declares.
    if printf '%s' "$lj_shut" | grep -q '"count":5'; then
        ok "listjobs: ...and the other account's five jobs are still published"
    else
        bad "listjobs: the other account's jobs survive a failed-open block" "$lj_shut"
    fi
    rm -f "$LJ/crontab.zamkniety" "$LJ/spool/zamkniety"
else
    ok "listjobs: (this environment cannot make a regular file unopenable -- the stub route below covers the same branch)"
    rm -f "$LJ/spool/zamkniety"
fi

# THE SAME BRANCH, WITHOUT DEPENDING ON THE FILESYSTEM: a parser that fails the
# way awk fails. This runs everywhere, including as root and on Git Bash, and it
# pins the actual condition the code tests -- the producer's exit status --
# rather than one way of provoking it.
lj_stub="$( export PATH="$LJ/bin:$PATH" LJX="$LJ"
            CLIENTS_DIR="$LJ/clients"
            RELATIONSHIPS_DIR="$LJ/rel"
            PEER_STATE_DIR="$LJ/peers"
            CRON_SPOOL_DIRS=("$LJ/spool")
            config_section_dump() { return 2; }
            cmd_list_jobs --json 2>/dev/null )"
if printf '%s' "$lj_stub" | grep -q '"count":0'; then
    ok "listjobs: a failed PARSE publishes no jobs -- it is not read as an empty config"
else
    bad "listjobs: a failed parse publishes no jobs" "$lj_stub"
fi
# ORDER-INDEPENDENT ON PURPOSE: the accounts come out in cron_known_accounts'
# order, and pinning "zfsbackup is the first element" made this fail while the
# behaviour was right -- both accounts WERE reported.
if printf '%s' "$lj_stub" | grep -q '"account":"zfsbackup","config":"[^"]*jobs\.conf","lines_in_block":3'; then
    ok "listjobs: ...and says which account is running how many lines it cannot explain"
else
    bad "listjobs: a failed parse names the account and its line count" "$lj_stub"
fi
# A COMPLETE DOCUMENT, not a truncated one: the same discipline REV-20260907-136
# imposed on the other readers.
case "$lj_stub" in
    *'"host":'*'"jobs":['*'"count":'*'"unreadable":['*']}') ok "listjobs: ...and the document is complete, never half-written" ;;
    *) bad "listjobs: the document is complete after a failed parse" "$lj_stub" ;;
esac



# --- A COMMENT IS NOT AN OWNERSHIP RECORD (REV-20260908-140 F1, P1) ---------
# cron permits arbitrary comments. The shared reader took the FIRST `# Source:`
# line in whatever it was handed, and four of its five callers hand it the whole
# crontab -- so a line above our block decided which config the INSTALL GUARDS
# compared against, and config B could replace the block generated from config
# A, deleting every send, prune and monitor line A described.
#
# The fixture is the reviewer's, byte for byte.
LJB="$LJ/bound"; mkdir -p "$LJB/bin"
cat > "$LJB/crontab.root" <<'LJEOF'
# Source: /tmp/want.conf -- unrelated user comment
# BEGIN zfs-backup-managed (generated)
# Source: /tmp/actual.conf -- DO NOT EDIT BY HAND, re-run gen-cron.sh instead
0 1 * * * /r/snapsend.sh tank/live tank/backup
# END zfs-backup-managed
LJEOF
cat > "$LJB/bin/crontab" <<'LJEOF'
#!/bin/sh
who=root
[ "$1" = "-u" ] && who="$2"
[ -f "$LJBX/crontab.$who" ] && cat "$LJBX/crontab.$who" || exit 1
LJEOF
chmod +x "$LJB/bin/crontab"

ljb_source() {   # -> what the shared reader derives from the WHOLE crontab
    ( export PATH="$LJB/bin:$PATH" LJBX="$LJB"
      crontab_for_target 2>/dev/null | cron_block_source )
}
if [ "$(ljb_source)" = "/tmp/actual.conf" ]; then
    ok "cronsource: a foreign '# Source:' ABOVE the block is ignored -- the block's own line decides"
else
    bad "cronsource: the foreign line above the block is ignored" "$(ljb_source)"
fi
# THE CONTROL THAT MAKES IT A DISCRIMINATOR: with the foreign line removed the
# answer must be the SAME. Without this, "always returns actual.conf" could be
# satisfied by a reader that ignores its input.
sed -i '1d' "$LJB/crontab.root"
if [ "$(ljb_source)" = "/tmp/actual.conf" ]; then
    ok "cronsource: ...and without it the answer is unchanged (the control)"
else
    bad "cronsource: unchanged without the foreign line" "$(ljb_source)"
fi
# AND A BLOCK WITH NO SOURCE LINE AT ALL yields nothing -- fail closed, so a
# caller cannot mistake a stale global comment for an ownership record.
cat > "$LJB/crontab.root" <<'LJEOF'
# Source: /tmp/want.conf -- unrelated user comment
# BEGIN zfs-backup-managed (generated)
0 1 * * * /r/snapsend.sh tank/live tank/backup
# END zfs-backup-managed
LJEOF
if [ -z "$(ljb_source)" ]; then
    ok "cronsource: a block carrying NO Source line yields nothing, never the comment above it"
else
    bad "cronsource: a block with no Source line yields nothing" "$(ljb_source)"
fi
fi   # --- koniec sekcji listjobs ---
if want showscope; then
# ============================================================================
# show-scope: WHAT IS ACTUALLY ON THE DISK (2026-09-08). Self-contained; always
# eligible, also under `--section showscope`.
#
# Screen 2 of the GUI. The engine is stubbed -- what is under test is not
# whether ZFS lists snapshots correctly, but everything between `zfs list` and
# the panel: which snapshots belong to which family, what happens to the ones
# that belong to none, and what a scope that cannot be read is reported as.
#
# The last one is the assertion that matters most. "I could not ask" rendered as
# "there is nothing here" reads, on this screen, as "you have no backups".
# ============================================================================
. "$REPO/test/harness.sh"

SS="$WORK/showscope"; rm -rf "$SS"; mkdir -p "$SS/bin"

# A scope carrying THREE populations: two declared families and one nobody here
# declared -- pvesr's. The foreign one is the reason `other` exists.
cat > "$SS/bin/zfs" <<'SSEOF'
#!/bin/sh
now=$(date +%s)
case "$*" in
  *"-t snapshot"*"hdd/dane"*)
    printf 'hdd/dane@automated_hourly_2026-09-08_06-00-01\t%s\t1048576\n' $((now-3600))
    printf 'hdd/dane@automated_hourly_2026-09-08_07-00-01\t%s\t2097152\n' $((now-600))
    printf 'hdd/dane@automated_daily_2026-09-07_01-00-01\t%s\t10485760\n' $((now-100000))
    printf 'hdd/dane@__replicate_107-0_178719__\t%s\t524288\n' $((now-7200))
    exit 0 ;;
  *"-t snapshot"*"hdd/pusty"*) exit 0 ;;
  *"-t snapshot"*"hdd/niema"*) echo "cannot open 'hdd/niema': dataset does not exist" >&2; exit 1 ;;
  *get*usedbysnapshots*) echo 13631488; exit 0 ;;
  *"-t bookmark"*"hdd/dane"*) printf 'hdd/dane#automated_hourly_2026-09-01\n'; exit 0 ;;
esac
exit 0
SSEOF
chmod +x "$SS/bin/zfs"

ss_run() {   # <args...> -> $WORK/ss.out, returns rc
    ( export PATH="$SS/bin:$PATH"
      cmd_show_scope "$@" ) >"$WORK/ss.out" 2>&1
}

ss_run hdd/dane --pattern=automated_hourly --pattern=automated_daily --json; ss_rc=$?
ss_got="$(cat "$WORK/ss.out")"

if [ "$ss_rc" -eq 0 ]; then
    ok "showscope: a readable scope exits 0"
else
    bad "showscope: a readable scope exits 0" "rc=$ss_rc: $ss_got"
fi

# THE FAMILY RULE IS THE ENGINE'S: a literal prefix. Two hourly snapshots, one
# daily -- and the counts must ADD UP to the total, which is what proves the
# buckets are disjoint rather than merely plausible.
if printf '%s' "$ss_got" | grep -q '"pattern":"automated_hourly","count":2'; then
    ok "showscope: a family is counted by literal prefix, as check-snap-age.sh matches it"
else
    bad "showscope: the hourly family is counted by prefix" "$ss_got"
fi
if printf '%s' "$ss_got" | grep -q '"pattern":"automated_daily","count":1'; then
    ok "showscope: ...and a second family does not swallow the first"
else
    bad "showscope: the daily family is counted separately" "$ss_got"
fi
# POPULATION CONTROL: 2 + 1 + 1 (other) = 4. A reader that dropped what it did
# not recognise would still satisfy both assertions above.
if printf '%s' "$ss_got" | grep -q '"total_snapshots":4'; then
    ok "showscope: every snapshot on the scope is accounted for (2 + 1 + 1 = 4)"
else
    bad "showscope: the buckets add up to the total" "$ss_got"
fi

# WHAT NOBODY DECLARED IS STILL REPORTED. pvesr's snapshot belongs to no
# requested family; hiding it is how a full pool becomes a mystery.
if printf '%s' "$ss_got" | grep -q '"other":{"pattern":"","count":1,"bytes":524288,"newest":"__replicate_107-0_178719__"'; then
    ok "showscope: a snapshot matching no requested family lands in 'other', named"
else
    bad "showscope: the foreign family lands in 'other'" "$ss_got"
fi

# BYTES ARE TWO DIFFERENT QUESTIONS and both are answered: what a family costs
# to keep (the sum of its snapshots' `used`) and what the scope's snapshots cost
# in total (the dataset's usedbysnapshots property).
if printf '%s' "$ss_got" | grep -q '"pattern":"automated_hourly","count":2,"bytes":3145728' \
   && printf '%s' "$ss_got" | grep -q '"used_by_snapshots":13631488'; then
    ok "showscope: per-family bytes and the scope's usedbysnapshots are both reported"
else
    bad "showscope: both byte answers are reported" "$ss_got"
fi
if printf '%s' "$ss_got" | grep -q '"bookmarks":1'; then
    ok "showscope: bookmarks are counted -- delsnaps -B prunes them and they outlive snapshots"
else
    bad "showscope: bookmarks are counted" "$ss_got"
fi

# AGE IS A NUMBER, not a formatted string: the front end formats, the reader
# reports. The newest hourly is 600s old in the stub; allow the seconds that
# pass while the suite runs.
ss_age=$(printf '%s' "$ss_got" | sed -n 's/.*"newest":"automated_hourly_2026-09-08_07-00-01","newest_epoch":[0-9]*,"newest_age_seconds":\([0-9]*\).*/\1/p')
if [ -n "$ss_age" ] && [ "$ss_age" -ge 600 ] && [ "$ss_age" -lt 700 ]; then
    ok "showscope: the newest snapshot's age is a number of seconds ($ss_age)"
else
    bad "showscope: the newest age is a plausible number of seconds" "got '$ss_age' from $ss_got"
fi

# THE ASSERTION THIS VERB EXISTS FOR. A scope that cannot be listed is NOT an
# empty scope, and on a detail panel the difference reads as "you have no
# backups".
ss_run hdd/niema --pattern=automated_hourly --json; ss_rc=$?
ss_gone="$(cat "$WORK/ss.out")"
if [ "$ss_rc" -ne 0 ]; then
    ok "showscope: a scope that cannot be listed exits NONZERO"
else
    bad "showscope: an unlistable scope exits nonzero" "rc=$ss_rc: $ss_gone"
fi
if printf '%s' "$ss_gone" | grep -q '"exists":false' \
   && printf '%s' "$ss_gone" | grep -q 'NOT an empty scope'; then
    ok "showscope: ...and says so in the document, not only in the exit status"
else
    bad "showscope: the unreadable document says what it is" "$ss_gone"
fi
# THE SHAPE SURVIVES THE ERROR. A front end reading other.count must not have to
# test for null first -- that is how an error page becomes a crashed page.
if printf '%s' "$ss_gone" | grep -q '"other":{"pattern":"","count":0'; then
    ok "showscope: ...and 'other' keeps its shape on the error document"
else
    bad "showscope: 'other' keeps its shape on the error document" "$ss_gone"
fi

# AN EMPTY SCOPE IS A DIFFERENT ANSWER FROM AN UNREADABLE ONE, and it is the
# discriminator for the assertion above: without it, "exists:false on failure"
# could be produced by a reader that calls everything empty.
ss_run hdd/pusty --pattern=automated_hourly --json; ss_rc=$?
ss_empty="$(cat "$WORK/ss.out")"
if [ "$ss_rc" -eq 0 ] && printf '%s' "$ss_empty" | grep -q '"exists":true' \
   && printf '%s' "$ss_empty" | grep -q '"total_snapshots":0'; then
    ok "showscope: a scope that IS readable and holds nothing is exists:true with zero -- the discriminator"
else
    bad "showscope: an empty readable scope is not an unreadable one" "rc=$ss_rc: $ss_empty"
fi

# AN EMPTY PATTERN IS REFUSED, for the reason check-snap-age.sh refuses one: it
# matches every snapshot on the scope, including somebody else's, and then
# reports a stranger's age as this family's.
if ! ss_run hdd/dane --pattern= --json && grep -q 'EMPTY --pattern' "$WORK/ss.out"; then
    ok "showscope: an empty --pattern is refused, naming why"
else
    bad "showscope: an empty --pattern is refused" "$(cat "$WORK/ss.out")"
fi

# THE TEXT FORM, for the operator with a terminal and no front end.
ss_run hdd/dane --pattern=automated_hourly --pattern=automated_daily
ss_txt="$(cat "$WORK/ss.out")"
if printf '%s' "$ss_txt" | grep -qE '^automated_hourly +2 +3145728' \
   && printf '%s' "$ss_txt" | grep -q '(other)'; then
    ok "showscope: the text form shows the same families, and names the leftovers"
else
    bad "showscope: the text form shows families and leftovers" "$ss_txt"
fi


# --- WHAT THE LAB CAUGHT AND THE STUB COULD NOT (pve10, 2026-09-08) ---------
# Two defects, both invisible to a stub that answers the same way whatever it is
# asked. They are pinned here by asserting the ARGUMENTS the reader passes and
# by a fixture built the way the pool really behaved.

SL="$SS/lab"; mkdir -p "$SL/bin"
# This stub LOGS its argv and hands back four snapshots stamped in the SAME
# SECOND -- which is what a real pool produced: `creation` has one-second
# resolution, so a recursive snapshot or a tight loop ties them all.
cat > "$SL/bin/zfs" <<'SLEOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SLZFSLOG"
case "$*" in
  *"-t snapshot"*)
    printf 'hdd/x@automated_hourly_2026-09-08_04-00-01\t1788000000\t0\n'
    printf 'hdd/x@automated_hourly_2026-09-08_07-00-01\t1788000000\t0\n'
    printf 'hdd/x@automated_hourly_2026-09-08_05-00-01\t1788000000\t0\n'
    printf 'hdd/x@automated_hourly_2026-09-08_06-00-01\t1788000000\t0\n'
    exit 0 ;;
  *get*usedbysnapshots*) echo 0; exit 0 ;;
esac
exit 0
SLEOF
chmod +x "$SL/bin/zfs"

sl_run() {   # <args...> -> $WORK/sl.out, and $SL/zfs.log holds the argv
    : > "$SL/zfs.log"
    ( export PATH="$SL/bin:$PATH" SLZFSLOG="$SL/zfs.log"
      cmd_show_scope "$@" ) >"$WORK/sl.out" 2>&1
}

# 1. `zfs list` DOES NOT RECURSE BY DEFAULT. The first implementation used an
# empty flag for --recursive and the option silently did nothing: measured on
# pve10 against a real pool, a parent with one snapshot and a child with six
# reported ONE either way. The flag is the assertion, because the answer alone
# cannot tell the two apart on a stub.
sl_run hdd/x --pattern=automated_hourly --json
if grep -q -- '-t snapshot -d 1' "$SL/zfs.log"; then
    ok "showscope: without --recursive the reader asks for THIS dataset only (-d 1)"
else
    bad "showscope: flat asks -d 1" "$(cat "$SL/zfs.log")"
fi
sl_run hdd/x --pattern=automated_hourly --recursive --json
if grep -q -- '-t snapshot -r' "$SL/zfs.log"; then
    ok "showscope: --recursive asks for descendants (-r) -- zfs list does not recurse on its own"
else
    bad "showscope: --recursive asks -r" "$(cat "$SL/zfs.log")"
fi

# 2. TIES ARE COMMON, AND THE FIRST ONE SEEN IS NOT THE NEWEST. All four
# snapshots above carry the same creation second; the panel showed 04-00-01
# while 07-00-01 existed. The NAME breaks the tie -- it carries the stamp the
# operator reads, and it sorts.
sl_run hdd/x --pattern=automated_hourly --json
sl_got="$(cat "$WORK/sl.out")"
if printf '%s' "$sl_got" | grep -q '"newest":"automated_hourly_2026-09-08_07-00-01"'; then
    ok "showscope: when creation times tie, the later NAME is the newest"
else
    bad "showscope: a creation tie is broken by name (newest)" "$sl_got"
fi
if printf '%s' "$sl_got" | grep -q '"oldest":"automated_hourly_2026-09-08_04-00-01"'; then
    ok "showscope: ...and the earlier name is the oldest, from the same tie"
else
    bad "showscope: a creation tie is broken by name (oldest)" "$sl_got"
fi


# --- THE AUXILIARY READS HAVE THEIR OWN STATUS (REV-20260908-139 F1) --------
# `0` is a valid measurement for both bookmarks and usedbysnapshots, which is
# what made the first version dangerous: a refusal was published as "no
# bookmarks" and "the snapshots occupy no space" -- two facts nobody measured,
# on the screen introduced to explain storage pressure.
#
# The discriminator is the reviewer's: the snapshot list SUCCEEDS while the two
# later reads fail, so this cannot pass by accident on the primary-failure path
# the suite already covered.
cat > "$SS/bin/zfs" <<'SSEOF'
#!/bin/sh
case "$*" in
  *"-t snapshot"*"hdd/aux"*)
    printf 'hdd/aux@automated_daily_2026-09-08_01-00-00\t1788000000\t4096\n'; exit 0 ;;
  *get*usedbysnapshots*)   [ -n "${SS_UBS_FAILS:-}" ] && { echo "permission denied" >&2; exit 1; }; echo 4096; exit 0 ;;
  *"-t bookmark"*)         [ -n "${SS_BMK_FAILS:-}" ] && { echo "permission denied" >&2; exit 1; }; printf 'hdd/aux#b1\n'; exit 0 ;;
esac
exit 0
SSEOF
chmod +x "$SS/bin/zfs"

( export PATH="$SS/bin:$PATH" SS_UBS_FAILS=1
  cmd_show_scope hdd/aux --pattern=automated_daily --json ) >"$WORK/ss.out" 2>&1
ss_ubs="$(cat "$WORK/ss.out")"
if printf '%s' "$ss_ubs" | grep -q '"used_by_snapshots":null'; then
    ok "showscope: a REFUSED usedbysnapshots read is null, never a measured zero"
else
    bad "showscope: a refused usedbysnapshots read is null" "$ss_ubs"
fi
if printf '%s' "$ss_ubs" | grep -q '"metric":"used_by_snapshots"'; then
    ok "showscope: ...and it is named in 'unavailable', with the reason"
else
    bad "showscope: the refused metric is named in unavailable" "$ss_ubs"
fi
# THE HALF THAT MUST SURVIVE: the families WERE measured, so they are published.
if printf '%s' "$ss_ubs" | grep -q '"pattern":"automated_daily","count":1' \
   && printf '%s' "$ss_ubs" | grep -q '"bookmarks":1'; then
    ok "showscope: ...while everything that WAS read is still reported (families, bookmarks)"
else
    bad "showscope: the measured half survives a partial read" "$ss_ubs"
fi

( export PATH="$SS/bin:$PATH" SS_BMK_FAILS=1
  cmd_show_scope hdd/aux --pattern=automated_daily --json ) >"$WORK/ss.out" 2>&1
ss_bmk="$(cat "$WORK/ss.out")"
# THE PIPELINE MASK: the old code counted the producer's lines with `| grep -c .`,
# so the PIPELINE's status was reported and a refusal became a count of zero.
if printf '%s' "$ss_bmk" | grep -q '"bookmarks":null'; then
    ok "showscope: a REFUSED bookmark list is null -- the producer's status, not the pipeline's"
else
    bad "showscope: a refused bookmark list is null" "$ss_bmk"
fi
if printf '%s' "$ss_bmk" | grep -q '"metric":"bookmarks"' \
   && printf '%s' "$ss_bmk" | grep -q '"used_by_snapshots":4096'; then
    ok "showscope: ...named in 'unavailable', while the metric that DID read is a number"
else
    bad "showscope: the failed metric is named and the read one is a number" "$ss_bmk"
fi

# AND THE POSITIVE CONTROL ON THE SAME FIXTURE, without which the two above
# prove only that something is null: with both reads allowed, both are numbers
# and `unavailable` is empty.
( export PATH="$SS/bin:$PATH"
  cmd_show_scope hdd/aux --pattern=automated_daily --json ) >"$WORK/ss.out" 2>&1
ss_ok="$(cat "$WORK/ss.out")"
if printf '%s' "$ss_ok" | grep -q '"bookmarks":1,"used_by_snapshots":4096,"unavailable":\[\]'; then
    ok "showscope: with both reads allowed, both are numbers and nothing is unavailable"
else
    bad "showscope: the positive control on the same fixture" "$ss_ok"
fi
fi   # --- koniec sekcji showscope ---
if want gfsshape; then

# ============================================================================
# gfsshape: THE HOST'S SHAPE, AND THE RELATIONSHIP THAT WOULD HAVE NO RETENTION
# (2026-09-08). Self-contained; always eligible, also under `--section gfsshape`.
#
# Measured on the real lab, pve10, and this is the whole reason the section
# exists: four relationships created through the one-command path were reported
# `active` while pruning NOTHING and being monitored by NOTHING. The chain, each
# link verified on the host:
#
#   an ORPHAN [template:profile__d30h24__hourly] left by a removed relationship
#     -> detect_profile_gfs scans every template in the file -> host reads FLAT
#     -> the ladder branch is skipped -> MANAGED_PRUNE_SCOPE recorded EMPTY
#     -> no local [prune:] section -> copies never pruned
#     -> and a staleness check rides the (scope,pattern) pair prune needed,
#        so no monitor either.
#
# Two changes, and each has its own controls here: the shape is decided only by
# templates a live section USES (A), and a relationship that would end up with
# no retention at all is refused instead of written (B).
# ============================================================================
. "$REPO/test/harness.sh"

GS="$WORK/gfsshape"; rm -rf "$GS"; mkdir -p "$GS"

# The lab's shape, reduced: a flat orphan nobody references, beside a live ladder.
cat > "$GS/orphan.conf" <<'GSEOF'
[defaults]
	host_label = pve10

[template:profile__d30h24__hourly]
	send_schedule  = 1 * * * *
	prune_schedule = 21 * * * *
	pattern        = automated_hourly
	retain         = -H24

[template:profile__default__standard_hourly]
	send_schedule = 1 * * * *
	prefix        = automated_hourly_

[template:profile__default__keep_hourly]
	prune_schedule = 25 * * * *
	pattern        = automated_hourly
	keep           = 24

[dataset:hdd/backups/peer/x]
	use_template = profile__default__standard_hourly

[prune:hdd/backups/peer]
	use_template = profile__default__keep_hourly
	gfs          = yes
GSEOF
# Byte-identical except that the flat template is the one a live section USES.
sed 's|use_template = profile__default__standard_hourly|use_template = profile__d30h24__hourly|' \
    "$GS/orphan.conf" > "$GS/live-flat.conf"

detect_profile_gfs "$GS/orphan.conf"
if [ "$PROFILE_GFS" -eq 1 ] && [ -z "${PROFILE_GFS_WHY:-}" ]; then
    ok "gfsshape: an ORPHAN flat template does not decide the host's shape"
else
    bad "gfsshape: an orphan flat template does not decide the shape" \
        "PROFILE_GFS=$PROFILE_GFS why=${PROFILE_GFS_WHY:-}"
fi
# THE CONTROL THAT MAKES IT A DISCRIMINATOR. Same bytes, one reference moved:
# a flat template a live section USES must still flip the host to flat, or the
# fix would have silently disabled the guard it was narrowing.
detect_profile_gfs "$GS/live-flat.conf"
if [ "$PROFILE_GFS" -eq 0 ] && [ "${PROFILE_GFS_WHY:-}" = "profile__d30h24__hourly" ]; then
    ok "gfsshape: ...but a REFERENCED one still does, and is named"
else
    bad "gfsshape: a referenced flat template flips the shape and is named" \
        "PROFILE_GFS=$PROFILE_GFS why=${PROFILE_GFS_WHY:-}"
fi
detect_profile_gfs "$GS/nie-ma-takiego.conf"
if [ "$PROFILE_GFS" -eq 1 ]; then
    ok "gfsshape: an unreadable or fresh config still answers 'ladder' (unchanged)"
else
    bad "gfsshape: fresh config answers ladder" "PROFILE_GFS=$PROFILE_GFS"
fi

# --- B: THE REFUSAL --------------------------------------------------------
# client_section_plan is driven directly: the caller's environment is what
# decides, and this pins exactly the combination that produced four
# retention-less relationships on the lab.
gs_plan() {   # <is_new> <profile> <config> -> rc, message in $WORK/gs.out
    ( PROFILE_GFS=0; PROFILE_LOADED=""
      PROFILE_GFS_WHY="profile__d30h24__hourly"
      PROFILE_ACTIVE="$2"
      PEER_SAVED_DATASETS=""
      PEER_SAVED_TARGET="hdd/backups"
      PEER_SAVED_MODE=""
      LOAD_LABEL="peer"
      client_section_plan "$3" proba "$1" ) >"$WORK/gs.out" 2>&1
}

if ! gs_plan 1 default "$GS/live-flat.conf" && grep -q 'NO RETENTION AT ALL' "$WORK/gs.out"; then
    ok "gfsshape: a LADDER profile on a FLAT host is refused at CREATE -- not written with no retention"
else
    bad "gfsshape: a ladder profile on a flat host is refused" "$(cat "$WORK/gs.out")"
fi
if grep -q 'profile__d30h24__hourly' "$WORK/gs.out"; then
    ok "gfsshape: ...and the refusal NAMES the template that made the host flat"
else
    bad "gfsshape: the refusal names the deciding template" "$(cat "$WORK/gs.out")"
fi
if grep -q 'edit-relation NAME --profile=' "$WORK/gs.out" && grep -q 'Nothing was changed' "$WORK/gs.out"; then
    ok "gfsshape: ...names the ways out, and says nothing was changed"
else
    bad "gfsshape: the refusal names the ways out" "$(cat "$WORK/gs.out")"
fi

# CONTROL 1: a FLAT profile on a flat host is the legitimate case and must pass.
# Without this the refusal could be "always refuse on a flat host".
if gs_plan 1 d30h24 "$GS/live-flat.conf"; then
    ok "gfsshape: a FLAT profile on the same flat host is NOT refused -- it prunes inside its tiers"
else
    bad "gfsshape: a flat profile on a flat host passes" "$(cat "$WORK/gs.out")"
fi
# CONTROL 2: re-activation of an EXISTING relationship must not start dying --
# REV-20260810-090 requires an installed relationship to keep re-activating.
if gs_plan 0 default "$GS/live-flat.conf"; then
    ok "gfsshape: re-activation (is_new=0) is never refused -- an installed relationship keeps working"
else
    bad "gfsshape: re-activation is not refused" "$(cat "$WORK/gs.out")"
fi
# CONTROL 3: on a LADDER host the ladder profile is the ordinary case.
if ( PROFILE_GFS=1; PROFILE_LOADED=""; PROFILE_ACTIVE=default; PEER_SAVED_DATASETS=""; PEER_SAVED_TARGET="hdd/backups"
     PEER_SAVED_MODE=""; LOAD_LABEL="peer"; client_section_plan "$GS/orphan.conf" proba 1 ) >"$WORK/gs.out" 2>&1; then
    ok "gfsshape: on a LADDER host the ladder profile passes, and plans a prune scope"
else
    bad "gfsshape: ladder profile on a ladder host passes" "$(cat "$WORK/gs.out")"
fi

# CONTROL 4: THE SAME DETECTOR, TWO INPUTS. Pointed at a HOST CONFIG only a
# template a live section uses may vote (the pve10 litter case above). Pointed
# at a PROFILE's rendered templates there are no sections at all, so under that
# rule a flat profile could never read as flat -- and migrate-profile onto a
# flat profile wrote a [prune:] with no use_template that gen-cron refused
# (96b/96m/122a went rc=1 after the 2026-09-08 change). `all` is the second
# question; this pair discriminates the two.
printf '[template:flat_hourly]
	send_schedule = 5 * * * *
	prune_schedule = 25 * * * *
' > "$GS/flat-profile.tpl"
if ( detect_profile_gfs "$GS/flat-profile.tpl"; [ "$PROFILE_GFS" = 1 ] )    && ( detect_profile_gfs "$GS/flat-profile.tpl" all; [ "$PROFILE_GFS" = 0 ] && [ "$PROFILE_GFS_WHY" = flat_hourly ] ); then
    ok "gfsshape: a sectionless PROFILE file reads LADDER as a host config (litter rule) and FLAT with 'all' (candidate list) -- the migrate-profile input"
else
    bad "gfsshape: detect_profile_gfs 'all' mode for a profile file" "$(detect_profile_gfs "$GS/flat-profile.tpl" all; echo "all: $PROFILE_GFS/$PROFILE_GFS_WHY")"
fi

# --- THE LADDER'S SCOPE: WHAT THIS RELATIONSHIP LANDS, NOT WHAT THE PEER OWNS ---
#
# Measured on pve10, 2026-09-08, right after the fix above started producing
# ladders at all: the FIRST relationship activated took [prune:<TARGET>/<peer>]
# -- the peer's whole subtree -- and the coverage guard then refused the other
# three siblings on their own re-activation, correctly:
#
#   'hdd/backups/192.168.28.99/hdd/lab/ct-201' overlaps
#   'hdd/backups/192.168.28.99', already owned by relationship 'lab-vm101'
#
# Three live relationships that could no longer be re-activated. Backup now
# writes one [prune:] per landing path, the way sync has since REV-033 slice 8.
GSS="$WORK/gfsscope"; rm -rf "$GSS"; mkdir -p "$GSS"

gss_head() {   # <config> -- defaults + the two templates every fixture needs
    cat > "$1" <<'GSSEOF'
[defaults]
	host_label = pve10

[template:profile__default__standard_hourly]
	send_schedule = 1 * * * *
	prefix        = automated_hourly_

[template:profile__default__keep_hourly]
	prune_schedule = 25 * * * *
	pattern        = automated_hourly
	keep           = 24
GSSEOF
}
gss_dataset() {   # <config> <landing path> <owner>
    printf '\n[dataset:%s]\n\t# managed-by: zfs-backup.sh client=%s\n\tuse_template = profile__default__standard_hourly\n' "$2" "$3" >> "$1"
}
gss_prune() {     # <config> <scope> <owner>
    printf '\n[prune:%s]\n\t# managed-by: zfs-backup.sh client=%s\n\tuse_template = profile__default__keep_hourly\n\tgfs          = yes\n' "$2" "$3" >> "$1"
}
gss_plan() {   # <is_new> <config> <name> <mode> <recorded prune scope> <src dataset>...
    local isnew="$1" cfg="$2" nm="$3" mode="$4" rec="$5"; shift 5
    ( PROFILE_GFS=1; PROFILE_LOADED=""
      PROFILE_ACTIVE=""
      MANAGED_DATASETS=""
      MANAGED_PRUNE_SCOPE="$rec"
      PEER_SAVED_DATASETS="$*"
      PEER_SAVED_TARGET="hdd/backups"
      PEER_SAVED_MODE="$mode"
      LOAD_LABEL="192.168.28.99"
      client_section_plan "$cfg" "$nm" "$isnew" >/dev/null 2>&1
      printf 'scope=[%s] legacy=[%s] gen=%s\n' \
             "$PLAN_PRUNE_SCOPE" "${PLAN_PRUNE_LEGACY:-}" "$PLAN_PRUNE_NEEDS_GEN" )
}

# 1. A NEW relationship never plans a ladder at the peer root.
gss_head "$GSS/fresh.conf"
R1=$(gss_plan 1 "$GSS/fresh.conf" lab-vm101 "" "" hdd/lab/vm-101)
if [ "$R1" = "scope=[hdd/backups/192.168.28.99/hdd/lab/vm-101] legacy=[] gen=1" ]; then
    ok "gfsscope: a new relationship scopes its ladder to its OWN landing path"
else
    bad "gfsscope: new relationship scopes to its landing path" "$R1"
fi

# 2. THE DEFECT ITSELF: two relationships pulling from the SAME peer must not
#    plan scopes that swallow one another. This is the assertion that would
#    have failed on 2026-09-08, and it is checked with path_overlaps -- the
#    same predicate the coverage guard refuses on -- rather than by eyeballing
#    the strings.
gss_head "$GSS/two.conf"
gss_dataset "$GSS/two.conf" hdd/backups/192.168.28.99/hdd/lab/vm-101 lab-vm101
gss_dataset "$GSS/two.conf" hdd/backups/192.168.28.99/hdd/lab/ct-201 lab-ct201
S_A=$(gss_plan 1 "$GSS/two.conf" lab-vm101 "" "" hdd/lab/vm-101)
S_B=$(gss_plan 1 "$GSS/two.conf" lab-ct201 "" "" hdd/lab/ct-201)
A_SCOPE=$(printf '%s' "$S_A" | sed -n 's/^scope=\[\([^]]*\)\].*/\1/p')
B_SCOPE=$(printf '%s' "$S_B" | sed -n 's/^scope=\[\([^]]*\)\].*/\1/p')
if [ -n "$A_SCOPE" ] && [ -n "$B_SCOPE" ] \
   && ! path_overlaps "$A_SCOPE" "$B_SCOPE" && ! path_overlaps "$B_SCOPE" "$A_SCOPE"; then
    ok "gfsscope: two relationships to the SAME peer plan DISJOINT ladders -- neither can lock the other out"
else
    bad "gfsscope: sibling relationships plan disjoint ladders" "A=$A_SCOPE B=$B_SCOPE"
fi
# ...and the positive control for that predicate: the OLD scope really did
# overlap, so the assertion above is discriminating and not vacuously true.
if path_overlaps "hdd/backups/192.168.28.99" "$B_SCOPE"; then
    ok "gfsscope: ...while the old peer-root scope DID swallow the sibling (control)"
else
    bad "gfsscope: the old peer-root scope overlaps the sibling" "B=$B_SCOPE"
fi

# 3. MIGRATION: a relationship carrying the old peer-root ladder is told to
#    drop it, in the same transaction that writes the replacements.
gss_head "$GSS/legacy.conf"
gss_dataset "$GSS/legacy.conf" hdd/backups/192.168.28.99/hdd/lab/vm-101 lab-vm101
gss_prune   "$GSS/legacy.conf" hdd/backups/192.168.28.99 lab-vm101
R3=$(gss_plan 0 "$GSS/legacy.conf" lab-vm101 "" hdd/backups/192.168.28.99 hdd/lab/vm-101)
if [ "$R3" = "scope=[hdd/backups/192.168.28.99/hdd/lab/vm-101] legacy=[hdd/backups/192.168.28.99] gen=1" ]; then
    ok "gfsscope: re-activation names the old peer-root ladder for removal and regenerates"
else
    bad "gfsscope: re-activation migrates off the peer-root ladder" "$R3"
fi

# 4. CONTROL: the same peer-root ladder owned by SOMEBODY ELSE is not ours to
#    delete. Without this, 'legacy' could be "whatever sits at the peer root".
gss_head "$GSS/foreign.conf"
gss_dataset "$GSS/foreign.conf" hdd/backups/192.168.28.99/hdd/lab/vm-101 lab-vm101
gss_prune   "$GSS/foreign.conf" hdd/backups/192.168.28.99 lab-ktos-inny
R4=$(gss_plan 0 "$GSS/foreign.conf" lab-vm101 "" "" hdd/lab/vm-101)
if printf '%s' "$R4" | grep -q 'legacy=\[\]'; then
    ok "gfsscope: ...but a peer-root ladder owned by ANOTHER relationship is left alone"
else
    bad "gfsscope: a foreign peer-root ladder is not removed" "$R4"
fi

# 5. REV-20260809-089 KEPT: an unchanged relationship already in the new shape
#    is left entirely alone -- its retention is NOT re-derived from today's
#    profile. This is the property the old single-ladder shape existed to give,
#    and the one that actually mattered.
gss_head "$GSS/settled.conf"
gss_dataset "$GSS/settled.conf" hdd/backups/192.168.28.99/hdd/lab/vm-101 lab-vm101
gss_prune   "$GSS/settled.conf" hdd/backups/192.168.28.99/hdd/lab/vm-101 lab-vm101
R5=$(gss_plan 0 "$GSS/settled.conf" lab-vm101 "" "" hdd/lab/vm-101)
if [ "$R5" = "scope=[hdd/backups/192.168.28.99/hdd/lab/vm-101] legacy=[] gen=0" ]; then
    ok "gfsscope: an already-migrated relationship re-activates with NOTHING regenerated (REV-089)"
else
    bad "gfsscope: settled relationship regenerates nothing" "$R5"
fi

# 6. SYNC IS UNTOUCHED: its scopes are the source datasets themselves, and it
#    has no peer root to migrate off.
gss_head "$GSS/sync.conf"
R6=$(gss_plan 1 "$GSS/sync.conf" lab-sync sync "" tank/a tank/b)
if [ "$R6" = "scope=[tank/a tank/b] legacy=[] gen=1" ]; then
    ok "gfsscope: sync mode is unchanged -- one ladder per source dataset, no legacy"
else
    bad "gfsscope: sync mode unchanged" "$R6"
fi

# 6b. REV-20260909-141: THE MIGRATION CARRIES THE INSTALLED POLICY, not the
#     profile's. The reviewer's fixture: a legacy peer-root ladder whose
#     gfs_pattern (automated_hourly) is NARROWER than the active profile's
#     (automated_). After re-activation the peer-root section is gone, the
#     per-landing one exists, and the REAL gen-cron.sh renders the delete line
#     with the installed pattern -- not the profile's. Judged on the generated
#     command, because that is what the engine is handed.
GSM="$WORK/gfsmigrate"; rm -rf "$GSM"; mkdir -p "$GSM/prof"
mkprof_copy "$GSM/prof"
gsm_emit() {   # <conf> <is_new> -> rc; output in $WORK/gsm.out
    ( ssh() { return 0; }
      load_ssh_opts() { LOAD_SSH_OPTS=(); }
      PROFILE_ROOT="$GSM" PROFILE_ACTIVE=prof PROFILE_LOADED="" \
      PEER_SAVED_MODE=backup PEER_SAVED_TARGET="tank/backups" LOAD_LABEL=pve9 \
      LOAD_ACCOUNT=zfsbackup LOAD_HOST=10.9.9.1 LOAD_FLAGS="-K /dev/null" \
      PEER_SAVED_DATASETS="rpool/data" PROFILE_GFS=1 \
      MANAGED_DATASETS="" MANAGED_PRUNE_SCOPE="" \
      emit_client_sections "$1" c9 "$2" ) >"$WORK/gsm.out" 2>&1
}
# The REAL consumer, the way section 89 crosses that boundary: emit_client_sections
# writes only the relationship's sections; [defaults] and the rendered templates
# are ensure_cron_config's job in the flow, so they are composed here.
( . "$REPO/lib-profile.sh"
  _t=$(mktemp); _d=$(mktemp); _p=$(mktemp); _e=$(mktemp); _L=$(mktemp)
  bash "$REPO/gen-cron.sh" --dump-tier-letters > "$_L"
  profile_split_one_file "$GSM/prof.conf" "$_t" "$_d" "$_p" "$_e"
  profile_render_templates "$_t" prof "$GSM/tpl.conf" "" "$_L" ) || true
gsm_render() {   # <sections config> -> the delsnaps -G line(s) the REAL gen-cron.sh renders
    { printf '[defaults]\n\thost_label = gsm\n\n'; cat "$GSM/tpl.conf"; printf '\n'; cat "$1"; } > "$GSM/cand.conf"
    bash "$REPO/gen-cron.sh" -c "$GSM/cand.conf" 2>"$GSM/cand.err" | grep 'delsnaps.sh -G'
}
# CREATE once, through the real path.
GSMC="$GSM/backup.conf"; : > "$GSMC"
gsm_emit "$GSMC" 1 || bad "gfsmigrate: fixture CREATE" "$(cat "$WORK/gsm.out")"
# Now REWRITE it into the legacy shape the reviewer supplied: the per-landing
# ladder becomes the peer-root ladder, with an admin's narrower pattern and a
# custom schedule -- policy that differs from the profile on every field that
# can differ.
python_free_rewrite() {
    awk '
        # A legacy install predates prune_foreign (U4, 2026-10-06): the fresh
        # emit carries it, the shape this fixture stands for never did.
        /^\tprune_foreign[ \t]*=/ { next }
        /^\[prune:tank\/backups\/pve9\/rpool\/data\]$/ { print "[prune:tank/backups/pve9]"; inl = 1; next }
        /^\[/ { inl = 0 }
        inl && /^\tgfs_pattern[ \t]*=/   { print "\tgfs_pattern  = automated_hourly"; next }
        inl && /^\tprune_schedule[ \t]*=/ { print "\tprune_schedule = 13 3 * * *"; next }
        inl && /^\trecursive[ \t]*=/      { print "\trecursive    = yes"; next }
        { print }
    ' "$GSMC" > "$GSMC.new" && mv "$GSMC.new" "$GSMC"
}
python_free_rewrite
gsm_before=$(gsm_render "$GSMC")
if grep -qxF '[prune:tank/backups/pve9]' "$GSMC" && grep -q 'gfs_pattern  = automated_hourly' "$GSMC" \
        && printf '%s' "$gsm_before" | grep -q '"tank/backups/pve9" "automated_hourly"'; then
    ok "gfsmigrate: fixture -- a VALID legacy peer-root ladder with policy that differs from the profile (control: the real gen-cron.sh renders it)"
else
    bad "gfsmigrate: fixture is a valid legacy ladder" "rendered: $gsm_before" "$(cat "$GSM/cand.err")" "$(cat "$GSMC")"
fi
# THE RE-ACTIVATION -- the reviewer's exact call shape: existing relationship.
gsm_emit "$GSMC" 0; gsm_rc=$?
gsm_after=$(gsm_render "$GSMC")
if [ "$gsm_rc" -eq 0 ] && ! grep -qxF '[prune:tank/backups/pve9]' "$GSMC" \
        && grep -qxF '[prune:tank/backups/pve9/rpool/data]' "$GSMC"; then
    ok "gfsmigrate: re-activation rc=0, the peer-root section is gone, the per-landing one exists"
else
    bad "gfsmigrate: migration shape" "rc=$gsm_rc" "$(cat "$WORK/gsm.out")" "$(cat "$GSMC")"
fi
# THE DISCRIMINATOR: the installed pattern is what the engine is handed.
if printf '%s' "$gsm_after" | grep -q '"tank/backups/pve9/rpool/data" "automated_hourly"' \
        && ! printf '%s' "$gsm_after" | grep 'tank/backups/pve9/rpool/data' | grep -q '"automated_" '; then   # judged on the TARGET line; the remote source prune legitimately carries the profile's automated_
    ok "gfsmigrate: the REAL gen-cron.sh renders the migrated ladder with the INSTALLED gfs_pattern (automated_hourly), not the profile's (automated_)"
else
    bad "gfsmigrate: installed gfs_pattern survives the migration in the rendered command" "before: $gsm_before" "after:  $gsm_after"
fi
if printf '%s' "$gsm_after" | grep -q '^13 3 \* \* \* '; then
    ok "gfsmigrate: ...and the installed prune_schedule survives too (not re-staggered from the profile)"
else
    bad "gfsmigrate: installed prune_schedule survives" "$gsm_after"
fi
if grep -A12 '^\[prune:tank/backups/pve9/rpool/data\]' "$GSMC" | grep -q 'recursive    = no' \
        && grep -A12 '^\[prune:tank/backups/pve9/rpool/data\]' "$GSMC" | grep -q 'notify       = c9-data'; then
    ok "gfsmigrate: only the topology-owned lines are recomputed for the new path (recursive, notify)"
else
    bad "gfsmigrate: topology lines recomputed" "$(grep -A12 '^\[prune:tank/backups/pve9/rpool/data\]' "$GSMC")"
fi
# POSITIVE CONTROL: the same migration with policy EQUAL to the profile's must
# still produce a section the profile would have produced -- proving the
# assertion above discriminates on the pattern, not on the migration itself.
GSMD="$GSM/same.conf"; : > "$GSMD"
gsm_emit "$GSMD" 1
awk '/^\tprune_foreign[ \t]*=/ { next }   # a legacy install predates the field (U4)
     /^\[prune:tank\/backups\/pve9\/rpool\/data\]$/ { print "[prune:tank/backups/pve9]"; next } { print }' "$GSMD" > "$GSMD.new" && mv "$GSMD.new" "$GSMD"
gsm_emit "$GSMD" 0; gsm_drc=$?
gsm_dafter=$(gsm_render "$GSMD")
if [ "$gsm_drc" -eq 0 ] && printf '%s' "$gsm_dafter" | grep -q '"tank/backups/pve9/rpool/data" "automated_" '; then
    ok "gfsmigrate: control -- an unchanged installed policy migrates to the same command the profile gives"
else
    bad "gfsmigrate: control with unchanged policy" "rc=$gsm_drc" "$gsm_dafter"
fi
# FAIL CLOSED: a legacy header the planner names but whose body cannot be read
# back must refuse, never fall back to the profile.
GSME="$GSM/empty.conf"; cp "$GSMC" "$GSME"
awk '/^\[prune:tank\/backups\/pve9\/rpool\/data\]$/ { print "[prune:tank/backups/pve9]"; print "\t# managed-by: zfs-backup.sh client=c9"; skip = 1; next } /^\[/ { skip = 0 } !skip { print }' "$GSME" > "$GSME.new" && mv "$GSME.new" "$GSME"
gsm_emit "$GSME" 0; gsm_erc=$?
if [ "$gsm_erc" -ne 0 ] && grep -q 'could not be read back' "$WORK/gsm.out"; then
    ok "gfsmigrate: a legacy ladder with no readable policy REFUSES the migration instead of re-deriving from the profile"
else
    bad "gfsmigrate: empty legacy body refuses" "rc=$gsm_erc" "$(cat "$WORK/gsm.out")"
fi

# 7. THE FIFTH EXEMPTION on the clobber guard. Migrating off the peer-root
#    ladder genuinely DROPS coverage, so assert_target_block_not_clobbered is
#    right to refuse it -- it did, on pve10, with "2 job line(s) would be
#    DELETED". These lines are the real ones, copied off that host.
GSL_OLD='44 * * * * /r/zfs-job.sh "pve10 gfs prune (lab-vm101)" --log=/r/cron.log -- /r/delsnaps.sh -G -R -L lab-vm101 -P "__replicate_:2" "hdd/backups/192.168.28.99" "automated_" -H24 -D7 -W4 -M12'
GSL_NEW='44 * * * * /r/zfs-job.sh "pve10 gfs prune (lab-vm101-vm-101)" --log=/r/cron.log -- /r/delsnaps.sh -G -R -L lab-vm101 -P "__replicate_:2" "hdd/backups/192.168.28.99/hdd/lab/vm-101" "automated_" -H24 -D7 -W4 -M12'
GSL_SIB='44 * * * * /r/zfs-job.sh "pve10 gfs prune (lab-ct201-ct-201)" --log=/r/cron.log -- /r/delsnaps.sh -G -R -L lab-ct201 -P "__replicate_:2" "hdd/backups/192.168.28.99/hdd/lab/ct-201" "automated_" -H24 -D7 -W4 -M12'

if ( PRUNE_SCOPE_MIGRATED="hdd/backups/192.168.28.99"
     printf '%s\n' "$GSL_NEW" | line_scope_narrowed_by_migration "$GSL_OLD" ); then
    ok "gfsscope: the clobber guard excuses the peer-root ladder REPLACED by its own narrower one"
else
    bad "gfsscope: the migrated ladder is excused" "not excused"
fi
# CONTROL A: without a migration planned this run, nothing is excused -- the
# guard must still refuse. This is what stops the exemption from being a
# permanent hole.
if ! ( PRUNE_SCOPE_MIGRATED=""
       printf '%s\n' "$GSL_NEW" | line_scope_narrowed_by_migration "$GSL_OLD" ); then
    ok "gfsscope: ...and excuses NOTHING when this run planned no migration"
else
    bad "gfsscope: no migration planned means no exemption" "excused anyway"
fi
# CONTROL B: a ladder that simply VANISHED is not excused. Without this the
# exemption would launder exactly the loss the guard exists to catch.
if ! ( PRUNE_SCOPE_MIGRATED="hdd/backups/192.168.28.99"
       printf '%s\n' "" | line_scope_narrowed_by_migration "$GSL_OLD" ); then
    ok "gfsscope: ...and a ladder that vanished with no replacement is still refused"
else
    bad "gfsscope: a vanished ladder is refused" "excused"
fi
# CONTROL C: a SIBLING's ladder under the same scope does not excuse this
# relationship's loss -- the replacement has to be ours (-L).
if ! ( PRUNE_SCOPE_MIGRATED="hdd/backups/192.168.28.99"
       printf '%s\n' "$GSL_SIB" | line_scope_narrowed_by_migration "$GSL_OLD" ); then
    ok "gfsscope: ...and another relationship's ladder does not excuse ours"
else
    bad "gfsscope: a sibling's ladder does not excuse ours" "excused"
fi
fi   # --- koniec sekcji gfsshape ---
if want jobstats; then
# ============================================================================
# jobstats: THE MAIL'S NUMBERS AS A CONTRACT (2026-09-11)
# Owner: "czasy jak w raporcie mailowym" and "jak w digescie -- spojnie z tym
# co przychodzi na mailu". So the test has two halves: the awk text is the
# digest's, byte for byte (twins), and the JSON over a REAL production log
# and a REAL snapshot table (pve2, captured 2026-09-11) says what the mail
# would say. The captures are not hand-written: a hand-written log would agree
# with the parser by definition.
# ============================================================================
JS="$WORK/jobstats"; rm -rf "$JS"; mkdir -p "$JS/bin"
CAP="$REPO/test/realshape/captures"
twin() {   # <file> <name> -> the awk text between the twin markers
    awk -v n="$2" '$0 ~ ("--- twin: " n " ") { on = 1; next } $0 ~ ("--- twin end: " n " ") { on = 0 } on' "$1" \
        | sed -e '1d' -e '$d' -e 's/^        //'
}
for tw in run-rows ds-rows; do
    a=$(twin "$ZFSBACKUP" "$tw"); b=$(twin "$REPO/hostscripts/alert-digest.sh" "$tw")
    if [ -n "$a" ] && [ "$a" = "$b" ]; then
        ok "jobstats: the '$tw' awk is the digest's, byte for byte (twins pinned)"
    else
        bad "jobstats: '$tw' twin drifted" "$(diff <(printf '%s\n' "$a") <(printf '%s\n' "$b") | head -20)"
    fi
done
# the zfs stub replays the captured table; the window is pinned by faking "today"
# through the capture's own dates: the log spans 2026-09-09..11, so --days large
# enough to cover it from the real today makes the window irrelevant to the
# assertions below, which count what the capture holds.
printf '#!/bin/sh\ncat "%s"\n' "$CAP/zfs-snapshots.pve2-written.txt" > "$JS/bin/zfs"; chmod +x "$JS/bin/zfs"
js_run() { ( PATH="$JS/bin:$PATH" ZFS_CRON_LOGS="$CAP/cron-log.pve2-2days.txt" bash "$ZFSBACKUP" job-stats --json "$@" ) 2>"$JS/err"; }
JSOUT=$(js_run --days=3650)
if printf '%s' "$JSOUT" | "$PY_OR_PYTHON" -c 'import sys,json; json.load(sys.stdin)' 2>/dev/null; then
    ok "jobstats: the output is valid JSON over a real production log and snapshot table"
else
    bad "jobstats: valid JSON" "$JSOUT" "$(cat "$JS/err")"
fi
# EVENTS (2026-10-08, owner "rob 1 i 2"): what a run DISCARDED (P-0) and why
# its newest run FAILED, per job label. The engine's stderr sits before the
# job's END line; another job's BEGIN can land inside it and must not cut it.
D=$(date +%Y-%m-%d)
cat > "$JS/ev.log" <<EVLOG
${D}T10:31:00+02:00 ZFS-JOB BEGIN pve10 hourly backup (ev-a)
${D} 10:31:05 - Mirror copy (no running guest on that path) 'hdd/lab/a' follows its source -- discarding 1 snapshot(s) after @s1 that the source no longer has: p0manual (zfs recv -F)
${D}T10:31:06+02:00 ZFS-JOB END pve10 hourly backup (ev-a) rc=0
${D}T10:32:00+02:00 ZFS-JOB BEGIN pve10 hourly backup (ev-b)
${D} 10:32:01 - Processing: x
${D}T10:32:02+02:00 ZFS-JOB BEGIN pve10 hourly backup (ev-c)
${D} 10:32:03 - Refusing 'hdd/lab/b': it is the disk of guest 901, which is currently RUNNING.
${D}T10:32:04+02:00 ZFS-JOB END pve10 hourly backup (ev-b) rc=1
${D}T10:32:05+02:00 ZFS-JOB END pve10 hourly backup (ev-c) rc=75
EVLOG
EVOUT=$( ( PATH="$JS/bin:$PATH" ZFS_CRON_LOGS="$JS/ev.log" bash "$ZFSBACKUP" job-stats --json ) 2>"$JS/err")
got=$(printf '%s' "$EVOUT" | "$PY_OR_PYTHON" -c '
import sys,json; d=json.load(sys.stdin); e={x["label"]: x for x in d["events"]}
print(e["hourly backup (ev-a)"]["discard"]); print(e["hourly backup (ev-b)"]["error"]); print(e["hourly backup (ev-b)"]["discard"] == "")
print("hourly backup (ev-c)" in e)' 2>&1 | tr -d '\r')
want="hdd/lab/a: 1 snapshot(s) after @s1 that the source no longer has: p0manual
Refusing 'hdd/lab/b': it is the disk of guest 901, which is currently RUNNING.
True
False"
if [ "$got" = "$want" ]; then
    ok "jobstats: events -- what a run discarded (copy: text, the count kept), why the newest run failed (an interleaved BEGIN does not cut it), and rc=75 (lock skip) is no event"
else
    bad "jobstats: events" "$(diff <(printf '%s\n' "$want") <(printf '%s\n' "$got"))" "$(cat "$JS/err")"
fi
# RUNS ONE BY ONE (--runs=HOURS, the GUI's Przebiegi, 2026-10-27): every END of the last
# HOURS with its BEGIN, rc and -- for a failure only -- the engine's error line; a BEGIN
# without END is a run in progress (rc -1); an END older than HOURS is left out; without
# --runs the field is absent. Times are made on this host, so they share its offset.
rt() { date -Is -d "-$1 minutes"; }
cat > "$JS/runs.log" <<RLOG
$(rt 300) ZFS-JOB BEGIN pve10 hourly backup (rn-old)
$(rt 299) ZFS-JOB END pve10 hourly backup (rn-old) rc=0
$(rt 40) ZFS-JOB BEGIN pve10 hourly backup (rn-ok)
$(rt 39) ZFS-JOB END pve10 hourly backup (rn-ok) rc=0
$(rt 30) ZFS-JOB BEGIN pve10 hourly backup (rn-bad)
$(date '+%Y-%m-%d %H:%M:%S' -d '-30 minutes') - Refusing 'hdd/lab/b': it is the disk of guest 901, which is currently RUNNING.
$(rt 29) ZFS-JOB END pve10 hourly backup (rn-bad) rc=1
$(rt 20) ZFS-JOB BEGIN pve10 hourly backup (rn-skip)
$(rt 20) ZFS-JOB END pve10 hourly backup (rn-skip) rc=75
$(rt 5) ZFS-JOB BEGIN pve10 hourly backup (rn-now)
$(rt 4) ZFS-JOB BEGIN pve10 replica copy (rn-dead)
RLOG
# U167: the process list -- pid 1, a live zfs-job.sh for rn-now, nothing for rn-dead.
JPR="$JS/proc"; mkdir -p "$JPR/1" "$JPR/4242" "$JPR/77"
printf 'init\0' > "$JPR/1/cmdline"
printf '/bin/bash\0/root/scripts/zfs-snapshot-all/zfs-job.sh\0--detail=8\0pve10 hourly backup (rn-now)\0--\0/x/snapsend.sh\0' > "$JPR/4242/cmdline"
printf '/bin/sleep\0pve10 replica copy (rn-dead)\0' > "$JPR/77/cmdline"
RNOUT=$( ( PATH="$JS/bin:$PATH" JOB_PROC_ROOT="$JPR" ZFS_CRON_LOGS="$JS/runs.log" bash "$ZFSBACKUP" job-stats --json --runs=2 ) 2>"$JS/err")
: > "$JPR/1/cmdline"
RNH=$( ( PATH="$JS/bin:$PATH" JOB_PROC_ROOT="$JPR" ZFS_CRON_LOGS="$JS/runs.log" bash "$ZFSBACKUP" job-stats --json --runs=2 ) 2>/dev/null)
rnh=$(printf '%s' "$RNH" | "$PY_OR_PYTHON" -c 'import sys,json; r={x["label"]: x["rc"] for x in json.load(sys.stdin)["runs"]}; print(r["hourly backup (rn-now)"], r["replica copy (rn-dead)"])' 2>&1 | tr -d '\r')
if [ "$rnh" = "-1 -1" ]; then
    ok "jobstats --runs U167: process list unreadable (hidepid) -> an open start stays running, never called interrupted"
else
    bad "jobstats --runs U167 hidepid" "$rnh"
fi
RN0=$( ( PATH="$JS/bin:$PATH" ZFS_CRON_LOGS="$JS/runs.log" bash "$ZFSBACKUP" job-stats --json ) 2>/dev/null)
got=$(printf '%s' "$RNOUT" | "$PY_OR_PYTHON" -c '
import sys,json; d=json.load(sys.stdin); r={x["label"]: x for x in d["runs"]}
print(d["runs_hours"], sorted(r))
print(r["hourly backup (rn-ok)"]["rc"], r["hourly backup (rn-ok)"]["error"] == "", bool(r["hourly backup (rn-ok)"]["start"]) and r["hourly backup (rn-ok)"]["end"] > r["hourly backup (rn-ok)"]["start"])
print(r["hourly backup (rn-bad)"]["rc"], r["hourly backup (rn-bad)"]["error"])
print(r["hourly backup (rn-skip)"]["rc"], r["hourly backup (rn-skip)"]["error"] == "")
print(r["hourly backup (rn-now)"]["rc"], r["hourly backup (rn-now)"]["end"] == "")
print(r["replica copy (rn-dead)"]["rc"], r["replica copy (rn-dead)"]["end"] == "")' 2>&1 | tr -d '\r')
want="2 ['hourly backup (rn-bad)', 'hourly backup (rn-now)', 'hourly backup (rn-ok)', 'hourly backup (rn-skip)', 'replica copy (rn-dead)']
0 True True
1 Refusing 'hdd/lab/b': it is the disk of guest 901, which is currently RUNNING.
75 True
-1 True
-2 True"
has_runs=$(printf '%s' "$RN0" | "$PY_OR_PYTHON" -c 'import sys,json; print("runs" in json.load(sys.stdin))' 2>&1 | tr -d '\r')
if [ "$got" = "$want" ] && [ "$has_runs" = False ]; then
    ok "jobstats --runs: each run with start/end/rc, the error only for a failure, rc=75 plain, a BEGIN without END running (rc -1) or, with no live zfs-job.sh of that label, interrupted (rc -2, U167), older than the window left out, absent without --runs"
else
    bad "jobstats --runs" "$(diff <(printf '%s\n' "$want") <(printf '%s\n' "$got"))" "without --runs: runs present=$has_runs" "$(cat "$JS/err")"
fi
# #33 (pve0 2026-11-25): a first copy started two days ago, the media gate skipping (rc 75) at
# every cron slot since. Its open start is older than the window AND older than the skip's END:
# running only while a live zfs-job.sh carries the label; otherwise -- and with an unreadable
# process list -- left out, as before.
cat > "$JS/runs33.log" <<RLOG
$(rt 200) ZFS-JOB BEGIN pve10 replica copy (rp-live)
$(rt 200) ZFS-JOB BEGIN pve10 replica copy (rp-gone)
$(rt 60) ZFS-JOB BEGIN pve10 replica copy (rp-live)
$(rt 60) ZFS-JOB END pve10 replica copy (rp-live) rc=75
$(rt 60) ZFS-JOB BEGIN pve10 replica copy (rp-gone)
$(rt 60) ZFS-JOB END pve10 replica copy (rp-gone) rc=75
$(rt 50) ZFS-JOB BEGIN pve10 replica copy (rp-in)
$(rt 30) ZFS-JOB BEGIN pve10 replica copy (rp-in)
$(rt 30) ZFS-JOB END pve10 replica copy (rp-in) rc=75
RLOG
J33="$JS/proc33"; mkdir -p "$J33/1" "$J33/501" "$J33/502"
printf 'init\0' > "$J33/1/cmdline"
printf '/bin/bash\0/root/scripts/zfs-snapshot-all/zfs-job.sh\0pve10 replica copy (rp-live)\0--log=/x\0' > "$J33/501/cmdline"
printf '/bin/bash\0/root/scripts/zfs-snapshot-all/zfs-job.sh\0pve10 replica copy (rp-in)\0--log=/x\0' > "$J33/502/cmdline"
r33() { ( PATH="$JS/bin:$PATH" JOB_PROC_ROOT="$J33" ZFS_CRON_LOGS="$JS/runs33.log" bash "$ZFSBACKUP" job-stats --json --runs=2 ) 2>"$JS/err" \
    | "$PY_OR_PYTHON" -c '
import sys,json; rs=json.load(sys.stdin)["runs"]
for x in sorted(rs, key=lambda x: (x["label"], x["start"])): print(x["label"], x["rc"], x["end"] == "")' 2>&1 | tr -d '\r'; }
got=$(r33); : > "$J33/1/cmdline"; goth=$(r33)
want="replica copy (rp-gone) 75 False
replica copy (rp-in) -1 True
replica copy (rp-in) 75 False
replica copy (rp-live) -1 True
replica copy (rp-live) 75 False"
wanth="replica copy (rp-gone) 75 False
replica copy (rp-in) 75 False
replica copy (rp-live) 75 False"
if [ "$got" = "$want" ] && [ "$goth" = "$wanth" ]; then
    ok "jobstats --runs #33: an open start older than the window or than a later skip END is running while a live zfs-job.sh carries its label; without one, or with the process list unreadable, it is left out"
else
    bad "jobstats --runs #33" "$(diff <(printf '%s\n' "$want") <(printf '%s\n' "$got"))" "hidepid: $(diff <(printf '%s\n' "$wanth") <(printf '%s\n' "$goth"))" "$(cat "$JS/err")"
fi
if ! bash "$ZFSBACKUP" job-stats --json --runs=x >/dev/null 2>"$JS/err" && grep -q 'count of hours' "$JS/err"; then
    ok "jobstats --runs: a non-number is refused"
else
    bad "jobstats --runs=x" "$(cat "$JS/err")"
fi
# OVERLAPPING RUNS OF ONE LINE (lab, 2026-11-07, pas1): a second start of the same label
# while the first still holds the lock exits 75 at once, so its END comes FIRST. The
# parser kept one BEGIN per label: the second BEGIN overwrote the first, END rc=75 took
# it, and the real 2-minute run lost its start -- Runs showed no duration and the job
# table counted the skip as a failure. Ends pair with the NEWEST open start; rc 75 is
# a skip, not a failure. A start a reboot killed (rt 15, no END) stays under them and
# must not read as a run in progress.
cat > "$JS/ov.log" <<OVLOG
$(rt 15) ZFS-JOB BEGIN pve10 hourly backup (rn-ov)
$(rt 10) ZFS-JOB BEGIN pve10 hourly backup (rn-ov)
$(rt 9) ZFS-JOB BEGIN pve10 hourly backup (rn-ov)
$(rt 9) ZFS-JOB END pve10 hourly backup (rn-ov) rc=75
$(rt 8) ZFS-JOB END pve10 hourly backup (rn-ov) rc=0
OVLOG
OVOUT=$( ( PATH="$JS/bin:$PATH" ZFS_CRON_LOGS="$JS/ov.log" bash "$ZFSBACKUP" job-stats --json --runs=2 ) 2>"$JS/err")
got=$(printf '%s' "$OVOUT" | "$PY_OR_PYTHON" -c '
import sys,json; d=json.load(sys.stdin)
j=[x for x in d["jobs"] if x["label"] == "hourly backup (rn-ov)"][0]
print(j["runs"], j["failures"], j["max_s"], j["last_s"], j["last_rc"])
r=sorted((x["rc"], x["start"] != "" and x["start"] != "-", x["start"] == x["end"]) for x in d["runs"] if x["label"] == "hourly backup (rn-ov)")
print(r)' 2>&1 | tr -d '\r')
want="2 0 120 120 0
[(0, True, False), (75, True, True)]"
if [ "$got" = "$want" ]; then
    ok "jobstats: overlapping runs of one label -- the lock skip (rc 75) pairs with its own start, the real run keeps its duration, a skip is not a failure, a killed start is not running"
else
    bad "jobstats: overlapping runs" "$(diff <(printf '%s\n' "$want") <(printf '%s\n' "$got"))" "$(cat "$JS/err")"
fi
# THE SAME MINUTE (lab, 2026-11-07, live on pve9): the skip ended at :05 and the real run
# at :40 of one minute. "Last" was compared to the minute, the tie kept the line read
# first, and the replica showed "skipped, 0 s" as its last run; the skip's 0 s also pulled
# the average down. Last is compared to the second; a skip is not in avg/max.
tb=$(date -d '-30 minutes' +%Y-%m-%dT%H:%M); tz=$(date +%:z)
cat > "$JS/tie.log" <<TLOG
${tb}:01${tz} ZFS-JOB BEGIN pve10 hourly backup (rn-tie)
${tb}:05${tz} ZFS-JOB BEGIN pve10 hourly backup (rn-tie)
${tb}:05${tz} ZFS-JOB END pve10 hourly backup (rn-tie) rc=75
${tb}:40${tz} ZFS-JOB END pve10 hourly backup (rn-tie) rc=0
TLOG
TIOUT=$( ( PATH="$JS/bin:$PATH" ZFS_CRON_LOGS="$JS/tie.log" bash "$ZFSBACKUP" job-stats --json ) 2>"$JS/err")
got=$(printf '%s' "$TIOUT" | "$PY_OR_PYTHON" -c '
import sys,json; d=json.load(sys.stdin)
j=[x for x in d["jobs"] if x["label"] == "hourly backup (rn-tie)"][0]
print(j["runs"], j["failures"], j["avg_s"], j["max_s"], j["last_s"], j["last_rc"])' 2>&1 | tr -d '\r')
if [ "$got" = "2 0 39 39 39 0" ]; then
    ok "jobstats: a skip and the real run ending in the same minute -- the later one (to the second) is last, and the skip is not in avg/max"
else
    bad "jobstats: same-minute last run" "want: 2 0 39 39 39 0" "got:  $got" "$(cat "$JS/err")"
fi
# A CONTROL CHARACTER IN AN ERROR LINE (pve10, 2026-10-29): ssh's "Connection reset by ...
# port 22" reached the cron log with a trailing CR; job-stats put it raw into the JSON string,
# json.load refused the whole document and the GUI showed "job-stats nie odpowiedział" on
# every panel. The error is read as text with the CR turned into a space -- in --runs and in
# the newest-failure event alike.
cat > "$JS/cr.log" <<RLOG
$(rt 30) ZFS-JOB BEGIN pve10 hourly backup (rn-cr)
$(date '+%Y-%m-%d %H:%M:%S' -d '-30 minutes') - Cannot reach host over ssh (exit 255). ssh said: Connection reset by 192.0.2.7 port 22$(printf '\r')
$(rt 29) ZFS-JOB END pve10 hourly backup (rn-cr) rc=1
RLOG
CRJ=$( ( PATH="$JS/bin:$PATH" ZFS_CRON_LOGS="$JS/cr.log" bash "$ZFSBACKUP" job-stats --json --runs=2 ) 2>"$JS/err")
got=$(printf '%s' "$CRJ" | "$PY_OR_PYTHON" -c '
import sys,json; d=json.load(sys.stdin)
r=[x for x in d["runs"] if x["label"] == "hourly backup (rn-cr)"][0]
e=[x for x in d.get("events", []) if x["label"] == "hourly backup (rn-cr)"]
print(r["rc"], repr(r["error"].rstrip()), all("\r" not in x["error"] for x in e) and bool(e))' 2>&1 | tr -d '\r')
if [ "$got" = "1 'Cannot reach host over ssh (exit 255). ssh said: Connection reset by 192.0.2.7 port 22' True" ]; then
    ok "jobstats: a CR in an engine's error line (ssh) leaves the JSON valid -- runs and events carry the text, the control character as a space"
else
    bad "jobstats: control character in an error line" "$got" "$(printf '%s' "$CRJ" | head -c 400)"
fi
# #16 (2026-11-25): --runs ends with "xfers" -- what the engines measured per cron job. Only
# a record with a "job" and a time inside the window counts: the same job 3 days ago and a
# record without "job" (an older engine) are left out. Discriminator: the old output has no
# "xfers" key at all, and a reader that skipped the time/job test would give 3 entries.
cat > "$JS/xf.stats" <<XFLOG
{"time":"$(date -u +%FT%TZ)","script":"snapsend.sh","label":"rel1","dataset":"a/x","target":"b/x","status":"success","duration_s":5,"resumed":false,"bytes":1000,"job":"h daily backup (x)"}
{"time":"$(date -u -d '-3 days' +%FT%TZ)","script":"snapsend.sh","label":"rel1","dataset":"a/x","target":"b/x","status":"success","duration_s":5,"resumed":false,"bytes":7,"job":"h daily backup (x)"}
{"time":"$(date -u +%FT%TZ)","script":"snapsend.sh","label":"rel1","dataset":"a/x","target":"b/x","status":"success","duration_s":5,"resumed":false,"bytes":9}
XFLOG
XFJ=$( ( PATH="$JS/bin:$PATH" ZFS_CRON_LOGS="$JS/cr.log" ZFS_STATS_LOGS="$JS/xf.stats" bash "$ZFSBACKUP" job-stats --json --runs=24 ) 2>"$JS/err")
got=$(printf '%s' "$XFJ" | "$PY_OR_PYTHON" -c '
import sys,json; d=json.load(sys.stdin)
x=d["xfers"]
print(len(x), [(e["job"], e["bytes"]) for e in x])' 2>&1 | tr -d '\r')
if [ "$got" = "1 [('h daily backup (x)', 1000)]" ]; then
    ok "jobstats --runs #16: xfers -- only the stats records that name a job and fall inside the window (the old one and the one without a job are left out)"
else
    bad "jobstats --runs #16 xfers" "want: 1 [('h daily backup (x)', 1000)]" "got:  $got" "$(cat "$JS/err")" "$(printf '%s' "$XFJ" | tail -c 300)"
fi
# ONE SNAPSHOT LISTING (campaign 2026-10-28: job-stats was 8.4 s of the GUI's 16.9 s start on
# pve10, two full `zfs list -t snapshot` per call). Without --vol-cache: exactly one listing,
# --runs included. With --vol-cache (the GUI): the second call reads the cached listing (no
# zfs at all) and gives the same JSON; a cron log that changed since -- a run wrote its END --
# makes the next call list again.
JC="$JS/cache"; rm -rf "$JC"; mkdir -p "$JC/bin" "$JC/run"; chmod 700 "$JC/run"
printf '#!/bin/sh\necho x >> "%s"\nprintf "hdd/a@automated_hourly_2026-10-28_10-00-01\\t4096\\t%%s\\n" "$(( $(date +%%s) - 600 ))"\n' "$JC/calls" > "$JC/bin/zfs"
chmod +x "$JC/bin/zfs"
cp "$JS/runs.log" "$JC/runs.log"
jc() { ( PATH="$JC/bin:$PATH" XDG_RUNTIME_DIR="$JC/run" ZFS_CRON_LOGS="$JC/runs.log" bash "$ZFSBACKUP" job-stats --json --runs=2 "$@" ) 2>>"$JC/err"; }
jcn() { [ -f "$JC/calls" ] && grep -c . "$JC/calls" || echo 0; }
: > "$JC/calls"; jc >/dev/null; JC0=$(jcn)
: > "$JC/calls"; JCA=$(jc --vol-cache=300); JC1=$(jcn); JCB=$(jc --vol-cache=300); JC2=$(jcn)
touch -d "@$(( $(date +%s) + 5 ))" "$JC/runs.log"; jc --vol-cache=300 >/dev/null; JC3=$(jcn)
if [ "$JC0" = 1 ] && [ "$JC1" = 1 ] && [ "$JC2" = 1 ] && [ "$JC3" = 2 ] && [ -n "$JCA" ] && [ "$JCA" = "$JCB" ] \
   && printf '%s' "$JCA" | grep -q 'hdd/a@automated_hourly_2026-10-28_10-00-01'; then
    ok "jobstats: one snapshot listing per call (--runs included); --vol-cache reuses it until a cron log changes"
else
    bad "jobstats: snapshot listing / cache" "zfs calls: fresh=$JC0 (1) cached first=$JC1 (1) second=$JC2 (1) after log change=$JC3 (2)" "same json: $([ "$JCA" = "$JCB" ] && echo yes || echo no)" "$(cat "$JC/err" 2>/dev/null | head -5)"
fi
# REV-20261029-183 (P1): the cache lives ONLY in a private runtime directory and never
# follows a link. Each case: the sentinel stays byte-for-byte, no unsafe cache object
# survives, the JSON stays valid; where there is no safe place, no cache (zfs every call).
jcr() { ( PATH="$JC/bin:$PATH" XDG_RUNTIME_DIR="$1" ZFS_CRON_LOGS="$JC/runs.log" bash "$ZFSBACKUP" job-stats --json --runs=2 --vol-cache=300 ) 2>>"$JC/err"; }
jvalid() { printf '%s' "$1" | "$PY_OR_PYTHON" -c 'import json,sys; json.load(sys.stdin)' 2>/dev/null; }
printf 'SENTINEL\n' > "$JC/target"; cp "$JC/target" "$JC/target.orig"
same_target() { cmp -s "$JC/target" "$JC/target.orig"; }   # byte for byte
# (a) the runtime directory is a symlink to a real private directory
mkdir -p "$JC/real"; chmod 700 "$JC/real"; rm -f "$JC/linkrun"; ln -s "$JC/real" "$JC/linkrun"
: > "$JC/calls"; RA=$(jcr "$JC/linkrun"); RA2=$(jcr "$JC/linkrun"); RAN=$(jcn)
# (b) the runtime directory is writable by others
mkdir -p "$JC/open"; chmod 777 "$JC/open"
: > "$JC/calls"; RB=$(jcr "$JC/open"); RB2=$(jcr "$JC/open"); RBN=$(jcn)
# (c) the stable cache names are symlinks to the sentinel inside a valid private directory
rm -rf "$JC/priv"; mkdir -p "$JC/priv"; chmod 700 "$JC/priv"
ln -s "$JC/target" "$JC/priv/zfs-snapshot-all-jobstats-snaps.$(id -u)"
: > "$JC/calls"; RC=$(jcr "$JC/priv"); RCN=$(jcn)
RCLINK=$(find "$JC/priv" -maxdepth 1 -type l | wc -l | tr -d ' ')
RCREG=$( [ -f "$JC/priv/zfs-snapshot-all-jobstats-snaps.$(id -u)" ] && [ ! -L "$JC/priv/zfs-snapshot-all-jobstats-snaps.$(id -u)" ] && echo yes || echo no)
# (d) no runtime directory, and a link planted at the OLD predictable /tmp temporary name of
#     this very process (exec keeps the PID) -- the reviewer's reproducer, without a race
RTMP="/tmp/zfs-snapshot-all-jobstats-snaps.$(id -u)"
RD="skip"
if [ ! -e "$RTMP" ] && [ ! -L "$RTMP" ]; then
    # count what is already there (another run's leftovers): only the planted link may be added
    RDBEFORE=$(ls -d /tmp/zfs-snapshot-all-jobstats-* 2>/dev/null | wc -l | tr -d ' ')
    RD=$(bash -c 'ln -s "$1" "/tmp/zfs-snapshot-all-jobstats-snaps.$(id -u).$$" || exit 2
        exec env PATH="$2/bin:$PATH" XDG_RUNTIME_DIR="$2/missing" ZFS_CRON_LOGS="$2/runs.log" bash "$3" job-stats --json --runs=2 --vol-cache=300' \
        _ "$JC/target" "$JC" "$ZFSBACKUP" 2>>"$JC/err")
    RDLEFT=$(( $(ls -d /tmp/zfs-snapshot-all-jobstats-* 2>/dev/null | wc -l | tr -d ' ') - RDBEFORE ))
    rm -f /tmp/zfs-snapshot-all-jobstats-snaps."$(id -u)".* 2>/dev/null
fi
# (e) two writers at once into the same private directory
rm -rf "$JC/par"; mkdir -p "$JC/par"; chmod 700 "$JC/par"
jcr "$JC/par" > "$JC/p1" & jcr "$JC/par" > "$JC/p2" & wait
REJ="$(jvalid "$(cat "$JC/p1")" && jvalid "$(cat "$JC/p2")" && echo ok)"
RETMP=$(find "$JC/par" -name '.zfs-snapshot-all-jobstats.*' | wc -l | tr -d ' ')
RESNAP=$( [ -f "$JC/par/zfs-snapshot-all-jobstats-snaps.$(id -u)" ] && [ ! -L "$JC/par/zfs-snapshot-all-jobstats-snaps.$(id -u)" ] && [ "$(stat -c %a "$JC/par/zfs-snapshot-all-jobstats-snaps.$(id -u)")" = 600 ] && echo yes || echo no)
if same_target && jvalid "$RA" && jvalid "$RA2" && [ "$RAN" = 2 ] && [ -z "$(ls -A "$JC/real")" ] \
   && jvalid "$RB" && jvalid "$RB2" && [ "$RBN" = 2 ] && [ -z "$(ls -A "$JC/open")" ] \
   && jvalid "$RC" && [ "$RCN" = 1 ] && [ "$RCREG" = yes ] \
   && { [ "$RD" = skip ] || { jvalid "$RD" && [ "${RDLEFT:-1}" = 1 ]; }; } \
   && [ "$REJ" = ok ] && [ "$RETMP" = 0 ] && [ "$RESNAP" = yes ]; then
    ok "jobstats REV-183: cache only in a private runtime dir -- symlinked or world-writable dir = no cache (zfs every call, nothing written); stable-name symlinks are replaced, never followed; no /tmp temp name; two writers leave valid JSON, one 0600 file, no temp files; sentinel unchanged"
else
    bad "jobstats REV-183: cache safety" "sentinel same: $(same_target && echo yes || echo NO)" \
        "a: calls=$RAN (2) real empty=$([ -z "$(ls -A "$JC/real")" ] && echo yes || echo no)" \
        "b: calls=$RBN (2) open empty=$([ -z "$(ls -A "$JC/open")" ] && echo yes || echo no)" \
        "c: calls=$RCN (1) stable regular=$RCREG links left=$RCLINK" "d: $( [ "$RD" = skip ] && echo skip || echo "valid=$(jvalid "$RD" && echo yes || echo no) new in /tmp=$RDLEFT (1: the planted link)")" \
        "e: json=$REJ temps=$RETMP snap 0600 regular=$RESNAP" "$(tail -5 "$JC/err")"
fi
# the NUMBERS, against the capture read by hand: how many "nextcloud" runs and
# transfers does the log hold?
want_runs=$(grep -c 'ZFS-JOB END pve2 hourly backup (nextcloud)' "$CAP/cron-log.pve2-2days.txt")
got_runs=$(printf '%s' "$JSOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print([j["runs"] for j in d["jobs"] if j["label"]=="hourly backup (nextcloud)"][0])' 2>/dev/null)
if [ -n "$want_runs" ] && [ "$got_runs" = "$want_runs" ] && [ "$want_runs" -gt 0 ]; then
    ok "jobstats: runs per job = the number of ZFS-JOB END lines for that label in the log ($want_runs)"
else
    bad "jobstats: runs per job" "want=$want_runs got=$got_runs"
fi
got=$(printf '%s' "$JSOUT" | "$PY_OR_PYTHON" -c '
import sys,json; d=json.load(sys.stdin)
j=[j for j in d["jobs"] if j["label"]=="hourly backup (nextcloud)"][0]
print(j["avg_s"]>=0 and j["max_s"]>=j["avg_s"] and j["last_s"]>=0 and j["last_rc"]==0 and j["last_at"].startswith("2026-09-1"), j["avg_s"], j["max_s"], j["last_s"], j["last_at"])' 2>/dev/null)
case "$got" in True*) ok "jobstats: avg <= max, last duration and time present, last rc 0 -- $got" ;; *) bad "jobstats: durations" "$got" ;; esac
want_tr=$(grep -c 'Transfer completed successfully' "$CAP/cron-log.pve2-2days.txt")
got_tr=$(printf '%s' "$JSOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(sum(x["transfers"] for x in d["datasets"]))' 2>/dev/null)
if [ "$got_tr" = "$want_tr" ] && [ "$want_tr" -gt 0 ]; then
    ok "jobstats: transfers per target dataset sum to the log's 'Transfer completed successfully' lines ($want_tr)"
else
    bad "jobstats: transfers" "want=$want_tr got=$got_tr"
fi
got_vol=$(printf '%s' "$JSOUT" | "$PY_OR_PYTHON" -c '
import sys,json; d=json.load(sys.stdin)
v=[x for x in d["volume"] if x["dataset"]=="hdd/backups/pve2/hdd/vm-disks/subvol-103-disk-0" and x["family"]=="automated_weekly"]
print(v[0]["bytes"] if v else "none")' 2>/dev/null)
want_vol=$(awk -F'\t' '$1 ~ /^hdd\/backups\/pve2\/hdd\/vm-disks\/subvol-103-disk-0@automated_weekly_/ { s += $2 } END { printf "%.0f", s }' "$CAP/zfs-snapshots.pve2-written.txt")
if [ "$got_vol" = "$want_vol" ] && [ "$want_vol" -gt 0 ]; then
    ok "jobstats: volume per dataset+family = sum of 'written' over the captured table ($want_vol B for subvol-103 weekly)"
else
    bad "jobstats: volume" "want=$want_vol got=$got_vol"
fi
# THE WINDOW: with --days=1 (today only) the capture from two days ago yields no runs.
JS1=$(js_run --days=1)
n1=$(printf '%s' "$JS1" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(len(d["jobs"]), d["window_days"])' 2>/dev/null)
case "$n1" in "0 1") ok "jobstats: the window is the digest's -- --days=1 sees no run from a capture two days old (empty list, not zeros)" ;; *) bad "jobstats: window" "$n1" ;; esac
# NO LOGS AT ALL: still valid JSON, empty lists, and the logs field says which files were read (none).
JSE=$( ( PATH="$JS/bin:$PATH" ZFS_CRON_LOGS="$JS/nie-ma.log" bash "$ZFSBACKUP" job-stats --json ) 2>/dev/null)
ne=$(printf '%s' "$JSE" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(len(d["jobs"]), len(d["datasets"]))' 2>/dev/null)
case "$ne" in "0 0") ok "jobstats: an unreadable log gives empty lists, not a failure -- the mail would be empty too" ;; *) bad "jobstats: no logs" "$JSE" ;; esac
if ! bash "$ZFSBACKUP" job-stats >/dev/null 2>"$JS/err" && grep -q 'JSON only' "$JS/err"; then
    ok "jobstats: without --json the verb refuses and points at the mail"
else
    bad "jobstats: refuses without --json" "$(cat "$JS/err")"
fi
fi   # --- koniec sekcji jobstats ---

if want listdatasets; then
# ============================================================================
# listdatasets: WHAT THE WIZARD CAN OFFER (2026-09-14)
# Owner: "albo wpisuje recznie sciezke, albo dostaje liste datasets po drugiej
# stronie i wybiera z niej". Local = `zfs list` here; remote = the same over ssh
# as ROOT with root's key (no pairing account exists before the relationship).
# Stubs record the exact argv, so the test says WHAT was asked of ssh, not only
# that something came back. A peer that refuses is an error with the reason on
# stderr and rc=1 -- never an empty list.
# ============================================================================
LD="$WORK/listdatasets"; rm -rf "$LD"; mkdir -p "$LD/bin"
cat > "$LD/bin/zfs" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" > "${LD_ARGS:?}/zfs.argv"
printf 'tank\tfilesystem\t1000\t9000\ntank/data\tfilesystem\t500\t9000\ntank/vm-1\tvolume\t300\t9000\n'
EOF
cat > "$LD/bin/ssh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" > "${LD_ARGS:?}/ssh.argv"
case "$*" in
    *deadpeer*) echo "ssh: connect to host deadpeer port 22: No route to host" >&2; exit 255 ;;
    *bannerpeer*) echo "Authorized access only" >&2; echo "Warning: Permanently added the ECDSA host key" >&2 ;;
esac
printf 'pool\tfilesystem\t1\t2\npool/guest\tvolume\t3\t2\n'
EOF
chmod +x "$LD/bin/zfs" "$LD/bin/ssh"
ld_run() { ( PATH="$LD/bin:$PATH" LD_ARGS="$LD" bash "$ZFSBACKUP" list-datasets "$@" ) 2>"$LD/err"; }
LDOUT=$(ld_run --json)
got=$(printf '%s' "$LDOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(d["host"], [x["name"] for x in d["datasets"]], d["datasets"][2]["type"], d["datasets"][1]["used"])' 2>/dev/null)
if [ "$got" = "local ['tank', 'tank/data', 'tank/vm-1'] volume 500" ] && grep -q -- '-H -p -o name,type,used,avail,encryption -t filesystem,volume' "$LD/zfs.argv" && [ ! -e "$LD/ssh.argv" ]    && printf '%s' "$LDOUT" | grep -q '"encryption":"-"'; then
    ok "listdatasets: no HOST = this host's zfs list (name, type, used, avail, encryption -- W17; filesystems and volumes), no ssh at all"
else
    bad "listdatasets: local" "$LDOUT" "$(cat "$LD/zfs.argv" 2>/dev/null)" "$(cat "$LD/err")"
fi
rm -f "$LD/zfs.argv" "$LD/ssh.argv"
LDOUT=$(ld_run peer.example:2222 --json)
got=$(printf '%s' "$LDOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(d["host"], d["port"], d["account"], [x["name"] for x in d["datasets"]])' 2>/dev/null)
if [ "$got" = "peer.example 2222 root ['pool', 'pool/guest']" ] && grep -q -- '-o BatchMode=yes' "$LD/ssh.argv" && grep -q -- '-o StrictHostKeyChecking=yes' "$LD/ssh.argv" \
        && grep -q -- '-p 2222 root@peer.example zfs list -H -p -o name,type,used,avail' "$LD/ssh.argv" && [ ! -e "$LD/zfs.argv" ]; then
    ok "listdatasets: HOST:PORT = zfs list over ssh as root@HOST on that port, BatchMode and strict host keys; nothing runs locally"
else
    bad "listdatasets: remote" "$LDOUT" "$(cat "$LD/ssh.argv" 2>/dev/null)" "$(cat "$LD/err")"
fi
rm -f "$LD/zfs.argv" "$LD/ssh.argv"
if ! ld_run deadpeer --json >"$LD/out" && [ ! -s "$LD/out" ] && grep -q 'No route to host' "$LD/err" && grep -q 'deadpeer: zfs list failed (rc=255)' "$LD/err"; then
    ok "listdatasets: a peer that does not answer is rc=1 with ssh's reason on stderr and NO JSON -- never an empty list"
else
    bad "listdatasets: dead peer" "$(cat "$LD/out")" "$(cat "$LD/err")"
fi
# REV-143 F1: a login banner / SSH warning on stderr of a SUCCESSFUL run is
# diagnostics, not data. Merged streams turned it into a dataset named
# "Authorized access only" that the picker offered first.
LDOUT=$(ld_run bannerpeer --json)
got=$(printf '%s' "$LDOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(len(d["datasets"]), [x["name"] for x in d["datasets"]])' 2>/dev/null)
if [ "$got" = "2 ['pool', 'pool/guest']" ] && ! printf '%s' "$LDOUT" | grep -q 'Authorized'; then
    ok "listdatasets: REV-143 -- stderr of a successful ssh (banner, host-key warning) never becomes a dataset: exactly 2, by name"
else
    bad "listdatasets: REV-143 banner parsed as dataset" "$LDOUT" "$got"
fi
if ! ld_run >/dev/null && grep -q 'JSON only' "$LD/err"; then
    ok "listdatasets: without --json the verb refuses"
else
    bad "listdatasets: refuses without --json" "$(cat "$LD/err")"
fi
# U8 (2026-10-06): --own-snapshots counts, per dataset, the snapshots OUTSIDE
# Proxmox's reserved families -- what tells the wizard a sync source is a link
# in a chain. Without the flag the listing is unchanged and no second zfs call
# is made.
LO="$WORK/listown"; rm -rf "$LO"; mkdir -p "$LO/bin"
cat > "$LO/bin/ssh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${LD_ARGS:?}/ssh.argv"
case "$*" in
    *"-t snapshot"*) printf 'pool/a@automated_hourly_1\npool/a@reczny\npool/a@vzdump_x\npool/b@__replicate_101_x\npool/b@__migration__\n' ;;
    *) printf 'pool\tfilesystem\t1\t2\npool/a\tfilesystem\t1\t2\npool/b\tvolume\t3\t2\n' ;;
esac
EOF
chmod +x "$LO/bin/ssh"
lo_run() { ( PATH="$LO/bin:$PATH" LD_ARGS="$LO" bash "$ZFSBACKUP" list-datasets "$@" ) 2>"$LO/err"; }
LDOUT=$(lo_run peer.example --json --own-snapshots)
got=$(printf '%s' "$LDOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print([(x["name"], x["own_snapshots"]) for x in d["datasets"]])' 2>/dev/null)
if [ "$got" = "[('pool', 0), ('pool/a', 2), ('pool/b', 0)]" ] && [ "$(grep -c . "$LO/ssh.argv")" -eq 2 ]; then
    ok "listdatasets: --own-snapshots counts per dataset the snapshots outside vzdump/__replicate_/__migration__ (pool/a 2, pool/b 0)"
else
    bad "listdatasets: --own-snapshots" "got=$got" "$LDOUT" "$(cat "$LO/err")"
fi
# A>B>C (wlasciciel 2026-10-20): kreator backupu pyta o NASZA rodzine osobno -- reczna
# migawka (pool/a@reczny) to nie lancuch, automated_* tak.
got=$(printf '%s' "$LDOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print([(x["name"], x["family_snapshots"]) for x in d["datasets"]])' 2>/dev/null)
if [ "$got" = "[('pool', 0), ('pool/a', 1), ('pool/b', 0)]" ]; then
    ok "listdatasets: --own-snapshots podaje tez family_snapshots -- tylko automated_* (pool/a 1 z 2 wlasnych)"
else
    bad "listdatasets: family_snapshots" "got=$got" "$LDOUT"
fi
# U175: "snapshots" is every snapshot of the dataset, the reserved families too -- the replica
# picker's Migawki column. Control: own_snapshots above still leaves them out (pool/b 0).
got=$(printf '%s' "$LDOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print([(x["name"], x["snapshots"]) for x in d["datasets"]])' 2>/dev/null)
if [ "$got" = "[('pool', 0), ('pool/a', 3), ('pool/b', 2)]" ]; then
    ok "listdatasets U175: --own-snapshots also gives snapshots -- every one, reserved too (pool/a 3, pool/b 2)"
else
    bad "listdatasets U175: snapshots" "got=$got" "$LDOUT"
fi
# U194 (owner 2026-11-25): the NEWEST snapshot of each dataset -- creation, USED, REFER -- for
# the replica picker. The newest by creation, not the last line (pool/a@s2 listed first);
# a reserved family counts (pool/b's newest is __replicate_). Control: no snapshot -> 0/-1/-1.
cp "$LO/bin/ssh" "$LO/ssh.u175"
cat > "$LO/bin/ssh" <<'EOF'
#!/bin/sh
case "$*" in
    *"-t snapshot"*) printf 'pool/a@s2\t200\t2048\t3221225472\npool/a@s1\t100\t10\t500\npool/b@__replicate_1\t150\t5\t50\n' ;;
    *) printf 'pool\tfilesystem\t1\t2\npool/a\tfilesystem\t1\t2\npool/b\tvolume\t3\t2\n' ;;
esac
EOF
LDN=$(lo_run peer.example --json --own-snapshots)
got=$(printf '%s' "$LDN" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print([(x["name"], x["newest_epoch"], x["newest_used"], x["newest_refer"]) for x in d["datasets"]])' 2>/dev/null)
if [ "$got" = "[('pool', 0, -1, -1), ('pool/a', 200, 2048, 3221225472), ('pool/b', 150, 5, 50)]" ]; then
    ok "listdatasets U194: --own-snapshots gives the newest snapshot's creation, USED and REFER per dataset (by creation, reserved families too)"
else
    bad "listdatasets U194: newest snapshot" "got=$got" "$LDN" "$(cat "$LO/err")"
fi
cp "$LO/ssh.u175" "$LO/bin/ssh"
# family_newest (2026-10-24): the listing asks for the creation column, the newest
# epoch counts only for OUR family (pool/a@reczny 9000 must not), and a peer that
# answers with names only (the stub above) reports 0 for every dataset.
got=$(printf '%s' "$LDOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print([(x["name"], x["family_newest"]) for x in d["datasets"]])' 2>/dev/null)
if [ "$got" = "[('pool', 0), ('pool/a', 0), ('pool/b', 0)]" ] && grep -q -- 'zfs list -H -p -o name,creation,used,referenced -t snapshot' "$LO/ssh.argv"; then
    ok "listdatasets: family_newest -- the snapshot call asks for name,creation (U194: also used,referenced); a names-only answer gives 0 for every dataset"
else
    bad "listdatasets: family_newest backward compat / argv" "got=$got" "$LDOUT" "$(cat "$LO/ssh.argv")"
fi
LC2="$WORK/listown2"; rm -rf "$LC2"; mkdir -p "$LC2/bin"
cat > "$LC2/bin/ssh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${LD_ARGS:?}/ssh.argv"
case "$*" in
    *"-t snapshot"*) printf 'pool/a@automated_hourly_1\t1000\npool/a@automated_daily_2\t3000\npool/a@reczny\t9000\npool/b@x_automated_hourly_3\t2000\n' ;;
    *) printf 'pool\tfilesystem\t1\t2\npool/a\tfilesystem\t1\t2\npool/b\tfilesystem\t1\t2\n' ;;
esac
EOF
chmod +x "$LC2/bin/ssh"
LDOUT=$( ( PATH="$LC2/bin:$PATH" LD_ARGS="$LC2" bash "$ZFSBACKUP" list-datasets peer.example --json --own-snapshots ) 2>"$LC2/err")
got=$(printf '%s' "$LDOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print([(x["name"], x["family_newest"], x["family_snapshots"]) for x in d["datasets"]])' 2>/dev/null)
if [ "$got" = "[('pool', 0, 0), ('pool/a', 3000, 2), ('pool/b', 2000, 1)]" ]; then
    ok "listdatasets: family_newest = newest creation epoch of automated_* only (pool/a 3000 not the manual 9000, pool/b 2000 via prefix_automated_, root 0)"
else
    bad "listdatasets: family_newest" "got=$got" "$LDOUT" "$(cat "$LC2/err")"
fi
rm -f "$LO/ssh.argv"
LDOUT=$(lo_run peer.example --json)
if ! printf '%s' "$LDOUT" | grep -q own_snapshots && [ "$(grep -c . "$LO/ssh.argv")" -eq 1 ]; then
    ok "listdatasets: ...without --own-snapshots the JSON carries no such field and only ONE zfs call is made"
else
    bad "listdatasets: plain listing changed by --own-snapshots" "$LDOUT" "$(cat "$LO/ssh.argv")"
fi
rm -f "$LD/zfs.argv" "$LD/ssh.argv"
if ! ld_run 'peer;rm -rf /' --json >/dev/null && grep -q 'HOST looks wrong' "$LD/err" && [ ! -e "$LD/ssh.argv" ]; then
    ok "listdatasets: a HOST with shell characters is refused before any ssh"
else
    bad "listdatasets: host validation" "$(cat "$LD/err")" "$(cat "$LD/ssh.argv" 2>/dev/null)"
fi
# zfs-tree --json ROOT / zfs-snapshots --json DS (F4 Kopie, 2026-10-28): to, co trzyma dysk, z DWOCH
# wywolan `zfs list` (zfs-tree: datasety + migawki; liczba migawek i najnowsza liczone w awk).
# Atrapa zfs odpowiada tylko na te ksztalty argv; inny ksztalt = rc 1 (verb nie ma prawa pytac o co innego).
# Migawki w atrapie leca NIEPOSORTOWANE (s1, s2, s0): "newest" ma byc maksimum, nie ostatnia linia.
ZT="$WORK/zfstree"; rm -rf "$ZT"; mkdir -p "$ZT/bin"
cat > "$ZT/bin/zfs" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${ZT_ARGS:?}/zfs.argv"
case "$*" in
    "list -H -p -o name,type,receive_resume_token -r -t filesystem,volume -- "*)
        printf 'tank/c\tfilesystem\t-\ntank/c/a\tfilesystem\t-\ntank/c/vm\tvolume\t-\ntank/c/empty\tfilesystem\t%s\n' "${ZT_TOKEN:--}" ;;
    "list -H -p -o name,creation -r -t snapshot -- "*)
        printf 'tank/c/a@s1\t1000\ntank/c/a@s2\t3000\ntank/c/a@s0\t500\ntank/c/vm@z1\t2000\ntank/c@r1\t100\n'
        [ -n "${ZT_PVESR:-}" ] && printf 'tank/c/vm@__replicate_105-0_1700000000__\t2500\n' ;;
    "list -H -p -o name,used,refer,written,creation -t snapshot -d 1 -s creation -- "*)
        printf 'tank/c/a@s0\t0\t10\t0\t500\ntank/c/a@s1\t4096\t20\t5\t1000\ntank/c/a@s2\t0\t30\t7\t3000\n' ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$ZT/bin/zfs"
zt_run() { ( PATH="$ZT/bin:$PATH" ZT_ARGS="$ZT" bash "$ZFSBACKUP" "$@" ) 2>"$ZT/err"; }
ZTOUT=$(zt_run zfs-tree --json tank/c)
got=$(printf '%s' "$ZTOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print([(x["name"], x["type"], x["snapshots"], x["newest"]) for x in d["datasets"]])' 2>/dev/null | tr -d '\r')
if [ "$got" = "[('tank/c', 'filesystem', 1, 100), ('tank/c/a', 'filesystem', 3, 3000), ('tank/c/vm', 'volume', 1, 2000), ('tank/c/empty', 'filesystem', 0, 0)]" ] \
        && grep -q -- '-t filesystem,volume -- tank/c$' "$ZT/zfs.argv" && grep -q -- '-t snapshot -- tank/c$' "$ZT/zfs.argv"; then
    ok "zfstree: zfs-tree --json ROOT = datasets in zfs's order with type, snapshot count and NEWEST creation (a max over unsorted snapshots, 0/0 for a dataset with none), from two zfs list calls"
else
    bad "zfstree: zfs-tree" "got=$got" "$ZTOUT" "$(cat "$ZT/zfs.argv" 2>/dev/null)" "$(cat "$ZT/err")"
fi
# A17 (SITE-C 2026-11-06): a dataset holding a pvesr snapshot (@__replicate_) says so --
# F4 lists a snapshot-only relation's pvesr copies by it, and nothing else under its roots.
rm -f "$ZT/zfs.argv"
ZTOUT=$(ZT_PVESR=1 zt_run zfs-tree --json tank/c)
got=$(printf '%s' "$ZTOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print([(x["name"], x["pvesr"]) for x in d["datasets"]])' 2>/dev/null | tr -d '\r')
if [ "$got" = "[('tank/c', False), ('tank/c/a', False), ('tank/c/vm', True), ('tank/c/empty', False)]" ]; then
    ok "zfstree: a dataset with a @__replicate_ snapshot is marked pvesr, the others are not (A17)"
else
    bad "zfstree: pvesr mark (A17)" "got=$got" "$ZTOUT"
fi
# U170 (lab pve11 2026-11-09): a dataset whose receive was cut off holds a receive_resume_token
# (zfs recv -s); F4 says "przerwana, wznowi się" by it. Control: '-' (no token) is resume false.
rm -f "$ZT/zfs.argv"
ZTOUT=$(ZT_TOKEN=1-e604ea4bf-e0-789c63 zt_run zfs-tree --json tank/c)
got=$(printf '%s' "$ZTOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print([(x["name"], x["resume"]) for x in d["datasets"]])' 2>/dev/null | tr -d '\r')
if [ "$got" = "[('tank/c', False), ('tank/c/a', False), ('tank/c/vm', False), ('tank/c/empty', True)]" ]; then
    ok "zfstree: a dataset with a receive_resume_token is marked resume, '-' is not (U170)"
else
    bad "zfstree: resume mark (U170)" "got=$got" "$ZTOUT" "$(cat "$ZT/err")"
fi
rm -f "$ZT/zfs.argv"
ZTOUT=$(zt_run zfs-snapshots --json tank/c/a)
got=$(printf '%s' "$ZTOUT" | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(d["dataset"], [(s["name"], s["used"], s["refer"], s["written"], s["creation"]) for s in d["snapshots"]])' 2>/dev/null | tr -d '\r')
if [ "$got" = "tank/c/a [('tank/c/a@s2', 0, 30, 7, 3000), ('tank/c/a@s1', 4096, 20, 5, 1000), ('tank/c/a@s0', 0, 10, 0, 500)]" ] \
        && grep -q -- '-t snapshot -d 1 -s creation -- tank/c/a$' "$ZT/zfs.argv"; then
    ok "zfstree: zfs-snapshots --json DS = this dataset's own snapshots (-d 1), NEWEST FIRST (zfs list sorts ascending; the verb reverses), with used/refer/written/creation"
else
    bad "zfstree: zfs-snapshots" "got=$got" "$ZTOUT" "$(cat "$ZT/zfs.argv" 2>/dev/null)" "$(cat "$ZT/err")"
fi
rm -f "$ZT/zfs.argv"
if ! zt_run zfs-tree --json 'tank/c;touch x' >"$ZT/out" && grep -q 'not a dataset name' "$ZT/err" && [ ! -s "$ZT/out" ] && [ ! -e "$ZT/zfs.argv" ]; then
    ok "zfstree: a ROOT with ';' dies before any zfs call (the name is never interpolated into a shell)"
else
    bad "zfstree: zfs-tree name validation" "$(cat "$ZT/err")" "$(cat "$ZT/out" 2>/dev/null)" "$(cat "$ZT/zfs.argv" 2>/dev/null)"
fi
if ! zt_run zfs-snapshots --json 'tank/c/a;touch x' >"$ZT/out" && grep -q 'not a dataset name' "$ZT/err" && [ ! -s "$ZT/out" ] && [ ! -e "$ZT/zfs.argv" ]; then
    ok "zfstree: a DATASET with ';' dies in zfs-snapshots before any zfs call"
else
    bad "zfstree: zfs-snapshots name validation" "$(cat "$ZT/err")" "$(cat "$ZT/out" 2>/dev/null)" "$(cat "$ZT/zfs.argv" 2>/dev/null)"
fi
fi   # --- koniec sekcji listdatasets ---

if want preparesource; then
# ============================================================================
# preparesource: A FRESH SOURCE WITHOUT THE PACKAGE (2026-09-14)
# Owner: "zakladamy, ze nowe zrodlo nie ma nawet pakietu zainstalowanego".
# check-source = three facts as JSON, never a fatal for a host that refuses;
# prepare-source = plan by default, --yes clones as root over ssh, and when the
# clone cannot reach origin a bundle of THIS checkout goes over scp. The stubs
# record argv and remember "installed" per host, so the verify probe after the
# clone sees what the clone did.
# ============================================================================
PS="$WORK/preparesource"; rm -rf "$PS"; mkdir -p "$PS/bin"
cat > "$PS/bin/ssh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${PS_ARGS:?}/ssh.argv"
host=""; for a in "$@"; do case "$a" in root@*) host="${a#root@}";; esac; done
cmd="${@: -1}"
case "$host" in dead) echo "ssh: connect to host dead port 22: No route to host" >&2; exit 255;; esac
case "$host" in deadcr) printf 'ssh: connect to host deadcr port 22: Connection timed out\r\n' >&2; exit 255;; esac
# real: the command the verb sends is RUN, here, by bash -- the probe's own shell
# snippet is what is under test, not an answer this stub makes up.
case "$host" in real) exec bash -c "$cmd";; esac
case "$cmd" in
    *"apt-get install -y git"*)
        case "$host" in aptfail) echo "E: Unable to locate package git" >&2; exit 100;; esac
        case "$host" in nogit404) echo "apt: 404 for git from the archive its list names -- trying git=1:2.30.2-1+deb11u2 from the main archive";; esac
        touch "$PS_ARGS/git-$host";;
    *PROBE=done*)
        echo "HOSTNAME=$host"; echo "ZFS=yes"; echo "POOL=hdd,39.5G,38.3G"
        case "$host" in
            nogitnoapt) ;;
            nogit|nogit404|aptfail) [ -e "$PS_ARGS/git-$host" ] && echo "GIT=yes"; echo "APT=yes";;
            olddir) echo "GIT=yes"; echo "APT=yes"; echo "DIR=notempty";;
            *) echo "GIT=yes";;
        esac
        if [ "$host" = withpkg ] || [ -e "$PS_ARGS/installed-$host" ]; then echo "PKG=/root/scripts/zfs-snapshot-all"; echo "REV=abc1234"; fi
        echo "PROBE=done";;
    *"git init -q "*) touch "$PS_ARGS/installed-$host";;
    *"git clone -q "*) case "$host" in nogh) echo "fatal: unable to access: could not resolve host" >&2; exit 128;; esac; touch "$PS_ARGS/installed-$host";;
esac
EOF
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "${PS_ARGS:?}/scp.argv"\n' > "$PS/bin/scp"
chmod +x "$PS/bin/ssh" "$PS/bin/scp"
ps_run() { ( PATH="$PS/bin:$PATH" PS_ARGS="$PS" bash "$ZFSBACKUP" "$@" ) 2>"$PS/err"; }
got=$(ps_run check-source withpkg --json | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(d["ssh"]["ok"], d["hostname"], d["zfs"]["ok"], d["zfs"]["pools"][0]["name"], d["package"]["ok"], d["package"]["rev"], d["git"])' 2>/dev/null)
if [ "$got" = "True withpkg True hdd True abc1234 True" ]; then
    ok "preparesource: check-source on a host with the package -- ssh ok, hostname, pool, package path+rev, git, as JSON"
else
    bad "preparesource: check-source withpkg" "$got" "$(cat "$PS/err")"
fi
got=$(ps_run check-source fresh:2222 --json | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(d["port"], d["ssh"]["ok"], d["package"]["ok"], d["repo_dir"])' 2>/dev/null)
if [ "$got" = "2222 True False /root/scripts/zfs-snapshot-all" ] && grep -q -- '-p 2222 root@fresh' "$PS/ssh.argv"; then
    ok "preparesource: check-source on a fresh host -- package false, port from HOST:PORT reaches ssh"
else
    bad "preparesource: check-source fresh" "$got" "$(cat "$PS/ssh.argv")"
fi
got=$(ps_run check-source dead --json | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(d["ssh"]["ok"], d["ssh"]["error"], d["zfs"]["ok"], d["package"]["ok"])' 2>/dev/null)
rc=$?
if [ "$got" = "False ssh: connect to host dead port 22: No route to host False False" ]; then
    ok "preparesource: check-source on a host that refuses is a FACT (ssh.ok=false with the reason), not a fatal"
else
    bad "preparesource: check-source dead" "$got" "$(cat "$PS/err")"
fi
rm -f "$PS/ssh.argv" "$PS/scp.argv"
# The REAL OpenSSH ends its diagnostics with CR LF. A raw CR inside a JSON
# string is invalid JSON; the wizard then could not read the reason at all.
got=$(ps_run check-source deadcr --json | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(d["ssh"]["ok"], repr(d["ssh"]["error"]))' 2>&1)
if [ "$got" = "False 'ssh: connect to host deadcr port 22: Connection timed out'" ]; then
    ok "preparesource: check-source stays VALID JSON when ssh's reason ends with CR LF, as the real client's does"
else
    bad "preparesource: check-source with a CR in the reason is not JSON" "$got"
fi
if ps_run prepare-source fresh >"$PS/out" && grep -q 'PLAN (prepare-source fresh)' "$PS/out" && grep -q 'plan only. Re-run with --yes' "$PS/out" && ! grep -q 'git clone' "$PS/ssh.argv"; then
    ok "preparesource: prepare-source without --yes prints the plan and clones nothing"
else
    bad "preparesource: plan" "$(cat "$PS/out")" "$(cat "$PS/ssh.argv")"
fi
rm -f "$PS/ssh.argv" "$PS/scp.argv" "$PS"/installed-*
if ps_run prepare-source fresh --yes >"$PS/out" && grep -q "git clone -q '[^']*' '/root/scripts/zfs-snapshot-all'" "$PS/ssh.argv" && grep -q '>>> verified: /root/scripts/zfs-snapshot-all (rev abc1234) on fresh' "$PS/out" && [ ! -e "$PS/scp.argv" ]; then
    ok "preparesource: --yes clones origin into the package path as root and verifies with a second probe; no scp when the clone works"
else
    bad "preparesource: --yes clone" "$(cat "$PS/out")" "$(cat "$PS/ssh.argv")" "$(cat "$PS/err")"
fi
rm -f "$PS/ssh.argv" "$PS/scp.argv" "$PS"/installed-*
if ps_run prepare-source nogh --yes >"$PS/out" && grep -q 'sending a bundle of this checkout instead' "$PS/err" && grep -q 'root@nogh:/tmp/zfs-snapshot-all.bundle' "$PS/scp.argv" \
        && grep -q "git init -q '/root/scripts/zfs-snapshot-all' && git -C '/root/scripts/zfs-snapshot-all' fetch -q /tmp/zfs-snapshot-all.bundle HEAD:refs/heads/[^ ]* && git -C '/root/scripts/zfs-snapshot-all' checkout -q '[^']*' && git -C '/root/scripts/zfs-snapshot-all' remote add origin" "$PS/ssh.argv" \
        && grep -q '>>> unpacked a bundle' "$PS/out" && grep -q -- '-o ConnectTimeout=' "$PS/scp.argv"; then
    ok "preparesource: when the clone cannot reach origin, a bundle of HEAD (detached checkout too) goes over scp with timeouts, is unpacked as a named branch and origin is added"
else
    bad "preparesource: bundle fallback" "$(cat "$PS/out")" "$(cat "$PS/err")" "$(cat "$PS/scp.argv" 2>/dev/null)" "$(cat "$PS/ssh.argv")"
fi
# RELEASE CHANNEL (REV-20261028-179): a checkout with no origin (archive, copied tree) must not
# enrol a host in the development repository. prepare-source through the real entry point, with
# this checkout's git replaced (GIT_DIR) by a repo with no origin and then by a fork; the clone
# and the bundle's origin both carry the URL. deploy.sh's own REPO_URL resolution is run as the
# exact block from the file, in a directory with no origin / a fork / an explicit REPO_URL.
REL_URL='https://github.com/AdalbertKing/zfsbackup.git'
CH="$WORK/channel"; rm -rf "$CH"; mkdir -p "$CH"
git init -q "$CH/noorigin" && git -C "$CH/noorigin" -c user.name=t -c user.email=t@t commit -q --allow-empty -m t
git init -q "$CH/fork" && git -C "$CH/fork" -c user.name=t -c user.email=t@t commit -q --allow-empty -m t \
    && git -C "$CH/fork" remote add origin https://example.invalid/someone/zfsbackup-fork.git
ch_ps() {   # <git dir> <host> -> ssh argv in $PS/ssh.argv
    rm -f "$PS/ssh.argv" "$PS/scp.argv" "$PS"/installed-*
    GIT_DIR="$1/.git" ps_run prepare-source "$2" --yes >"$PS/out"
}
ch_ps "$CH/noorigin" fresh; c1=$(grep -c "git clone -q '$REL_URL' '/root/scripts/zfs-snapshot-all'" "$PS/ssh.argv")
ch_ps "$CH/noorigin" nogh;  c2=$(grep -c "remote add origin '$REL_URL'" "$PS/ssh.argv")
ch_ps "$CH/fork" fresh;     c3=$(grep -c "git clone -q 'https://example.invalid/someone/zfsbackup-fork.git' " "$PS/ssh.argv")
ch_ps "$CH/fork" nogh;      c4=$(grep -c "remote add origin 'https://example.invalid/someone/zfsbackup-fork.git'" "$PS/ssh.argv")
dev_left=$(grep -c 'AdalbertKing/zfs-snapshot-all' "$PS/ssh.argv")
if [ "$c1$c2$c3$c4" = 1111 ] && [ "$dev_left" = 0 ]; then
    ok "release channel: prepare-source with no origin clones (and a bundle gets origin) zfsbackup; a fork's origin wins in both paths"
else
    bad "release channel: prepare-source" "noorigin clone=$c1 bundle=$c2 fork clone=$c3 bundle=$c4 dev=$dev_left" "$(cat "$PS/ssh.argv")" "$(cat "$PS/err")"
fi
dep_block=$(sed -n '/^_DEPLOY_DIR=/,/^fi$/p' "$REPO/deploy.sh")
dep_url() {   # <dir> [REPO_URL] -> the URL deploy.sh would clone
    ( cd "$1" && REPO_URL="${2:-}" bash -c "$dep_block"'
printf "%s\n" "$REPO_URL"' )
}
d1=$(dep_url "$CH/noorigin"); d2=$(dep_url "$CH/fork"); d3=$(dep_url "$CH/noorigin" https://example.invalid/x.git)
if [ -n "$dep_block" ] && [ "$d1" = "$REL_URL" ] && [ "$d2" = https://example.invalid/someone/zfsbackup-fork.git ] && [ "$d3" = https://example.invalid/x.git ]; then
    ok "release channel: deploy.sh with no origin clones zfsbackup; a fork's origin and an explicit REPO_URL win"
else
    bad "release channel: deploy.sh REPO_URL" "noorigin=$d1" "fork=$d2" "explicit=$d3"
fi
rm -f "$PS/ssh.argv" "$PS/scp.argv"
if ps_run prepare-source withpkg --yes >"$PS/out" && grep -q 'already there: /root/scripts/zfs-snapshot-all (rev abc1234). Nothing to do.' "$PS/out" && ! grep -q 'git clone' "$PS/ssh.argv"; then
    ok "preparesource: a host that already has the package gets 'nothing to do', no clone"
else
    bad "preparesource: already there" "$(cat "$PS/out")" "$(cat "$PS/ssh.argv")"
fi
# FIRST INSTALL ON SITE-C (2026-11-04): a fresh PVE source had no git, and the
# verb refused although it already had the root channel to install it. Now the
# plan names apt-get, --yes runs it BEFORE the clone, a failed apt stops before
# the clone, and a host with neither git nor apt-get is still refused.
rm -f "$PS/ssh.argv" "$PS/scp.argv" "$PS"/installed-* "$PS"/git-*
if ps_run prepare-source nogit >"$PS/out" && grep -q 'apt-get install -y git' "$PS/out" && grep -q 'plan only' "$PS/out" \
        && ! grep -q 'apt-get install' "$PS/ssh.argv" && ! grep -q 'git clone' "$PS/ssh.argv"; then
    ok "preparesource: no git on the source -- the plan names apt-get install git; without --yes nothing is installed"
else
    bad "preparesource: no-git plan" "$(cat "$PS/out")" "$(cat "$PS/err")" "$(cat "$PS/ssh.argv")"
fi
rm -f "$PS/ssh.argv" "$PS/scp.argv" "$PS"/installed-* "$PS"/git-*
ps_rc=0; ps_run prepare-source nogit --yes >"$PS/out" || ps_rc=$?
n_apt=$(grep -n 'apt-get install -y git' "$PS/ssh.argv" | head -1 | cut -d: -f1)
n_cln=$(grep -n 'git clone -q ' "$PS/ssh.argv" | head -1 | cut -d: -f1)
if [ "$ps_rc" -eq 0 ] && [ -n "$n_apt" ] && [ -n "$n_cln" ] && [ "$n_apt" -lt "$n_cln" ] \
        && grep -q '>>> installed git on nogit' "$PS/out" && grep -q '>>> verified: /root/scripts/zfs-snapshot-all' "$PS/out"; then
    ok "preparesource: no git + --yes -- apt-get install git over root ssh first, then the clone, then the verify probe"
else
    bad "preparesource: no-git --yes" "rc=$ps_rc apt@$n_apt clone@$n_cln" "$(cat "$PS/out")" "$(cat "$PS/err")" "$(cat "$PS/ssh.argv")"
fi
rm -f "$PS/ssh.argv" "$PS/scp.argv" "$PS"/installed-* "$PS"/git-*
if ! ps_run prepare-source aptfail --yes >"$PS/out" && grep -q 'apt-get install git on aptfail failed: E: Unable to locate package git' "$PS/err" \
        && ! grep -q 'git clone' "$PS/ssh.argv" && [ ! -e "$PS/scp.argv" ]; then
    ok "preparesource: apt-get failing on the source stops before the clone, with apt's own last line"
else
    bad "preparesource: apt fails" "$(cat "$PS/out")" "$(cat "$PS/err")" "$(cat "$PS/ssh.argv")"
fi
rm -f "$PS/ssh.argv" "$PS/scp.argv" "$PS"/installed-* "$PS"/git-*
# Lab 2026-11-05 (real 404 on pve11): the main-archive fallback installed git and the
# verb said only "installed git" -- the fallback's own line is on the success line now.
if ps_run prepare-source nogit404 --yes >"$PS/out" \
        && grep -q 'installed git on nogit404: 404 from the archive its list names -- trying git=1:2.30.2-1+deb11u2 from the main archive' "$PS/out"; then
    ok "preparesource: a git install that took the main-archive version after a 404 says so on its success line"
else
    bad "preparesource: 404 fallback unseen" "$(cat "$PS/out")" "$(cat "$PS/err")"
fi
rm -f "$PS/ssh.argv" "$PS/scp.argv" "$PS"/installed-* "$PS"/git-*
if ! ps_run prepare-source nogitnoapt --yes >"$PS/out" && grep -q 'has no git and no apt-get' "$PS/err" \
        && ! grep -q 'apt-get install\|git clone' "$PS/ssh.argv"; then
    ok "preparesource: neither git nor apt-get on the source -- refused, nothing attempted"
else
    bad "preparesource: no git no apt" "$(cat "$PS/err")" "$(cat "$PS/ssh.argv")"
fi
# OLD LAYOUT (SITE-C): /root/scripts/zfs-snapshot-all holding old scripts and no
# .git. git clone cannot go there; the verb refuses before ANY change (no apt,
# no clone, no scp) and names the move; nothing is moved for the operator.
rm -f "$PS/ssh.argv" "$PS/scp.argv" "$PS"/installed-* "$PS"/git-*
if ! ps_run prepare-source olddir --yes >"$PS/out" && grep -q 'exists, is not empty and holds no package' "$PS/err" \
        && grep -q "mv /root/scripts/zfs-snapshot-all /root/scripts/zfs-snapshot-all.old-" "$PS/err" && grep -q "crontab" "$PS/err" \
        && ! grep -q 'apt-get install\|git clone\|git init\|mv ' "$PS/ssh.argv" && [ ! -e "$PS/scp.argv" ]; then
    ok "preparesource: an old non-empty package directory without the package -- refused before any change, the move is named, nothing moved"
else
    bad "preparesource: old dir" "$(cat "$PS/out")" "$(cat "$PS/err")" "$(cat "$PS/ssh.argv")"
fi
got=$(ps_run check-source olddir --json | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(d["package"]["ok"], d["apt"], repr(d["repo_dir_blocked"]))' 2>/dev/null)
if [ "$got" = "False True 'notempty'" ]; then
    ok "preparesource: check-source carries apt and repo_dir_blocked for the wizard"
else
    bad "preparesource: check-source olddir" "$got" "$(cat "$PS/err")"
fi
# The probe's own shell, run for real (host 'real' = bash -c of the sent command)
# against a directory with old scripts, an empty one and a plain file.
mkdir -p "$PS/real-old" "$PS/real-empty"; : > "$PS/real-old/delsnaps.sh"; : > "$PS/real-file"
real_blk() { SOURCE_REPO_DIR="$1" ps_run check-source real --json | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(d["ssh"]["ok"], repr(d["repo_dir_blocked"]))' 2>/dev/null; }
r_old=$(real_blk "$PS/real-old"); r_empty=$(real_blk "$PS/real-empty"); r_file=$(real_blk "$PS/real-file"); r_none=$(real_blk "$PS/real-none")
rm -f "$PS/ssh.argv"
r_rc=0; SOURCE_REPO_DIR="$PS/real-old" ps_run prepare-source real --yes >"$PS/out" || r_rc=$?
if [ "$r_old" = "True 'notempty'" ] && [ "$r_empty" = "True ''" ] && [ "$r_file" = "True 'notadir'" ] && [ "$r_none" = "True ''" ] \
        && [ "$r_rc" -ne 0 ] && [ -e "$PS/real-old/delsnaps.sh" ] && [ "$(ls -A "$PS/real-old")" = delsnaps.sh ] && ! grep -q 'git clone' "$PS/ssh.argv"; then
    ok "preparesource: the real probe tells an old non-empty dir, an empty dir, a file and no path apart; prepare-source leaves the old dir as it was"
else
    bad "preparesource: real probe" "old=$r_old empty=$r_empty file=$r_file none=$r_none rc=$r_rc" "$(ls -A "$PS/real-old")" "$(cat "$PS/err")"
fi
rm -rf "$PS/real-old" "$PS/real-empty" "$PS/real-file"
# An old copy WITH an executable zfs-backup.sh but no .git (install test,
# 2026-11-05): not a package -- the directory is busy. The same files with a
# .git are the package (and then nothing is reported as blocking: zfs-backup.sh, json).
mkdir -p "$PS/real-oldpkg" "$PS/real-git/.git"
printf '#!/bin/bash\n' > "$PS/real-oldpkg/zfs-backup.sh"; cp "$PS/real-oldpkg/zfs-backup.sh" "$PS/real-git/"
chmod +x "$PS/real-oldpkg/zfs-backup.sh" "$PS/real-git/zfs-backup.sh"
real_pkg() { SOURCE_REPO_DIR="$1" ps_run check-source real --json | "$PY_OR_PYTHON" -c 'import sys,json; d=json.load(sys.stdin); print(d["package"]["ok"], repr(d["repo_dir_blocked"]))' 2>/dev/null; }
r_op=$(real_pkg "$PS/real-oldpkg"); r_g=$(real_pkg "$PS/real-git")
if [ "$r_op" = "False 'notempty'" ] && [ "$r_g" = "True ''" ]; then
    ok "preparesource: the real probe -- old scripts with zfs-backup.sh but no .git are NOT the package (busy dir); with .git they are"
else
    bad "preparesource: real probe, old copy with zfs-backup.sh" "oldpkg=$r_op git=$r_g" "$(cat "$PS/err")"
fi
rm -rf "$PS/real-oldpkg" "$PS/real-git"
# apt 404 from the security archive (first install on Debian 11, 2026-11-04):
# the lists named bullseye-security debs security.debian.org no longer served;
# the same package from the main archive installed. Stub apt-get fails every
# install with that 404 (APT404=1) or with a plain "Unable to locate"
# (APT404=0), except PKG=<the main-archive version>; apt-cache madison lists
# the security version first, as the real one sorts it. Both installers --
# the remote command prepare-source/the sudo check send, and deploy.sh's own
# apt_install_with_fallback -- run for real against it.
AP="$PS/apt"; mkdir -p "$AP"
cat > "$AP/apt-get" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${APT_LOG:?}"
[ "$1" = update ] && exit 0
for a in "$@"; do case "$a" in *=1:2.30.2-1+deb11u2) exit 0 ;; esac; done
if [ "${APT404:-1}" -eq 1 ]; then
    echo "E: Failed to fetch http://security.debian.org/debian-security/pool/updates/main/g/git/git_2.30.2-1+deb11u5_amd64.deb  404  Not Found [IP: 151.101.2.132 80]"
else
    echo "E: Unable to locate package git"
fi
exit 100
EOF
cat > "$AP/apt-cache" <<'EOF'
#!/bin/bash
echo "       git | 1:2.30.2-1+deb11u5 | http://security.debian.org bullseye-security/main amd64 Packages"
echo "       git | 1:2.30.2-1+deb11u2 | http://ftp.debian.org/debian bullseye/main amd64 Packages"
EOF
chmod +x "$AP/apt-get" "$AP/apt-cache"
if grep -q '^remote_apt_install_cmd() {' "$ZFSBACKUP"; then
    eval "$(product_fn "$ZFSBACKUP" remote_apt_install_cmd)"
    eval "$(product_fn "$ZFSBACKUP" apt_main_archive_pins)"
    : > "$AP/log"; r404_rc=0; r404=$(PATH="$AP:$PATH" APT_LOG="$AP/log" APT404=1 bash -c "$(remote_apt_install_cmd git)" 2>&1) || r404_rc=$?
    r404_log=$(cat "$AP/log")
    : > "$AP/log"; rno_rc=0; rno=$(PATH="$AP:$PATH" APT_LOG="$AP/log" APT404=0 bash -c "$(remote_apt_install_cmd git)" 2>&1) || rno_rc=$?
    rno_log=$(cat "$AP/log")
    if [ "$r404_rc" -eq 0 ] && printf '%s' "$r404" | grep -q 'trying git=1:2.30.2-1+deb11u2 from the main archive' \
            && printf '%s\n' "$r404_log" | grep -qx 'install -y git=1:2.30.2-1+deb11u2' \
            && [ "$rno_rc" -eq 1 ] && printf '%s' "$rno" | grep -q '^E: Unable to locate package git' \
            && ! printf '%s\n' "$rno_log" | grep -q 'git='; then
        ok "apt 404: the remote install command takes the main-archive version on a 404 and says so; any other failure is apt's own line, rc 1"
    else
        bad "apt 404: remote install command" "404: rc=$r404_rc $r404" "$r404_log" "other: rc=$rno_rc $rno" "$rno_log"
    fi
else
    bad "apt 404: remote install command" "zfs-backup.sh has no remote_apt_install_cmd"
fi
(
    warn() { echo "!!! $*" >&2; }
    eval "$(product_fn "$REPO/deploy.sh" apt_install_with_fallback)"
    eval "$(product_fn "$REPO/deploy.sh" apt_main_archive_pins)"
    export PATH="$AP:$PATH" APT_LOG="$AP/log"
    : > "$AP/log"; d404_rc=0; APT404=1 apt_install_with_fallback git > "$AP/d404.out" 2>&1 || d404_rc=$?
    d404_log=$(cat "$AP/log"); d404_fb="$APT_FALLBACK"
    : > "$AP/log"; dno_rc=0; APT404=0 apt_install_with_fallback git > "$AP/dno.out" 2>&1 || dno_rc=$?
    dno_err="$APT_LAST_ERR"; dno_log=$(cat "$AP/log")
    # APT_FALLBACK is what check_dep names, its own call being silenced (lab 2026-11-05)
    if [ "$d404_rc" -eq 0 ] && grep -q 'trying git=1:2.30.2-1+deb11u2 from the main archive' "$AP/d404.out" \
            && [ "$d404_fb" = "git=1:2.30.2-1+deb11u2" ] && [ -z "$APT_FALLBACK" ] \
            && printf '%s\n' "$d404_log" | grep -qx 'install -y --no-install-recommends git=1:2.30.2-1+deb11u2' \
            && [ "$dno_rc" -ne 0 ] && [ "$dno_err" = "E: Unable to locate package git" ] \
            && ! printf '%s\n' "$dno_log" | grep -q 'git='; then
        echo "PASS"
    else
        echo "FAIL 404: rc=$d404_rc $(tr '\n' ' ' < "$AP/d404.out") | $d404_log || other: rc=$dno_rc err='$dno_err' | $dno_log"
    fi
) > "$AP/deploy.res" 2>&1
case "$(tail -1 "$AP/deploy.res")" in
    PASS) ok "apt 404: deploy.sh's apt_install_with_fallback takes the main-archive version on a 404 and says so; otherwise APT_LAST_ERR carries apt's line for check_dep" ;;
    *)    bad "apt 404: deploy.sh apt_install_with_fallback" "$(cat "$AP/deploy.res")" ;;
esac
rm -rf "$AP"
# apt 404 on a DEPENDENCY (SITE-C pve0, 2026-11-05): git from the main archive
# still pulled git-man from the security archive -- a 404 again, and the
# wizard's prepare-source failed. The stub is apt as measured on pve1 that
# night: plain git -> 404 for git-man and git; git=<main> alone -> 404 for
# git-man; both pinned -> installed. APTFIRST=git shows only git's 404 first,
# so the dependency surfaces on the second try.
AD="$PS/aptdep"; mkdir -p "$AD"
cat > "$AD/apt-get" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${APT_LOG:?}"
[ "$1" = update ] && exit 0
g=0; m=0
for a in "$@"; do case "$a" in git=1:2.30.2-1+deb11u2) g=1 ;; git-man=1:2.30.2-1+deb11u2) m=1 ;; esac; done
[ $g -eq 1 ] && [ $m -eq 1 ] && exit 0
f404() { echo "E: Failed to fetch http://security.debian.org/pool/updates/main/g/git/$1_2.30.2-1%2bdeb11u5_$2.deb  404  Not Found [IP: 199.232.18.132 80]"; }
[ $g -eq 1 ] || [ "${APTFIRST:-both}" = git ] || f404 git-man all
[ $g -eq 1 ] || f404 git amd64
[ $g -eq 1 ] && f404 git-man all
echo "E: Unable to fetch some archives, maybe run apt-get update or try with --fix-missing?"
exit 100
EOF
cat > "$AD/apt-cache" <<'EOF'
#!/bin/bash
echo "       $2 | 1:2.30.2-1+deb11u5 | http://security.debian.org bullseye-security/main amd64 Packages"
echo "       $2 | 1:2.30.2-1+deb11u2 | http://ftp.pl.debian.org/debian bullseye/main amd64 Packages"
EOF
chmod +x "$AD/apt-get" "$AD/apt-cache"
dep_pins="git=1:2.30.2-1+deb11u2 git-man=1:2.30.2-1+deb11u2"
dep_res=""
eval "$(product_fn "$ZFSBACKUP" remote_apt_install_cmd)"
eval "$(product_fn "$ZFSBACKUP" apt_main_archive_pins)"
for first in both git; do
    : > "$AD/log"; rc=0; out=$(PATH="$AD:$PATH" APT_LOG="$AD/log" APTFIRST=$first bash -c "$(remote_apt_install_cmd git)" 2>&1) || rc=$?
    [ "$rc" -eq 0 ] && [ "$(tail -1 "$AD/log")" = "install -y $dep_pins" ] \
        && printf '%s' "$out" | grep -q "^apt: 404 for git .*trying $dep_pins from the main archive" \
        || dep_res="$dep_res remote/$first: rc=$rc $(tr '\n' ' ' < "$AD/log") | $out;"
done
(
    warn() { echo "!!! $*" >&2; }
    eval "$(product_fn "$REPO/deploy.sh" apt_install_with_fallback)"
    eval "$(product_fn "$REPO/deploy.sh" apt_main_archive_pins)"
    export PATH="$AD:$PATH" APT_LOG="$AD/log"
    for first in both git; do
        : > "$AD/log"; rc=0; APTFIRST=$first apt_install_with_fallback git > "$AD/d.out" 2>&1 || rc=$?
        [ "$rc" -eq 0 ] && [ "$APT_FALLBACK" = "$dep_pins" ] \
            && [ "$(tail -1 "$AD/log")" = "install -y --no-install-recommends $dep_pins" ] \
            || echo "deploy/$first: rc=$rc fb='$APT_FALLBACK' $(tr '\n' ' ' < "$AD/log")"
    done
) > "$AD/deploy.res" 2>&1
dep_res="$dep_res$(cat "$AD/deploy.res")"
# apt's output is data: a 404 line whose file name is not a Debian package
# name adds no pin (the pins go unquoted into apt-get)
odd=$(PATH="$AD:$PATH" apt_main_archive_pins git 'E: Failed to fetch http://x/pool/main/g/g$(id)*_1_all.deb  404  Not Found [IP: 1.2.3.4 80]')
[ "$odd" = "git=1:2.30.2-1+deb11u2" ] || dep_res="$dep_res odd name: '$odd';"
# the two copies of apt_main_archive_pins are one function
[ "$(product_fn "$ZFSBACKUP" apt_main_archive_pins)" = "$(product_fn "$REPO/deploy.sh" apt_main_archive_pins)" ] \
    || dep_res="$dep_res apt_main_archive_pins differs between zfs-backup.sh and deploy.sh;"
if [ -z "$dep_res" ]; then
    ok "apt 404 on a dependency: both installers pin git AND git-man to the main archive (one try, or a second when the dependency's 404 shows later); the two copies match"
else
    bad "apt 404 on a dependency" "$dep_res"
fi
rm -rf "$AD"
rm -f "$PS/ssh.argv"
if ! ps_run prepare-source dead --yes >"$PS/out" && grep -q 'no root SSH channel to dead' "$PS/err" && grep -q 'ssh-copy-id root@dead' "$PS/err" && ! grep -q 'git clone' "$PS/ssh.argv"; then
    ok "preparesource: no ssh channel = refusal naming ssh-copy-id as the operator's step; nothing attempted"
else
    bad "preparesource: dead" "$(cat "$PS/err")" "$(cat "$PS/ssh.argv" 2>/dev/null)"
fi
fi   # --- koniec sekcji preparesource ---

if want delrel; then
# ============================================================================
# delrel: THE WHOLE REMOVAL AS ONE COMMAND, and the freeze grant (2026-09-20)
#
# Owner: "Musi byc obsluzone z GUI pauzowanie i usuwanie relacji (...) logicznie
# pakiet musi byc spojny." Measured on pve10 <- pve11: after remove-client the
# wizard offered the same name again and the plan said "removed and cannot be
# revived". delete-relation composes the three existing halves; what it SKIPS it
# skips on evidence read from the records, and that is what is pinned here. The
# three halves themselves are exercised live (create -> pause -> resume -> delete
# -> create again under the same name), not by this section.
# ============================================================================
DR="$WORK/delrel"; rm -rf "$DR"; mkdir -p "$DR/clients"
# 2026-10-12 (pve9b): removing the LAST relationship of a config that still holds a
# REPLICA took the whole cron block, the replica's lines and monitor with it -- the
# remote delete path asked for [dataset:]/[prune:] only. Both delete paths now ask
# config_has_job_sections, which counts a replica; pinned on the helper and on the
# call site of each path (the paths themselves need a live host -- done on pve9b).
printf '[defaults]
	host_label = x
[replica:r]
	source = tank/a
' > "$DR/onlyrep.conf"
printf '[defaults]
	host_label = x
[template:t]
	keep = 1
' > "$DR/norep.conf"
_h1=$( ( . "$ZFSBACKUP" >/dev/null 2>&1; config_has_job_sections "$DR/onlyrep.conf" && echo y || echo n ) )
_h2=$( ( . "$ZFSBACKUP" >/dev/null 2>&1; config_has_job_sections "$DR/norep.conf" && echo y || echo n ) )
_cs=$(awk '/^cmd_remove_client\(\)|^remove_local_relation\(\)/{f=1} f&&/config_has_job_sections "\$workfile"/{n++} END{print n+0}' "$ZFSBACKUP")
if [ "$_h1:$_h2" = "y:n" ] && [ "$_cs" -ge 2 ] && ! grep -qF "grep -qE '^\\[(dataset|prune):' \"\$workfile\"" "$ZFSBACKUP"; then
    ok "delrel: a config left with only a REPLICA still has jobs -- both delete paths keep the cron block (no [dataset|prune]-only test left)"
else
    bad "delrel: replica keeps the block" "helper=$_h1:$_h2 call-sites=$_cs"
fi
printf 'CLIENT_NAME=a\nSTATE=active\nPEER_HOST=10.0.0.5\nACTIVE_ENDPOINT=10.0.0.5:22\nCLIENT_TARGET=tank/b\nMANAGED_DATASETS=tank/b/10.0.0.5/p/x\n' > "$DR/clients/a.conf"
printf 'CLIENT_NAME=b\nSTATE=active\nPEER_HOST=10.0.0.5\n' > "$DR/clients/b.conf"
printf 'CLIENT_NAME=c\nSTATE=removed\nPEER_HOST=10.0.0.9\nACTIVE_ENDPOINT=10.0.0.9:2222\n' > "$DR/clients/c.conf"
printf 'CLIENT_NAME=d\nSTATE=removed\nPEER_HOST=10.0.0.5\n' > "$DR/clients/d.conf"
dr_run() { ( CLIENTS_DIR="$DR/clients" bash "$ZFSBACKUP" delete-relation "$@" ) 2>"$DR/err"; }
DROUT=$(dr_run a); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$DROUT" | grep -q '1\. collector : remove-client a ' \
   && printf '%s' "$DROUT" | grep -q '2\. source    : skipped -- other relationships still use 10.0.0.5: b$' \
   && printf '%s' "$DROUT" | grep -q '3\. record    : clean-relationships.sh --purge=a ' \
   && printf '%s' "$DROUT" | grep -q '4\. copies    : KEPT on this host (tank/b/10.0.0.5/p/x)' \
   && printf '%s' "$DROUT" | grep -q '^plan only\. Re-run with --yes' && [ -f "$DR/clients/a.conf" ]; then
    ok "delrel: a peer shared with another LIVE relationship keeps its source half (the removed record 'd' on the same peer does not count); copies are kept; without --yes it is a plan and nothing moves"
else
    bad "delrel: plan for a shared peer" "rc=$rc" "$DROUT" "$(cat "$DR/err")"
fi
# U149-c (pve0, 2026-11-05): the shipped quiesce_whitelist_gaps over a block of
# real pve0 shape and a stub zfs. The account's whitelist names 102's disks; the
# -q line on hdd/lxc with -R also reaches CT 105, which it lists; the parent-only
# -q line (no -R) and the line without -q list nothing; root lists nothing.
QG="$(mktemp -d)"; mkdir -p "$QG/bin" "$QG/allow"
qgfn=$(sed -n '/^quiesce_whitelist_gaps() {/,/^}$/p' "$ZFSBACKUP")
cat > "$QG/bin/zfs" <<'EOF'
#!/bin/bash
# zfs list [-r] -H -o name -- <ds>
r=0; for a in "$@"; do [ "$a" = -r ] && r=1; done; ds="${@: -1}"
# REV-20261105-188: QG_FAIL=<ds>:before|after -- this listing fails with rc 77, before
# any row or after the rows it has (a pool going away mid-walk).
case "${QG_FAIL:-}" in "$ds:before") echo "cannot open '$ds': stub failure" >&2; exit 77 ;; esac
all="hdd/lxc
hdd/lxc/subvol-102-disk-0
hdd/lxc/subvol-102-disk-1
hdd/lxc/subvol-105-disk-0"
if [ "$r" = 1 ]; then printf '%s\n' "$all" | grep -E "^$ds(/|$)"; else printf '%s\n' "$all" | grep -xF "$ds"; fi
rc=$?
case "${QG_FAIL:-}" in "$ds:after") echo "cannot iterate '$ds': stub failure" >&2; exit 77 ;; esac
exit "$rc"
EOF
chmod +x "$QG/bin/zfs"
printf '# managed\nhdd/lxc/subvol-102-disk-0\nhdd/lxc/subvol-102-disk-1\n' > "$QG/allow/zfsbackup"
J='/h/zfs-job.sh "pve0 rel daily snapshot (x)" --log=/h/cron.log --detail=8 -- /h/zfs-snapshot-all/snapsend.sh -m "automated_daily_"'
{ printf '27 1 * * * %s -R -E vzdump -q auto,degrade -L rel "hdd/lxc"\n' "$J"
  printf '27 1 * * * %s -q auto,degrade -L rel "hdd/lxc"\n' "$J"
  printf '17 * * * * %s -R -E vzdump -L rel "hdd/lxc"\n' "$J"; } > "$QG/blk"
head -1 "$QG/blk" > "$QG/blk1"; sed -n 2,3p "$QG/blk" > "$QG/blk23"
qg() { PATH="$QG/bin:$PATH" QUIESCE_ALLOW_DIR="$QG/allow" bash -c "$qgfn
quiesce_whitelist_gaps '$1' '$2'"; }
qg_all=$(qg zfsbackup "$QG/blk"); qg_23=$(qg zfsbackup "$QG/blk23"); qg_root=$(qg root "$QG/blk1")
rm "$QG/allow/zfsbackup"; qg_none=$(qg zfsbackup "$QG/blk1")
if [ -n "$qgfn" ] && [ "$qg_all" = "105 hdd/lxc/subvol-105-disk-0" ] && [ -z "$qg_23" ] && [ -z "$qg_root" ] \
        && [ "$(printf '%s\n' "$qg_none" | wc -l)" = 3 ] && grep -q 'quiesce_whitelist_warn "$(cron_target_user)" "$_blk"' "$ZFSBACKUP"; then
    ok "U149-c: a -q line of a delegated account names the guest its whitelist misses (CT 105), parent-only and -q-less lines and root name none, no whitelist = every guest; the install path asks it"
else
    bad "U149-c: quiesce_whitelist_gaps" "all=[$qg_all] 23=[$qg_23] root=[$qg_root] none=[$qg_none]"
fi
# REV-20261105-188: a listing that fails is not an empty answer. Job side and
# whitelist side, failing before any row and after the rows it has: the answer is
# "? <dataset> <reason>", and no gap line is built from the job side's partial rows.
# The caller (quiesce_whitelist_warn, as the install path runs it) says UNKNOWN with
# the dataset and the reason. Controls: the healthy answers above, and a healthy
# whitelist with a failure elsewhere still naming CT 105.
printf '# managed\nhdd/lxc/subvol-102-disk-0\nhdd/lxc/subvol-102-disk-1\n' > "$QG/allow/zfsbackup"
qgwfn=$(sed -n '/^quiesce_whitelist_warn() {/,/^}$/p' "$ZFSBACKUP")
qgf() { QG_FAIL="$3" PATH="$QG/bin:$PATH" QUIESCE_ALLOW_DIR="$QG/allow" bash -c "$qgfn
quiesce_whitelist_gaps '$1' '$2'"; }
qgw() { QG_FAIL="$3" PATH="$QG/bin:$PATH" QUIESCE_ALLOW_DIR="$QG/allow" bash -c "warn() { echo \"WARNING: \$*\"; }
$qgfn
$qgwfn
quiesce_whitelist_warn '$1' '$2'" 2>&1; }
r188_bad=""
for _m in before after; do
    _o=$(qgf zfsbackup "$QG/blk1" "hdd/lxc:$_m")
    case "$_o" in "? hdd/lxc zfs list rc=77: cannot "*) ;; *) r188_bad="$r188_bad job-$_m=[$_o]" ;; esac
    printf '%s\n' "$_o" | grep -q '^105 ' && r188_bad="$r188_bad job-$_m-gap-from-partial"
    _o=$(qgf zfsbackup "$QG/blk1" "hdd/lxc/subvol-102-disk-0:$_m")
    printf '%s\n' "$_o" | grep -q '^? hdd/lxc/subvol-102-disk-0 zfs list rc=77: cannot ' || r188_bad="$r188_bad allow-$_m=[$_o]"
    _w=$(qgw zfsbackup "$QG/blk1" "hdd/lxc:$_m"); _wrc=$?
    case "$_w" in *"is UNKNOWN -- hdd/lxc: zfs list rc=77: cannot "*) ;; *) r188_bad="$r188_bad warn-$_m=[$_w]" ;; esac
    case "$_w" in *"does not cover:"*) r188_bad="$r188_bad warn-$_m-claims-gaps" ;; esac
    [ "$_wrc" -eq 0 ] || r188_bad="$r188_bad warn-$_m-rc=$_wrc"
    # whitelist side through the caller: UNKNOWN names the root, and the gap list that
    # follows is qualified (a covered guest can look uncovered when its root failed)
    _w=$(qgw zfsbackup "$QG/blk1" "hdd/lxc/subvol-102-disk-0:$_m"); _wrc=$?
    case "$_w" in *"is UNKNOWN -- hdd/lxc/subvol-102-disk-0: zfs list rc=77: cannot "*"may be incomplete"*) ;; *) r188_bad="$r188_bad warn-allow-$_m=[$_w]" ;; esac
    [ "$_wrc" -eq 0 ] || r188_bad="$r188_bad warn-allow-$_m-rc=$_wrc"
done
# Control with a real failure: the second whitelist root fails, the first still covers
# CT 102 -- the answer is its '?' line AND the known gap 105, nothing else.
_ctl=$(qgf zfsbackup "$QG/blk1" "hdd/lxc/subvol-102-disk-1:before" | LC_ALL=C sort)
_wctl=$(qgw zfsbackup "$QG/blk1" "")
_wroot=$(qgw root "$QG/blk1" "hdd/lxc:before")
if [ -z "$r188_bad" ] && [ "$(printf '%s\n' "$_ctl" | sed -n 2p)" = "? hdd/lxc/subvol-102-disk-1 zfs list rc=77: cannot open 'hdd/lxc/subvol-102-disk-1': stub failure" ] \
        && [ "$(printf '%s\n' "$_ctl" | sed -n 1p)" = "105 hdd/lxc/subvol-105-disk-0" ] && [ "$(printf '%s\n' "$_ctl" | wc -l)" = 2 ] && [ -z "$_wroot" ] \
        && case "$_wctl" in *"does not cover: 105 (hdd/lxc/subvol-105-disk-0)"*) ! printf '%s' "$_wctl" | grep -q UNKNOWN ;; *) false ;; esac; then
    ok "REV-188: a failed zfs list (job or whitelist side, before or after rows) is '? <ds> <reason>' and the install warning says UNKNOWN with it; no gap from partial rows; healthy answer, root and the known gap unchanged"
else
    bad "REV-188: failed enumeration in the quiesce preflight" "${r188_bad:- none}" "ctl=[$_ctl] root=[$_wroot]" "warn=[$_wctl]"
fi
# REV-188 round 1: the INSTALL PATH itself. The shipped atomic_replace_and_install runs
# with its outside neighbours stubbed -- gen-cron renders the block above and records
# --install, the crontab reads empty, the runnability check (not the subject) passes --
# and the real quiesce functions, warn and zfs (with the failure injected). Asserted:
# the operator's stderr carries UNKNOWN with the dataset and reason, the install still
# happens (config swapped, gen-cron --install called) and the status is 0. Control:
# a healthy listing warns the known gap and no UNKNOWN, same status.
mkdir -p "$QG/inst"
qgi() {   # <QG_FAIL> -> "rc=<n>" line, then stderr of the install
    printf 'new config\n' > "$QG/inst/work.conf"; printf 'old config\n' > "$QG/inst/real.conf"; rm -f "$QG/inst/installed"
    ( source "$ZFSBACKUP" >/dev/null 2>&1
      export PATH="$QG/bin:$PATH" QUIESCE_ALLOW_DIR="$QG/allow" QG_FAIL="$1"
      cron_target_user() { echo zfsbackup; }
      gencron_as_target() { case " $* " in *" --install "*) : > "$QG/inst/installed" ;; *) cat "$QG/blk1" ;; esac; }
      crontab_for_target() { :; }; assert_block_runnable_by() { return 0; }
      warn_if_block_has_other_source() { :; }; workfile_untrack() { :; }
      atomic_replace_and_install "$QG/inst/real.conf" "$QG/inst/work.conf" 2>"$QG/inst/err" >/dev/null
      echo "rc=$?" ) 2>/dev/null
    cat "$QG/inst/err"
}
r188i_bad=""
for _m in before after; do
    _i=$(qgi "hdd/lxc:$_m")
    case "$_i" in "rc=0"*) ;; *) r188i_bad="$r188i_bad $_m-status=[$(printf '%s' "$_i" | head -1)]" ;; esac
    case "$_i" in *"is UNKNOWN -- hdd/lxc: zfs list rc=77: cannot "*) ;; *) r188i_bad="$r188i_bad $_m-no-unknown=[$(printf '%s' "$_i" | tail -n +2 | cut -c1-200)]" ;; esac
    { [ -e "$QG/inst/installed" ] && [ "$(cat "$QG/inst/real.conf")" = "new config" ]; } || r188i_bad="$r188i_bad $_m-not-installed"
done
_ih=$(qgi "")
if [ -z "$r188i_bad" ] && case "$_ih" in "rc=0"*"does not cover: 105 (hdd/lxc/subvol-105-disk-0)"*) ! printf '%s' "$_ih" | grep -q UNKNOWN ;; *) false ;; esac \
        && [ -e "$QG/inst/installed" ]; then
    ok "REV-188: the real install path (atomic_replace_and_install) with a failed zfs list -- UNKNOWN with the dataset and reason on stderr, config swapped, gen-cron --install run, status 0; healthy control warns the known gap only"
else
    bad "REV-188: install path with a failed listing" "${r188i_bad:- none}" "healthy=[$(printf '%s' "$_ih" | tr '\n' ' ' | cut -c1-300)]"
fi
rm -rf "$QG"
# U165 (CI 2026-11-05, run 42100030120): cron_block_source fed the managed block to
# `grep -m1`, which leaves after the first `# Source:` line while sed still writes the
# rest. With SIGPIPE ignored (as it was in that CI job) sed says "couldn't flush stdout:
# Broken pipe" and, under pipefail, the status is non-zero; list-jobs --json got the
# message inside its JSON. A block well past the pipe buffer makes the race certain.
CBS="$(mktemp)"
{ echo '# BEGIN zfs-backup-managed (generated)'
  echo '# Source: /etc/zfs-backup/jobs.conf -- DO NOT EDIT BY HAND'
  for _i in $(seq 1 20000); do echo "# filler line $_i of the managed block, long enough"; done
  echo '# Source: /tmp/second.conf -- not the first'
  echo '# END zfs-backup-managed'; } > "$CBS"
_cbs=$( ( trap '' PIPE; cron_block_source < "$CBS"; echo "rc=$?" ) 2>"$CBS.err" )
_cbs_err=$(head -c 200 "$CBS.err")
if [ "$_cbs" = "/etc/zfs-backup/jobs.conf
rc=0" ] && [ -z "$_cbs_err" ]; then
    ok "U165: cron_block_source over a block past the pipe buffer, SIGPIPE ignored -- the first Source path, status 0, nothing on stderr"
else
    bad "U165: cron_block_source with an early reader" "got=[$_cbs]" "stderr=[$_cbs_err]"
fi
rm -f "$CBS" "$CBS.err"
# T7 (install test 2026-11-05): two live records with NO peer are not a shared
# pairing -- the plan names no "other relationships" and no empty peer.
printf 'CLIENT_NAME=np1\nSTATE=active\n' > "$DR/clients/np1.conf"
printf 'CLIENT_NAME=np2\nSTATE=active\n' > "$DR/clients/np2.conf"
DROUT=$(dr_run np1)
if printf '%s' "$DROUT" | grep -q '2\. source    : skipped -- the record names no peer' \
   && ! printf '%s' "$DROUT" | grep -q 'other relationships still use'; then
    ok "delrel: records without a peer do not share one -- no 'other relationships still use :' for an empty peer"
else
    bad "delrel: empty peer counted as shared" "$DROUT" "$(cat "$DR/err")"
fi
rm -f "$DR/clients/np1.conf" "$DR/clients/np2.conf"
DROUT=$(dr_run c)
if printf '%s' "$DROUT" | grep -q "1\. collector : skipped -- the record already says 'removed'" \
   && printf '%s' "$DROUT" | grep -q '2\. source    : on 10.0.0.9 (10.0.0.9:2222), as root over SSH: deploy.sh --leave=' \
   && printf '%s' "$DROUT" | grep -q '4\. copies    : KEPT on this host -- pass'; then
    ok "delrel: on a record that already says 'removed' the collector half is skipped -- the verb then means 'free the name'; a never-activated record (no MANAGED_DATASETS) is not a crash; the port comes from the recorded endpoint"
else
    bad "delrel: plan for a removed record" "$DROUT" "$(cat "$DR/err")"
fi
# Owner note 11 (2026-10-08): a removed COLLECTOR record whose name is also this
# host's live SOURCE identity (account zfsbackup-NAME + peers/NAME.conf) -- the purge
# groups by name and refused forever. Only the record is archived; peers/ stays.
mkdir -p "$DR/peers"; printf 'PEER_JOIN_GRANTED_DATASETS="p/x"\n' > "$DR/peers/c.conf"
dr_src() {   # <args...> -> output; account zfsbackup-c "exists" via a stubbed id
    ( CLIENTS_DIR="$DR/clients" PEER_STATE_DIR="$DR/peers"
      . "$ZFSBACKUP"
      id() { [ "$1" = zfsbackup-c ]; }
      rux_root_ssh() { echo "SSH $*"; return 0; }
      cmd_delete_relation "$@" ) 2>&1
}
DROUT=$(dr_src c)
if printf '%s' "$DROUT" | grep -q "3\. record    : archived as c.conf.removed-<time> -- 'c' is also this host's live SOURCE identity" \
   && [ -f "$DR/clients/c.conf" ]; then
    ok "delrel: plan -- a removed record whose name is this host's live SOURCE identity is ARCHIVED, not purged"
else
    bad "delrel: plan for a removed record named like a live source identity" "$DROUT"
fi
DROUT=$(dr_src c --keep-source --yes)
if [ ! -f "$DR/clients/c.conf" ] && ls "$DR/clients"/c.conf.removed-* >/dev/null 2>&1 && [ -s "$DR/peers/c.conf" ] \
   && ! printf '%s' "$DROUT" | grep -q 'clean-relationships'; then
    ok "delrel: --yes archives ONLY clients/c.conf (kept as c.conf.removed-<time>), peers/c.conf is untouched and no purge runs"
else
    bad "delrel: archive of a removed record named like a live source identity" "$DROUT" "$(ls "$DR/clients" "$DR/peers")"
fi
mv "$DR/clients"/c.conf.removed-* "$DR/clients/c.conf" 2>/dev/null; rm -rf "$DR/peers"
# SETTINGS (owner 2026-10-19: "nowy plik ustawień z sekcjami", F10). The verb reads
# the registry, validates, plans, and with --yes writes the file and applies: a
# cron key re-renders the managed blocks, a host key rewrites that host line.
# The two appliers are stubbed -- what is pinned is WHICH runs for WHICH key.
ST="$WORK/settings"; rm -rf "$ST"; mkdir -p "$ST"
st_run() {   # <args...> -> output (+ APPLY lines from the stubs)
    ( SETTINGS_FILE="$ST/settings.ini" CLIENTS_DIR="$DR/clients"
      . "$ZFSBACKUP"
      id() { [ "${1:-}" = -u ] && { echo 0; return 0; }; command id "$@"; }
      settings_reinstall_crons() { echo "APPLY cron"; }
      settings_rewrite_host_line() { echo "APPLY host $1 $2"; }
      cmd_settings "$@" ) 2>&1
}
printf '[alerts]\nemail = a@b.pl\n' > "$ST/settings.ini"
SP1=$(st_run); SP2=$(st_run set alerts.digest_time=06:30 monitor.interval=10m); SP3=$(st_run set alerts.digest_time=25:00)
SP4=$(st_run set alerts.digest_time=06:30 monitor.interval=10m capacity.threshold=85 --yes)
SP5=$(st_run set nosuch.key=1); SP6=$(st_run get alerts.digest_time)
if printf '%s' "$SP1" | grep -qE 'alerts\.email +a@b\.pl +\(file\)' && printf '%s' "$SP1" | grep -qE 'alerts\.digest_time +07:00 +\(default\)' \
   && printf '%s' "$SP2" | grep -q 'alerts.digest_time       07:00 -> 06:30' && printf '%s' "$SP2" | grep -q '^plan only' && ! printf '%s' "$SP2" | grep -q APPLY \
   && printf '%s' "$SP3" | grep -q 'HH:MM' && printf '%s' "$SP5" | grep -q 'unknown key' \
   && printf '%s' "$SP4" | grep -q '^APPLY cron$' && printf '%s' "$SP4" | grep -q '^APPLY host /alert-digest.sh 30 6 \* \* \*$' \
   && ! printf '%s' "$SP4" | grep -q 'APPLY host /check-pool' && [ "$SP6" = "06:30" ] \
   && grep -q '^threshold = 85$' "$ST/settings.ini" && grep -q '^email = a@b.pl$' "$ST/settings.ini"; then
    ok "settings: list with sources, plan without --yes changes nothing, a bad value and an unknown key refused, --yes writes and applies exactly the cron/host part each key needs"
else
    bad "settings verb" "$SP1" "$SP2" "$SP3" "$SP4" "$SP5" "get=$SP6" "$(cat "$ST/settings.ini")"
fi
# The alert scripts read the same file (alert-env.sh): [alerts] wins over zfs-alert.conf,
# the environment over both.
printf 'ZFS_ALERT_EMAIL=old@x.pl\nZFS_ALERT_MODE=immediate\n' > "$ST/zfs-alert.conf"
printf '[alerts]\nemail = new@x.pl\nrepeat_after = 2h\n[capacity]\nthreshold = 80\n' > "$ST/s2.ini"
AE=$( ( unset ZFS_ALERT_EMAIL ZFS_ALERT_MODE ZFS_ALERT_COOLDOWN ZFS_CAPACITY_THRESHOLD
        ZFS_ALERT_CONF="$ST/zfs-alert.conf" SETTINGS_FILE="$ST/s2.ini"
        . "$REPO/hostscripts/alert-env.sh"; echo "$ZFS_ALERT_EMAIL $ZFS_ALERT_MODE $ZFS_ALERT_COOLDOWN $ZFS_CAPACITY_THRESHOLD" ) )
AE2=$( ( ZFS_ALERT_EMAIL=env@x.pl ZFS_ALERT_CONF="$ST/zfs-alert.conf" SETTINGS_FILE="$ST/s2.ini"
         . "$REPO/hostscripts/alert-env.sh"; echo "$ZFS_ALERT_EMAIL" ) )
if [ "$AE" = "new@x.pl immediate 7200 80" ] && [ "$AE2" = "env@x.pl" ]; then
    ok "settings: alert-env.sh -- [alerts]/[capacity] win over zfs-alert.conf (which still fills the rest), the environment wins over both"
else
    bad "settings: alert-env.sh precedence" "got: $AE / $AE2"
fi
rm -rf "$ST"
# U20 (owner 2026-10-19, g3-bc): add-source on a MIRROR -- activation measures the
# committed scope against RUX_SOURCE's dataset list, so the list must follow the scope
# (REQUESTED_DATASETS is empty on a mirror). The source side and the re-activation are
# stubbed; what is pinned is the record the re-activation then reads.
printf 'CLIENT_NAME=m\nSTATE=active\nPEER_HOST=10.0.0.6\nACTIVE_ENDPOINT=10.0.0.6:22\nRUX_MODE=sync\nRUX_SOURCE=10.0.0.6:p/ct\nREQUESTED_DATASETS=\x27\x27\nMANAGED_DATASETS=p/ct\n' > "$DR/clients/m.conf"
as_mirror() {   # <dataset> -> RUX_SOURCE the stubbed activate-client saw
    ( CLIENTS_DIR="$DR/clients" COLLECTOR_LABEL=pve9
      . "$ZFSBACKUP"
      rux_root_ssh() { case "$*" in *awk*) echo ALREADY-IN-SCOPE ;; esac; return 0; }
      bash() { [ "${2:-}" = activate-client ] && echo "ACTIVATE saw $(record_get "$(client_conf_path m)" RUX_SOURCE)"; return 0; }
      crontab_for_target() { :; }
      add_source_first_copy() { :; }
      cmd_add_source m "$1" --yes ) 2>&1
}
AM1=$(as_mirror p/data); AM2=$(as_mirror p/data/docs)
# The same for a BACKUP the one-command form created (pve9b, re-created by import,
# 2026-10-19): it has RUX_SOURCE's list too, and activation measured the scope by it.
sed -i 's/^RUX_MODE=sync$/RUX_MODE=/' "$DR/clients/m.conf"
AM3=$(as_mirror p/db)
if printf '%s' "$AM1" | grep -q 'ACTIVATE saw 10.0.0.6:p/ct,p/data' && printf '%s' "$AM1" | grep -q "recorded in RUX_SOURCE of 'm'" \
   && printf '%s' "$AM2" | grep -q 'ACTIVATE saw 10.0.0.6:p/ct,p/data$' && ! printf '%s' "$AM2" | grep -q 'recorded in RUX_SOURCE' \
   && printf '%s' "$AM3" | grep -q 'ACTIVATE saw 10.0.0.6:p/ct,p/data,p/db$'; then
    ok "addsrc: the new dataset joins RUX_SOURCE's list BEFORE the re-activation -- mirror and one-command backup alike; a child of a listed root adds nothing (U20)"
else
    bad "addsrc: RUX_SOURCE request" "$AM1" "$AM2" "$AM3"
fi
rm -f "$DR/clients/m.conf"
# A record that never got its join (pending_enroll, no pairing key) -- what a failed
# import leaves. Loading its connection DIES, and that die ended the whole verb, rc 1
# and not a word, so the record could not be removed (pve10, 2026-10-19).
printf 'CLIENT_NAME=pe\nSTATE=pending_enroll\nPEER_HOST=10.0.0.8\nCLIENT_TARGET=tank/b\n' > "$DR/clients/pe.conf"
DPE=$(dr_run pe); dpe_rc=$?
if [ "$dpe_rc" -eq 0 ] && printf '%s' "$DPE" | grep -q "^delete-relation 'pe' (state=pending_enroll, peer=10.0.0.8):" \
   && printf '%s' "$DPE" | grep -q '^plan only'; then
    ok "delrel: a never-joined record (pending_enroll) gets its plan -- the load that dies is confined, not the verb"
else
    bad "delrel: pending_enroll record" "rc=$dpe_rc" "$DPE" "$(cat "$DR/err")"
fi
rm -f "$DR/clients/pe.conf"
# U16 (owner 2026-10-19): --check-source asks the plan whether root ssh to the source
# works at all. pve9 -> pve10 had none, and the composite stopped half-way. The probe is
# ONE `true` over the same channel; without the flag the plan opens no connection.
dr_probe() {   # <rc of the root channel> <args...> -> plan + "CALLS=<n>"
    local prc="$1"; shift
    ( CLIENTS_DIR="$DR/clients"
      . "$ZFSBACKUP"
      n=0; rux_root_ssh() { n=$((n + 1)); return "$prc"; }
      cmd_delete_relation "$@"; echo "CALLS=$n" ) 2>&1
}
DP_NO=$(dr_probe 255 c --check-source); DP_OK=$(dr_probe 0 c --check-source); DP_PLAIN=$(dr_probe 255 c)
if printf '%s' "$DP_NO" | grep -q '2\. source    : NO root SSH to 10.0.0.9:2222 from this host -- on 10.0.0.9, as root: cd .* && \./deploy.sh --leave=' \
   && printf '%s' "$DP_NO" | grep -q 'CALLS=1' \
   && printf '%s' "$DP_OK" | grep -q '2\. source    : on 10.0.0.9 (10.0.0.9:2222), as root over SSH: deploy.sh --leave=' \
   && printf '%s' "$DP_PLAIN" | grep -q '2\. source    : on 10.0.0.9' && printf '%s' "$DP_PLAIN" | grep -q 'CALLS=0'; then
    ok "delrel: --check-source -- no root channel: the plan says so with the manual --leave; channel up: the usual line; without the flag: no connection at all (U16)"
else
    bad "delrel: --check-source" "$DP_NO" "$DP_OK" "$DP_PLAIN"
fi
DROUT=$(dr_run a --keep-source --keep-record --destroy-copies)
if printf '%s' "$DROUT" | grep -q '2\. source    : skipped -- --keep-source' && printf '%s' "$DROUT" | grep -q "3\. record    : kept (--keep-record) -- the name 'a' stays taken" \
   && printf '%s' "$DROUT" | grep -q '4\. COPIES    : zfs destroy -r, on THIS host, of (from the record):' && printf '%s' "$DROUT" | grep -q '^ *tank/b/10.0.0.5/p/x$'; then
    ok "delrel: --keep-source / --keep-record / --destroy-copies each change exactly their own line of the plan, and the copies to destroy are NAMED"
else
    bad "delrel: option lines" "$DROUT"
fi
# U9 (2026-10-06): a relationship SEEDED and never activated has copies on disk
# but no MANAGED_DATASETS (activation writes it). The plan derives the landings
# the way the seed placed them, lists only those that EXIST, and drops one that
# sits under another listed one (destroy -r of the root takes it).
printf 'CLIENT_NAME=s\nSTATE=seed_complete\nPEER_HOST=10.0.0.7\nACTIVE_ENDPOINT=10.0.0.7:22\nCLIENT_TARGET=tank/b\n' > "$DR/clients/s.conf"
DROUT=$( ( CLIENTS_DIR="$DR/clients"
           . "$ZFSBACKUP"
           load_client_and_connection() { PEER_SAVED_MODE=backup PEER_SAVED_TARGET=tank/b LOAD_LABEL=10.0.0.7
                                          PEER_SAVED_DATASETS="hdd/ct hdd/ct/sub hdd/gone"; }
           zfs() { case "$*" in *tank/b/10.0.0.7/hdd/gone*) return 1 ;; *) return 0 ;; esac; }
           cmd_delete_relation s --keep-source --destroy-copies ) 2>&1 )
if printf '%s' "$DROUT" | grep -q '4\. COPIES    : zfs destroy -r, on THIS host, of (from the pairing -- seeded, never activated' \
   && [ "$(printf '%s\n' "$DROUT" | grep -c '^ *tank/b/10.0.0.7/hdd/ct$')" -eq 1 ] \
   && ! printf '%s' "$DROUT" | grep -q 'hdd/ct/sub\|hdd/gone' && ! printf '%s' "$DROUT" | grep -qF '(the record lists none)'; then
    ok "delrel: U9 -- a seeded, never-activated relationship's copies are derived from the pairing: the existing root is listed, its child is covered by -r, a missing one is not listed"
else
    bad "delrel: U9 -- copies after a seed without activation" "$DROUT"
fi
# G-1 (pve10 2026-10-22): a MIRROR writes under the source's own names. Its seed refused
# ('hdd/archive already exists and shares no common snapshot' -- pve10's OWN dataset), and
# the plan then offered that dataset as a copy to destroy. A mirror whose seed never
# finished: the derived paths are NOT offered, and --destroy-copies is refused before
# anything. Positive control: the same mirror after its seed lists them as before.
dr_mirror() {   # <seed_completed_at or ""> <args...>
    local sc="$1"; shift
    { printf 'CLIENT_NAME=m\nSTATE=seeding\nRUX_MODE=sync\nPEER_HOST=10.0.0.8\nACTIVE_ENDPOINT=10.0.0.8:22\n'
      [ -n "$sc" ] && printf 'SEED_COMPLETED_AT="%s"\n' "$sc"; } > "$DR/clients/m.conf"
    ( CLIENTS_DIR="$DR/clients"
      . "$ZFSBACKUP"
      load_client_and_connection() { PEER_SAVED_MODE=sync PEER_SAVED_TARGET="" LOAD_LABEL=10.0.0.8
                                     PEER_SAVED_DATASETS="hdd/archive"; }
      client_local_path() { printf '%s' "$1"; }
      zfs() { return 0; }
      cmd_delete_relation m --keep-source "$@" ) 2>&1
}
DM1=$(dr_mirror "" --destroy-copies); dm1_rc=$?
DM2=$(dr_mirror "")
DM3=$(dr_mirror "2026-10-22 06:00:00" --destroy-copies)
if printf '%s' "$DM1" | grep -q "is a mirror that never finished its seed: its paths (hdd/archive)" && ! printf '%s' "$DM1" | grep -q 'COPIES    : zfs destroy' \
   && printf '%s' "$DM2" | grep -q '4\. copies    : NOT offered -- a mirror whose seed never finished: hdd/archive' && ! printf '%s' "$DM2" | grep -q 'KEPT on this host (hdd/archive)' \
   && printf '%s' "$DM3" | grep -q '4\. COPIES    : zfs destroy -r' && printf '%s' "$DM3" | grep -q '^ *hdd/archive$'; then
    ok "delrel G-1: a mirror whose seed never finished does not offer its same-name paths as copies; --destroy-copies refused; after a seed it lists them"
else
    bad "delrel G-1: mirror without seed" "$DM1" "$DM2" "$DM3"
fi
rm -f "$DR/clients/m.conf"
if ! dr_run zz >/dev/null && grep -q "no relationship 'zz' on this host" "$DR/err" && ! dr_run a --bogus >/dev/null && grep -q "unknown option '--bogus'" "$DR/err"; then
    ok "delrel: an unknown name and an unknown option are refusals, before anything is read or run"
else
    bad "delrel: refusals" "$(cat "$DR/err")"
fi
# --grant-quiesce: the freeze grant rides --grant-remotely and nothing else
if ! ( bash "$ZFSBACKUP" --source=h:p/x --target=t/b --grant-quiesce ) >/dev/null 2>"$DR/err" && grep -q -- '--grant-quiesce only means something WITH --grant-remotely' "$DR/err" && grep -q -- '--allow-quiesce' "$DR/err"; then
    ok "delrel: --grant-quiesce without --grant-remotely is refused, and the refusal names the source-side flag it stands for"
else
    bad "delrel: --grant-quiesce guard" "$(cat "$DR/err")"
fi
# The three runs share rux_remote_commit_scope (#5, first install 2026-11-04):
# its one ssh line carries $aq, and each of the three calls passes it.
if [ "$(grep -c -- "--commit-scope='\$COLLECTOR_LABEL'\$aq\" 2>&1" "$ZFSBACKUP")" -eq 1 ] \
        && [ "$(grep -cE '^ +rux_remote_commit_scope "\$host" "\$port" "\$[a-z_]+" "\$aq" ' "$ZFSBACKUP")" -eq 3 ] \
        && ! grep -q -- "deploy.sh --commit-scope='\$COLLECTOR_LABEL'\" 2>&1" "$ZFSBACKUP"; then
    ok "delrel: every remote commit-scope --grant-remotely runs (first commit, extension, already-covered re-commit) carries the freeze grant when asked -- none was left without it"
else
    bad "delrel: a remote commit-scope without \$aq" "$(grep -n -- "--commit-scope='\$COLLECTOR_LABEL'\|rux_remote_commit_scope" "$ZFSBACKUP" | cut -c1-160)"
fi
# U154 (Site-B 2026-11-04): a run of the relationship in flight stops delete-relation
# --yes before anything is touched (record kept, no zfs call); the plan names the run.
# A fake pgrep answers for -L e; control: nothing running -> the plan has no such note.
printf 'CLIENT_NAME=e\nSTATE=removed\nPEER_HOST=10.0.0.9\nACTIVE_ENDPOINT=10.0.0.9:22\nCLIENT_TARGET=tank/b\nMANAGED_DATASETS=tank/b/10.0.0.9/p/x\n' > "$DR/clients/e.conf"
mkdir -p "$DR/pg"
printf '#!/bin/sh\ncase "$*" in *"-L e"*) echo "4242 bash /x/snapget.sh -m automated_hourly_ -L e 10.0.0.9:p/x tank/b" ;; esac\nexit 0\n' > "$DR/pg/pgrep"
printf '#!/bin/sh\necho "$@" >>"%s"\nexit 0\n' "$DR/zfs154.calls" > "$DR/pg/zfs"
chmod +x "$DR/pg/pgrep" "$DR/pg/zfs"
: > "$DR/zfs154.calls"
U154Y=$( PATH="$DR/pg:$PATH" dr_run e --destroy-copies --yes 2>&1 ); u154y=$?; U154E=$(cat "$DR/err" 2>/dev/null)
U154P=$( PATH="$DR/pg:$PATH" dr_run e 2>&1 )
U154C=$( dr_run e 2>&1 )
if [ "$u154y" -ne 0 ] && printf '%s%s' "$U154Y" "$U154E" | grep -q "has a run in progress" \
   && [ -f "$DR/clients/e.conf" ] && [ ! -s "$DR/zfs154.calls" ] \
   && printf '%s' "$U154P" | grep -q "is in progress RIGHT NOW" && printf '%s' "$U154P" | grep -q "4242" \
   && ! printf '%s' "$U154C" | grep -q "in progress RIGHT NOW"; then
    ok "delrel U154: a run of the relationship in flight -- --yes refused, record kept, no zfs call; the plan names the run; nothing running -> no note"
else
    bad "delrel U154: running run" "rc=$u154y" "$U154Y" "err: $U154E" "plan: $U154P" "control: $U154C" "zfs: $(cat "$DR/zfs154.calls")"
fi
# A18 (Site-B 2026-11-06): delete-relation's last step drops the progress records of
# the deleted relationship (label = its name) -- one left "running" by a cut-short copy
# alarmed "bez pulsu" two days later. Exactly that label: "e2" is another relationship.
A18D="$DR/prog18"; mkdir -p "$A18D"
printf '{"dataset":"a","target":"t","label":"e","mode":"full","state":"running","pid":1}\n' > "$A18D/1.json"
printf '{"dataset":"b","target":"t","label":"e","mode":"incr","state":"ok","pid":2}\n' > "$A18D/2.json"
printf '{"dataset":"c","target":"t","label":"e2","mode":"incr","state":"ok","pid":3}\n' > "$A18D/3.json"
a18n=$( ZFS_PROGRESS_DIR="$A18D" bash -c "source '$ZFSBACKUP'; progress_forget_label e" 2>&1 )
if [ "$a18n" = 2 ] && [ ! -e "$A18D/1.json" ] && [ ! -e "$A18D/2.json" ] && [ -e "$A18D/3.json" ]; then
    ok "delrel A18: the deleted relationship's progress records go (running or not); another label's stays"
else
    bad "delrel A18: progress records" "n=$a18n" "$(ls "$A18D")"
fi
# REV-144: THE RECORD IS THE RETRY STATE. A source half that did not complete used to
# be logged as rc=1 and then walked straight into `--purge` -- which deleted the peer,
# the endpoint and the label the retry needs, so `delete-relation NAME --yes` answered
# "no relationship" ever after -- and on into --destroy-copies. The boundary is executed
# here, with an `ssh` that fails the way a dead peer fails (255) and a `zfs` that records
# every call it is given.
printf 'CLIENT_NAME=e\nSTATE=removed\nPEER_HOST=10.0.0.9\nACTIVE_ENDPOINT=10.0.0.9:22\nCLIENT_TARGET=tank/b\nMANAGED_DATASETS=tank/b/10.0.0.9/p/x\n' > "$DR/clients/e.conf"
mkdir -p "$DR/bin"
printf '#!/bin/sh\necho "ssh: connect to host failed" >&2\nexit %s\n' '255' > "$DR/bin/ssh"
printf '#!/bin/sh\necho "$@" >>"%s"\nexit 0\n' "$DR/zfs.calls" > "$DR/bin/zfs"
chmod +x "$DR/bin/ssh" "$DR/bin/zfs"
: > "$DR/zfs.calls"
DROUT=$( PATH="$DR/bin:$PATH" dr_run e --destroy-copies --yes ); rc=$?
if [ "$rc" -ne 0 ] && [ -f "$DR/clients/e.conf" ] && grep -q '^MANAGED_DATASETS=tank/b/10.0.0.9/p/x$' "$DR/clients/e.conf" \
   && ! printf '%s%s' "$DROUT" "$(cat "$DR/err")" | grep -q '3/4 purge the record' \
   && ! printf '%s%s' "$DROUT" "$(cat "$DR/err")" | grep -q '4/4 zfs destroy' \
   && [ ! -s "$DR/zfs.calls" ] \
   && printf '%s' "$DROUT" | grep -q 'STOPPED before 3/4' \
   && printf '%s' "$DROUT" | grep -q 'delete-relation e --destroy-copies --yes'; then
    ok "delrel: when the source's half does NOT complete, the composite stops there -- nonzero, the record (with its peer, endpoint and copy list) is KEPT so the same command can retry, the purge does not run and NOT ONE zfs destroy is issued (REV-144)"
else
    bad "delrel: a failed source half still purged the record / destroyed copies" "rc=$rc" "$DROUT" "$(cat "$DR/err")" "zfs: $(cat "$DR/zfs.calls")"
fi
# U1 (pve10, 2026-11-16): the kept record says STATE=removed, so deploy.sh --uninstall
# took it for history and deleted it. It now names the source whose half is owed.
if [ "$(sed -n 's/^SOURCE_LEAVE_PENDING=//p' "$DR/clients/e.conf" | tail -1)" = 10.0.0.9 ]; then
    ok "delrel U1: a source half that did not complete marks the kept record SOURCE_LEAVE_PENDING=<peer> (deploy.sh --uninstall refuses on it)"
else
    bad "delrel U1: no SOURCE_LEAVE_PENDING in the kept record" "$(cat "$DR/clients/e.conf")"
fi
# REV-20261116-B02 F1: the marker is written BEFORE anything changes, and a write that
# fails stops the verb there. The refusal is real: a file-size limit of 0 makes the append
# fail for root too (SIGXFSZ ignored, so the write returns EFBIG); output goes through a
# pipe, which the limit does not touch. The ssh stub records every call it gets.
mkdir -p "$DR/binw"
printf '#!/bin/sh\necho "$@" >>"%s"\nexit 255\n' "$DR/ssh-w.calls" > "$DR/binw/ssh"
chmod +x "$DR/binw/ssh"; : > "$DR/ssh-w.calls"
printf 'CLIENT_NAME=w\nSTATE=removed\nPEER_HOST=10.0.0.9\nACTIVE_ENDPOINT=10.0.0.9:22\nCLIENT_TARGET=tank/b\nMANAGED_DATASETS=tank/b/10.0.0.9/p/w\n' > "$DR/clients/w.conf"
wsum=$(cksum < "$DR/clients/w.conf")
WOUT=$( ( trap '' XFSZ; ulimit -f 0; CLIENTS_DIR="$DR/clients" PATH="$DR/binw:$PATH" bash "$ZFSBACKUP" delete-relation w --yes 2>&1; echo "rc=$?" ) | cat )
if printf '%s' "$WOUT" | grep -q "could not record in $DR/clients/w.conf that the source's half on 10.0.0.9 is owed -- nothing was changed" \
   && ! printf '%s' "$WOUT" | grep -q '^rc=0$' && [ ! -s "$DR/ssh-w.calls" ] \
   && [ "$(cksum < "$DR/clients/w.conf")" = "$wsum" ] && ! printf '%s' "$WOUT" | grep -q '2/4 source side'; then
    ok "delrel B02 F1: a record that cannot take the SOURCE_LEAVE_PENDING marker stops delete-relation before any step -- no ssh to the source, the record byte-identical, nonzero"
else
    bad "delrel B02 F1: marker write error" "$WOUT" "ssh: $(cat "$DR/ssh-w.calls")" "$(cat "$DR/clients/w.conf")"
fi
# ...and a source half that completes with the record kept (--keep-record) leaves it saying
# so: the marker set before the source half, then cleared with an empty value -- the shape
# deploy.sh --uninstall reads as history. (ssh exit 1 = the probe finds nothing of ours.)
mkdir -p "$DR/bink"; printf '#!/bin/sh\nexit 1\n' > "$DR/bink/ssh"; chmod +x "$DR/bink/ssh"
printf 'CLIENT_NAME=k\nSTATE=removed\nPEER_HOST=10.0.0.9\nACTIVE_ENDPOINT=10.0.0.9:22\nCLIENT_TARGET=tank/b\nMANAGED_DATASETS=tank/b/10.0.0.9/p/k\n' > "$DR/clients/k.conf"
KOUT=$( PATH="$DR/bink:$PATH" dr_run k --keep-record --yes ); krc=$?
if [ "$krc" -eq 0 ] && [ -f "$DR/clients/k.conf" ] \
   && [ "$(grep -c '^SOURCE_LEAVE_PENDING=' "$DR/clients/k.conf")" -eq 2 ] \
   && [ "$(sed -n 's/^SOURCE_LEAVE_PENDING=//p' "$DR/clients/k.conf" | head -1)" = 10.0.0.9 ] \
   && [ "$(sed -n 's/^SOURCE_LEAVE_PENDING=//p' "$DR/clients/k.conf" | tail -1 | tr -d "'\"")" = "" ]; then
    ok "delrel B02 F1: a completed source half with --keep-record leaves the marker set then cleared (peer, then empty)"
else
    bad "delrel B02 F1: cleared marker" "rc=$krc" "$KOUT" "$(cat "$DR/err")" "$(cat "$DR/clients/k.conf")"
fi
# ...and a removed record from an older release (no SOURCE_LEAVE_PENDING at all) whose source
# holds nothing of ours: delete-relation is the triage deploy.sh --uninstall names -- it reaches
# the purge, so a genuinely completed legacy record is blocked only until this one run.
printf 'CLIENT_NAME=l
STATE=removed
PEER_HOST=10.0.0.9
ACTIVE_ENDPOINT=10.0.0.9:22
CLIENT_TARGET=tank/b
MANAGED_DATASETS=tank/b/10.0.0.9/p/l
' > "$DR/clients/l.conf"
LOUT=$( PATH="$DR/bink:$PATH" dr_run l --yes )
if printf '%s%s' "$LOUT" "$(cat "$DR/err")" | grep -q "nothing of .* is left on 10.0.0.9" \
   && printf '%s%s' "$LOUT" "$(cat "$DR/err")" | grep -q "3/4 purge the record of 'l'"; then
    ok "delrel B02 F1: a legacy removed record (no marker) with a clean source goes through delete-relation to the purge -- the triage --uninstall names works"
else
    bad "delrel B02 F1: legacy triage" "$LOUT" "$(cat "$DR/err")"
fi
# The positive control: the same boundary with a source that is positively proven clean
# (the probe's `[ -e manifest ] || id ...` answers 1 = nothing of ours there) is NOT a
# failure and must still reach the purge -- the guard is about failure, not about caution.
printf '#!/bin/sh\nexit 1\n' > "$DR/bin/ssh"
DROUT=$( PATH="$DR/bin:$PATH" dr_run e --yes )
if printf '%s%s' "$DROUT" "$(cat "$DR/err")" | grep -q "nothing of .* is left on 10.0.0.9" \
   && printf '%s%s' "$DROUT" "$(cat "$DR/err")" | grep -q "3/4 purge the record of 'e'"; then
    ok "delrel: ...and a source proven to hold nothing of ours is not a failure -- that run still goes on to purge the record"
else
    bad "delrel: the clean-source path no longer purges" "$DROUT" "$(cat "$DR/err")"
fi
# activation: a profile with no ladder gets no ladder section
if grep -q '\[ -n "\$LEGACY_LADDER_BODY" \] || profile_declares_ladder || continue' "$ZFSBACKUP"; then
    ok "delrel: activate-client writes a [prune:] ladder section only for a profile that DECLARES one -- every quiescing (family-per-tier) profile used to get an empty one and gen-cron refused it (pve10, 2026-09-20)"
else
    bad "delrel: the ladder guard in activation is gone"
fi
# remove-source: THE VERB THAT WAS MISSING (2026-09-20)
#
# delete-relation skips the source side entirely when the peer is SHARED, so the
# zfs grants and the scope entry of a dataset that left the relationship STAYED.
# There was no verb for "this one dataset is out"; on pve9 it was done by editing
# the scope file by hand. The plan and the refusals are pinned here; the awk
# program that does the edit is exercised below against real scope text, because
# that is the part with the branches.
RS="$WORK/rmsrc"; rm -rf "$RS"; mkdir -p "$RS/clients"
printf 'CLIENT_NAME=r1\nSTATE=active\nPEER_HOST=10.0.0.5\nACTIVE_ENDPOINT=10.0.0.5:2222\n' > "$RS/clients/r1.conf"
printf 'CLIENT_NAME=r2\nSTATE=removed\nPEER_HOST=10.0.0.6\n' > "$RS/clients/r2.conf"
rs_run() { ( CLIENTS_DIR="$RS/clients" bash "$ZFSBACKUP" remove-source "$@" ) 2>"$RS/err"; }
RSOUT=$(rs_run r1 pool/a/b); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$RSOUT" | grep -q "1\. source    : /etc/zfs-snapshot-all/peers/.*\.scope" \
   && printf '%s' "$RSOUT" | grep -q '2\. source    : deploy.sh --commit-scope=' \
   && printf '%s' "$RSOUT" | grep -q '3\. collector : its .dataset:./.prune:. sections are dropped'    && printf '%s' "$RSOUT" | grep -q '3\. collector : its' \
   && printf '%s' "$RSOUT" | grep -q '4\. copies    : KEPT on this host' \
   && printf '%s' "$RSOUT" | grep -q '^plan only\.'; then
    ok "rmsrc: without --yes it is a PLAN naming all four steps in the order they run -- scope, commit, re-activate -- and saying copies are kept"
else
    bad "rmsrc: plan" "rc=$rc" "$RSOUT" "$(cat "$RS/err")"
fi
if ! rs_run r1 >/dev/null && grep -q 'usage: zfs-backup.sh remove-source' "$RS/err" \
   && ! rs_run r1 notadataset >/dev/null && grep -q "does not look like a dataset" "$RS/err" \
   && ! rs_run r1 'pool/a;rm -rf /' >/dev/null && grep -q "refusing to send it anywhere" "$RS/err" \
   && ! rs_run zz pool/a >/dev/null && grep -q "no relationship 'zz'" "$RS/err" \
   && ! rs_run r2 pool/a >/dev/null && grep -q "already removed" "$RS/err"; then
    ok "rmsrc: refusals come first -- a missing dataset argument, something that is not a dataset, a name carrying shell metacharacters (never sent anywhere), an unknown relationship, and one that is already removed"
else
    bad "rmsrc: refusals" "$(cat "$RS/err")"
fi
# THE ARGUMENT ORDER OF THE INSTALL, pinned because getting it backwards DELETED
# the live config on pve10 (the helper takes the live file first, the candidate
# second; reversed, it treats the live config as the candidate).
rs_call=$(sed -n "/remove-source: 3.3 dropping/,/is no longer part of/p" "$ZFSBACKUP" | grep -F 'atomic_replace_and_install')
if printf '%s' "$rs_call" | grep -qF 'atomic_replace_and_install "$CRON_CONFIG" "$workfile"'; then
    ok "rmsrc: the install is called (live file, candidate) -- reversed, it takes the live config for the candidate and the config VANISHES (measured on pve10)"
else
    bad "rmsrc: install argument order" "$rs_call"
fi

# The EDIT itself, against real scope text. Three branches, three shapes.
SC="$RS/scope"
printf '# comment\n[dataset:pool/one]\ninclude_parent = yes\ninclude_children = yes\n[dataset:pool/two]\ninclude_parent = yes\ninclude_children = yes\n' > "$SC"
rs_awk=$(sed -n "/^      BEGIN {/,/^    '/p" "$ZFSBACKUP" | sed '$d')
[ -n "$rs_awk" ] || bad "rmsrc: could not lift the awk program from zfs-backup.sh -- anchors changed"
awk -v target=pool/two "$rs_awk" "$SC" > "$RS/o1" 2>/dev/null
if ! grep -q 'pool/two' "$RS/o1" && grep -q '\[dataset:pool/one\]' "$RS/o1" && [ "$(grep -c include_parent "$RS/o1")" -eq 1 ]; then
    ok "rmsrc/awk: a dataset that IS a scope root loses its whole section, and the OTHER root keeps every line of its own"
else
    bad "rmsrc/awk: dropping a root section" "$(cat "$RS/o1")"
fi
awk -v target=pool/one/child "$rs_awk" "$SC" > "$RS/o2" 2>/dev/null
if grep -q '^exclude = pool/one/child$' "$RS/o2" \
   && [ "$(sed -n '/\[dataset:pool\/one\]/,/\[dataset:pool\/two\]/p' "$RS/o2" | grep -c '^exclude = pool/one/child$')" -eq 1 ] \
   && grep -q '\[dataset:pool/two\]' "$RS/o2"; then
    ok "rmsrc/awk: a dataset UNDER a root is excluded inside that root's own section (not appended at the end, where it would belong to the wrong root)"
else
    bad "rmsrc/awk: excluding a child" "$(cat "$RS/o2")"
fi
awk -v target=pool/one/child "$rs_awk" "$RS/o2" > "$RS/o3" 2>"$RS/e3"
if grep -q ALREADY-EXCLUDED "$RS/e3" && [ "$(grep -c '^exclude = pool/one/child$' "$RS/o3")" -eq 1 ]; then
    ok "rmsrc/awk: running it again on an already-excluded dataset SAYS so and does not write the exclusion twice"
else
    bad "rmsrc/awk: idempotence" "$(cat "$RS/o3")" "$(cat "$RS/e3")"
fi

fi   # --- koniec sekcji delrel ---

if want editrel; then
# ============================================================================
# edit-relation (2026-10-07): an INSTALLED relationship regenerated in place.
#
# Measured on pve10 editing pve11 from m12w4d7h24-gfs to m31w4d7h24: the
# anti-deletion guard refused "16 job line(s) would be DELETED" -- every line
# of the relationship carries its template name, so a profile change renames
# all of them. The eighth exemption lets THAT relationship's own lines go, and
# only while the new block still runs it. Shipped guard on stub crontabs.
# ============================================================================
ER="$WORK/editrel"; rm -rf "$ER"; mkdir -p "$ER/bin"; : > "$ER/new.conf"
er_r1='57 * * * * /root/x/zfs-job.sh "h profile__a__hourly snapshot (r-ct)" -- /root/x/snapget.sh -m "automated_hourly_" -A -L r "u@h:tank/ct" "hdd/b"'
er_r2='17 * * * * /root/x/zfs-job.sh "h profile__a__hourly prune (r-ct)" -- /root/x/delsnaps.sh -G -R -L r "hdd/b/tank/ct" "" -H24'
er_s1='31 * * * * /root/x/zfs-job.sh "h profile__p__hourly backup (s-a)" -- /root/x/snapget.sh -m "" -e -A -L s "u@h:tank/a"'
er_q1='41 * * * * /root/x/zfs-job.sh "h profile__a__hourly snapshot (r2-ct)" -- /root/x/snapget.sh -m "automated_hourly_" -A -L r2 "u@h:tank/q" "hdd/b"'
er_n1='57 * * * * /root/x/zfs-job.sh "h profile__b__hourly snapshot (r-ct)" -- /root/x/snapget.sh -m "automated_hourly_" -A -L r "u@h:tank/ct" "hdd/b"'
er_n2='17 * * * * /root/x/zfs-job.sh "h profile__b__hourly prune (r-ct)" -- /root/x/delsnaps.sh -R -L r "hdd/b/tank/ct" "automated_hourly" -H24'
{ echo '# BEGIN zfs-backup-managed'; echo "$er_r1"; echo "$er_r2"; echo "$er_s1"; echo "$er_q1"; echo '# END zfs-backup-managed'; } > "$ER/target.cron"
printf '#!/bin/bash\ncat "%s"\nexit 0\n' "$ER/target.cron" > "$ER/bin/crontab"; chmod +x "$ER/bin/crontab"
er_guard() {   # <proposal file> <EDIT_RELATION_NAME> -> rc ; output in $ER/out
    PATH="$ER/bin:$PATH" LOCAL_USER="zfsbackup" bash -c \
        "source '$ZFSBACKUP'; EDIT_RELATION_NAME='$2'; gencron_as_target() { cat '$1'; }; assert_target_block_not_clobbered '$ER/new.conf'" > "$ER/out" 2>&1
    echo "$?"
}
{ echo '# BEGIN zfs-backup-managed'; echo "$er_n1"; echo "$er_n2"; echo "$er_s1"; echo "$er_q1"; echo '# END zfs-backup-managed'; } > "$ER/edit.txt"
got=$(er_guard "$ER/edit.txt" r)
if [ "$got" = 0 ] && [ "$(grep -c "edited relationship 'r'" "$ER/out")" -eq 2 ]; then
    ok "editrel: the edited relationship's own lines, renamed by a profile change, are replaced -- installed, each one named"
else
    bad "editrel: an edit of relationship r was refused or passed silently" "rc=$got" "$(cat "$ER/out")"
fi
got=$(er_guard "$ER/edit.txt" "")
if [ "$got" != 0 ] && grep -q '2 job line(s) would be DELETED' "$ER/out"; then
    ok "editrel: ...the same proposal outside an edit is still two deletions (control)"
else
    bad "editrel: the exemption applies without edit-relation having named the relationship" "rc=$got" "$(cat "$ER/out")"
fi
{ echo '# BEGIN zfs-backup-managed'; echo "$er_n1"; echo "$er_n2"; echo "$er_q1"; echo '# END zfs-backup-managed'; } > "$ER/nos.txt"
got=$(er_guard "$ER/nos.txt" r)
if [ "$got" != 0 ] && grep -q '1 job line(s) would be DELETED' "$ER/out" && grep -q 'backup (s-a)' "$ER/out"; then
    ok "editrel: ...ANOTHER relationship's vanished line is still a deletion during an edit"
else
    bad "editrel: editing r excused relationship s's lost job" "rc=$got" "$(cat "$ER/out")"
fi
{ echo '# BEGIN zfs-backup-managed'; echo "$er_n1"; echo "$er_n2"; echo "$er_s1"; echo '# END zfs-backup-managed'; } > "$ER/nor2.txt"
got=$(er_guard "$ER/nor2.txt" r)
if [ "$got" != 0 ] && grep -q '1 job line(s) would be DELETED' "$ER/out" && grep -q '(r2-ct)' "$ER/out"; then
    ok "editrel: ...a relationship whose name merely STARTS with the edited one (r2 vs r) is not covered"
else
    bad "editrel: editing r excused r2's lost job" "rc=$got" "$(cat "$ER/out")"
fi
{ echo '# BEGIN zfs-backup-managed'; echo "$er_s1"; echo "$er_q1"; echo '# END zfs-backup-managed'; } > "$ER/gone.txt"
got=$(er_guard "$ER/gone.txt" r)
if [ "$got" != 0 ] && grep -q '2 job line(s) would be DELETED' "$ER/out"; then
    ok "editrel: ...an edit that leaves the relationship NO job at all is refused, not excused"
else
    bad "editrel: an edit that removed the whole relationship passed" "rc=$got" "$(cat "$ER/out")"
fi

# The families a section stamps come from its templates, not only from its
# own prefix field -- a multi-family profile carries none of its own.
cat > "$ER/fam.conf" <<'EOF'
[template:profile__a__hourly]
	prefix         = automated_hourly_
[template:profile__a__daily]
	prefix         = automated_daily_
[template:profile__z__monthly]
	prefix         = automated_monthly_

[dataset:hdd/b/tank/ct]
	use_template = profile__a__hourly,profile__a__daily
	src          = u@h:tank/ct

[dataset:hdd/b/tank/p]
	use_template = profile__a__hourly
	prefix       =
EOF
fam=$(bash -c "source '$ZFSBACKUP'; section_stamped_families '$ER/fam.conf' hdd/b/tank/ct" 2>&1 | paste -sd' ')
if [ "$fam" = "automated_daily_ automated_hourly_" ]; then
    ok "editrel: section_stamped_families reads the families from the section's templates (and only those it uses)"
else
    bad "editrel: section_stamped_families" "got: $fam"
fi

# The flags belong to edit-relation: activate-client alone must not take them.
out=$(bash "$ZFSBACKUP" activate-client x --profile=d30 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'that is edit-relation NAME'; then
    ok "editrel: activate-client --profile without edit-relation is refused before anything is read"
else
    bad "editrel: activate-client accepted --profile" "rc=$rc" "$out"
fi
out=$(bash "$ZFSBACKUP" edit-relation x --target=y 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'edit-relation: unknown option --target=y'; then
    ok "editrel: edit-relation refuses an option it does not edit"
else
    bad "editrel: edit-relation accepted --target" "rc=$rc" "$out"
fi
# W16: set-transfer refuses a value it does not know and a call that sets nothing,
# before anything is read.
o1=$(bash "$ZFSBACKUP" set-transfer x --history=bad 2>&1); r1=$?
o2=$(bash "$ZFSBACKUP" set-transfer x 2>&1); r2=$?
o3=$(bash "$ZFSBACKUP" set-transfer x --compression=lz4 2>&1); r3=$?
if [ "$r1" -ne 0 ] && printf '%s' "$o1" | grep -q "history='bad' -- all, newest, auto:N or default"    && [ "$r2" -ne 0 ] && printf '%s' "$o2" | grep -q 'nothing to set'    && [ "$r3" -ne 0 ] && printf '%s' "$o3" | grep -q "compression='lz4'"; then
    ok "settransfer: unknown values and an empty call are refused before anything is read"
else
    bad "settransfer: refusals" "$o1" "$o2" "$o3"
fi

fi   # --- koniec sekcji editrel ---

if want runreplicas; then
# W18 (owner 2026-10-12): replica-restart -- the plan names the replica's OWN engine
# options (prefix included: the first cut stopped at the first quote and lost it,
# measured on pve9b), -t onto <target>-restart, and destroys the old copy only after
# the new one. And delete-relation's plan warns when a replica with snapshots of its
# own reads a copy being removed; a passive one is not named.
RS="$WORK/rsrestart"; rm -rf "$RS"; mkdir -p "$RS"
printf '[defaults]\n\thost_label = h\n[replica:own]\n\tsource = tank/b/x\n\tdst = disk/rep\n\tschedule = 0 3 1 * *\n\tprefix = replica_\n\tkeep = 2\n[replica:pas]\n\tsource = tank/b\n\tdst = disk2/rep\n\tschedule = 0 4 * * *\n\tpassive = yes\n' > "$RS/c.conf"
rs_out=$(bash -c "source '$ZFSBACKUP'; cron_target_user() { echo root; }; cron_context_resolve() { CRON_CTX_FILE='$RS/c.conf'; }; cmd_replica_restart own --config='$RS/c.conf'" 2>&1); rs_rc=$?
rw_out=$(bash -c "source '$ZFSBACKUP'; default_cron_config() { echo '$RS/c.conf'; }; replica_restart_warning 'tank/b/x/sub tank/b/y'" 2>&1)
if [ "$rs_rc" -eq 0 ] && printf '%s' "$rs_out" | grep -qF 'snapget.sh -m replica_ --source-keep=1 -i "tank/b/x" "disk/rep/restart-tmp"' && ! printf '%s' "$rs_out" | grep -qF -- ' -t ' \
   && printf '%s' "$rs_out" | grep -qF 'zfs rename -p disk/rep/restart-tmp/tank/b/x disk/rep/tank/b/x' \
   && printf '%s' "$rs_out" | grep -qF 'zfs destroy -r disk/rep/tank/b/x   -- the old copy, only after step 1 succeeded' \
   && printf '%s' "$rs_out" | grep -q '^plan only' \
   && printf '%s' "$rw_out" | grep -qF "replica 'own'" && ! printf '%s' "$rw_out" | grep -qF "replica 'pas'"; then
    ok "runreplicas: replica-restart plan = the replica's own options onto a temporary base (no -t: the engine refuses -t with -R), old copy destroyed only after, then rename -p; delete-relation warns for a replica with its own snapshots, not a passive one"
else
    bad "runreplicas: replica-restart / warning" "rc=$rs_rc" "$rs_out" "$rw_out"
fi
# ============================================================================
# run-replicas (2026-10-07): what F7 on F6 and the udev rule run. It used to
# take only lines carrying the media bracket, so a FIXED replica (no bracket)
# never ran by hand, and an on-insert replica (a '#on-insert' comment in the
# block) did not exist. The shipped cmd_run_replicas over a stub render: every
# replica line runs, the comment marker is stripped, nothing else runs.
# ============================================================================
RR="$WORK/runreplicas"; rm -rf "$RR"; mkdir -p "$RR"; : > "$RR/c.conf"; : > "$RR/ran"
cat > "$RR/block" <<EOF
# BEGIN zfs-backup-managed
30 2 * * * echo bracketed >> $RR/ran # zfs-media-gate.sh attach
#on-insert echo oninsert >> $RR/ran # zfs-media-gate.sh attach
30 3 * * * echo fixed >> $RR/ran # zfs-job.sh "h replica copy (fx)" --log=x
21 * * * * echo notareplica >> $RR/ran # zfs-job.sh "h hourly prune (x)" --log=x
# END zfs-backup-managed
EOF
rr_out=$(bash -c "source '$ZFSBACKUP'; cron_target_user() { echo root; }; cron_context_resolve() { CRON_CTX_FILE='$RR/c.conf'; }; gencron_as_target() { cat '$RR/block'; }; cmd_run_replicas --config='$RR/c.conf'" 2>&1); rr_rc=$?
if [ "$rr_rc" -eq 0 ] && grep -qx bracketed "$RR/ran" && grep -qx oninsert "$RR/ran"; then
    ok "runreplicas: a scheduled bracketed replica and an on-insert one (marker stripped) both run"
else
    bad "runreplicas: bracketed / on-insert" "rc=$rr_rc" "$(cat "$RR/ran")" "$rr_out"
fi
if grep -qx fixed "$RR/ran"; then
    ok "runreplicas: ...a FIXED replica (no media bracket) runs too, found by its job label"
else
    bad "runreplicas: the fixed replica did not run" "$(cat "$RR/ran")"
fi
if ! grep -qx notareplica "$RR/ran"; then
    ok "runreplicas: ...a job that is not a replica does not run"
else
    bad "runreplicas: a non-replica line ran" "$(cat "$RR/ran")"
fi
# --name= (owner note 18, 2026-10-08): F7 on F6 runs the SELECTED replica only; an
# unknown name is an error, not a quiet "nothing to run".
: > "$RR/ran"
rr_out=$(bash -c "source '$ZFSBACKUP'; cron_target_user() { echo root; }; cron_context_resolve() { CRON_CTX_FILE='$RR/c.conf'; }; gencron_as_target() { cat '$RR/block'; }; cmd_run_replicas --config='$RR/c.conf' --name=fx" 2>&1); rr_rc=$?
if [ "$rr_rc" -eq 0 ] && [ "$(cat "$RR/ran")" = fixed ]; then
    ok "runreplicas: --name=fx runs that replica and nothing else"
else
    bad "runreplicas: --name" "rc=$rr_rc" "$(cat "$RR/ran")" "$rr_out"
fi
rr_out=$(bash -c "source '$ZFSBACKUP'; cron_target_user() { echo root; }; cron_context_resolve() { CRON_CTX_FILE='$RR/c.conf'; }; gencron_as_target() { cat '$RR/block'; }; cmd_run_replicas --config='$RR/c.conf' --name=nope" 2>&1); rr_rc=$?
if [ "$rr_rc" -ne 0 ] && printf '%s' "$rr_out" | grep -q "no replica 'nope'"; then
    ok "runreplicas: --name of a replica that does not exist is refused"
else
    bad "runreplicas: --name unknown" "rc=$rr_rc" "$rr_out"
fi

# --on-insert (P5, owner 2026-10-09, note 6): the udev rule runs only the replicas
# that want it -- the '#on-insert' lines. A scheduled replica with on_insert = yes has
# a commented copy of its line; a manual run takes its scheduled line once and skips
# the copy; --on-insert takes only the copies and on-insert-only replicas.
cat > "$RR/block2" <<EOF
# BEGIN zfs-backup-managed
30 2 * * * echo a-sched >> $RR/ran # zfs-job.sh "h replica copy (a)" --log=x
#on-insert echo a-insert >> $RR/ran # zfs-job.sh "h replica copy (a)" --log=x
#on-insert echo b-insert >> $RR/ran # zfs-job.sh "h replica copy (b)" --log=x
30 3 * * * echo c-sched >> $RR/ran # zfs-job.sh "h replica copy (c)" --log=x
# END zfs-backup-managed
EOF
: > "$RR/ran"
bash -c "source '$ZFSBACKUP'; cron_target_user() { echo root; }; cron_context_resolve() { CRON_CTX_FILE='$RR/c.conf'; }; gencron_as_target() { cat '$RR/block2'; }; cmd_run_replicas --config='$RR/c.conf'" >/dev/null 2>&1
rr_manual="$(sort "$RR/ran" | tr '\n' ' ')"
: > "$RR/ran"
REPLICA_INSERT_WAIT=0 bash -c "source '$ZFSBACKUP'; cron_target_user() { echo root; }; cron_context_resolve() { CRON_CTX_FILE='$RR/c.conf'; }; gencron_as_target() { cat '$RR/block2'; }; cmd_run_replicas --config='$RR/c.conf' --on-insert" >/dev/null 2>&1
rr_insert="$(sort "$RR/ran" | tr '\n' ' ')"
if [ "$rr_manual" = "a-sched b-insert c-sched " ] && [ "$rr_insert" = "a-insert b-insert " ]; then
    ok "runreplicas: manual run = each replica once (scheduled line, not its on-insert copy); --on-insert = only the replicas that want it"
else
    bad "runreplicas: --on-insert" "manual=[$rr_manual] (want a-sched b-insert c-sched)" "insert=[$rr_insert] (want a-insert b-insert)"
fi
if grep -q 'run-replicas --on-insert --device=%k --config=' "$ZFSBACKUP"; then
    ok "runreplicas: the udev rule written by install-media-trigger calls run-replicas --on-insert --device=%k"
else
    bad "runreplicas: udev rule without --on-insert --device=%k"
fi
# The rule as WRITTEN, not as grepped from the source (owner 2026-11-09, pve1): the old
# generator wrote `ENV{ID_FS_TYPE}=="zfs_member", \` + newline + `  RUN+=...`; systemd 247
# joined it as `..., \  RUN+="..."` and udevd logged "90-zfs-replica.rules:10 Invalid
# key/value pair, ignoring" -- on-insert never fired. The rule must be one physical
# line with no backslash at all, and a stale rule is rewritten by a second --install.
UR="$WORK/udevrule"; rm -rf "$UR"; mkdir -p "$UR/bin"
printf '#!/bin/sh\nexit 0\n' > "$UR/bin/systemd-run"; chmod +x "$UR/bin/systemd-run"
printf '[replica:a]\n\tdst = r/x\n' > "$UR/c.conf"
printf '# Managed by zfs-backup.sh install-media-trigger -- do not hand-edit.\nACTION=="add", ENV{ID_FS_TYPE}=="zfs_member", \\\n  RUN+="/old"\n' > "$UR/r.rules"
ur_out=$( ( export PATH="$UR/bin:$PATH"; source "$ZFSBACKUP"
            cron_target_user() { echo root; }
            cron_context_resolve() { CRON_CTX_FILE="$UR/c.conf"; }
            udevadm() { :; }
            cmd_install_media_trigger --install --rules="$UR/r.rules" --config="$UR/c.conf" ) 2>&1 )
ur_act=$(grep -v '^#' "$UR/r.rules" | grep -v '^$')
if [ "$(printf '%s\n' "$ur_act" | wc -l)" -eq 1 ] \
   && ! grep -q '\\' "$UR/r.rules" \
   && printf '%s' "$ur_act" | grep -q '^ACTION=="add", SUBSYSTEM=="block", KERNEL!="zd\*", ENV{ID_FS_TYPE}=="zfs_member", RUN+="[^"]*systemd-run --no-block --collect .*run-replicas --on-insert --device=%k --config=' \
   && ! grep -q '/old' "$UR/r.rules"; then
    ok "installmedia: the written udev rule is ONE line, no backslash anywhere, and --install rewrites a stale rule"
else
    bad "installmedia: udev rule shape" "$(cat "$UR/r.rules")" "$ur_out"
fi
# #57 (pve2 2026-11-27): remove-media-trigger removes with --remove (and --install, kept for
# the GUI); without either it is a plan that names --remove. Control: the plan leaves the file.
cp "$UR/r.rules" "$UR/r2.rules"; cp "$UR/r.rules" "$UR/r3.rules"
rm_plan=$( ( source "$ZFSBACKUP"; udevadm() { :; }; cmd_remove_media_trigger --rules="$UR/r2.rules" ) 2>&1 ); rm_p=$([ -f "$UR/r2.rules" ] && echo kept || echo gone)
rm_rem=$( ( source "$ZFSBACKUP"; udevadm() { :; }; cmd_remove_media_trigger --remove --rules="$UR/r2.rules" ) 2>&1 ); rm_r=$([ -f "$UR/r2.rules" ] && echo kept || echo gone)
( source "$ZFSBACKUP"; udevadm() { :; }; cmd_remove_media_trigger --install --rules="$UR/r3.rules" ) >/dev/null 2>&1; rm_i=$([ -f "$UR/r3.rules" ] && echo kept || echo gone)
if [ "$rm_p:$rm_r:$rm_i" = "kept:gone:gone" ] && printf '%s' "$rm_plan" | grep -q 'repeat the same command with --remove'; then
    ok "removemedia #57: no flag = plan naming --remove (file kept); --remove removes; --install still removes"
else
    bad "removemedia #57" "plan=$rm_p remove=$rm_r install=$rm_i" "$rm_plan" "$rm_rem"
fi
if command -v udevadm >/dev/null 2>&1 && udevadm verify --help >/dev/null 2>&1; then
    if udevadm verify "$UR/r.rules" >/dev/null 2>&1; then ok "installmedia: udevadm verify accepts the written rule"
    else bad "installmedia: udevadm verify" "$(udevadm verify "$UR/r.rules" 2>&1)"; fi
else
    echo "SKIP installmedia udevadm verify: not available on this host"
fi
rm -rf "$UR"
# U52 (owner 2026-10-21, "oj, nie ten kabel"): --on-insert waits first, then runs
# only if the device that fired the rule is still there and still a ZFS member.
# The wait is [replica] insert_wait, never below 60 s.
mkdir -p "$RR/dev"
rr_dev() {  # $1 = what blkid says ('' = device absent); prints what ran, then rc
    rm -f "$RR/dev/sdz1"; [ -n "$1" ] && : > "$RR/dev/sdz1"
    : > "$RR/ran"
    REPLICA_INSERT_WAIT=0 REPLICA_DEV_DIR="$RR/dev" bash -c "source '$ZFSBACKUP'; blkid() { echo '$1'; }; cron_target_user() { echo root; }; cron_context_resolve() { CRON_CTX_FILE='$RR/c.conf'; }; gencron_as_target() { cat '$RR/block2'; }; cmd_run_replicas --config='$RR/c.conf' --on-insert --device=sdz1" >"$RR/devout" 2>&1
    local rc=$?
    printf '%s|%s' "$(sort "$RR/ran" | tr '\n' ' ')" "$rc"
}
rr_gone="$(rr_dev '')"; rr_other="$(rr_dev ext4)"; rr_here="$(rr_dev zfs_member)"
if [ "$rr_gone" = "|0" ] && [ "$rr_other" = "|0" ] && [ "$rr_here" = "a-insert b-insert |0" ]; then
    ok "runreplicas: --on-insert --device: pulled before the wait ends or no longer ZFS = nothing runs (rc 0); still there = the on-insert replicas run"
else
    bad "runreplicas: --on-insert --device" "gone=[$rr_gone] other=[$rr_other] here=[$rr_here]" "$(cat "$RR/devout")"
fi
# pve1 2026-11-09: an on-insert run ran EVERY on-insert replica for ANY ZFS disk -- a
# benchmark disk produced a replica "run" shown as "Last run OK", and a disk just formatted
# by the wizard (GUID not saved yet) was refused with rc 2 and an alert. Now only the
# replicas whose medium the disk is run: by pool GUID when the replica lists GUIDs,
# otherwise by pool name. blkid: LABEL = pool name, UUID = pool GUID.
cat > "$RR/block3" <<EOF
# BEGIN zfs-backup-managed
#on-insert echo m-insert >> $RR/ran; : zfs-media-gate.sh attach mpool m --dataset mpool/replica --guids 111,222 # zfs-job.sh "h replica copy (m)" --log=x
#on-insert echo n-insert >> $RR/ran; : zfs-media-gate.sh attach npool n --dataset npool/replica # zfs-job.sh "h replica copy (n)" --log=x
#on-insert echo f-insert >> $RR/ran # zfs-job.sh "h replica copy (f)" --log=x
# END zfs-backup-managed
EOF
rr_pool() {  # $1 = pool name (LABEL), $2 = pool GUID (UUID); prints what ran, then rc
    : > "$RR/dev/sdz1"; : > "$RR/ran"
    REPLICA_INSERT_WAIT=0 REPLICA_DEV_DIR="$RR/dev" bash -c "source '$ZFSBACKUP'; blkid() { case \"\$*\" in *TYPE*) echo zfs_member ;; *LABEL*) echo '$1' ;; *UUID*) echo '$2' ;; esac; }; cron_target_user() { echo root; }; cron_context_resolve() { CRON_CTX_FILE='$RR/c.conf'; }; gencron_as_target() { cat '$RR/block3'; }; cmd_run_replicas --config='$RR/c.conf' --on-insert --device=sdz1" >"$RR/poolout" 2>&1
    local rc=$?
    printf '%s|%s' "$(sort "$RR/ran" | tr '\n' ' ')" "$rc"
}
rr_m="$(rr_pool mpool 222)"; rr_n="$(rr_pool npool 999)"; rr_new="$(rr_pool mpool 999)"; rr_bench="$(rr_pool bench_usb 555)"
if [ "$rr_m" = "f-insert m-insert |0" ] && [ "$rr_n" = "f-insert n-insert |0" ] \
   && [ "$rr_new" = "f-insert |0" ] && [ "$rr_bench" = "f-insert |0" ] && grep -q 'not a disk of replica' "$RR/poolout" ; then
    ok "runreplicas: --on-insert runs only the replicas whose medium the disk is (GUID list, else pool name); a disk with the right name but an unknown GUID runs nothing, rc 0"
else
    bad "runreplicas: --on-insert pool filter" "m=[$rr_m] n=[$rr_n] new=[$rr_new] bench=[$rr_bench]" "$(cat "$RR/poolout")"
fi
# REV-20261109-193 F1: a ZFS disk whose pool name AND GUID blkid cannot read ran EVERY
# on-insert replica (the filter was skipped). Now nothing runs, rc 0, one log line. Half an
# identity still filters: GUID 222 alone runs m (GUID list) and f (no medium), not n (by name).
rr_none="$(rr_pool '' '')"; rr_none_log="$(cat "$RR/poolout")"; rr_half="$(rr_pool '' 222)"
if [ "$rr_none" = "|0" ] && printf '%s' "$rr_none_log" | grep -q 'read neither its pool name nor its GUID' \
   && [ "$rr_half" = "f-insert m-insert |0" ]; then
    ok "runreplicas: --on-insert with an unreadable pool identity runs no replica (rc 0, logged); a GUID alone still selects by GUID (REV-193)"
else
    bad "runreplicas: --on-insert unknown identity (REV-193)" "none=[$rr_none] half=[$rr_half]" "$rr_none_log"
fi
rr_badname="$(REPLICA_INSERT_WAIT=0 bash -c "source '$ZFSBACKUP'; cmd_run_replicas --config='$RR/c.conf' --on-insert --device='../x y'" 2>&1; echo "rc=$?")"
case "$rr_badname" in *"expected a kernel device name"*rc=[1-9]*) ok "runreplicas: --device with a path or space is refused" ;;
    *) bad "runreplicas: --device validation" "$rr_badname" ;; esac
rr_waits="$(for v in 5 59 60 600 abc 999999; do bash -c "source '$ZFSBACKUP'; settings_get() { echo '$v'; }; insert_wait"; echo -n ' '; done)"
if [ "$rr_waits" = "60 60 60 600 60 60 " ]; then
    ok "runreplicas: insert_wait never below 60 s (5/59 -> 60, 600 kept, garbage -> 60)"
else
    bad "runreplicas: insert_wait clamp" "[$rr_waits] (want 60 60 60 600 60 60)"
fi

# add-replica --media-guid / --on-insert (P5): media_guids and on_insert in the section,
# read back by list-replicas; on an on-insert-only replica on_insert is not written.
MG="$WORK/replicaguids"; rm -rf "$MG"; mkdir -p "$MG"
printf '[defaults]\n\thost_label = h\n' > "$MG/c.conf"
( source "$ZFSBACKUP"; replica_section_upsert "$MG/c.conf" mg "hdd/data" "repl/replica" "0 22 * * *" "replica_" 1 removable "" "" "" "" 0 "" "4242,777" yes
  replica_section_upsert "$MG/c.conf" mi "hdd/data2" "repl2/replica" "on-insert" "replica_" 1 removable "" "" "" "" 0 "" "5" yes ) 2>&1
lr=$( ( source "$ZFSBACKUP"; zfs() { return 1; }; zpool() { return 1; }; cmd_list_replicas --json --config="$MG/c.conf" ) 2>&1 )
if grep -q "^$(printf '\t')media_guids = 4242,777\$" "$MG/c.conf" && [ "$(grep -c 'on_insert = yes' "$MG/c.conf")" = 1 ] \
   && printf '%s' "$lr" | grep -qE '"name":"mg"[^}]*"media_guids":"4242,777","on_insert":"yes"' \
   && printf '%s' "$lr" | grep -qE '"name":"mi"[^}]*"media_guids":"5","on_insert":"no"'; then
    ok "addreplica: media_guids and on_insert in the section, read back by list-replicas (on-insert-only: no on_insert line)"
else
    bad "addreplica: guids / on_insert" "$(cat "$MG/c.conf")" "$lr"
fi
out=$(bash "$ZFSBACKUP" add-replica mg --source=hdd/data --dst=repl/replica --media-guid=12x 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'a pool GUID is digits'; then
    ok "addreplica: --media-guid that is not digits is refused"
else
    bad "addreplica: --media-guid validation" "rc=$rc" "$out"
fi
# U179(6): the wizard formats a disk, then adds the replica naming it by GUID -- the plan
# must not warn "in the slot but not imported ... not checked" about its own work.
# Control: the same disk in the slot, not named by GUID, is still warned about.
u1796() { ( source "$ZFSBACKUP"
    zfs() { case "$*" in "list -H -o name hdd/data") return 0 ;;
        "list -H -o name,encryption,keystatus -r hdd/data") printf 'hdd/data\toff\t-\n'; return 0 ;; esac; return 1; }
    zpool() { case "$1" in list) return 1 ;; import) printf '   pool: repl\n     id: 999\n' ;; esac; }
    cmd_add_replica rr --source=hdd/data --dst=repl/replica --config="$MG/u.conf" "$@" ) 2>&1; }
printf '[defaults]\n\thost_label = h\n' > "$MG/u.conf"
o1=$(u1796 --media-guid=999); o2=$(u1796)
if ! printf '%s' "$o1" | grep -q 'is in the slot but not imported' && printf '%s' "$o2" | grep -q 'is in the slot but not imported'; then
    ok "addreplica: no 'not checked' warning for the disk named by --media-guid (U179-6); control: an unnamed disk in the slot still warned"
else
    bad "addreplica: not-checked warning (U179-6)" "named: $o1" "unnamed: $o2"
fi
# Tutorial lab 2026-11-17: a replica added without --raw over an encrypted child whose key
# is not loaded failed on its first run ("dataset key must be loaded"). The command now
# refuses it. Controls: --raw, --exclude-child over that child, a loaded key -- no refusal.
ulock() { ( source "$ZFSBACKUP"
    zfs() { case "$*" in
        "list -H -o name hdd/data") return 0 ;;
        "list -H -o name,encryption,keystatus -r hdd/data")
            case "${ULOCK_MODE:-}" in
                fail)    echo "cannot open 'hdd/data': permission denied" >&2; return 1 ;;
                partial) printf 'hdd/data\toff\t-\n'; return 1 ;;
                empty)   return 0 ;;
                short)   printf 'hdd/data\toff\t-\nhdd/data/enc\taes-256-gcm\n'; return 0 ;;
                alien)   printf 'other/x\toff\t-\n'; return 0 ;;
            esac
            printf 'hdd/data\toff\t-\nhdd/data/enc\taes-256-gcm\t%s\nhdd/data/enc/docs\taes-256-gcm\t%s\n' "$ULOCK_KS" "$ULOCK_KS"
            return 0 ;;
        esac; return 1; }
    zpool() { return 1; }
    cmd_add_replica lk --source=hdd/data --dst=repl/replica --config="$MG/u.conf" --plan "$@" ) 2>&1; }
o1=$(ULOCK_KS=unavailable ulock); r1=$?
o2=$(ULOCK_KS=unavailable ulock --raw)
o3=$(ULOCK_KS=unavailable ulock --exclude-child=/enc)
o4=$(ULOCK_KS=available ulock)
if [ "$r1" -ne 0 ] && printf '%s' "$o1" | grep -q 'key not loaded: hdd/data/enc hdd/data/enc/docs --' \
   && ! printf '%s' "$o2$o3$o4" | grep -q 'key not loaded'; then
    ok "addreplica: encrypted child without its key and no --raw is refused; --raw, --exclude-child over it, a loaded key pass"
else
    bad "addreplica: locked encrypted child" "no raw rc=$r1: $o1" "raw: $o2" "excluded: $o3" "loaded: $o4"
fi
# REV-20261117-B01 F1: the encryption read fails closed. rc != 0 (with or without a partial
# answer), an empty answer, a row with two fields and a row outside the source each refuse
# and name the source; the passing cases above show none of these refusals.
ULOCK_REF='cannot read the encryption|no encryption row|unexpected encryption row'
of=$(ULOCK_KS=available ULOCK_MODE=fail ulock); rf=$?
op=$(ULOCK_KS=available ULOCK_MODE=partial ulock); rp=$?
oe=$(ULOCK_KS=available ULOCK_MODE=empty ulock); re=$?
os=$(ULOCK_KS=available ULOCK_MODE=short ulock); rs=$?
oa=$(ULOCK_KS=available ULOCK_MODE=alien ulock); ra=$?
if [ "$rf" -ne 0 ] && printf '%s' "$of" | grep -q "cannot read the encryption of 'hdd/data' (zfs list rc 1: cannot open 'hdd/data': permission denied" \
   && [ "$rp" -ne 0 ] && printf '%s' "$op" | grep -q "cannot read the encryption of 'hdd/data' (zfs list rc 1" \
   && [ "$re" -ne 0 ] && printf '%s' "$oe" | grep -q "no encryption row for 'hdd/data'" \
   && [ "$rs" -ne 0 ] && printf '%s' "$os" | grep -q "unexpected encryption row for 'hdd/data'" \
   && [ "$ra" -ne 0 ] && printf '%s' "$oa" | grep -q "unexpected encryption row for 'hdd/data'" \
   && ! printf '%s' "$o2$o3$o4" | grep -Eq "$ULOCK_REF"; then
    ok "addreplica: an unreadable, empty, partial or malformed encryption answer refuses; the passing cases do not"
else
    bad "addreplica: encryption read fails closed" "fail rc=$rf: $of" "partial rc=$rp: $op" "empty rc=$re: $oe" "short rc=$rs: $os" "alien rc=$ra: $oa" "pass: $o3 / $o4"
fi
# U183 (Site-A 2026-11-09): the plan says how big the first copy is, next to the medium's
# free space -- the wizard shows it before EXECUTE. Too small: "!!!" with both numbers.
# Controls: room enough -> ">>>" line, no "!!!"; pool not imported -> size only, free checked
# at start; the source already on the medium -> no first copy, no line.
u183p() { ( source "$ZFSBACKUP"
    zfs() { case "$*" in
        "list -H -o name hdd/data"|"list -H -o name repl/replica") return 0 ;;
        "list -H -o name repl/replica/hdd/data") [ -n "${U183_ON:-}" ] ;;
        "get -H -p -o value used hdd/data") echo "${U183_USED:-2147483648}" ;;
        "get -H -p -o value available repl/replica") echo "$U183_FREE" ;;
        "list -H -o name,encryption,keystatus -r hdd/data") printf 'hdd/data\toff\t-\n' ;;
        "list -H -t snapshot -o name -r hdd/data") [ -z "${U46_PV:-}" ] || printf 'hdd/data/vm-100-disk-0@automated_hourly_1\nhdd/data/vm-100-disk-0@__replicate_100-0_1__\nhdd/data/vm-101-disk-0@automated_hourly_1\n' ;;
        # REV-20261127-B01 F1: a non-recursive source is probed with -d 1 -- its own snapshots
        # only (vm-100's tag below it must not count). Real zfs answers -d 1 with the named
        # dataset's snapshots; the stub answers the exact argument list, so any other probe is empty.
        "list -H -t snapshot -o name -d 1 hdd/data") [ -z "${U46_D1:-}" ] || printf 'hdd/data@automated_hourly_1\nhdd/data@__replicate_200-0_1__\n' ;;
        *) return 1 ;; esac; }
    zpool() { case "$1" in list) [ -n "${U183_IMP:-}" ] ;; *) return 1 ;; esac; }
    cmd_add_replica rr --source=hdd/data --dst=repl/replica --config="$MG/u.conf" ${U46_X:+--exclude-child=$U46_X} ${U46_NR:+--recursive=no} ) 2>&1; }
p1=$(U183_IMP=1 U183_FREE=1073741824 u183p); p2=$(U183_IMP=1 U183_FREE=3221225472 u183p); p3=$(U183_FREE=1 u183p)
p4=$(U183_IMP=1 U183_ON=1 U183_FREE=1 u183p)
if printf '%s' "$p1" | grep -qE "^!!! the first copy of hdd/data needs about 2\.0G and 'repl/replica' has 1\.0G free" \
   && printf '%s' "$p2" | grep -qE "^>>> first copy: hdd/data -- about 2\.0G, 'repl/replica' has 3\.0G free" && ! printf '%s' "$p2" | grep -q 'cannot fit' \
   && printf '%s' "$p3" | grep -qE "^>>> first copy: hdd/data -- about 2\.0G; the medium's free space is checked when the copy starts" \
   && ! printf '%s' "$p4" | grep -q 'first copy'; then
    ok "addreplica U183: the plan sizes the first copy -- too small '!!!' with both numbers; room enough '>>>'; not imported: size only; already on the medium: nothing"
else
    bad "addreplica U183: first copy size in the plan" "small: $(printf '%s' "$p1" | grep -i 'first copy')" "room: $(printf '%s' "$p2" | grep -i 'first copy')" \
        "away: $(printf '%s' "$p3" | grep -i 'first copy')" "on medium: $(printf '%s' "$p4" | grep -i 'first copy')"
fi
# #7 (pve0 2026-11-24): the plan says how long the first copy may run -- at the rate measured on
# an SMR disk over USB (3 MB/s), said as such. 800 GB -> 74 h (3 days). Control: 2 GiB (p2 above,
# under an hour) gets no such line.
p5=$(U183_FREE=1 U183_USED=800000000000 u183p)
if printf '%s' "$p5" | grep -qE '^>>> first copy time: at 3 MB/s \(measured on an SMR disk over USB\) about 74 h \(3 days\)'    && ! printf '%s' "$p2" | grep -q 'first copy time'; then
    ok "addreplica #7: the plan gives the first copy's time at the measured SMR rate (800 GB: 74 h, 3 days); under an hour: no line"
else
    bad "addreplica #7: first copy time" "$(printf '%s' "$p5" | grep -i 'first copy')" "control: $(printf '%s' "$p2" | grep -i 'first copy time')"
fi
# #46 (pve0 2026-11-27): a source holding a pvesr target (a dataset with __replicate_
# snapshots) is named in a warning with the way out; vm-101 (no pvesr) is not. Controls: no
# pvesr target -> no warning; the target left out by --exclude-child -> no warning.
p6=$(U46_PV=1 U183_FREE=1 u183p); p7=$(U46_PV=1 U46_X=vm-100 U183_FREE=1 u183p)
if printf '%s' "$p6" | grep -q 'a Proxmox replication (pvesr) target is in this replica: hdd/data/vm-100-disk-0\. pvesr receives there' \
   && ! printf '%s' "$p6" | grep -q 'replica: hdd/data/vm-100-disk-0 hdd/data/vm-101' \
   && printf '%s' "$p6" | grep -q 'the FIRST copy is a full one.*every later copy only for its increment' \
   && ! printf '%s' "$p2$p7" | grep -q 'pvesr) target'; then
    ok "addreplica #46/#62: a source holding a pvesr target is named in a warning (first copy full, later ones only their increment) with --exclude-child; none without one or with it left out"
else
    bad "addreplica #46: pvesr target warning" "pv: $(printf '%s' "$p6" | grep -i pvesr)" "excluded: $(printf '%s' "$p7" | grep -i pvesr)"
fi
# REV-20261127-B01 F1: a NON-recursive source that is itself a pvesr target is named; a pvesr
# target only below it (U46_PV, answered for -r alone) is not. On 2d4d0e78 the probe had no
# -d 1, so the direct target went unnamed.
p8=$(U46_NR=1 U46_D1=1 U46_PV=1 U183_FREE=1 u183p); p9=$(U46_NR=1 U46_PV=1 U183_FREE=1 u183p)
if printf '%s' "$p8" | grep -q 'a Proxmox replication (pvesr) target is in this replica: hdd/data\. pvesr receives there' \
   && ! printf '%s' "$p8" | grep -q 'vm-100-disk-0' && ! printf '%s' "$p9" | grep -q 'pvesr) target'; then
    ok "addreplica B01-F1: a non-recursive source that is a pvesr target is named; a target only below it is not"
else
    bad "addreplica B01-F1: non-recursive pvesr probe" "direct: $(printf '%s' "$p8" | grep -i pvesr)" "below only: $(printf '%s' "$p9" | grep -i pvesr)"
fi
# U186: list-replicas carries the medium's size and allocation while its pool is imported
# (gate status 0 = here). Control: the gate says away -> both fields empty, zpool list unread.
mkdir -p "$MG/gd"; printf '#!/bin/sh\nexit "${U186_GATE:-0}"\n' > "$MG/gd/zfs-media-gate.sh"; chmod +x "$MG/gd/zfs-media-gate.sh"
u186() { ( source "$ZFSBACKUP"; SCRIPT_DIR="$MG/gd"
    zpool() { case "$*" in "list -Hp -o size,alloc repl") printf '4000\t1000\n' ;; *) return 1 ;; esac; }
    cmd_list_replicas --json --config="$MG/c.conf" ) 2>&1; }
l1=$(U186_GATE=0 u186); l2=$(U186_GATE=1 u186)
if printf '%s' "$l1" | grep -qE '"name":"mg"[^}]*"present":"here"[^}]*"medium_size":"4000","medium_alloc":"1000"' \
   && printf '%s' "$l2" | grep -qE '"name":"mg"[^}]*"present":"away"[^}]*"medium_size":"","medium_alloc":""'; then
    ok "listreplicas U186: imported medium carries medium_size/medium_alloc; away -> both empty"
else
    bad "listreplicas U186: medium usage" "here: $l1" "away: $l2"
fi
# U174: running_since from the gate's `running` answer. Control: gate says nothing runs -> empty.
printf '#!/bin/sh\n[ "$1" = running ] || exit 1\n[ "$3" = mg ] || exit 1\necho "2026-11-11 10:00:00 - a copy of '"'"'mg'"'"' is running since 2026-11-09 22:28 (pid 7)." >&2\nexit 0\n' > "$MG/gd/zfs-media-gate.sh"
l3=$(u186)
if printf '%s' "$l3" | grep -qE '"name":"mg"[^}]*"running_since":"2026-11-09 22:28"' \
   && printf '%s' "$l3" | grep -qE '"name":"mi"[^}]*"running_since":""'; then
    ok "listreplicas U174: running_since from the gate's run record; a replica with no copy running has it empty"
else
    bad "listreplicas U174: running_since" "$l3"
fi
# U180: a disk just inserted, its copy waiting -- run-replicas --on-insert records the wait per
# device; list-replicas gives insert_in (seconds) to the replica whose pool that device carries
# (blkid LABEL). Controls: an expired record and a device of another pool -> empty.
mkdir -p "$MG/st" "$MG/dev"; : > "$MG/dev/sdz"; : > "$MG/dev/sdy"
u180() { ( source "$ZFSBACKUP"; SCRIPT_DIR="$MG/gd"; export MEDIA_STATE_DIR="$MG/st" REPLICA_DEV_DIR="$MG/dev"
    zpool() { return 1; }
    blkid() { case "$*" in *"/sdz") echo repl2 ;; *"/sdy") echo other ;; esac; }
    cmd_list_replicas --json --config="$MG/c.conf" ) 2>&1; }
rm -f "$MG/st"/insert-wait.*; echo $(( $(date +%s) + 40 )) > "$MG/st/insert-wait.sdz"; echo $(( $(date +%s) + 40 )) > "$MG/st/insert-wait.sdy"
l4=$(u180)
echo $(( $(date +%s) - 5 )) > "$MG/st/insert-wait.sdz"; l5=$(u180)
# the writer: run-replicas --on-insert records "until" before its wait and drops it after
w180=$( ( source "$ZFSBACKUP"; export MEDIA_STATE_DIR="$MG/st" REPLICA_DEV_DIR="$MG/dev"; rm -f "$MG/st"/insert-wait.*
    insert_wait() { echo 60; }; sleep() { cat "$MG/st/insert-wait.sdx" > "$MG/w180" 2>/dev/null || echo none > "$MG/w180"; }
    cmd_run_replicas --on-insert --device=sdx --config="$MG/c.conf" >/dev/null 2>&1; cat "$MG/w180"; ls "$MG/st" | grep -c insert-wait ) 2>&1 )
if printf '%s' "$l4" | grep -qE '"name":"mi"[^}]*"insert_in":"(3[0-9]|40)"' && printf '%s' "$l4" | grep -qE '"name":"mg"[^}]*"insert_in":""' \
   && printf '%s' "$l5" | grep -qE '"name":"mi"[^}]*"insert_in":""' \
   && [ "$(printf '%s\n' "$w180" | head -1)" -gt "$(( $(date +%s) + 50 ))" ] && [ "$(printf '%s\n' "$w180" | tail -1)" = 0 ]; then
    ok "listreplicas U180: a waiting inserted disk gives its replica insert_in; expired / other pool -> empty; run-replicas writes the record and drops it"
else
    bad "listreplicas U180: insert_in" "l4: $l4" "l5: $l5" "writer: $w180"
fi
rm -rf "$MG/st" "$MG/dev"
# U190 (lab pve11, 2026-11-11): WHY a medium is the wrong one. mg's disks are 4242,777 (pool
# repl). Imported with ID 999 (gate rc 2) and in the slot with ID 888 (gate rc 1, import scan)
# -> wrong_why guid with that ID. Controls: imported with one of its own IDs but the gate still
# says 2 (another refusal) -> dataset, wrong_guid that own ID; here -> both empty.
mkdir -p "$MG/g190"; printf '#!/bin/sh\n[ "$1" = status ] || exit 1\n[ "$3" = mg ] || exit 1\nexit "${U190_GATE:-0}"\n' > "$MG/g190/zfs-media-gate.sh"; chmod +x "$MG/g190/zfs-media-gate.sh"
u190() { ( source "$ZFSBACKUP"; SCRIPT_DIR="$MG/g190"
    zpool() { case "$*" in
        "get -H -o value guid repl") [ -n "${U190_GET:-}" ] && echo "$U190_GET" || return 1 ;;
        import) [ -n "${U190_SCAN:-}" ] && printf '   pool: repl\n     id: %s\n  state: ONLINE\n' "$U190_SCAN" || return 1 ;;
        *) return 1 ;; esac; }
    cmd_list_replicas --json --config="$MG/c.conf" ) 2>&1; }
l1=$(U190_GATE=2 U190_GET=999 u190); l2=$(U190_GATE=1 U190_SCAN=888 u190)
l3=$(U190_GATE=2 U190_GET=4242 u190); l4=$(U190_GATE=0 u190)
if printf '%s' "$l1" | grep -qE '"name":"mg"[^}]*"present":"wrong_medium"[^}]*"wrong_why":"guid","wrong_guid":"999"' \
   && printf '%s' "$l2" | grep -qE '"name":"mg"[^}]*"present":"wrong_medium"[^}]*"wrong_why":"guid","wrong_guid":"888"' \
   && printf '%s' "$l3" | grep -qE '"name":"mg"[^}]*"present":"wrong_medium"[^}]*"wrong_why":"dataset","wrong_guid":"4242"' \
   && printf '%s' "$l4" | grep -qE '"name":"mg"[^}]*"present":"here"[^}]*"wrong_why":"","wrong_guid":""'; then
    ok "listreplicas U190: same pool name, another ID (imported or in the slot) -> wrong_why guid with that ID; own ID without the dataset -> dataset; here -> empty"
else
    bad "listreplicas U190: wrong_why/wrong_guid" "imported 999: $l1" "slot 888: $l2" "own id: $l3" "here: $l4"
fi
# U169/U178: remove-replica asks the gate whether a copy runs (NOTE in the plan) and, once
# installed, has it forget the replica's state files. Control: a plan alone forgets nothing,
# and with no copy running there is no NOTE.
cat > "$MG/gd/zfs-media-gate.sh" <<'GATE'
#!/bin/sh
echo "$*" >> "$U169_LOG"
[ "$1" = running ] || exit 0
[ "${U169_RUN:-1}" = 0 ] && { echo "2026-11-11 10:00:00 - a copy of '$3' is running since 2026-11-11 09:00 (pid 42)." >&2; exit 0; }
exit 1
GATE
chmod +x "$MG/gd/zfs-media-gate.sh"
u169() { ( source "$ZFSBACKUP"; SCRIPT_DIR="$MG/gd"
    cron_target_user() { echo root; }; cron_context_resolve() { CRON_CTX_FILE="$MG/c.conf"; }
    show_activation_proposal() { :; }; atomic_replace_and_install() { mv -f "$2" "$1"; }
    cmd_remove_replica "$@" ) 2>&1; }
export U169_LOG="$MG/gate.log"; : > "$U169_LOG"
p1=$(U169_RUN=0 u169 mg); g1=$(cat "$U169_LOG"); : > "$U169_LOG"
p2=$(U169_RUN=1 u169 mi --install --yes); g2=$(cat "$U169_LOG")
if printf '%s' "$p1" | grep -q "NOTE: a copy of 'mg' is running since 2026-11-11 09:00" && [ "$g1" = "running repl mg" ] \
   && ! printf '%s' "$p2" | grep -q 'NOTE:' && printf '%s\n' "$g2" | grep -qx 'forget repl2 mi' \
   && ! grep -qxF '[replica:mi]' "$MG/c.conf" && grep -qxF '[replica:mg]' "$MG/c.conf"; then
    ok "removereplica U169/U178: running copy named in the plan; --install has the gate forget the state files; plan alone forgets nothing"
else
    bad "removereplica U169/U178" "plan: $p1" "gate1: $g1" "install: $p2" "gate2: $g2"
fi
unset U169_LOG
rm -rf "$MG"

# add-replica --passive (owner note 20, 2026-10-08): the section says passive = yes
# and carries no prefix; --passive with --prefix is a refusal; list-replicas shows a
# passive replica's prefix as '-' (the GUI says "bez wlasnych migawek").
PV="$WORK/passivereplica"; rm -rf "$PV"; mkdir -p "$PV"
printf '[defaults]\n\thost_label = h\n' > "$PV/c.conf"
( source "$ZFSBACKUP"; replica_section_upsert "$PV/c.conf" pv "hdd/backups" "repl/replica" "0 22 * * 5" "" 1 removable "" "" "" "" 1 ) 2>&1
if grep -q "^$(printf '\t')passive   = yes\$" "$PV/c.conf" && ! grep -q 'prefix' "$PV/c.conf"; then
    ok "addreplica: --passive writes 'passive = yes' and no prefix"
else
    bad "addreplica: passive section" "$(cat "$PV/c.conf")"
fi
out=$(bash "$ZFSBACKUP" add-replica pv --source=hdd/backups --dst=repl/replica --passive --prefix=replica_ 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q -- '--passive takes no snapshots of its own'; then
    ok "addreplica: --passive together with --prefix is refused"
else
    bad "addreplica: --passive --prefix" "rc=$rc" "$out"
fi
lr=$( ( source "$ZFSBACKUP"; zfs() { return 1; }; zpool() { return 1; }; cmd_list_replicas --json --config="$PV/c.conf" ) 2>&1 )
if printf '%s' "$lr" | grep -q '"name":"pv"[^}]*"prefix":"-"'; then
    ok "addreplica: list-replicas shows a passive replica's prefix as '-'"
else
    bad "addreplica: list-replicas passive" "$lr"
fi
# #42 (owner 2026-11-29): the vacuum -- the section carries `vacuum = <family>:<N> ...`,
# list-replicas reads it back, and add-replica refuses it without --passive or with --keep.
( source "$ZFSBACKUP"; replica_section_upsert "$PV/c.conf" vac "rpool/data" "repl/replica" "0 * * * *" "" 1 removable "" "" "" "" 1 "" "" "" "" 0 "automated_hourly:48 automated_daily:30" ) 2>&1
lr=$( ( source "$ZFSBACKUP"; zfs() { return 1; }; zpool() { return 1; }; cmd_list_replicas --json --config="$PV/c.conf" ) 2>&1 )
out=$(bash "$ZFSBACKUP" add-replica vac --source=rpool/data --dst=repl/replica --vacuum='automated_hourly:48' 2>&1); rc=$?
out2=$(bash "$ZFSBACKUP" add-replica vac --source=rpool/data --dst=repl/replica --passive --keep=3 --vacuum='automated_hourly:48' 2>&1); rc2=$?
if grep -q "^$(printf '\t')vacuum    = automated_hourly:48 automated_daily:30\$" "$PV/c.conf" \
   && printf '%s' "$lr" | grep -q '"name":"vac"[^}]*"vacuum":"automated_hourly:48 automated_daily:30"' \
   && printf '%s' "$lr" | grep -q '"name":"pv"[^}]*"vacuum":""' \
   && [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q -- '--vacuum needs --passive' \
   && [ "$rc2" -ne 0 ] && printf '%s' "$out2" | grep -q -- '--vacuum and --keep'; then
    ok "#42 addreplica: vacuum is written, read back by list-replicas, refused without --passive and with --keep"
else
    bad "#42 addreplica: vacuum" "$(cat "$PV/c.conf")" "$lr" "rc=$rc $out" "rc=$rc2 $out2"
fi
# REV-20261129-B01 B1: a count past 6 digits wrapped delsnaps' arithmetic into a negative
# keep and destroyed the family. The CLI refuses it before anything is written.
out=$(bash "$ZFSBACKUP" add-replica pve --source=hdd/data --dst=repl/replica --passive --vacuum='automated_hourly:9223372036854775808' 2>&1); rc=$?
out2=$(bash "$ZFSBACKUP" add-replica pve --source=hdd/data --dst=repl/replica --passive --vacuum='automated_hourly:1000000' 2>&1); rc2=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'from 1 to 999999' && [ "$rc2" -ne 0 ] && printf '%s' "$out2" | grep -q 'from 1 to 999999'; then
    ok "#42 addreplica: a vacuum count past 999999 is refused (B1: it wrapped delsnaps to a negative keep)"
else
    bad "#42 addreplica: vacuum count range" "rc=$rc $out" "rc=$rc2 $out2"
fi
# A22 (field 2026-11-06): a passive replica skips snapshot families as a relationship does
# (exclude_family -> -E). pvesr renames and rotates __replicate_ under a long copy; a copy
# standing on it reported VERIFY FAILED. -E in the section's flags, read back as
# list-replicas' exclude_family; refused without --passive and for a malformed name.
( source "$ZFSBACKUP"; replica_section_upsert "$PV/c.conf" pve "hdd/data" "repl/replica" "0 22 * * 5" "" 1 removable "" "" "" "" 1 '-E __replicate_ -E vzdump' ) 2>&1
lr=$( ( source "$ZFSBACKUP"; zfs() { return 1; }; zpool() { return 1; }; cmd_list_replicas --json --config="$PV/c.conf" ) 2>&1 )
out=$(bash "$ZFSBACKUP" add-replica pve --source=hdd/data --dst=repl/replica --exclude-family=__replicate_ 2>&1); rc=$?
out2=$(bash "$ZFSBACKUP" add-replica pve --source=hdd/data --dst=repl/replica --passive --exclude-family=-E 2>&1); rc2=$?
if printf '%s' "$lr" | grep -q '"name":"pve"[^}]*"exclude_family":"__replicate_,vzdump"'    && printf '%s' "$lr" | grep -q '"name":"pv"[^}]*"exclude_family":""'    && [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q -- '--exclude-family needs --passive'    && [ "$rc2" -ne 0 ] && printf '%s' "$out2" | grep -q 'not a snapshot family name'; then
    ok "A22 addreplica: -E in flags is list-replicas' exclude_family; without --passive or with '-E' as a name it is refused"
else
    bad "A22 addreplica: exclude_family" "$lr" "rc=$rc $out" "rc=$rc2 $out2"
fi
# REV-20261106-190: every name becomes an -E word in root's crontab, so the CLI
# refuses shell syntax and empty entries before anything is written; several
# --exclude-family options and a valid list still pass the check.
_r190=""
for _v in 'foo;touch>/tmp/rev190-proof' 'a,,b' '' 'a,' 'a b'; do
    out=$(bash "$ZFSBACKUP" add-replica pve --source=hdd/data --dst=repl/replica --passive "--exclude-family=$_v" 2>&1); rc=$?
    { [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qE 'not a (list of )?snapshot family name|empty entry'; } || _r190="$_r190 [$_v rc=$rc]"
done
out=$( ( source "$ZFSBACKUP"; check_family_list t __replicate_,vzdump && check_family_list t autosnap_:x.1 && echo OK ) 2>&1 )
if [ -z "$_r190" ] && [ "$out" = OK ]; then
    ok "REV190 add-replica: shell syntax, empty and stray-comma families refused; valid lists pass"
else
    bad "REV190 add-replica: family grammar" "not refused:$_r190" "valid: $out"
fi
# T11 (test od zera, 2026-11-05): the only relation runs on a delegated account, so
# root's default config does not exist. The GUI's reader got a FATAL and the header
# said "! no response: 1" on a fresh host. No config is no replicas; a --config=
# naming a missing file is still refused.
lr=$( ( source "$ZFSBACKUP"; cron_context_resolve() { CRON_CTX_FILE="$PV/absent.conf"; }
        cmd_list_replicas --json ) 2>&1 ); rc=$?
lr2=$( ( source "$ZFSBACKUP"; cron_context_resolve() { CRON_CTX_FILE="$2"; }
         cmd_list_replicas --json --config="$PV/absent.conf" ) 2>&1 ); rc2=$?
if [ "$rc" -eq 0 ] && [ "$lr" = '{"replicas":[]}' ] && [ "$rc2" -ne 0 ] && printf '%s' "$lr2" | grep -q 'no readable config'; then
    ok "T11: list-replicas with no default config is an empty list; a named missing --config= is still refused"
else
    bad "T11: list-replicas without a config" "default: rc=$rc $lr" "named: rc=$rc2 $lr2"
fi
rm -rf "$PV"
# add-replica --exclude-child (owner note 13, 2026-10-09): the replica wizard uses
# the relationship basket, exceptions included. They are -X in the section's flags,
# read back as list-replicas' exclude_child; without recursion they are refused.
RX="$WORK/replicaexcl"; rm -rf "$RX"; mkdir -p "$RX"
printf '[defaults]\n\thost_label = h\n' > "$RX/c.conf"
( source "$ZFSBACKUP"; replica_section_upsert "$RX/c.conf" rx "hdd/data" "repl/replica" "0 22 * * *" "replica_" 1 removable "" "" "" "" 0 '-X ^hdd/data/mail$ -X ^hdd/data/mail/' ) 2>&1
lr=$( ( source "$ZFSBACKUP"; zfs() { return 1; }; zpool() { return 1; }; cmd_list_replicas --json --config="$RX/c.conf" ) 2>&1 )
if grep -q "^$(printf '\t')flags     = -X ^hdd/data/mail\$ -X ^hdd/data/mail/\$" "$RX/c.conf" \
   && printf '%s' "$lr" | grep -qF '"exclude_child":["^hdd/data/mail$","^hdd/data/mail/"]'; then
    ok "addreplica: --exclude-child is -X in the section's flags, and list-replicas reads it back as exclude_child"
else
    bad "addreplica: exclusions" "$(cat "$RX/c.conf")" "$lr"
fi
out=$(bash "$ZFSBACKUP" add-replica rx --source=hdd/data --dst=repl/replica --recursive=no --exclude-child='^hdd/data/mail$' 2>&1); rc=$?
out2=$(bash "$ZFSBACKUP" add-replica rx --source=hdd/data --dst=repl/replica --exclude-child='^a b$' 2>&1); rc2=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q -- '--exclude-child needs --recursive=yes' \
   && [ "$rc2" -ne 0 ] && printf '%s' "$out2" | grep -q 'a pattern without spaces or quotes'; then
    ok "addreplica: --exclude-child without recursion, or with a space in the pattern, is refused"
else
    bad "addreplica: exclusion refusals" "$out" "$out2"
fi
rm -rf "$RX"
# prepare-media (owner note 15, 2026-10-08): refused only when the disk is IN USE.
# media_disk_in_use over stubbed lsblk / zpool / readlink: a mounted partition, a
# partition of an imported pool's vdev, and a free disk carrying an EXPORTED pool.
PMD="$WORK/prepmedia"; rm -rf "$PMD"; mkdir -p "$PMD"
pm_case() {   # <device> -> "rc|reason"
    ( source "$ZFSBACKUP"
      readlink() { [ "$1" = -f ] && shift; printf '%s\n' "$1"; }
      lsblk() { case "$*" in
          *"MOUNTPOINT /dev/sda"*) printf '\n/\n' ;;
          *"MOUNTPOINT"*) printf '\n' ;;
          *"PKNAME /dev/sdb1"*) echo sdb ;;
          *"PKNAME"*) echo "" ;;
        esac; }
      zpool() { [ "$1" = status ] && printf '\tNAME\n\t  /dev/sdb1  ONLINE\n'; }
      r=$(media_disk_in_use "$1"); printf '%s|%s' "$?" "$r" )
}
a=$(pm_case /dev/sda); b=$(pm_case /dev/sdb); c=$(pm_case /dev/sdc)
if [ "${a%%|*}" = 0 ] && printf '%s' "$a" | grep -q 'mounted at /' \
   && [ "${b%%|*}" = 0 ] && printf '%s' "$b" | grep -q 'part of an imported pool' && [ "${c%%|*}" = 1 ]; then
    ok "prepare-media: in use = mounted or a vdev of an imported pool (via its partition); any other disk is free"
else
    bad "prepare-media: media_disk_in_use" "sda=$a" "sdb=$b" "sdc=$c"
fi
out=$(bash "$ZFSBACKUP" prepare-media 2>&1); r1=$?
out2=$(bash "$ZFSBACKUP" prepare-media 1bad /dev/x 2>&1); r2=$?
if [ "$r1" -ne 0 ] && printf '%s' "$out" | grep -q 'usage: prepare-media POOL DEVICE' \
   && [ "$r2" -ne 0 ] && printf '%s' "$out2" | grep -q "pool name '1bad'"; then
    ok "prepare-media: no arguments and a bad pool name are refusals, before any disk is touched"
else
    bad "prepare-media: refusals" "$out" "$out2"
fi
# A14 (SITE-C 2026-11-06): a USB bridge reported 512/512 for a 4096-byte disk and
# the pool came out ashift=9 -- every write a read-modify-write, 11 MB/s. The
# medium is created ashift=12 whatever the bridge says. zpool is a stub that
# records its arguments; nothing touches a disk. Needs any block device for the
# [ -b ] check, read only.
PMBD=$(find /dev -maxdepth 1 -type b 2>/dev/null | head -1)
if [ -n "$PMBD" ]; then
    out=$( ( source "$ZFSBACKUP"
             media_disk_in_use() { return 1; }
             lsblk() { :; }
             zpool() { echo "zpool $*" >> "$PMD/zpool.log"; [ "$1" = create ] && return 1; return 1; }
             MEDIA_KEY_DIR="$PMD/keys"
             cmd_prepare_media pm1 "$PMBD" --yes ) 2>&1 )
    if grep -q '^zpool create .*-o ashift=12 ' "$PMD/zpool.log" 2>/dev/null \
       && printf '%s' "$out" | grep -q 'zpool create -f -m none -o ashift=12 '; then
        ok "prepare-media: the pool is created ashift=12, and the plan says so (A14)"
    else
        bad "prepare-media: ashift=12" "$(cat "$PMD/zpool.log" 2>/dev/null)" "$out"
    fi
else
    echo "SKIP prepare-media ashift: no block device on this host"
fi
# Owner direction 2026-11-09 (pve1, WD My Passport 2 TB): (1) the plan warns when the
# kernel's physical_block_size is smaller than what smartctl reports (plain, then
# -d sat); (2) the USB queue is raised before zpool create. Fake sysfs + stub smartctl.
FSB="$PMD/sys"; mkdir -p "$FSB/block" "$PMD/bin"
for spec in "sda:pci0/ata1:2" "sdb:pci0/usb2/2-1:2" "sdd:pci0/usb3/3-1:2"; do
    n="${spec%%:*}"; rest="${spec#*:}"; path="${rest%%:*}"; v="${rest##*:}"
    mkdir -p "$FSB/dev/$path/$n/queue"; echo "$v" > "$FSB/dev/$path/$n/queue/nr_requests"; echo 512 > "$FSB/dev/$path/$n/queue/physical_block_size"
    ln -s "$FSB/dev/$path/$n" "$FSB/block/$n" 2>/dev/null
done
cat > "$PMD/bin/smartctl" <<'SM'
#!/bin/sh
# plain smartctl fails on a USB bridge; -d sat answers (the pve1 case). SM_PHYS picks the answer.
case "$*" in *"-d sat"*) echo "Sector Sizes:     512 bytes logical, ${SM_PHYS:-4096} bytes physical"; exit 0 ;; esac
echo "Smartctl open device: /dev/sdb failed: Unknown USB bridge"; exit 1
SM
chmod +x "$PMD/bin/smartctl"
w1=$( ( export PATH="$PMD/bin:$PATH" MEDIA_SYS_BLOCK="$FSB/block"; source "$ZFSBACKUP"; media_sector_warning /dev/sdb ) 2>&1 )
w2=$( ( export PATH="$PMD/bin:$PATH" MEDIA_SYS_BLOCK="$FSB/block" SM_PHYS=512; source "$ZFSBACKUP"; media_sector_warning /dev/sdb ) 2>&1 ); r2=$?
w3=$( ( export PATH="$PMD/bin:$PATH" MEDIA_SYS_BLOCK="$FSB/block"; source "$ZFSBACKUP"
        command() { if [ "$1" = -v ] && [ "$2" = smartctl ]; then return 1; fi; builtin command "$@"; }
        media_sector_warning /dev/sdb; echo "rc=$?" ) 2>&1 )
if printf '%s' "$w1" | grep -q 'WARNING:.*kernel sees physical sectors of 512 B, the drive reports 4096 B' \
   && [ -z "$w2" ] && [ "$r2" -eq 0 ] && [ "$w3" = "rc=0" ]; then
    ok "prepare-media: warns when the drive's physical sector (smartctl, -d sat fallback) exceeds the kernel's; silent when equal or without smartctl, never fails"
else
    bad "prepare-media: sector warning" "warn=[$w1]" "equal=[$w2] rc=$r2" "nosmart=[$w3]"
fi
# #8 (pve0 2026-11-24, TOSHIBA MQ04UBD200): smartctl -i says "Zoned Device: Device managed
# zones" for a DM-SMR disk; the plan says so before formatting. Through the USB bridge (-d sat)
# as above. Control: a disk without that line (pve0's CMR and SSD disks) -> nothing.
cat > "$PMD/bin/smartctl" <<'SM'
#!/bin/sh
case "$*" in *"-d sat"*) echo "Device Model:     TOSHIBA MQ04UBD200"; [ -n "${SM_ZONE:-}" ] && echo "Zoned Device:     $SM_ZONE"; exit 0 ;; esac
echo "Smartctl open device: /dev/sdb failed: Unknown USB bridge"; exit 1
SM
z1=$( ( export PATH="$PMD/bin:$PATH" SM_ZONE="Device managed zones"; source "$ZFSBACKUP"; media_smr_warning /dev/sdb ) 2>&1 )
z2=$( ( export PATH="$PMD/bin:$PATH"; source "$ZFSBACKUP"; media_smr_warning /dev/sdb; echo "rc=$?" ) 2>&1 )
if printf '%s' "$z1" | grep -q 'WARNING:.*"Zoned Device: Device managed zones" (smartctl): an SMR disk' && [ "$z2" = "rc=0" ]; then
    ok "prepare-media #8: an SMR disk (smartctl Zoned Device, -d sat fallback) is named in the plan; a disk without it gets nothing"
else
    bad "prepare-media #8: SMR warning" "smr=[$z1]" "cmr=[$z2]"
fi
case "$(readlink -f "$FSB/block/sdb" 2>/dev/null)" in
*/usb2/*)
    q1=$( ( export MEDIA_SYS_BLOCK="$FSB/block"; source "$ZFSBACKUP"; usb_queue_raise sdb ) 2>&1 )
    if [ "$(cat "$FSB/dev/pci0/usb2/2-1/sdb/queue/nr_requests")" = 128 ] \
       && [ "$(cat "$FSB/dev/pci0/usb3/3-1/sdd/queue/nr_requests")" = 2 ] \
       && [ "$(cat "$FSB/dev/pci0/ata1/sda/queue/nr_requests")" = 2 ] \
       && [ "$q1" = "sdb nr_requests 2 -> 128" ]; then
        ok "prepare-media: usb_queue_raise raises only the named USB disk (not another USB disk, not SATA)"
    else
        bad "prepare-media: usb_queue_raise scoping" "$q1"
    fi
    echo 2 > "$FSB/dev/pci0/usb2/2-1/sdb/queue/nr_requests"
    if [ -n "$PMBD" ]; then
        out=$( ( export MEDIA_SYS_BLOCK="$FSB/block"
                 source "$ZFSBACKUP"
                 media_disk_in_use() { return 1; }
                 lsblk() { case "$*" in *PKNAME*) echo sdb ;; esac; }
                 zpool() { echo "queue=$(cat "$FSB/dev/pci0/usb2/2-1/sdb/queue/nr_requests")" >> "$PMD/order.log"; return 1; }
                 MEDIA_KEY_DIR="$PMD/keys"
                 cmd_prepare_media pm2 "$PMBD" --yes ) 2>&1 )
        if grep -q '^queue=128$' "$PMD/order.log" 2>/dev/null && printf '%s' "$out" | grep -q 'USB queue depth raised -- sdb nr_requests 2 -> 128'; then
            ok "prepare-media: the USB queue is already 128 when zpool create runs, and the raise is logged"
        else
            bad "prepare-media: queue before zpool create" "$(cat "$PMD/order.log" 2>/dev/null)" "$out"
        fi
    fi
    ;;
*) echo "SKIP prepare-media USB queue: this host cannot make symlinks into a fake /sys/block" ;;
esac

# U185 (Site-C 2026-11-10): after the export the plain `zpool import` scan did not
# list the new pool for over a minute. prepare-media must not report the medium
# ready until the plain scan shows THIS pool's GUID: udev settle, one change
# trigger, then a refusal naming the pool. PM_SEEN = how many scans miss it first.
if [ -n "$PMBD" ]; then
    pm_scan() {   # <misses> -> "out rc" ; udevadm calls logged to $PMD/udev.log
        : > "$PMD/udev.log"; : > "$PMD/blkid.log"; echo 0 > "$PMD/scans"
        ( source "$ZFSBACKUP"
          media_disk_in_use() { return 1; }
          lsblk() { :; }; usb_queue_raise() { :; }
          blkid() { echo "blkid $*" >> "$PMD/blkid.log"; return 0; }
          zfs() { return 0; }
          udevadm() { echo "udevadm $1" >> "$PMD/udev.log"; return 0; }
          zpool() {
              case "$1" in
                  list) return 1 ;;
                  create|export) return 0 ;;
                  get) echo 777123 ;;
                  import) local n; n=$(cat "$PMD/scans"); echo $((n + 1)) > "$PMD/scans"
                          # PM_BLKID=1 (Site-B pve0 2026-11-24): the scan sees the pool
                          # only after the disk was re-probed into the blkid cache.
                          if [ "${PM_BLKID:-0}" -eq 1 ]; then
                              grep -qxF "blkid $PMBD" "$PMD/blkid.log" && n=$PM_MISS || n=-1
                          fi
                          [ "$n" -ge "$PM_MISS" ] \
                              && printf '   pool: pm3\n     id: 777123\n' || printf '   pool: pm3\n     id: 555\n' ;;
              esac
          }
          MEDIA_KEY_DIR="$PMD/keys"
          cmd_prepare_media pm3 "$PMBD" --yes ) 2>&1
    }
    # The plan's own "another disk is in the slot" scan runs before --yes; count it.
    o0=$(PM_MISS=0 pm_scan); r0=$?
    o1=$(PM_MISS=2 pm_scan); r1=$?; u1=$(tr '\n' ' ' < "$PMD/udev.log")
    o2=$(PM_MISS=99 pm_scan); r2=$?; u2=$(tr '\n' ' ' < "$PMD/udev.log")
    o3=$(PM_MISS=0 PM_BLKID=1 pm_scan); r3=$?; u3=$(tr '\n' ' ' < "$PMD/udev.log")
    if [ "$r0" -eq 0 ] && printf '%s' "$o0" | grep -q 'medium ready' \
       && [ "$r1" -eq 0 ] && printf '%s' "$o1" | grep -q 'medium ready' && [ -n "$u1" ] \
       && [ "$r2" -ne 0 ] && printf '%s' "$o2" | grep -q "does not list pool 'pm3' (guid 777123)" \
       && ! printf '%s' "$o2" | grep -q 'medium ready' \
       && printf '%s' "$u2" | grep -q 'udevadm trigger' \
       && [ "$r3" -eq 0 ] && printf '%s' "$o3" | grep -q 'medium ready' && [ -z "$u3" ]; then
        ok "prepare-media: ready only when a plain zpool import scan lists the new GUID; blkid cache refreshed first, udev settle/trigger once, else a refusal (U185)"
    else
        bad "prepare-media: plain scan after export (U185)" "r0=$r0 r1=$r1 u1=[$u1] r2=$r2 u2=[$u2] r3=$r3 u3=[$u3]" "$o0" "$o1" "$o2" "$o3"
    fi
fi
rm -rf "$PMD"
fi   # --- koniec sekcji runreplicas ---

if want statusquiesce; then
# ============================================================================
# K2 (2026-10-07): `status` "Spojnosc" echoed ${QUIESCE_MODE:-bez quiesce}, a
# variable nothing here sets -- every relationship read "bez quiesce" while its
# pulls carried -q. Now from the relationship's own job lines in its account's
# managed block. Shipped status_quiesce_from_cron over a stub crontab.
# ============================================================================
SQ="$WORK/statusquiesce"; rm -rf "$SQ"; mkdir -p "$SQ"
cat > "$SQ/tab" <<'EOF'
# BEGIN zfs-backup-managed
56 * * * * /x/zfs-job.sh "h profile__m__hourly snapshot (r-ct)" -- /x/snapget.sh -m "automated_hourly_" -R -L r "u@h:hdd/ct" "hdd/b"
6 2 * * * /x/zfs-job.sh "h profile__m__daily snapshot (r-ct)" -- /x/snapget.sh -m "automated_daily_" -R -q auto,degrade -L r "u@h:hdd/ct" "hdd/b"
26 4 1 * * /x/zfs-job.sh "h profile__m__monthly snapshot (r-ct)" -- /x/snapget.sh -m "automated_monthly_" -R -q auto,degrade -L r "u@h:hdd/ct" "hdd/b"
16 * * * * /x/zfs-job.sh "h profile__m__hourly prune (r-ct)" -- /x/delsnaps.sh -R -L r -q x "hdd/b/hdd/ct" "" -H24
31 * * * * /x/zfs-job.sh "h profile__p__hourly backup (r2-a)" -- /x/snapget.sh -m "" -e -q agent -L r2 "u@h:hdd/a"
# END zfs-backup-managed
EOF
sq() {   # <name> [INSTALLED_ENDPOINT] -> the Spojnosc text
    bash -c "source '$ZFSBACKUP'; INSTALLED_ENDPOINT='${2-e:22}'; crontab_for_target() { cat '$SQ/tab'; }; status_quiesce_from_cron '$1'" 2>&1
}
got=$(sq r)
if [ "$got" = "quiesce auto,degrade (daily, monthly); without: hourly" ]; then
    ok "statusquiesce: the -q of each copy tier, in tier order, and the tiers without it -- prunes and other relationships ignored"
else
    bad "statusquiesce: mixed tiers" "got: $got"
fi
got=$(sq r2)
if [ "$got" = "quiesce agent (hourly)" ]; then
    ok "statusquiesce: ...a relationship whose name the other's starts with is read on its own label only"
else
    bad "statusquiesce: r2" "got: $got"
fi
sed -i 's/ -q auto,degrade//' "$SQ/tab"
got=$(sq r)
if [ "$got" = "crash-consistent (no quiesce)" ]; then
    ok "statusquiesce: ...no -q on any copy line is crash-consistent"
else
    bad "statusquiesce: none" "got: $got"
fi
got=$(sq nosuch)
case "$got" in "? (no line"*) ok "statusquiesce: ...a relationship with no job line says so, it does not claim crash-consistent" ;; *) bad "statusquiesce: no lines" "got: $got" ;; esac
got=$(sq r "")
if [ "$got" = "(not activated yet)" ]; then
    ok "statusquiesce: ...a relationship never activated reads 'not activated', no crontab asked"
else
    bad "statusquiesce: not activated" "got: $got"
fi

fi   # --- koniec sekcji statusquiesce ---

if want addsource; then
# ============================================================================
# add-source (2026-10-08): the scope-widening awk, lifted from cmd_add_source
# and run on scope files the way the source runs it. Inverse of rmsrc/awk:
# an exclusion under a root is LIFTED, a dataset a root with children already
# covers is left ALREADY-IN-SCOPE, anything else becomes a ROOT of its own, and
# an EXCLUDED ANCESTOR is refused (lifting it would bring in more than asked).
# ============================================================================
AS="$WORK/addsource"; rm -rf "$AS"; mkdir -p "$AS"
as_awk=$(sed -n "/^      function flush() {/,/^    '/p" "$ZFSBACKUP" | sed '$d')
[ -n "$as_awk" ] || bad "addsource: could not lift the awk program from zfs-backup.sh -- anchors changed"
# add-source seeds EVERY source that got its copy job only now (2026-10-08):
# adding hdd/lab/ct-201/p0cli brought its sibling p0gui in too, uncopied, and
# the relationship's monitor reported it missing until the next cron tick.
as_fn=$(sed -n '/^relation_copy_sources() {/,/^}/p; /^add_source_first_copy() {/,/^}/p' "$ZFSBACKUP")
[ -n "$as_fn" ] || bad "addsource: could not lift relation_copy_sources/add_source_first_copy -- anchors changed"
cat > "$AS/tab" <<'TAB'
5 * * * * root-cmd
# BEGIN zfs-backup-managed
31 * * * * /x/zfs-job.sh "h hourly backup (r-a)" --log=LOGF -- /x/snapget.sh -m "" -M -L rel "u@10.0.0.1:hdd/lab/a" ""
31 * * * * /x/zfs-job.sh "h hourly backup (r-b)" --log=LOGF -- /x/snapget.sh -m "" -M -L rel "u@10.0.0.1:hdd/lab/a/b" ""
45 * * * * /x/zfs-job.sh "h prune (r-a)" --log=LOGF -- /x/delsnaps.sh -L rel "hdd/lab/a" "automated_"
31 * * * * /x/zfs-job.sh "h hourly backup (o-c)" --log=LOGF -- /x/snapget.sh -m "" -L other "u@10.0.0.2:hdd/lab/c" ""
# END zfs-backup-managed
TAB
got=$(bash -c "crontab_for_target() { cat '$AS/tab'; }; $as_fn
relation_copy_sources rel" 2>&1)
if [ "$got" = "hdd/lab/a
hdd/lab/a/b" ]; then
    ok "addsource: relation_copy_sources lists what THIS relationship's copy jobs pull -- not its prune lines, not another relationship's"
else
    bad "addsource: relation_copy_sources" "$got"
fi
# THE RELATION IS ITS CONFIG (owner 2026-10-22): a dataset joining an existing
# relationship clones a sibling of the SAME relationship (not another one's) -- new
# header, src and notify; the sibling's own child exclusions dropped; minutes, flags,
# relation and side as installed. No profile file is read (measured before on pve10:
# add-source ab hdd/db died "profile 'd30h24' ... is missing").
rs_fn=$(sed -n '/^cron_config_section() {/,/^}/p; /^relation_sibling() {/,/^}/p; /^clone_relation_section() {/,/^}/p' "$ZFSBACKUP")
[ -n "$rs_fn" ] || bad "addsource: could not lift relation_sibling/clone_relation_section -- anchors changed"
cat > "$AS/rel.conf" <<'CONF'
[relation:other]
	tiers = hourly
[dataset:hdd/b/h/x]
	relation     = other
	side         = target
	src          = u@h:x
	notify       = other-x
[relation:r]
	tiers = hourly, daily
[dataset:hdd/b/h/data]
	# managed-by: zfs-backup.sh client=r
	relation     = r
	side         = target
	send_schedule_hourly = 16 * * * *
	src          = u@h:hdd/data
	exclude_child_1 = tmp
	recursive    = flat
	pair_label   = r
	notify       = r-data
[prune:u@h:hdd/data]
	relation     = r
	side         = source
	notify       = r-src-data
CONF
got=$(bash -c "$rs_fn
relation_sibling '$AS/rel.conf' r dataset target; echo \"rc=\$?\"
relation_sibling '$AS/rel.conf' r prune target; echo \"rc=\$?\"
relation_sibling '$AS/rel.conf' r prune source
clone_relation_section '$AS/rel.conf' dataset hdd/b/h/data hdd/b/h/db r-db u@h:hdd/db" 2>&1)
want="hdd/b/h/data
rc=0
rc=1
u@h:hdd/data
[dataset:hdd/b/h/db]
	# managed-by: zfs-backup.sh client=r
	relation     = r
	side         = target
	send_schedule_hourly = 16 * * * *
	src          = u@h:hdd/db
	recursive    = flat
	pair_label   = r
	notify       = r-db"
if [ "$got" = "$want" ]; then
    ok "addsource: a new dataset clones a sibling of the SAME relationship -- new src/notify, the sibling's exclusions dropped, no profile involved"
else
    bad "addsource: relation_sibling / clone_relation_section" "got: $got" "want: $want"
fi
# zfs-job.sh EXITS 0 WHATEVER THE ENGINE DID; the first copy is judged by the
# job's END line in its log. A stub job that fails the engine but exits 0 must
# not be reported as done.
printf '#!/bin/sh\nprintf "%%s ZFS-JOB END %%s rc=%%s\\n" now "$1" "$ZJ_RC" >> "%s"\nexit 0\n' "$AS/job.log" > "$AS/zfs-job.sh"
chmod +x "$AS/zfs-job.sh"
sed "s#/x/zfs-job.sh#$AS/zfs-job.sh#; s#LOGF#$AS/job.log#" "$AS/tab" > "$AS/tab2"
as_seed() {   # <engine rc the stub records> -> the verb's messages
    : > "$AS/job.log"
    ZJ_RC="$1" bash -c "crontab_for_target() { cat '$AS/tab2'; }; cron_target_user() { echo root; }
log() { echo \"LOG \$*\"; }; warn() { echo \"WARN \$*\"; }; $as_fn
add_source_first_copy rel hdd/lab/a" 2>&1
}
out1=$(as_seed 1); out0=$(as_seed 0)
if printf '%s' "$out1" | grep -q 'WARN add-source: the first copy of .hdd/lab/a. did not finish' \
   && ! printf '%s' "$out1" | grep -q 'first copy of .hdd/lab/a. done' \
   && printf '%s' "$out0" | grep -q 'LOG add-source: first copy of .hdd/lab/a. done'; then
    ok "addsource: the first copy is judged by the job's END rc in its log, not by zfs-job.sh's own exit (always 0)"
else
    bad "addsource: first copy verdict" "rc=1: $out1" "rc=0: $out0"
fi
# Owner note 12 (2026-10-08): activation ends with the same first copy for EVERY
# source of the relationship -- a fresh relationship whose seed base was an old
# source snapshot read CRITICAL until the first cron tick. Only this relationship's
# copy jobs run (not 'other', not the prune line), each source once.
af_fn=$(sed -n '/^activate_first_copies() {/,/^}/p' "$ZFSBACKUP")
[ -n "$af_fn" ] || bad "addsource: could not lift activate_first_copies -- anchor changed"
: > "$AS/job.log"
out=$(ZJ_RC=0 bash -c "crontab_for_target() { cat '$AS/tab2'; }; cron_target_user() { echo root; }
log() { echo \"LOG \$*\"; }; warn() { echo \"WARN \$*\"; }; $as_fn
$af_fn
activate_first_copies rel" 2>&1)
if [ "$(grep -c 'ZFS-JOB END' "$AS/job.log")" = 2 ] \
   && printf '%s' "$out" | grep -q "LOG activate-client: first copy of .hdd/lab/a. done" \
   && printf '%s' "$out" | grep -q "LOG activate-client: first copy of .hdd/lab/a/b. done" \
   && ! printf '%s' "$out" | grep -q 'hdd/lab/c'; then
    ok "addsource: activate-client runs the first copy of each of the relationship's sources once, and only theirs"
else
    bad "addsource: activation first copies" "$out" "$(cat "$AS/job.log")"
fi
# run-relation (owner 2026-10-17, F7 "Uruchom teraz" on F3): every dataset of the
# relationship once, by its FINEST installed job (hour '*'); a dataset with only a
# daily job runs that one; never a prune line, never another relationship's job,
# never the daily of a dataset that has an hourly. Paused = refused, nothing run.
# Since 2026-10-29 "finest" is the tier's RANK, not hour '*': r-c has its weekly line
# BEFORE its daily in cron order and must run the daily (owner: "F7 najnizszy szczebel").
rr_fn=$(sed -n '/^tiers_cadence_rank() {/p; /^cmd_run_relation() {/,/^}/p' "$ZFSBACKUP")
[ -n "$rr_fn" ] || bad "addsource: could not lift cmd_run_relation -- anchor changed"
cat > "$AS/rrtab" <<TAB
# BEGIN zfs-backup-managed
11 1 * * * $AS/zfs-job.sh "h daily backup (r-a)" --log=$AS/job.log -- /x/snapget.sh -m "d_" -L rel "u@10.0.0.1:hdd/lab/a" "b"
31 * * * * $AS/zfs-job.sh "h hourly backup (r-a)" --log=$AS/job.log -- /x/snapget.sh -m "h_" -L rel "u@10.0.0.1:hdd/lab/a" "b"
11 1 * * * $AS/zfs-job.sh "h daily backup (r-b)" --log=$AS/job.log -- /x/snapget.sh -m "d_" -L rel "u@10.0.0.1:hdd/lab/b" "b"
21 2 * * 0 $AS/zfs-job.sh "h profile__relacja-rel__weekly snapshot (r-c)" --log=$AS/job.log -- /x/snapget.sh -s -m "w_" -L rel "u@10.0.0.1:hdd/lab/c" "b"
11 1 * * * $AS/zfs-job.sh "h profile__relacja-rel__daily snapshot (r-c)" --log=$AS/job.log -- /x/snapget.sh -s -m "d_" -L rel "u@10.0.0.1:hdd/lab/c" "b"
45 * * * * $AS/zfs-job.sh "h prune (r-a)" --log=$AS/job.log -- /x/delsnaps.sh -L rel "hdd/lab/a" "h_"
31 * * * * $AS/zfs-job.sh "h hourly backup (o-c)" --log=$AS/job.log -- /x/snapget.sh -m "h_" -L other "u@10.0.0.2:hdd/lab/c" "b"
# END zfs-backup-managed
TAB
rr_run() {   # <engine rc> <paused 0/1> -> messages; rc in $rr_rc
    : > "$AS/job.log"
    out=$(ZJ_RC="$1" RR_PAUSED="$2" bash -c "crontab_for_target() { cat '$AS/rrtab'; }; cron_target_user() { echo root; }
client_name_valid() { :; }; client_conf_path() { echo '$AS/rrtab'; }; record_load() { :; }
client_paused() { [ \"\$RR_PAUSED\" = 1 ]; }
log() { echo \"LOG \$*\"; }; warn() { echo \"WARN \$*\"; }; die() { echo \"DIE \$*\"; exit 1; }
$rr_fn
cmd_run_relation rel" 2>&1); rr_rc=$?
    printf '%s' "$out"
}
rr_run 0 0 > "$AS/rr.out"; rc=$rr_rc; out=$(cat "$AS/rr.out")
ran=$(sed -nE 's/.* ZFS-JOB END (.*) rc=.*/\1/p' "$AS/job.log" | tr '\n' '|')
if [ "$ran" = "h hourly backup (r-a)|h daily backup (r-b)|h profile__relacja-rel__daily snapshot (r-c)|" ] && printf '%s' "$out" | grep -q "LOG run-relation 'rel': 3 done, 0 not done"; then
    ok "run-relation: each dataset once by its lowest tier (hourly over daily; a daily-only dataset runs its daily; daily over a weekly listed first); no prune, no other relationship"
else
    bad "run-relation: finest job per dataset" "ran=[$ran]" "$out"
fi
rr_run 1 0 > "$AS/rr.out"; rc=$rr_rc; out=$(cat "$AS/rr.out")
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "WARN run-relation:   did NOT finish (rc=1)" && printf '%s' "$out" | grep -q "0 done, 3 not done"; then
    ok "run-relation: a job whose END rc is not 0 is reported as not done, and the verb fails"
else
    bad "run-relation: failure verdict" "rc=$rc" "$out"
fi
# Campaign 3 (2026-10-22): 75 = the engine's lock, i.e. ANOTHER run of the same copy is
# in progress (F7 twice, F7 during cron). Said as busy, not "did NOT finish", and the
# verb does not fail on it (owner 2026-10-06: a warning).
rr_run 75 0 > "$AS/rr.out"; rc=$rr_rc; out=$(cat "$AS/rr.out")
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "WARN run-relation:   busy -- another run of this copy holds its lock" \
   && ! printf '%s' "$out" | grep -q "did NOT finish" && printf '%s' "$out" | grep -q "0 done, 3 busy (another run is copying them), 0 not done"; then
    ok "run-relation: rc 75 (the lock of another run) is reported as busy, and the verb does not fail on it"
else
    bad "run-relation: busy verdict" "rc=$rc" "$out"
fi
rr_run 0 1 > "$AS/rr.out"; rc=$rr_rc; out=$(cat "$AS/rr.out")
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "DIE run-relation: 'rel' is paused" && [ ! -s "$AS/job.log" ]; then
    ok "run-relation: a paused relationship is refused, nothing run"
else
    bad "run-relation: paused" "rc=$rc" "$out" "$(cat "$AS/job.log")"
fi
as_run() {   # <scope text> <target> -> stdout new file, stderr verdict; rc
    printf '%b' "$1" > "$AS/in"
    awk -v target="$2" "$as_awk" "$AS/in" > "$AS/out" 2> "$AS/err"
    echo "$?"
}
rc=$(as_run '[dataset:pool/a]\ninclude_parent = yes\ninclude_children = yes\n' pool/a/x)
if [ "$rc" = 0 ] && grep -qx ALREADY-IN-SCOPE "$AS/err" && cmp -s "$AS/in" "$AS/out"; then
    ok "addsource/awk: a child of a root with include_children = yes is already in scope -- file unchanged"
else
    bad "addsource/awk: covered child" "rc=$rc" "$(cat "$AS/err")" "$(cat "$AS/out")"
fi
rc=$(as_run '[dataset:pool/a]\ninclude_parent = yes\ninclude_children = yes\nexclude = pool/a/x\nexclude = pool/a/y\n' pool/a/x)
if [ "$rc" = 0 ] && grep -qx LIFTED "$AS/err" && ! grep -q '^exclude = pool/a/x$' "$AS/out" && grep -q '^exclude = pool/a/y$' "$AS/out"; then
    ok "addsource/awk: its exclusion under the root is LIFTED, and only its own"
else
    bad "addsource/awk: lift" "rc=$rc" "$(cat "$AS/err")" "$(cat "$AS/out")"
fi
rc=$(as_run '[dataset:pool/a]\ninclude_parent = yes\ninclude_children = yes\n' pool/b)
if [ "$rc" = 0 ] && grep -qx ADDED-ROOT "$AS/err" && grep -qx '\[dataset:pool/b\]' "$AS/out" \
   && [ "$(sed -n '/^\[dataset:pool\/b\]/,$p' "$AS/out" | grep -c '^include_\(parent\|children\) = yes$')" -eq 2 ] \
   && grep -qx '\[dataset:pool/a\]' "$AS/out"; then
    ok "addsource/awk: an unrelated dataset becomes a ROOT of its own (parent and children), the old root stays"
else
    bad "addsource/awk: new root" "rc=$rc" "$(cat "$AS/err")" "$(cat "$AS/out")"
fi
rc=$(as_run '[dataset:pool/a]\ninclude_parent = yes\ninclude_children = yes\nexclude = pool/a/x\n' pool/a/x/y)
if [ "$rc" = 3 ] && grep -q '^EXCLUDED-ANCESTOR pool/a/x$' "$AS/err"; then
    ok "addsource/awk: a dataset whose ANCESTOR is excluded is refused (rc 3), not widened past what was asked"
else
    bad "addsource/awk: excluded ancestor" "rc=$rc" "$(cat "$AS/err")"
fi
rc=$(as_run '[dataset:pool/a]\ninclude_parent = yes\ninclude_children = no\n' pool/a/x)
if [ "$rc" = 0 ] && grep -qx ADDED-ROOT "$AS/err" && grep -qx '\[dataset:pool/a/x\]' "$AS/out"; then
    ok "addsource/awk: under a root WITHOUT children it is not covered -- it becomes its own root"
else
    bad "addsource/awk: root without children" "rc=$rc" "$(cat "$AS/err")" "$(cat "$AS/out")"
fi
rc=$(as_run '[dataset:pool/a]\ninclude_parent = yes\ninclude_children = yes\n' pool/a)
if [ "$rc" = 0 ] && grep -qx ALREADY-IN-SCOPE "$AS/err"; then
    ok "addsource/awk: ...and the root itself is already in scope"
else
    bad "addsource/awk: root itself" "rc=$rc" "$(cat "$AS/err")"
fi
out=$(bash "$ZFSBACKUP" add-source x pool/a --bogus 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "add-source: unknown option '--bogus'"; then
    ok "addsource: unknown options are refused before anything is read"
else
    bad "addsource: option parsing" "rc=$rc" "$out"
fi

# REV-20261025-175: add-source, remove-source and delete-relation reach the source at the
# ACTIVE endpoint -- host and port of ONE record shape (management_host_port), never the
# pairing host with the active port. The SSH wrapper is stubbed: the first EP_OK_CALLS
# calls answer like the source would, the rest fail (unreachable). Every call's route is
# recorded, and nothing local may change behind a failed remote step.
ep_case() {   # <verb args...> ; env: EP_PEER EP_AE EP_SLOT_HOST EP_SLOT_PORT EP_OK_CALLS
    local w; w=$(mktemp -d); touch "$w/client.conf" "$w/ssh"; mkdir "$w/clients"
    # CLIENTS_DIR of its own: on a host with real relations (pve9, 2026-11-15) the stubbed
    # record_load gave every one of them this peer, and delete-relation skipped the source's
    # half as "shared with other relations" -- no SSH at all.
    ( source "$ZFSBACKUP" >/dev/null 2>&1
      CLIENTS_DIR="$w/clients"
      client_conf_path() { printf '%s\n' "$w/client.conf"; }
      record_get() { printf '%s\n' backup; }
      record_load() {
          PEER_HOST="$EP_PEER"; STATE=active; RUX_MODE=backup
          REQUESTED_DATASETS="pool/old pool/new"; MANAGED_DATASETS=""; CLIENT_TARGET=""
          if [ -n "$EP_AE" ]; then ACTIVE_ENDPOINT="$EP_AE"; else unset ACTIVE_ENDPOINT; fi
          ENDPOINT_VPN_HOST="${EP_SLOT_HOST:-}"; ENDPOINT_VPN_PORT="${EP_SLOT_PORT:-}"
          [ -n "$ENDPOINT_VPN_HOST" ] || unset ENDPOINT_VPN_HOST
      }
      rux_root_ssh() {
          printf '%s:%s\n' "$1" "$2" >> "$w/ssh"
          [ "$(wc -l < "$w/ssh")" -le "${EP_OK_CALLS:-0}" ] || return 255
          printf '%s\n' pool/new
      }
      cmd_activate_client() { echo activate >> "$w/local"; }
      record_set() { echo record >> "$w/local"; }
      remove_client() { echo remove >> "$w/local"; }
      "$@" ) > "$w/out" 2>&1
    local rc=$?
    # rc | every route used (deduplicated) | number of calls | local steps | refusal marker
    printf 'rc=%s routes=%s calls=%s local=%s%s\n' "$rc" "$(sort -u "$w/ssh" | tr '\n' ,)" \
        "$(wc -l < "$w/ssh" | tr -d ' ')" "$(cat "$w/local" 2>/dev/null | tr '\n' ,)" \
        "$(grep -q 'names no host' "$w/out" && echo ' NO-HOST')"
    rm -rf "$w"
}
for v in "cmd_add_source rel pool/new --yes" "cmd_remove_source rel pool/new --yes" "cmd_delete_relation rel --check-source"; do
    vn=${v%% *}
    got=$(EP_PEER=lan.example EP_AE=vpn.example:2222 ep_case $v)
    case "$got" in *"routes=vpn.example:2222, calls=1 local=") ok "rev175: $vn -- moved relationship (host AND port changed) is reached at the active endpoint, nothing local changed" ;;
        *) bad "rev175: $vn moved host+port" "$got" ;; esac
    got=$(EP_PEER=lan.example EP_AE=lan.example:2200 ep_case $v)
    case "$got" in *"routes=lan.example:2200, calls=1 local=") ok "rev175: $vn -- same host, changed port" ;;
        *) bad "rev175: $vn same host, port" "$got" ;; esac
    got=$(EP_PEER=lan.example EP_AE=vpn EP_SLOT_HOST=vpn.example EP_SLOT_PORT=2022 ep_case $v)
    case "$got" in *"routes=vpn.example:2022, calls=1 local=") ok "rev175: $vn -- legacy named slot resolves through ENDPOINT_VPN_HOST/PORT" ;;
        *) bad "rev175: $vn legacy slot" "$got" ;; esac
    got=$(EP_PEER=lan.example EP_AE= ep_case $v)
    case "$got" in *"routes=lan.example:22, calls=1 local=") ok "rev175: $vn -- no active endpoint: the pairing host, port 22" ;;
        *) bad "rev175: $vn default" "$got" ;; esac
done
# Both remote steps of add-source, not only the first: the probe answers, the scope edit
# (call 2) fails -- both went to the active endpoint and nothing local ran.
got=$(EP_OK_CALLS=1 EP_PEER=lan.example EP_AE=vpn.example:2222 ep_case cmd_add_source rel pool/new --yes)
case "$got" in "rc=1 routes=vpn.example:2222, calls=2 local=") ok "rev175: add-source -- probe and scope edit both go to the active endpoint; step 2 failing changes nothing locally" ;;
    *) bad "rev175: add-source both steps" "$got" ;; esac
for v in "cmd_add_source rel pool/new --yes" "cmd_remove_source rel pool/new --yes"; do
    got=$(EP_PEER=lan.example EP_AE=vpn ep_case $v)
    case "$got" in "rc=1 routes= calls=0 local= NO-HOST") ok "rev175: ${v%% *} -- a legacy slot naming no host is refused before any SSH" ;;
        *) bad "rev175: ${v%% *} unresolvable slot" "$got" ;; esac
done
got=$(EP_PEER=lan.example EP_AE=vpn ep_case cmd_delete_relation rel)
case "$got" in *"routes= calls=0 local= NO-HOST") ok "rev175: delete-relation -- an endpoint naming no host skips the source's half (manual command in the plan), no SSH" ;;
    *) bad "rev175: delete-relation unresolvable slot" "$got" ;; esac

fi   # --- koniec sekcji addsource ---

if want editconfig; then
# ============================================================================
# edit-config (2026-10-08, owner: "rob edit-config z dowiazaniem zfs-backup"):
# crontab -e for the config. What it decides from the text alone is pinned
# here: which [dataset:] sections a config holds (src, owning relationship),
# and how a hand-written section is marked as a relationship's -- marker and
# pair_label added only when missing, everything else kept as written. The
# whole flow (editor, gen-cron, install, the source side) is proved live.
# ============================================================================
EC="$WORK/editconfig"; rm -rf "$EC"; mkdir -p "$EC"
ec_fn=$(sed -n '/^cfg_dataset_sections() {/,/^}/p; /^cfg_mark_section() {/,/^}/p' "$ZFSBACKUP")
[ -n "$ec_fn" ] || bad "editconfig: could not lift cfg_dataset_sections/cfg_mark_section -- anchors changed"
printf '%s\n' '[defaults]' 'prefix = automated_' '' \
    '[dataset:hdd/lab/a]' '	# managed-by: zfs-backup.sh client=rel-x' '	src          = u@10.0.0.1:hdd/lab/a' '	pair_label   = rel-x' '' \
    '[prune:hdd/lab/a]' '	src = u@10.0.0.1:hdd/lab/a' '' \
    '[dataset:hdd/lab/new]' '	src          = u@10.0.0.1:hdd/lab/new' '	notify       = rel-x-new' '' \
    '[dataset:rpool/local]' '	use_template = t' > "$EC/cfg"
got=$(bash -c "$ec_fn
cfg_dataset_sections '$EC/cfg'")
want=$(printf '%s\t%s\t%s\n' hdd/lab/a u@10.0.0.1:hdd/lab/a rel-x hdd/lab/new u@10.0.0.1:hdd/lab/new - rpool/local - -)
if [ "$got" = "$want" ]; then
    ok "editconfig: sections listed with src and owning relationship (marker), [prune:] not counted, '-' for none"
else
    bad "editconfig: cfg_dataset_sections" "$(diff <(printf '%s\n' "$want") <(printf '%s\n' "$got"))"
fi
cp "$EC/cfg" "$EC/cfg2"
bash -c "$ec_fn
cfg_mark_section '$EC/cfg2' hdd/lab/new rel-x; cfg_mark_section '$EC/cfg2' hdd/lab/a rel-x"
sec_new=$(awk '/^\[/{p=($0=="[dataset:hdd/lab/new]")} p' "$EC/cfg2")
want_new=$(printf '%s\n' '[dataset:hdd/lab/new]' '	# managed-by: zfs-backup.sh client=rel-x' '	src          = u@10.0.0.1:hdd/lab/new' '	notify       = rel-x-new' '	pair_label   = rel-x' '')
if [ "$sec_new" = "$want_new" ] \
   && diff <(awk '/^\[/{p=($0!="[dataset:hdd/lab/new]")} p' "$EC/cfg") <(awk '/^\[/{p=($0!="[dataset:hdd/lab/new]")} p' "$EC/cfg2") >/dev/null; then
    ok "editconfig: a hand-written section gets marker (after its header) and pair_label (after its last line); a section that has both, and every other section, is unchanged"
else
    bad "editconfig: cfg_mark_section" "$sec_new" "$(diff "$EC/cfg" "$EC/cfg2")"
fi
if bash "$ZFSBACKUP" --help 2>&1 | grep -q 'zfs-backup.sh edit-config \[NAME\] \[--account=USER\] \[--yes\]'; then
    ok "editconfig: the verb is in the usage"
else
    bad "editconfig: usage line missing"
fi
# Through a symlink (deploy Phase 2b: /usr/local/bin/zfs-backup) the script must
# still find its own directory -- before readlink -f it looked in the link's.
ln -sfn "$ZFSBACKUP" "$EC/zfs-backup-link"
if [ ! -L "$EC/zfs-backup-link" ]; then
    echo "SKIP editconfig: run through a symlink -- this platform made a copy, not a link (Git Bash); CI runs it"
elif [ "$(sed -n 's/^SCRIPT_DIR=.*readlink -f.*/yes/p' "$ZFSBACKUP")" = yes ] \
   && bash "$EC/zfs-backup-link" --help 2>&1 | grep -q 'edit-config'; then
    ok "editconfig: zfs-backup.sh run through a symlink resolves its own directory (readlink -f)"
else
    bad "editconfig: run through a symlink"
fi
fi
if want replicamonitor; then
# ============================================================================
# `monitor` reads a replica's gate line (2026-10-08): `zfs-media-gate.sh age
# "POOL" "LABEL" --warn D --crit D` is the staleness monitor of a replica on a
# REMOVABLE medium. It used to see only check-snap-age lines. The shipped
# cmd_monitor over a stub crontab, running the REAL gate (zfs/zpool stubbed,
# its state dir in the work area).
# ============================================================================
RM="$WORK/replicamonitor"; rm -rf "$RM"; mkdir -p "$RM/bin" "$RM/state"
printf '#!/bin/sh\nexit 0\n' > "$RM/bin/zfs"; printf '#!/bin/sh\nexit 0\n' > "$RM/bin/zpool"; chmod +x "$RM/bin/"*
cat > "$RM/tab" <<EOF
# BEGIN zfs-backup-managed
*/15 * * * * d=\$($REPO/zfs-media-gate.sh age "usb" "fresh" --warn 9d --crit 14d 2>&1); rc=\$?
*/15 * * * * d=\$($REPO/zfs-media-gate.sh age "usb2" "old" --warn 9d --crit 14d 2>&1); rc=\$?
*/15 * * * * d=\$($REPO/zfs-media-gate.sh age "usb3" "broken" --warn nine 2>&1); rc=\$?
# END zfs-backup-managed
EOF
echo $(( $(date +%s) - 3600 )) > "$RM/state/fresh.current"
echo $(( $(date +%s) - 20 * 86400 )) > "$RM/state/old.current"
rmj=$(PATH="$RM/bin:$PATH" MEDIA_STATE_DIR="$RM/state" bash -c "source '$ZFSBACKUP'; cron_known_accounts() { echo root; }; cron_read() { cp '$RM/tab' \"\$2\"; }; cmd_monitor --json" 2>&1)
rmv() {   # <label> <field> -> value from the JSON
    printf '%s' "$rmj" | python -c "
import json,sys
d=json.load(sys.stdin)
for m in d['monitors']:
    if m.get('label')=='$1': print(m.get('$2')); break" 2>/dev/null
}
if [ "$(rmv fresh verdict)" = OK ] && [ "$(rmv fresh pattern)" = replica ] && [ "$(rmv fresh warn)" = 9d ] \
   && printf '%s' "$(rmv fresh engine_run)" | grep -q 'zfs-media-gate\.sh$'; then
    ok "replicamonitor: a gate age line is a monitor -- label = replica, pattern 'replica', its thresholds, run by the gate"
else
    bad "replicamonitor: gate line read" "$rmj"
fi
if [ "$(rmv old verdict)" = CRITICAL ] && [ "$(rmv old rc)" = 2 ]; then
    ok "replicamonitor: ...a medium last proved current 20 days ago is CRITICAL against 9d/14d"
else
    bad "replicamonitor: old medium" "$rmj"
fi
if printf '%s' "$rmj" | python -c "
import json,sys
d=json.load(sys.stdin)
b=[m for m in d['monitors'] if m.get('parsed') is False]
sys.exit(0 if len(b)==1 and b[0].get('verdict')=='UNKNOWN' and d.get('worst') in ('CRITICAL','UNKNOWN') else 1)"; then
    ok "replicamonitor: ...a malformed gate line is reported unparsed (UNKNOWN), not skipped"
else
    bad "replicamonitor: malformed line" "$rmj"
fi

fi   # --- koniec sekcji replicamonitor ---

if want pairctl; then
# ============================================================================
# THE CONTROL VERBS GO THROUGH A DISABLED GATE (2026-10-16, lab pve10 -> pve9b).
#
# After `disable-client pve9b`, `enable-client pve9b` died with "cannot reach
# ... signed a scope" BEFORE it sent `PAIR-CONTROL enable`: the loader asked
# the source for its committed scope over the DATA plane, and a DISABLED gate
# refuses every data-plane command with rc 93. Section 43 never saw it because
# it stubs load_client_and_connection whole. Here the loader is the REAL one
# and only ssh is replaced -- by a gate with the same rule as
# zfs-pair-gate.sh: PAIR-CONTROL status/enable/disable always answer, anything
# else exits 93 while disabled. Both dataset shapes that query the source are
# covered: an explicit list (has_committed_scope) and a mode-based
# relationship with no list (fetch_committed_scope).
# ============================================================================
PC="$WORK/pairctl"
pc_setup() {   # <shape: explicit|mode>
    rm -rf "$PC"; mkdir -p "$PC/clients" "$PC/peers" "$PC/keys" "$PC/rel/pc"
    printf 'CLIENT_NAME=pc\nSTATE=active\nPEER_HOST=10.9.9.7\nACTIVE_ENDPOINT=10.9.9.7:22\n' > "$PC/clients/pc.conf"
    if [ "$1" = mode ]; then
        printf 'PEER_SAVED_ACCOUNT=zfsbackup\nPEER_SAVED_TARGET=tank/backups\nPEER_SAVED_MODE=sync\n' > "$PC/peers/10.9.9.7.conf"
    else
        printf 'PEER_SAVED_ACCOUNT=zfsbackup\nPEER_SAVED_TARGET=tank/backups\nPEER_SAVED_DATASETS="tank/a"\n' > "$PC/peers/10.9.9.7.conf"
    fi
    printf 'PAUSED_AT="x"\n' > "$PC/rel/pc/paused"
    : > "$PC/disabled"; : > "$PC/calls"
}
pc_run() {   # <shell code to run against the fixture> -> stdout+stderr, rc
    ( set +e
      id() { echo 0; }
      ensure_alias_known_hosts() { echo /dev/null; }
      CLIENTS_DIR="$PC/clients"; PEER_STATE_DIR="$PC/peers"; PEER_KEY_DIR="$PC/keys"
      RELATIONSHIPS_DIR="$PC/rel"
      ssh() {
          local c="${*: -1}"
          printf '%s\n' "$c" >> "$PC/calls"
          case "$c" in
              "PAIR-CONTROL status")
                  if [ -f "$PC/disabled" ]; then printf 'PAIR_STATE=DISABLED\nPAIR_LABEL=pc\n'
                  else printf 'PAIR_STATE=ACTIVE\nPAIR_LABEL=pc\n'; fi; return 0 ;;
              "PAIR-CONTROL enable")  rm -f "$PC/disabled"; printf 'PAIR_STATE=ACTIVE\n'; return 0 ;;
              "PAIR-CONTROL disable") : > "$PC/disabled"; printf 'PAIR_STATE=DISABLED\n'; return 0 ;;
          esac
          if [ -f "$PC/disabled" ]; then
              echo "PAIR_DISABLED: relationship pc is disabled by administrator" >&2
              return 93
          fi
          return 1
      }
      eval "$1" ) 2>&1
}
pc_dataplane() { grep -v '^PAIR-CONTROL ' "$PC/calls" | tr '\n' ';'; }

for pc_shape in explicit mode; do
    # 1. enable-client lifts a disable: the peer is enabled, the local pause
    #    goes, and the gate never saw a data-plane command.
    pc_setup "$pc_shape"
    out=$(pc_run 'cmd_enable_client pc'); rc=$?
    if [ "$rc" -eq 0 ] && [ ! -f "$PC/disabled" ] && [ ! -e "$PC/rel/pc/paused" ] \
       && [ -z "$(pc_dataplane)" ] && grep -qx 'PAIR-CONTROL enable' "$PC/calls"; then
        ok "pairctl[$pc_shape]: enable-client lifts a DISABLED peer without a data-plane command"
    else
        bad "pairctl[$pc_shape]: enable-client lifts a DISABLED peer without a data-plane command" \
            "rc=$rc disabled=$([ -f "$PC/disabled" ] && echo STILL || echo gone) paused=$([ -e "$PC/rel/pc/paused" ] && echo STILL || echo gone)" \
            "calls=$(tr '\n' ';' < "$PC/calls")" "$out"
    fi

    # 2. disable-client re-run against a peer already DISABLED (the documented
    #    safe retry) succeeds instead of dying on the scope query.
    pc_setup "$pc_shape"
    out=$(pc_run 'cmd_disable_client pc'); rc=$?
    if [ "$rc" -eq 0 ] && [ -f "$PC/disabled" ] && [ -z "$(pc_dataplane)" ] && printf '%s' "$out" | grep -q "is DISABLED"; then
        ok "pairctl[$pc_shape]: disable-client retried against a DISABLED peer confirms it"
    else
        bad "pairctl[$pc_shape]: disable-client retried against a DISABLED peer confirms it" \
            "rc=$rc calls=$(tr '\n' ';' < "$PC/calls")" "$out"
    fi

    # 3. the status reader reports the peer as DISABLED -- the moment it
    #    matters most -- not UNKNOWN.
    pc_setup "$pc_shape"
    out=$(pc_run 'status_json_record "$CLIENTS_DIR/pc.conf" 1')
    if printf '%s' "$out" | grep -q '"peer_pair_state":"DISABLED"'; then
        ok "pairctl[$pc_shape]: status --json reads a DISABLED peer as DISABLED, not UNKNOWN"
    else
        bad "pairctl[$pc_shape]: status --json reads a DISABLED peer as DISABLED, not UNKNOWN" "$out"
    fi

    # 4. POSITIVE CONTROL -- the refusal #101 put on anything that ACTS on
    #    datasets still stands: the plain loader, unflagged, refuses a source
    #    it cannot ask. Without this the three passes above would also be
    #    produced by deleting the refusal.
    pc_setup "$pc_shape"
    out=$(pc_run 'load_client_and_connection "$CLIENTS_DIR/pc.conf"; echo LOADED'); rc=$?
    if ! printf '%s' "$out" | grep -q '^LOADED$' && [ -n "$(pc_dataplane)" ]; then
        ok "pairctl[$pc_shape]: the data-plane loader still refuses a source whose scope it cannot ask"
    else
        bad "pairctl[$pc_shape]: the data-plane loader still refuses a source whose scope it cannot ask" \
            "calls=$(tr '\n' ';' < "$PC/calls")" "$out"
    fi
done
fi   # --- koniec sekcji pairctl ---

if want snaponly; then
# ============================================================================
# snaponly (REV-20261017-152 round 1, F1-F3): a pull relationship that copies
# NOTHING. The sections it writes are run through the REAL gen-cron.sh -- the
# assertions are on the cron lines that would be installed, not on the config.
# ============================================================================
SO="$WORK/snaponly"; rm -rf "$SO"; mkdir -p "$SO/clients"
so_emit() {   # <profile> <relationship> <config> -> messages; rc of the emitter
    ( hostname() { echo PVE10; }
      LOAD_ACCOUNT=zfsbackup-pve10 LOAD_HOST=10.0.0.9 LOAD_PORT=22 LOAD_KEYFILE=/k LOAD_ALIAS_KH=/kh LOAD_ALIAS=pve9b
      PEER_SAVED_DATASETS="hdd/so/a hdd/so/b" PEER_SAVED_RECURSIVE_ROOTS="hdd/so/b" RECURSION=""
      PROFILE="$1" SOURCE_PROFILE=""
      emit_snaponly_sections "$3" "$2" ) 2>&1
}
printf '[defaults]\n\thost_label = pve10\n\tmonitor_schedule = 7 * * * *\n' > "$SO/c.conf"
# m12w4d7h24-age: four tiers, count retention (the suite's own default.conf is a ladder fixture).
so_emit m12w4d7h24-age rel1 "$SO/c.conf" > "$SO/emit.out"; rc=$?
so_emit m12w4d7h24-age rel1 "$SO/c.conf" >> "$SO/emit.out" || rc=1     # a re-render replaces, never duplicates
bash "$REPO/gen-cron.sh" -c "$SO/c.conf" > "$SO/cron" 2> "$SO/cron.err" || rc=1
# U141 (variant B): a NEW relationship's family is the plain tier prefix -- no collector stamp.
so_snap=$(grep -c '/snapget.sh -s -m "automated_' "$SO/cron")
so_bad=$(grep '/snapget.sh' "$SO/cron" | grep -vc 'snapget.sh -s ')
so_prune=$(grep '/delsnaps.sh' "$SO/cron" | grep -c '"zfsbackup-pve10@10.0.0.9:hdd/so/[ab]" "automated_')
so_prune_all=$(grep -c '/delsnaps.sh' "$SO/cron")
so_mon=$(grep -c 'check-snap-age.sh .*"zfsbackup-pve10@10.0.0.9:hdd/so/[ab]" "automated_' "$SO/cron")
if [ "$rc" -eq 0 ] && [ "$so_snap" = 8 ] && [ "$so_bad" = 0 ] && [ "$so_prune" = 8 ] && [ "$so_prune_all" = 8 ] && [ "$so_mon" = 8 ] \
   && ! grep '/snapget.sh' "$SO/cron" | grep -q '"zfsbackup-pve10@10.0.0.9:hdd/so/[ab]" "'; then
    ok "snaponly: 2 datasets x 4 tiers -> snapget -s with the PLAIN family (automated_*, U141), no destination argument; source prune and remote monitor of that family only; a re-render does not duplicate"
else
    bad "snaponly: emitted sections through gen-cron" "rc=$rc snap=$so_snap bad=$so_bad prune=$so_prune/$so_prune_all mon=$so_mon" "$(cat "$SO/emit.out" "$SO/cron.err")" "$(head -5 "$SO/cron")"
fi
# U141: the stamp. (a) FAMILY_STAMP=1 in the record -> '<label>_' families; (b) a relationship
# installed BEFORE the field (stamped sections, no FAMILY_STAMP) keeps its stamp on a re-render;
# (c) the control: the plain relationship above stays plain on a re-render, and its decision is 0.
printf '[defaults]\n\thost_label = pve10\n\tmonitor_schedule = 7 * * * *\n' > "$SO/st.conf"
( FAMILY_STAMP=1; so_emit m12w4d7h24-age rel1 "$SO/st.conf" ) > /dev/null 2>&1
st_a=$(grep -c '^[[:space:]]*prefix[[:space:]]*= pve10_automated_' "$SO/st.conf")
so_emit m12w4d7h24-age rel1 "$SO/st.conf" > /dev/null 2>&1           # no FAMILY_STAMP: read back from the installed sections
st_b=$(grep -c '^[[:space:]]*prefix[[:space:]]*= pve10_automated_' "$SO/st.conf")
st_plain=$(grep -c '^[[:space:]]*prefix[[:space:]]*= automated_' "$SO/st.conf")
st_dec=$( ( hostname() { echo PVE10; }; LOAD_ACCOUNT=zfsbackup-pve10; snaponly_stamp_decide "$SO/st.conf" rel1 ) 2>&1 )
st_dec0=$( ( hostname() { echo PVE10; }; LOAD_ACCOUNT=zfsbackup-pve10; snaponly_stamp_decide "$SO/c.conf" rel1 ) 2>&1 )
st_new=$( ( hostname() { echo PVE10; }; LOAD_ACCOUNT=zfsbackup-pve10; snaponly_stamp_decide "$SO/c.conf" brandnew ) 2>&1 )
if [ "$st_a" = 4 ] && [ "$st_b" = 4 ] && [ "$st_plain" = 0 ] && [ "$st_dec" = 1 ] && [ "$st_dec0" = 0 ] && [ "$st_new" = 0 ]; then
    ok "snaponly U141: FAMILY_STAMP=1 stamps the 4 tier families with the collector label; a re-render without the field keeps an installed stamp; a plain relationship and a new one decide 0"
else
    bad "snaponly U141 stamp decision" "stamped=$st_a after-rerender=$st_b plain-in-stamped=$st_plain decide(stamped)=$st_dec decide(plain)=$st_dec0 decide(new)=$st_new" "$(grep -n 'prefix' "$SO/st.conf")"
fi
# U137 C2: every monitored snaponly tier carries its start (monitor_since); a re-render keeps
# the value (read before the strip). ("now" for a new one: localbackup's set-tiers --add-tier test.)
so_since() { awk '/^\[template:snaponly__rel1__/{f=1;next} /^\[/{f=0} f && $1=="monitor_since"{print $3}' "$1" | paste -sd, -; }
ms_a=$(so_since "$SO/st.conf")
sed -i 's/^\(\s*monitor_since\s*=\s*\).*/\11700000000/' "$SO/st.conf"
so_emit m12w4d7h24-age rel1 "$SO/st.conf" > /dev/null 2>&1
ms_b=$(so_since "$SO/st.conf")
if [ -n "$ms_a" ] && [ "$(printf '%s' "$ms_a" | tr ',' '\n' | grep -c '^[0-9][0-9]*$')" = 4 ] && [ "$ms_b" = "1700000000,1700000000,1700000000,1700000000" ]; then
    ok "snaponly U137 C2: each of the 4 monitored tiers carries monitor_since; a re-render keeps an installed value instead of moving it to now"
else
    bad "snaponly U137 C2: monitor_since" "first=[$ms_a] after re-render=[$ms_b]"
fi

# U141: a PLAIN family is guarded by snaponly_assert_plain_family_free. Stub ssh answers
# `zfs allow` and `zfs list -t snapshot`; no real host. Cases: another collector's peer
# account with destroy (refused, names --stamp-family); a NEW relationship whose family
# already has snapshots below a root (refused, names both answers); the same with
# OWN_SNAPSHOTS=1, or an installed relationship (pass); a STAMPED other family only (pass,
# the control: 'pve10_automated_hourly_' does not start with 'automated_hourly_');
# an unreadable zfs list (refused, fails closed).
PF="$WORK/plainfam"; mkdir -p "$PF/bin"
cat > "$PF/bin/ssh" <<'EOF'
#!/bin/sh
case "$*" in
  *"zfs allow"*"tank/foreign"*) printf '%b' '---- Permissions on tank/foreign ----\nLocal+Descendent permissions:\n\tuser zfsbackup-pve9 bookmark,destroy,snapshot\n\tuser zfsbackup-me destroy,snapshot\n' ;;
  *"zfs allow"*) printf '%b' 'Local+Descendent permissions:\n\tuser zfsbackup-me destroy,snapshot\n\tuser zfsbackup destroy,snapshot\n' ;;
  *"zfs list"*"tank/left"*) printf '%b' 'tank/left/vm-1@automated_hourly_2026-11-01_10-01-01\t100\ntank/left/vm-1@automated_hourly_2026-11-01_11-01-01\t200\ntank/left@manual\t300\n' ;;
  *"zfs list"*"tank/stamped"*) printf '%b' 'tank/stamped/vm-1@pve10_automated_hourly_2026-11-01_10-01-01\t100\n' ;;
  *"zfs list"*"tank/broken"*) echo 'cannot open' >&2; exit 1 ;;
  *"zfs list"*) : ;;
esac
EOF
chmod +x "$PF/bin/ssh"
printf '[template:snaponly__rel1__hourly]\n\tprefix        = automated_hourly_\n\tpattern       = automated_hourly_\n[template:snaponly__rel1__daily]\n\tprefix        = automated_daily_\n' > "$PF/wf.conf"
pff() {   # <new 0|1> <dataset...> -> output; rc
    local n="$1"; shift
    ( PATH="$PF/bin:$PATH"; hostname() { echo PVE10; }; LOAD_ACCOUNT=zfsbackup-me LOAD_HOST=10.0.0.9 LOAD_PORT=22
      LOAD_KEYFILE=/dev/null LOAD_ALIAS=zfs-client-x LOAD_ALIAS_KH=/dev/null PEER_SAVED_RECURSIVE_ROOTS="tank/left tank/stamped tank/broken"
      snaponly_assert_plain_family_free "$PF/wf.conf" rel1 "$n" zfsbackup-me 10.0.0.9 22 /dev/null zfs-client-x /dev/null "$@" && echo FREE ) 2>&1
}
pf_foreign=$(pff 1 tank/foreign)
pf_left=$(pff 1 tank/left)
pf_own=$( OWN_SNAPSHOTS=1 pff 1 tank/left )
pf_inst=$(pff 0 tank/left)
pf_stamp=$(pff 1 tank/stamped)
pf_broken=$(pff 1 tank/broken)
if printf '%s' "$pf_foreign" | grep -q 'another collector can already DELETE' && printf '%s' "$pf_foreign" | grep -q -- '--stamp-family' && ! printf '%s' "$pf_foreign" | grep -q FREE \
   && printf '%s' "$pf_left" | grep -q 'automated_hourly_\*  (newest: tank/left/vm-1@automated_hourly_2026-11-01_11-01-01)' && printf '%s' "$pf_left" | grep -q -- '--own-snapshots' && printf '%s' "$pf_left" | grep -q -- '--stamp-family' && ! printf '%s' "$pf_left" | grep -q FREE \
   && [ "$(printf '%s' "$pf_own" | tail -1)" = FREE ] && [ "$(printf '%s' "$pf_inst" | tail -1)" = FREE ] && [ "$(printf '%s' "$pf_stamp" | tail -1)" = FREE ] \
   && printf '%s' "$pf_broken" | grep -q 'failed' && ! printf '%s' "$pf_broken" | grep -q FREE; then
    ok "snaponly U141 plain-family guard: a foreign peer pruner and a new relationship over existing family snapshots are refused with the answers named; --own-snapshots, an installed relationship and a stamped other family pass; an unreadable zfs list fails closed"
else
    bad "snaponly U141 plain-family guard" "foreign: $pf_foreign" "left: $pf_left" "own: $pf_own" "installed: $pf_inst" "stamped: $pf_stamp" "broken: $pf_broken"
fi
# The recursive root takes -R on all three (snapshot, prune, monitor); the plain one none.
if ! grep -q '"zfsbackup-pve10@10.0.0.9:hdd/so/b"' "$SO/cron"    || grep '"zfsbackup-pve10@10.0.0.9:hdd/so/b"' "$SO/cron" | grep -v -- ' -R ' | grep -q . \
   || grep '"zfsbackup-pve10@10.0.0.9:hdd/so/a"' "$SO/cron" | grep -q -- ' -R '; then
    bad "snaponly: recursion follows the source's recursive roots" "$(grep -n 'hdd/so' "$SO/cron" | cut -c1-160)"
else
    ok "snaponly: a recursive source root snapshots, prunes and monitors with -R; a plain one without"
fi
# F5: no job of the relationship starts on a multiple of five (pvesr's minutes).
so_min=$(grep -E '/(snapget|delsnaps)\.sh' "$SO/cron" | awk '{print $1}' | sort -u | tr '\n' ' ')
so_five=$(grep -E '/(snapget|delsnaps)\.sh' "$SO/cron" | awk '$1 % 5 == 0' | wc -l)
if [ "$so_five" -eq 0 ] && [ -n "$so_min" ]; then
    ok "snaponly: no snapshot or prune minute is a multiple of five (minutes: $so_min)"
else
    bad "snaponly: minutes off the multiples of five" "minutes: $so_min"
fi
for m in 0 4 5 55 59 60; do
    r=$(snaponly_minute "$m")
    [ $(( r % 5 )) -ne 0 ] && [ "$r" -ge 0 ] && [ "$r" -le 59 ] || bad "snaponly_minute $m" "-> $r"
done
ok "snaponly_minute: 0 4 5 55 59 60 all land on a minute 0-59 that is not a multiple of five"

# strip: only THIS relationship's sections go; another snaponly relationship and
# unrelated sections stay, and what is left is still a config gen-cron accepts.
so_emit m12w4d7h24-age rel2 "$SO/c.conf" >/dev/null 2>&1 || true
# rel2 targets the same fake datasets -- fine for the strip test, it is never installed.
printf '\n[template:keepme]\n\tsend_schedule = 1 * * * *\n' >> "$SO/c.conf"
cp "$SO/c.conf" "$SO/s.conf"
snaponly_strip "$SO/s.conf" rel1
if ! grep -q 'client=rel1$' "$SO/s.conf" && ! grep -q '__rel1__' "$SO/s.conf" \
   && grep -q 'client=rel2$' "$SO/s.conf" && grep -q '^\[template:keepme\]' "$SO/s.conf" \
   && grep -q '^\[defaults\]' "$SO/s.conf"; then
    ok "snaponly_strip: removes the relationship's own [snaponly:]/[prune:] sections and templates; another relationship's and foreign sections stay"
else
    bad "snaponly_strip" "$(grep -n '^\[\|managed-by' "$SO/s.conf")"
fi

# F3 (2026-10-18): a GFS profile is ACCEPTED -- its source templates carry `gfs = yes`
# and gen-cron renders each such tier's [prune:] line with -G (it used to be refused,
# because [prune:] read gfs from the section only). A prefixless profile is refused.
printf '[defaults]\n\thost_label = pve10\n' > "$SO/g.conf"
out=$(so_emit d7h24-gfs rel1 "$SO/g.conf"); rc=$?
so_gfs=$(awk '/^\[template:snaponly_src__rel1__/{f=1} /^\[/{if(!/snaponly_src__rel1__/)f=0} f' "$SO/g.conf" | grep -c 'gfs            = yes')
# ...and through the REAL gen-cron the source prune lines carry -G (side = source).
so_g=$(bash "$REPO/gen-cron.sh" -c "$SO/g.conf" 2>&1 | grep -c 'delsnaps\.sh -G .*zfsbackup-pve10@10\.0\.0\.9:hdd/so/')
if [ "$rc" -eq 0 ] && [ "$so_gfs" -ge 1 ] && [ "$so_g" -ge 1 ] && ! printf '%s' "$out" | grep -q 'keeps a GFS ladder'; then
    ok "snaponly: a per-tier GFS profile is accepted -- its source templates carry 'gfs = yes' ($so_gfs), which gen-cron renders as -G"
else
    bad "snaponly: GFS profile" "rc=$rc gfs-lines=$so_gfs -G-lines=$so_g" "$out" "$(grep -n 'snaponly_src\|gfs' "$SO/g.conf")"
fi
out=$(so_emit passive-flat rel1 "$SO/g.conf"); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'no prefix'; then
    ok "snaponly: a prefixless profile is refused -- the relationship needs a family of its own"
else
    bad "snaponly: prefixless profile refused" "rc=$rc" "$out"
fi

# F2: one relationship per SOURCE dataset on this collector (peer + dataset,
# parent/child included). Another source host with the same path is allowed.
printf "STATE='active'\nRUX_MODE='snaponly'\nPEER_HOST='10.0.0.9'\nREQUESTED_DATASETS='hdd/so'\n" > "$SO/clients/other.conf"
so_free() { ( CLIENTS_DIR="$SO/clients"; snaponly_assert_source_free "$@" && echo FREE ) 2>&1; }
out=$(so_free new 10.0.0.9 hdd/so/a)
o2=$(so_free new 10.0.0.9 hdd)
o3=$(so_free new 10.0.0.7 hdd/so/a)
o4=$(so_free new 10.0.0.9 hdd/other)
if printf '%s' "$out" | grep -q "overlaps 'hdd/so' of relationship 'other'" && printf '%s' "$o2" | grep -q overlaps \
   && [ "$(printf '%s' "$o3" | tail -1)" = FREE ] && [ "$(printf '%s' "$o4" | tail -1)" = FREE ]; then
    ok "snaponly: a child or parent of another relationship's source dataset on the same peer is refused; another peer or a disjoint dataset is not"
else
    bad "snaponly: source-free check" "child: $out" "parent: $o2" "other peer: $o3" "disjoint: $o4"
fi

# F1: nothing builds a collector path for it, and copy-only / in-place verbs refuse it by name.
out=$( ( RUX_MODE=snaponly CLIENT_NAME=x; snapget_local_base ) 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'has no collector path'; then
    ok "snaponly: snapget_local_base refuses instead of fabricating '<target>/<label>' from an empty target"
else
    bad "snaponly: snapget_local_base guard" "rc=$rc" "$out"
fi
printf "STATE='pending_enroll'\nRUX_MODE='snaponly'\n" > "$SO/clients/so1.conf"
printf "STATE='active'\n" > "$SO/clients/cp1.conf"
so_ref_ok=1
for v in restore set-tiers; do
    out=$( ( CLIENTS_DIR="$SO/clients"; snaponly_refuse "$v" so1; echo PASSED ) 2>&1 )
    printf '%s' "$out" | grep -q "'so1' is a snaponly relationship" && ! printf '%s' "$out" | grep -q PASSED || { so_ref_ok=0; bad "snaponly_refuse $v" "$out"; }
    out=$( ( CLIENTS_DIR="$SO/clients"; snaponly_refuse "$v" cp1; echo PASSED ) 2>&1 )
    [ "$(printf '%s' "$out" | tail -1)" = PASSED ] || { so_ref_ok=0; bad "snaponly_refuse $v passes a copy relationship" "$out"; }
done
[ "$so_ref_ok" -eq 1 ] && ok "snaponly_refuse: restore/set-tiers refuse a snaponly relationship and let a copy relationship through"

# add-client --snaponly: a target (even an empty one) and a copy mode are refused at the command line.
out=$( ( CLIENTS_DIR="$SO/clients"; cmd_add_client sx --host=10.0.0.9 --snaponly --target= --datasets=hdd/so/a ) 2>&1 ); rc=$?
o2=$( ( CLIENTS_DIR="$SO/clients"; cmd_add_client sx --host=10.0.0.9 --snaponly --mode=sync --datasets=hdd/so/a ) 2>&1 )
o3=$( ( CLIENTS_DIR="$SO/clients"; cmd_add_client sx --host=10.0.0.9 --snaponly ) 2>&1 )
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'takes no --target' && printf '%s' "$o2" | grep -q 'different relationship kinds' \
   && printf '%s' "$o3" | grep -q 'needs --datasets' && [ ! -e "$SO/clients/sx.conf" ]; then
    ok "add-client --snaponly: --target (even empty), --mode and a missing --datasets are refused before any record exists"
else
    bad "add-client --snaponly refusals" "target: $out" "mode: $o2" "datasets: $o3"
fi
# U137, variant C (owner 2026-11-01): creating or changing a relationship takes NO snapshot
# and sends NO copy -- each tier's first snapshot is its first cron run. Read off the code,
# because the point is an ABSENCE: snaponly_first_snapshots is gone, and none of the verbs
# that used to run a first snapshot / copy calls one (activate_snaponly, set-tiers,
# set-datasets, add-source, edit-config); each says so in its log instead. The control: the
# same reader still finds activate_first_copies in cmd_activate_client (a COPY relationship's
# activation, U137 step 4 -- not this step), so an empty extraction cannot pass as "absent".
# In a subshell: its loop variables must not leak into the suite's shell (they did, and a
# later section's client_section_plan read them -- gfsshape failed only in the full run).
c_bad=$( fn_body() { sed -n "/^$1() {/,/^}/p" "$ZFSBACKUP"; }
         [ -z "$(fn_body snaponly_first_snapshots)" ] || printf ' snaponly_first_snapshots-still-defined'
         for fn in activate_snaponly cmd_set_tiers cmd_set_datasets cmd_add_source cmd_edit_config cmd_local_backup; do
             body=$(fn_body "$fn")
             [ -n "$body" ] || { printf ' %s-not-found' "$fn"; continue; }
             printf '%s' "$body" | grep -qE 'snaponly_first_snapshots|add_source_first_copy|FIRST_RUN_ANY|SNAPONLY_FIRST_(ONLY|TIER)' && printf ' %s-runs-a-first-snapshot' "$fn"
         done
         fn_body activate_snaponly | grep -q 'nothing was taken now' || printf ' activate_snaponly-silent'
         fn_body cmd_set_tiers | grep -q 'nothing was taken now' || printf ' set-tiers-silent'
         fn_body cmd_activate_client | grep -q 'activate_first_copies "\$name"' || printf ' control:activate_first_copies-not-found' )
if [ -z "$c_bad" ]; then
    ok "U137 C1: no first snapshot / copy when a snaponly or local relationship is created, a tier or dataset is added, a source added, or the config edited -- each verb says so; control: the copy relationship's activation still has its first copy (step 4)"
else
    bad "U137 C1: first snapshots gone" "$c_bad"
fi

# The family tag is the PAIRING LABEL the source knows (round 1 review): read
# from the peer account zfsbackup-<label>, not from today's hostname, case kept
# (the source keeps "PVE9" and "pve9" apart, so must the family); a root
# pairing falls back to the hostname; a label holding the '_' separator is
# refused, never rewritten.
t1=$( ( hostname() { echo renamed-host; }; LOAD_ACCOUNT=zfsbackup-pve10; snaponly_collector_tag ) 2>&1 )
t2=$( ( hostname() { echo PVE10; }; LOAD_ACCOUNT=root; snaponly_collector_tag ) 2>&1 )
t3=$( ( hostname() { echo x; }; LOAD_ACCOUNT=zfsbackup-a_b; snaponly_collector_tag; echo PASSED ) 2>&1 )
if [ "$t1" = pve10 ] && [ "$t2" = PVE10 ] && printf '%s' "$t3" | grep -q "contains '_'" && ! printf '%s' "$t3" | grep -q PASSED; then
    ok "snaponly: the family tag is the pairing label (account wins over a renamed host), case kept; a label with '_' is refused"
else
    bad "snaponly: family tag" "account: $t1" "root: $t2" "underscore: $t3"
fi

# Two collectors on one source (owner decision, round 1 review): another
# account holding destroy there is SAID for snaponly, not refused -- its family
# is disjoint by construction. Not knowing (the zfs allow read fails) is still a
# refusal. POSITIVE CONTROL: a backup relationship's guard, fed the same answer,
# still refuses -- the ordinary family safety is unchanged.
so_allow='---- Permissions on hdd/solab ----
Local+Descendent permissions:
	user zfsbackup-pve11 bookmark,destroy,hold,mount,release,send,snapshot
	user zfsbackup-pve9 bookmark,destroy,hold,mount,release,send,snapshot'
so_fp() {   # <function> <ssh rc> -> messages; rc in $so_rc
    out=$( ( ssh() { [ "$SO_SSH_RC" = 0 ] && printf '%s\n' "$so_allow"; return "$SO_SSH_RC"; }
             SO_SSH_RC="$2"; LOAD_ACCOUNT=zfsbackup-pve9
             "$1" zfsbackup-pve9 10.0.0.9 22 /k a /kh hdd/solab; echo "RC=$?" ) 2>&1 )
    printf '%s' "$out"
}
o_so=$(so_fp snaponly_note_foreign_pruners 0)
o_bk=$(so_fp assert_no_foreign_source_pruner 0)
o_er=$(so_fp snaponly_note_foreign_pruners 255)
if printf '%s' "$o_so" | grep -q 'RC=0' && printf '%s' "$o_so" | grep -q 'zfsbackup-pve11' && printf '%s' "$o_so" | grep -q 'ONLY its own family (pve9_\*)' \
   && ! printf '%s' "$o_bk" | grep -q 'RC=0' && printf '%s' "$o_bk" | grep -q 'another collector can already DELETE' \
   && ! printf '%s' "$o_er" | grep -q 'RC=0' && printf '%s' "$o_er" | grep -q 'failed (ssh/zfs exit 255)'; then
    ok "snaponly: another pruner on the source is named and allowed (disjoint family); a backup relationship still refuses it; an unreadable zfs allow still refuses"
else
    bad "snaponly: foreign pruner" "snaponly: $o_so" "backup: $o_bk" "ssh 255: $o_er"
fi

# F1.1 (round 1 re-review): RE-activation keeps the installed policy. The real
# emitter renders the relationship once; the administrator then edits its
# source retention, a schedule and a monitor threshold in the CONFIG; the
# profile is deleted. snaponly_prepare_workfile -- the step activation and its
# --plan preview run -- must leave every byte as installed and never read the
# profile again (apply_client_profile_choice is a tripwire here).
RR="$SO/reactivate"; mkdir -p "$RR"
printf '[defaults]\n\thost_label = pve10\n\tmonitor_schedule = 7 * * * *\n' > "$RR/c.conf"
so_emit m12w4d7h24-age rr "$RR/c.conf" > "$RR/emit.out" 2>&1 || bad "snaponly F1.1: first render failed" "$(cat "$RR/emit.out")"
sed -i -e '/^\[template:snaponly_src__rr__hourly\]/,/^\[/ s/retain *= *-[A-Za-z]*[0-9]*/retain         = -H240/' \
       -e '/^\[template:snaponly__rr__daily\]/,/^\[/ s/send_schedule *= .*/send_schedule  = 43 4 * * */' \
       -e '/^\[template:snaponly__rr__hourly\]/,/^\[/ s/monitor_warn *= .*/monitor_warn  = 100m/' "$RR/c.conf"
cp "$RR/c.conf" "$RR/edited.conf"
out=$( ( apply_client_profile_choice() { echo "TRIPWIRE profile read"; exit 9; }
         LOAD_ACCOUNT=zfsbackup-pve10 LOAD_HOST=10.0.0.9 LOAD_PORT=22 LOAD_KEYFILE=/k LOAD_ALIAS_KH=/kh LOAD_ALIAS=pve9b
         PEER_SAVED_DATASETS="hdd/so/a hdd/so/b" PEER_SAVED_RECURSIVE_ROOTS="hdd/so/b" RECURSION=""
         PROFILE=no-such-profile SOURCE_PROFILE=no-such-profile
         snaponly_prepare_workfile "$RR/c.conf" rr; echo "REUSED=$SNAPONLY_REUSED DS=${SOURCE_PRUNE_EMITTED_DS[*]} PSD=$PEER_SAVED_DATASETS" ) 2>&1 ); rc=$?
bash "$REPO/gen-cron.sh" -c "$RR/c.conf" > "$RR/cron" 2>&1
if [ "$rc" -eq 0 ] && cmp -s "$RR/c.conf" "$RR/edited.conf" && printf '%s' "$out" | grep -q 'REUSED=1 DS=hdd/so/a hdd/so/b PSD=hdd/so/a hdd/so/b' \
   && ! printf '%s' "$out" | grep -q TRIPWIRE && grep -q 'automated_hourly_" -H240$' "$RR/cron" \
   && grep -q '^43 4 \* \* \* .*snapget.sh -s -m "automated_daily_"' "$RR/cron" && grep -q '"automated_hourly_" 100m ' "$RR/cron"; then
    ok "snaponly F1.1: re-activation keeps the edited retain (-H240), schedule and monitor byte-for-byte, with the profile deleted and never read"
else
    bad "snaponly F1.1: re-activation preserves installed policy" "rc=$rc $out" "$(diff "$RR/edited.conf" "$RR/c.conf" | head -5)" "$(grep -c . "$RR/cron") cron lines"
fi
# (An activation for another host is no longer refused: since 2026-10-18 it follows the
# record's endpoint -- see "snaponly edit: set-endpoint" below.)
printf '[defaults]\n\thost_label = pve10\n' > "$RR/fresh.conf"
out=$( ( hostname() { echo PVE10; }; apply_client_profile_choice() { echo "PROFILE-APPLIED"; }
         LOAD_ACCOUNT=zfsbackup-pve10 LOAD_HOST=10.0.0.9 LOAD_PORT=22 LOAD_KEYFILE=/k LOAD_ALIAS_KH=/kh LOAD_ALIAS=a
         PEER_SAVED_DATASETS="hdd/so/a" PEER_SAVED_RECURSIVE_ROOTS="" RECURSION="" PROFILE=m12w4d7h24-age SOURCE_PROFILE=""
         snaponly_prepare_workfile "$RR/fresh.conf" rr; echo "REUSED=$SNAPONLY_REUSED" ) 2>&1 )
if printf '%s' "$out" | grep -q PROFILE-APPLIED && printf '%s' "$out" | grep -q 'REUSED=0' && grep -q '^\[snaponly:zfsbackup-pve10@10.0.0.9:hdd/so/a\]' "$RR/fresh.conf"; then
    ok "snaponly F1.1: the FIRST activation (no sections yet) renders from the profile"
else
    bad "snaponly F1.1: first activation renders" "$out"
fi

# F1.2: the record's kind is validated where it is loaded. An unknown or blank-
# but-present-garbage mode, or snaponly naming a target, ends the load; legacy
# (absent) and every kind this package writes still load. And a lifecycle verb
# on such a record stops at the load -- no ssh, no zfs, no record change.
rk_ok=1
for rk in "RUX_MODE='snaponyl'|bad" "RUX_MODE='Snaponly'|bad" "RUX_MODE='snaponly'\nCLIENT_TARGET='hdd/x'|bad" "CLIENT_TARGET='hdd/x'\nRUX_MODE='snaponly'|bad" \
          "RUX_MODE='snaponly'\nCLIENT_TARGET=''|good" "RUX_MODE=''|good" "RUX_MODE='backup'|good" "RUX_MODE='sync'|good" "RUX_MODE='local'|good" "CLIENT_TARGET='hdd/b'|good"; do
    body="${rk%|*}"; want="${rk##*|}"
    printf "CLIENT_NAME='k'\nSTATE='active'\nPEER_HOST='10.0.0.9'\n$body\n" > "$SO/kind.conf"
    out=$( ( record_load client "$SO/kind.conf"; echo LOADED ) 2>&1 )
    if [ "$want" = bad ]; then
        printf '%s' "$out" | grep -q 'is not a relationship kind this package writes' && ! printf '%s' "$out" | grep -q LOADED || { rk_ok=0; bad "snaponly F1.2: record kind '$body' must be refused" "$out"; }
    else
        printf '%s' "$out" | grep -q LOADED || { rk_ok=0; bad "snaponly F1.2: record kind '$body' must load" "$out"; }
    fi
done
[ "$rk_ok" -eq 1 ] && ok "snaponly F1.2: unknown mode, wrong case and snaponly-with-target are refused at load (target before or after the mode); legacy and every written kind load"
# The target-path helper on such a record: the load stops first, so no
# collector path is ever computed from it (before, snapget_local_base answered
# '' -- the sync meaning -- for a 'snaponyl' record with a sync-shaped pairing).
printf "CLIENT_NAME='k'\nSTATE='active'\nPEER_HOST='10.0.0.9'\nRUX_MODE='snaponyl'\nCLIENT_TARGET=''\n" > "$SO/kind.conf"
out=$( ( PEER_SAVED_MODE=sync; record_load client "$SO/kind.conf"; printf 'BASE=[%s]' "$(snapget_local_base)" ) 2>&1 )
if printf '%s' "$out" | grep -q 'is not a relationship kind' && ! printf '%s' "$out" | grep -q 'BASE='; then
    ok "snaponly F1.2: snapget_local_base is never reached for a 'snaponyl' record with a sync-shaped pairing"
else
    bad "snaponly F1.2: snapget_local_base on an unknown-mode record" "$out"
fi
mkdir -p "$SO/kclients"; printf "CLIENT_NAME='bk'\nSTATE='endpoint_verified'\nPEER_HOST='10.0.0.9'\nRUX_MODE='snaponyl'\nCLIENT_TARGET=''\n" > "$SO/kclients/bk.conf"
cp "$SO/kclients/bk.conf" "$SO/kclients/bk.orig"
: > "$SO/k.calls"
for verb in seed activate-client remove-client status delete-relation; do
    out=$( ( CLIENTS_DIR="$SO/kclients"; ssh() { echo "ssh $*" >> "$SO/k.calls"; return 255; }; zfs() { echo "zfs $*" >> "$SO/k.calls"; return 1; }
             case "$verb" in
                 seed) cmd_seed bk ;; activate-client) cmd_activate_client bk --yes ;; remove-client) cmd_remove_client bk ;;
                 status) cmd_status bk ;; delete-relation) cmd_delete_relation bk --yes ;;
             esac; echo "RC=$?" ) 2>&1 )
    if ! printf '%s' "$out" | grep -q 'is not a relationship kind this package writes'; then rk_ok=0; bad "snaponly F1.2: '$verb' on an unknown-mode record stops at the load" "$(printf '%s' "$out" | tail -3)"; fi
done
if [ ! -s "$SO/k.calls" ] && cmp -s "$SO/kclients/bk.conf" "$SO/kclients/bk.orig" && [ "$rk_ok" -eq 1 ]; then
    ok "snaponly F1.2: seed, activate-client, remove-client, status and delete-relation on a 'snaponyl' record stop at the load -- no ssh, no zfs, record unchanged"
else
    bad "snaponly F1.2: lifecycle on unknown mode" "calls: $(cat "$SO/k.calls")" "$(diff "$SO/kclients/bk.orig" "$SO/kclients/bk.conf")"
fi

# F2.1: the overlap check reads every OTHER record whole. Malformed, kind-less,
# state-less, host-less or scope-less records of this collector are refusals;
# so is a same-peer backup relationship whose manifest is malformed. Controls:
# removed, local, disjoint and other-peer records keep their behaviour.
FR="$SO/free"; mkdir -p "$FR/clients" "$FR/peers"
fr_case() {   # <label> <record body> <want: REFUSE|FREE> [manifest body]
    rm -f "$FR/clients/"*.conf "$FR/peers/"*
    printf "$2\n" > "$FR/clients/other.conf"
    [ -n "${4:-}" ] && printf "$4\n" > "$FR/peers/10.0.0.9.conf"
    out=$( ( CLIENTS_DIR="$FR/clients"; peer_manifest_path() { echo "$FR/peers/$1.conf"; }
             snaponly_assert_source_free new 10.0.0.9 hdd/so/a && echo FREE ) 2>&1 )
    if [ "$3" = FREE ]; then [ "$(printf '%s' "$out" | tail -1)" = FREE ] || { bad "snaponly F2.1: $1 -> free" "$out"; return 1; }
    else ! printf '%s' "$out" | grep -q '^FREE$' && printf '%s' "$out" | grep -q 'Nothing was changed' || { bad "snaponly F2.1: $1 -> refused" "$out"; return 1; }; fi
    return 0
}
fr_ok=1
fr_case "unterminated REQUESTED_DATASETS quote" "STATE='active'\nRUX_MODE='snaponly'\nPEER_HOST='10.0.0.9'\nREQUESTED_DATASETS='hdd/so" REFUSE || fr_ok=0
fr_case "no STATE" "RUX_MODE='snaponly'\nPEER_HOST='10.0.0.9'\nREQUESTED_DATASETS='hdd/so'" REFUSE || fr_ok=0
fr_case "unknown mode" "STATE='active'\nRUX_MODE='snaponyl'\nPEER_HOST='10.0.0.9'\nREQUESTED_DATASETS='hdd/so'" REFUSE || fr_ok=0
fr_case "no PEER_HOST" "STATE='active'\nRUX_MODE='snaponly'\nREQUESTED_DATASETS='hdd/so'" REFUSE || fr_ok=0
fr_case "snaponly with no datasets" "STATE='active'\nRUX_MODE='snaponly'\nPEER_HOST='10.0.0.9'" REFUSE || fr_ok=0
fr_case "a line that is not a record" "STATE='active'\nthis is not a record\nPEER_HOST='10.0.0.9'" REFUSE || fr_ok=0
fr_case "same-peer backup, malformed manifest" "STATE='active'\nPEER_HOST='10.0.0.9'\nCLIENT_TARGET='hdd/b'" REFUSE "PEER_SAVED_DATASETS='hdd/so" || fr_ok=0
fr_case "same-peer backup, manifest overlaps" "STATE='active'\nPEER_HOST='10.0.0.9'\nCLIENT_TARGET='hdd/b'" REFUSE "PEER_SAVED_DATASETS='hdd/so'" || fr_ok=0
fr_case "control: removed record" "STATE='removed'\nRUX_MODE='snaponly'\nPEER_HOST='10.0.0.9'\nREQUESTED_DATASETS='hdd/so'" FREE || fr_ok=0
fr_case "control: local relationship" "STATE='active'\nRUX_MODE='local'\nREQUESTED_DATASETS='hdd/so'" FREE || fr_ok=0
fr_case "control: disjoint dataset" "STATE='active'\nRUX_MODE='snaponly'\nPEER_HOST='10.0.0.9'\nREQUESTED_DATASETS='hdd/other'" FREE || fr_ok=0
fr_case "control: another peer" "STATE='active'\nRUX_MODE='snaponly'\nPEER_HOST='10.0.0.7'\nREQUESTED_DATASETS='hdd/so'" FREE || fr_ok=0
fr_case "control: legacy record without RUX_MODE, disjoint manifest" "STATE='active'\nPEER_HOST='10.0.0.9'\nCLIENT_TARGET='hdd/b'" FREE "PEER_SAVED_DATASETS='hdd/x'" || fr_ok=0
fr_case "malformed STATE (unclosed quote)" "STATE='active\nRUX_MODE='snaponly'\nPEER_HOST='10.0.0.9'\nREQUESTED_DATASETS='hdd/so'" REFUSE || fr_ok=0
fr_case "malformed PEER_HOST (unclosed quote)" "STATE='active'\nRUX_MODE='snaponly'\nPEER_HOST='10.0.0.9\nREQUESTED_DATASETS='hdd/so'" REFUSE || fr_ok=0
fr_case "snaponly with REQUESTED_DATASETS=''" "STATE='active'\nRUX_MODE='snaponly'\nPEER_HOST='10.0.0.9'\nREQUESTED_DATASETS=''" REFUSE || fr_ok=0
fr_case "a field this package does not write" "STATE='active'\nRUX_MODE='snaponly'\nPEER_HOST='10.0.0.9'\nREQUESTED_DATASETS='hdd/so'\nEVIL_FIELD='x'" REFUSE || fr_ok=0
fr_case "control: rux-written RUX_MODE='' (default backup), disjoint manifest" "STATE='active'\nRUX_MODE=''\nPEER_HOST='10.0.0.9'\nCLIENT_TARGET='hdd/b'" FREE "PEER_SAVED_DATASETS='hdd/x'" || fr_ok=0
[ "$fr_ok" -eq 1 ] && ok "snaponly F2.1: malformed, state-less, kind-less, host-less and scope-less records and a malformed manifest are refusals; removed/local/disjoint/other-peer/legacy keep their behaviour"

# THE GUI'S READERS on a real snaponly block (round 3). The crontab is the REAL
# gen-cron.sh output of the relation rendered above ($RR/cron, whose Source
# header names $RR/c.conf).
#   list-jobs: [snaponly:] sections are rows -- section_kind and direction
#     `snaponly` (never "pull": nothing comes here) -- not only its source prunes;
#   monitor --json: the remote line's ssh options (-K -k -O ...) are options, not
#     positionals, and the re-run carries them (before: parsed=false, the key file
#     read as the "dataset", verdict UNKNOWN -- pve9 'solab', 2026-10-18).
SR="$SO/readers"; mkdir -p "$SR/bin" "$SR/spool"
: > "$SR/spool/root"
cp "$RR/cron" "$SR/crontab.root"
cat > "$SR/bin/crontab" <<'SREOF'
#!/bin/sh
who=root
[ "$1" = "-u" ] && who="$2"
if [ -f "$SRX/crontab.$who" ]; then cat "$SRX/crontab.$who"; else echo "no crontab for $who" >&2; exit 1; fi
SREOF
chmod +x "$SR/bin/crontab"
out=$( ( export PATH="$SR/bin:$PATH" SRX="$SR"; CLIENTS_DIR="$SR/clients"; RELATIONSHIPS_DIR="$SR/rel"; PEER_STATE_DIR="$SR/peers"
         CRON_SPOOL_DIRS=("$SR/spool"); cmd_list_jobs --json ) 2>&1 )
sr_rows=$(printf '%s' "$out" | python -c "
import json,sys
d=json.load(sys.stdin)
r=[j for j in d.get('jobs',[]) if j.get('label')=='rr']
print(sum(1 for j in r if j.get('section_kind')=='snaponly' and j.get('direction')=='snaponly'),
      sum(1 for j in r if j.get('section_kind')=='prune'),
      sum(1 for j in r if j.get('section_kind')=='snaponly' and j.get('direction')=='pull'),
      sorted({j.get('prefix') for j in r if j.get('section_kind')=='snaponly'}) == ['automated_daily_','automated_hourly_','automated_monthly_','automated_weekly_'])" 2>&1)
if [ "$sr_rows" = "8 8 0 True" ]; then
    ok "snaponly GUI readers: list-jobs gives the 8 snapshot jobs (kind and direction 'snaponly', the four owned families) beside the 8 source prunes"
else
    bad "snaponly GUI readers: list-jobs rows" "got: $sr_rows" "$(printf '%s' "$out" | head -3)"
fi
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s"\necho "OK stub"\nexit 0\n' "$SR/csa.argv" > "$SR/csa.sh"; chmod +x "$SR/csa.sh"
out=$( ( cron_known_accounts() { echo root; }; cron_read() { cp "$SR/crontab.root" "$2"; }
         CHECKSNAPAGE="$SR/csa.sh"; cmd_monitor --json ) 2>&1 )
sr_mon=$(printf '%s' "$out" | python -c "
import json,sys
d=json.load(sys.stdin)
m=[x for x in d.get('monitors',[]) if x.get('label')=='rr' and x.get('pattern')=='automated_hourly_' and not x.get('recursive')]
x=m[0] if m else {}
print(len(m), x.get('parsed'), x.get('datasets'), x.get('warn'), x.get('crit'), x.get('verdict'))" 2>&1)
sr_argv=$(tr '\n' ' ' < "$SR/csa.argv" 2>/dev/null)
case "$sr_mon|$sr_argv" in
    "1 True ['zfsbackup-pve10@10.0.0.9:hdd/so/a'] 100m 150m OK|"*"-K /k -k /kh -O HostKeyAlias=pve9b"*"zfsbackup-pve10@10.0.0.9:hdd/so/"*)
        ok "snaponly GUI readers: monitor --json reads the remote line (dataset, family, thresholds) and the re-run carries -K/-k/-O" ;;
    *) bad "snaponly GUI readers: monitor --json on a remote line" "monitor: $sr_mon" "argv: $sr_argv" ;;
esac
case "$sr_argv" in
    *"-S "[0-9]*" -W "*) ok "U137 C2: monitor --json re-runs the line with its -S <start> and -W (the GUI's WAITING lines)" ;;
    *) bad "U137 C2: monitor --json carries -S/-W" "argv: $sr_argv" "$(grep -o 'check-snap-age.sh [^\"]*' "$SR/crontab.root" | head -2)" ;;
esac

# THE SAME LIFECYCLE AS EVERY RELATIONSHIP (owner 2026-10-18: one GUI path, 'e'
# included). On the installed relation rendered above ($RR/edited.conf, with its
# hand-edited -H240 / schedule / threshold):
#   add-source  -> the record requests one more dataset: activation APPENDS its
#                  [snaponly:]/[prune:] with the installed templates, the rest
#                  stays byte-for-byte;
#   set-endpoint -> the record's host changed: section names and ssh_flags follow,
#                  templates and policy do not move;
#   edit-relation --profile= -> rerender=1 renders from the (new) profile;
#   remove-source -> one dataset's own sections go, its siblings and the templates stay.
ED="$SO/edit"; mkdir -p "$ED"
ed_prep() {   # <config> <host> <datasets> <rerender> <profile>
    ( hostname() { echo PVE10; }; apply_client_profile_choice() { :; }; log() { echo "LOG $*"; }
      LOAD_ACCOUNT=zfsbackup-pve10 LOAD_HOST="$2" LOAD_PORT=22 LOAD_KEYFILE=/k LOAD_ALIAS_KH=/kh LOAD_ALIAS=pve9b
      PEER_SAVED_DATASETS="$3" PEER_SAVED_RECURSIVE_ROOTS="hdd/so/b" RECURSION="" PROFILE="$5" SOURCE_PROFILE=""
      snaponly_prepare_workfile "$1" rr "$4"; echo "DS=$PEER_SAVED_DATASETS" ) 2>&1
}
cp "$RR/edited.conf" "$ED/add.conf"
out=$(ed_prep "$ED/add.conf" 10.0.0.9 "hdd/so/a hdd/so/b hdd/so/c" 0 no-such-profile)
if printf '%s' "$out" | grep -q "LOG activate: 'hdd/so/c' joins 'rr'" && printf '%s' "$out" | grep -q 'DS=hdd/so/a hdd/so/b hdd/so/c' \
   && grep -q '^\[snaponly:zfsbackup-pve10@10.0.0.9:hdd/so/c\]' "$ED/add.conf" \
   && [ "$(snaponly_section_field "$ED/add.conf" rr snaponly zfsbackup-pve10@10.0.0.9:hdd/so/c use_template)" = "$(snaponly_section_field "$ED/add.conf" rr snaponly zfsbackup-pve10@10.0.0.9:hdd/so/a use_template)" ]; then
    ok "snaponly edit: add-source -- the new dataset gets [snaponly:]/[prune:] with the INSTALLED templates, never the profile"
else
    bad "snaponly edit: add-source" "$out" "$(grep -n '^\[' "$ED/add.conf")"
fi
cp "$ED/add.conf" "$ED/add2.conf"; snaponly_strip_dataset "$ED/add2.conf" rr hdd/so/c
# The guard makes the diff mean something: without hdd/so/c in add.conf (no append)
# the "strip" has nothing to strip and the diff would pass on an empty operation.
if grep -q 'hdd/so/c' "$ED/add.conf" && ! grep -q 'hdd/so/c' "$ED/add2.conf" \
   && diff <(tr -s '\n' < "$ED/add2.conf") <(tr -s '\n' < "$RR/edited.conf") >/dev/null; then
    ok "snaponly edit: remove-source -- only that dataset's two sections go; the rest is the config as it was (blank lines aside)"
else
    bad "snaponly edit: remove-source strip" "$(diff <(tr -s '\n' < "$ED/add2.conf") <(tr -s '\n' < "$RR/edited.conf") | head -8)"
fi
cp "$RR/edited.conf" "$ED/move.conf"
out=$(ed_prep "$ED/move.conf" 10.0.0.77 "hdd/so/a hdd/so/b" 0 no-such-profile)
ed_tpl_before=$(awk '/^\[template:/,/^$/' "$RR/edited.conf"); ed_tpl_after=$(awk '/^\[template:/,/^$/' "$ED/move.conf")
if printf '%s' "$out" | grep -q "moves from 'zfsbackup-pve10@10.0.0.9' to 'zfsbackup-pve10@10.0.0.77'" \
   && grep -q '^\[snaponly:zfsbackup-pve10@10.0.0.77:hdd/so/a\]' "$ED/move.conf" && grep -q '^\[prune:zfsbackup-pve10@10.0.0.77:hdd/so/b\]' "$ED/move.conf" \
   && ! grep -q '10\.0\.0\.9' "$ED/move.conf" && [ "$ed_tpl_before" = "$ed_tpl_after" ] && grep -q 'retain *= -H240' "$ED/move.conf"; then
    ok "snaponly edit: set-endpoint -- section names follow the record's host, the templates (-H240 kept) do not move"
else
    bad "snaponly edit: re-aim" "$out" "$(grep -n '^\[\|ssh_flags' "$ED/move.conf" | head -12)"
fi
cp "$RR/edited.conf" "$ED/rr.conf"
out=$( ( hostname() { echo PVE10; }; apply_client_profile_choice() { echo "PROFILE-APPLIED $2"; }; log() { :; }
         LOAD_ACCOUNT=zfsbackup-pve10 LOAD_HOST=10.0.0.9 LOAD_PORT=22 LOAD_KEYFILE=/k LOAD_ALIAS_KH=/kh LOAD_ALIAS=pve9b
         PEER_SAVED_DATASETS="hdd/so/a hdd/so/b" PEER_SAVED_RECURSIVE_ROOTS="hdd/so/b" RECURSION="" PROFILE=d7h24 SOURCE_PROFILE=""
         snaponly_prepare_workfile "$ED/rr.conf" rr 1; echo "REUSED=$SNAPONLY_REUSED" ) 2>&1 )
if printf '%s' "$out" | grep -q 'PROFILE-APPLIED d7h24' && printf '%s' "$out" | grep -q 'REUSED=0' \
   && ! grep -q -- '-H240' "$ED/rr.conf" && ! grep -q '__rr__weekly' "$ED/rr.conf" && grep -q '__rr__daily' "$ED/rr.conf"; then
    ok "snaponly edit: edit-relation --profile= re-renders from the chosen profile (d7h24: two tiers, the hand edit replaced on request)"
else
    bad "snaponly edit: rerender" "$out" "$(grep -n '^\[template' "$ED/rr.conf")"
fi
# show-config is what the GUI relation window reads. It listed the [prune:] and
# never the [snaponly:] that takes the snapshots (pve9 solab, 2026-10-18).
mkdir -p "$ED/clients"
printf 'CLIENT_NAME=rr\nSTATE=active\nRUX_MODE=snaponly\nCRON_CONFIG=%s\n' "$RR/edited.conf" > "$ED/clients/rr.conf"
out=$( ( CLIENTS_DIR="$ED/clients"; SERVER_CONF="$ED/no-such-server-conf"; cmd_show_config rr --json ) 2>&1 )
if printf '%s' "$out" | grep -q '"kind":"snaponly","name":"zfsbackup-pve10@10.0.0.9:hdd/so/a"' \
   && printf '%s' "$out" | grep -q '"kind":"prune","name":"zfsbackup-pve10@10.0.0.9:hdd/so/a"' \
   && printf '%s' "$out" | grep -q '"name":"snaponly__rr__'; then
    ok "snaponly show-config: the relation's [snaponly:] sections and their templates are shown beside [prune:]"
else
    bad "snaponly show-config" "$out"
fi
# REV-20261104-187: a snaponly relationship's tiers ARE its config. show-tiers reads its
# [template:snaponly(_src)__rr__*] sections -- the record names a profile that does not
# exist, so a profile read cannot pass -- and set-tiers rewrites ONE field in place: the
# hand edits of F1.1 above (-H240, the daily schedule, the hourly threshold) survive a
# change of another tier. On main show-tiers died on relblock_require and set-tiers on
# snaponly_refuse (the control: either refusal fails these checks).
printf 'CLIENT_NAME=rr\nSTATE=active\nRUX_MODE=snaponly\nPROFILE=relacja-rr\nCRON_CONFIG=%s\n' "$RR/edited.conf" > "$ED/clients/rr.conf"
out=$( ( CLIENTS_DIR="$ED/clients"; SERVER_CONF="$ED/no-such-server-conf"; PROFILE_USER_ROOT="$ED/no-profiles"; cmd_show_tiers rr --json ) 2>&1 )
st=$(printf '%s' "$out" | python -c "
import json,sys
d=json.load(sys.stdin); t={x['name']:x for x in d['target']}
print(d['mode'], len(d['source']), sorted(t), t['hourly']['mechanism'], t['hourly']['keep'], t['daily']['retain'], t['daily']['send_schedule'], t['hourly']['monitor_warn'])" 2>&1)
if [ "$st" = "snaponly 0 ['daily', 'hourly', 'monthly', 'weekly'] flat 240 -d7 43 4 * * * 100m" ]; then
    ok "REV-187 show-tiers on snaponly: tiers, counts, schedules and thresholds come from the config (hand edits included), no profile read"
else
    bad "REV-187 show-tiers on snaponly" "got: $st" "$(printf '%s' "$out" | head -3)"
fi
cp "$RR/edited.conf" "$ED/st.conf"
out=$( ( snaponly_tiers_apply_ops "$ED/st.conf" rr --tier=weekly --keep=6 --tier=daily --quiesce=agent; printf 'CHG=%s\n' "${TIERS_CHANGES[@]}" ) 2>&1 )
st_diff=$(diff "$RR/edited.conf" "$ED/st.conf" | grep -c '^[<>]')
if printf '%s' "$out" | grep -q 'CHG=weekly: retain=-w6' && printf '%s' "$out" | grep -q 'CHG=daily: quiesce=agent' \
   && [ "$(tiers_sec_field "$ED/st.conf" '[template:snaponly_src__rr__weekly]' retain)" = "-w6" ] \
   && [ "$(tiers_sec_field "$ED/st.conf" '[template:snaponly__rr__daily]' quiesce)" = "agent" ] \
   && [ "$(tiers_sec_field "$ED/st.conf" '[template:snaponly_src__rr__hourly]' retain)" = "-H240" ] \
   && [ "$(tiers_sec_field "$ED/st.conf" '[template:snaponly__rr__daily]' send_schedule)" = "43 4 * * *" ] \
   && [ "$(tiers_sec_field "$ED/st.conf" '[template:snaponly__rr__hourly]' monitor_warn)" = "100m" ] && [ "$st_diff" -eq 4 ]; then
    ok "REV-187 set-tiers on snaponly: one field per op rewritten in its section; the other tiers' hand edits are byte-for-byte as installed"
else
    bad "REV-187 set-tiers on snaponly" "$out" "diff lines: $st_diff" "$(diff "$RR/edited.conf" "$ED/st.conf")"
fi
st_ref=""
for op in "--tier=hourly --keep=0" "--add-tier=daily" "--add-tier=nosuch" "--drop-tier=nosuch" "--method=ladder" "--tier=nosuch --keep=3" "--keep=3"; do
    cp "$RR/edited.conf" "$ED/st2.conf"
    # shellcheck disable=SC2086
    o=$( ( snaponly_tiers_apply_ops "$ED/st2.conf" rr $op; echo PASSED ) 2>&1 )
    if printf '%s' "$o" | grep -q PASSED || ! printf '%s' "$o" | grep -q 'nothing was changed' || [ -e "$ED/st2.conf" ]; then st_ref="$st_ref [$op]"; fi
done
if [ -z "$st_ref" ]; then
    ok "REV-187 set-tiers on snaponly refuses keep=0, adding a tier it has or no tier word, dropping one it lacks, an unknown method, an unknown tier and an op without a tier -- the working copy removed"
else
    bad "REV-187 set-tiers on snaponly refusals" "not refused cleanly:$st_ref"
fi
# The VERB: cmd_set_tiers on the installed config, the real gen-cron.sh validating the working
# copy, the install step replaced by a copy. The cron rendered from the result carries the new
# weekly count and the hand-edited hourly -H240; a failing generator leaves the config as it was.
so_st_run() {   # <args...> -> output; installed config $ED/vt.conf
    ( CLIENTS_DIR="$ED/clients"; PROFILE_USER_ROOT="${SO_PR:-$ED/no-profiles}"
      cron_context_resolve() { CRON_CTX_FILE="$ED/vt.conf"; }
      assert_cron_config_matches_installed() { :; }
      gencron_as_target() { [ -n "${ST_GEN_FAILS:-}" ] && return 1; bash "$REPO/gen-cron.sh" "$@" >/dev/null 2>&1; }
      show_activation_proposal() { :; }
      atomic_replace_and_install() { cp "$2" "$1"; }
      cmd_set_tiers rr "$@" ) 2>&1
}
printf 'CLIENT_NAME=rr\nSTATE=active\nRUX_MODE=snaponly\nPROFILE=relacja-rr\nCRON_CONFIG=%s\n' "$ED/vt.conf" > "$ED/clients/rr.conf"
cp "$RR/edited.conf" "$ED/vt.conf"
vt_out=$(so_st_run --tier=weekly --keep=6 --yes); vt_rc=$?
bash "$REPO/gen-cron.sh" -c "$ED/vt.conf" > "$ED/vt.cron" 2>&1
cp "$RR/edited.conf" "$ED/vt.conf"
vt_out2=$(ST_GEN_FAILS=1 so_st_run --tier=weekly --keep=6 --yes); vt_rc2=$?
if [ "$vt_rc" -eq 0 ] && grep -q 'automated_weekly_" -w6$' "$ED/vt.cron" && grep -q 'automated_hourly_" -H240$' "$ED/vt.cron" \
   && [ "$vt_rc2" -ne 0 ] && cmp -s "$RR/edited.conf" "$ED/vt.conf"; then
    ok "REV-187 set-tiers verb on snaponly: the cron from the result has weekly -w6 and the hand-edited hourly -H240; a failing generator changes nothing"
else
    bad "REV-187 set-tiers verb on snaponly" "rc=$vt_rc $vt_out" "gen-fails rc=$vt_rc2 $vt_out2" "$(grep -E 'weekly|hourly' "$ED/vt.cron" | head -4)"
fi
# REV-20261104-187 round 1: the GUI table also changes the METHOD and the SET of tiers. They work
# from the config like the numbers (no template read): a STALE relacja-rr profile in
# PROFILE_USER_ROOT (other tiers, other counts) must not change the result -- compared byte for
# byte with the run that has no profile at all. Each case: gen-cron renders the result, the
# hand edits of the other fields stay. On round 0 every one of these was refused.
mkdir -p "$ED/stale-profiles"
printf '[template:keep_yearly]\n\tsend_schedule = 5 5 1 1 *\n\tprefix = automated_yearly_\n\tretain = -Y99\n' > "$ED/stale-profiles/relacja-rr.conf"
so_case() {   # <profile root> <ops...> -> the result in $ED/vt.conf, its cron in $ED/vt.cron; rc of the verb
    local pr="$1"; shift
    cp "${SO_BASE:-$RR/edited.conf}" "$ED/vt.conf"
    SO_PR="$pr" so_st_run "$@" --yes > "$ED/vt.out" 2>&1 || return 1
    bash "$REPO/gen-cron.sh" -c "$ED/vt.conf" > "$ED/vt.cron" 2>&1
}
f_src() { tiers_sec_field "$ED/vt.conf" "[template:snaponly_src__rr__$1]" "$2"; }
f_snp() { tiers_sec_field "$ED/vt.conf" "[template:snaponly__rr__$1]" "$2"; }
so_r=""
# method gfs: every source tier counts (upper case) and carries gfs = yes; numbers stay
if so_case "$ED/no-profiles" --method=gfs; then
    [ "$(f_src hourly retain)/$(f_src daily retain)/$(f_src weekly retain)/$(f_src daily gfs)" = "-H240/-D7/-W4/yes" ] \
      && [ "$(f_snp daily send_schedule)" = "43 4 * * *" ] && [ "$(f_snp hourly monitor_warn)" = "100m" ] || so_r="$so_r [gfs: $(f_src hourly retain)/$(f_src daily retain)/$(f_src weekly retain)/$(f_src daily gfs)]"
else so_r="$so_r [gfs refused: $(tail -2 "$ED/vt.out")]"; fi
# method age: lower case, no gfs
if so_case "$ED/no-profiles" --method=age; then
    [ "$(f_src hourly retain)/$(f_src daily retain)/$(f_src monthly gfs)" = "-h240/-d7/" ] || so_r="$so_r [age: $(f_src hourly retain)/$(f_src daily retain)]"
    grep -q 'automated_hourly_" -h240$' "$ED/vt.cron" || so_r="$so_r [age: cron]"
else so_r="$so_r [age refused: $(tail -2 "$ED/vt.out")]"; fi
# drop weekly: both sections and both use_template entries go, the cron has no weekly line, the rest stays
if so_case "$ED/no-profiles" --drop-tier=weekly; then
    ! grep -q 'snaponly_src__rr__weekly\|snaponly__rr__weekly' "$ED/vt.conf" && ! grep -q 'automated_weekly_' "$ED/vt.cron" \
      && grep -q 'automated_hourly_" -H240$' "$ED/vt.cron" && grep -q '^43 4 \* \* \* .*snapget.sh -s -m "automated_daily_"' "$ED/vt.cron" || so_r="$so_r [drop]"
else so_r="$so_r [drop refused: $(tail -2 "$ED/vt.out")]"; fi
cp "$ED/vt.conf" "$ED/vt.nostale"
if so_case "$ED/stale-profiles" --drop-tier=weekly; then cmp -s "$ED/vt.conf" "$ED/vt.nostale" || so_r="$so_r [drop: a stale template changed the result]"
else so_r="$so_r [drop+stale refused]"; fi
# add yearly: a family named like its siblings, the source section with a count, in use_template and in the cron
if so_case "$ED/no-profiles" --add-tier=yearly --tier=yearly --keep=3; then
    [ "$(f_snp yearly prefix)/$(f_src yearly retain)" = "automated_yearly_/-Y3" ] && grep -q 'snaponly__rr__yearly' "$ED/vt.conf" \
      && grep -q 'automated_yearly_" -Y3$' "$ED/vt.cron" && grep -q 'automated_hourly_" -H240$' "$ED/vt.cron" || so_r="$so_r [add: $(f_snp yearly prefix)/$(f_src yearly retain)]"
    [ "$( (CLIENTS_DIR="$ED/clients"; PROFILE_USER_ROOT="$ED/no-profiles"; cmd_show_tiers rr --json) 2>&1 | python -c 'import json,sys; print(" ".join(t["name"] for t in json.load(sys.stdin)["target"]))')" = "hourly daily weekly monthly yearly" ] || so_r="$so_r [add: show-tiers order]"
else so_r="$so_r [add refused: $(tail -2 "$ED/vt.out")]"; fi
cp "$ED/vt.conf" "$ED/vt.nostale"
if so_case "$ED/stale-profiles" --add-tier=yearly --tier=yearly --keep=3; then
    # monitor_since is the time of the run; everything else byte for byte
    diff <(grep -v monitor_since "$ED/vt.conf") <(grep -v monitor_since "$ED/vt.nostale") >/dev/null || so_r="$so_r [add: a stale template changed the result]"
else so_r="$so_r [add+stale refused]"; fi
if [ -z "$so_r" ]; then
    ok "REV-187 r1 set-tiers on snaponly: --method gfs/age, --drop-tier, --add-tier work from the config, render through gen-cron, keep the hand edits; a stale relacja-rr template changes nothing"
else
    bad "REV-187 r1 set-tiers method/add/drop on snaponly" "$so_r"
fi
# REV-20261104-187 round 2: tier membership is PER DATASET. hdd/so/b leaves daily out of both
# its use_template lists (an installed, deliberate choice); adding yearly and dropping weekly
# must edit each list in place -- b stays without daily, a keeps it -- and the cron follows.
# Round 1 rewrote every list from the relation's tiers, giving daily back to b.
so_narrow() {   # <in> <out> <tier...>: hdd/so/b leaves these tiers out of both its lists
    local i="$1" o="$2"; shift 2
    awk -v drop=" $* " '
        /^\[/ { inb = (index($0, "[snaponly:") == 1 || index($0, "[prune:") == 1) && $0 ~ /hdd\/so\/b\]$/ }
        inb && /^[ \t]*use_template[ \t]*=/ {
            n = split(substr($0, index($0, "=") + 1), a, ","); o = ""
            for (k = 1; k <= n; k++) { g = a[k]; gsub(/[ \t]/, "", g); t = g; sub(/.*__/, "", t)
                if (index(drop, " " t " ") == 0) o = o (o == "" ? "" : ",") g }
            sub(/=.*/, "= " o) }
        { print }' "$i" > "$o"
}
f_ut() { tiers_sec_field "$ED/vt.conf" "$(grep -E "^\[$1:.*$2\]\$" "$ED/vt.conf" | head -1)" use_template; }
so_narrow "$RR/edited.conf" "$ED/narrow.conf" daily
so_m=""
grep -E '^\[(snaponly|prune):.*hdd/so/b\]$' "$ED/narrow.conf" | wc -l | grep -qx 2 || so_m="$so_m [fixture: no two hdd/so/b sections]"
[ "$(tiers_sec_field "$ED/narrow.conf" "$(grep -E '^\[snaponly:.*hdd/so/b\]$' "$ED/narrow.conf")" use_template)" = "snaponly__rr__hourly,snaponly__rr__weekly,snaponly__rr__monthly" ] \
    || so_m="$so_m [fixture: b's snaponly list is $(tiers_sec_field "$ED/narrow.conf" "$(grep -E '^\[snaponly:.*hdd/so/b\]$' "$ED/narrow.conf")" use_template)]"
so_b_daily() { grep 'automated_daily_' "$ED/vt.cron" | grep -c 'hdd/so/b'; }
so_a_daily() { grep 'automated_daily_' "$ED/vt.cron" | grep -c 'hdd/so/a'; }
if SO_BASE="$ED/narrow.conf" so_case "$ED/no-profiles" --add-tier=yearly --tier=yearly --keep=3; then
    [ "$(f_ut snaponly hdd/so/b)" = "snaponly__rr__hourly,snaponly__rr__weekly,snaponly__rr__monthly,snaponly__rr__yearly" ] || so_m="$so_m [add: b snaponly=$(f_ut snaponly hdd/so/b)]"
    [ "$(f_ut prune hdd/so/b)" = "snaponly_src__rr__hourly,snaponly_src__rr__weekly,snaponly_src__rr__monthly,snaponly_src__rr__yearly" ] || so_m="$so_m [add: b prune=$(f_ut prune hdd/so/b)]"
    [ "$(f_ut snaponly hdd/so/a)" = "snaponly__rr__hourly,snaponly__rr__daily,snaponly__rr__weekly,snaponly__rr__monthly,snaponly__rr__yearly" ] || so_m="$so_m [add: a snaponly=$(f_ut snaponly hdd/so/a)]"
    [ "$(so_b_daily)/$(so_a_daily)" = "0/$(grep 'automated_daily_' "$ED/vt.cron" | grep -c .)" ] && [ "$(so_a_daily)" -ge 1 ] || so_m="$so_m [add: daily cron b/a = $(so_b_daily)/$(so_a_daily)]"
    grep 'automated_yearly_' "$ED/vt.cron" | grep -q 'hdd/so/b' || so_m="$so_m [add: no yearly cron for b]"
    grep -q 'automated_hourly_" -H240$' "$ED/vt.cron" && grep -q '^43 4 \* \* \* .*snapget.sh -s -m "automated_daily_"' "$ED/vt.cron" || so_m="$so_m [add: hand edits]"
else so_m="$so_m [add refused: $(tail -2 "$ED/vt.out")]"; fi
cp "$ED/vt.conf" "$ED/vt.nostale"
if SO_BASE="$ED/narrow.conf" so_case "$ED/stale-profiles" --add-tier=yearly --tier=yearly --keep=3; then
    diff <(grep -v monitor_since "$ED/vt.conf") <(grep -v monitor_since "$ED/vt.nostale") >/dev/null || so_m="$so_m [add: a stale template changed the result]"
else so_m="$so_m [add+stale refused]"; fi
if SO_BASE="$ED/narrow.conf" so_case "$ED/no-profiles" --drop-tier=weekly; then
    [ "$(f_ut snaponly hdd/so/b)" = "snaponly__rr__hourly,snaponly__rr__monthly" ] || so_m="$so_m [drop: b snaponly=$(f_ut snaponly hdd/so/b)]"
    [ "$(f_ut prune hdd/so/b)" = "snaponly_src__rr__hourly,snaponly_src__rr__monthly" ] || so_m="$so_m [drop: b prune=$(f_ut prune hdd/so/b)]"
    [ "$(f_ut snaponly hdd/so/a)" = "snaponly__rr__hourly,snaponly__rr__daily,snaponly__rr__monthly" ] || so_m="$so_m [drop: a snaponly=$(f_ut snaponly hdd/so/a)]"
    [ "$(so_b_daily)" = 0 ] && [ "$(so_a_daily)" -ge 1 ] && ! grep -q 'automated_weekly_' "$ED/vt.cron" || so_m="$so_m [drop: cron daily b/a $(so_b_daily)/$(so_a_daily), weekly $(grep -c 'automated_weekly_' "$ED/vt.cron")]"
else so_m="$so_m [drop refused: $(tail -2 "$ED/vt.out")]"; fi
cp "$ED/vt.conf" "$ED/vt.nostale"
if SO_BASE="$ED/narrow.conf" so_case "$ED/stale-profiles" --drop-tier=weekly; then
    cmp -s "$ED/vt.conf" "$ED/vt.nostale" || so_m="$so_m [drop: a stale template changed the result]"
else so_m="$so_m [drop+stale refused]"; fi
# A dataset whose ONLY tier is dropped is refused; the installed config stays byte for byte.
so_narrow "$RR/edited.conf" "$ED/only.conf" daily weekly monthly
if SO_BASE="$ED/only.conf" so_case "$ED/no-profiles" --drop-tier=hourly; then
    so_m="$so_m [only-tier drop was accepted]"
else
    grep -q "takes only the 'hourly' tier" "$ED/vt.out" && cmp -s "$ED/vt.conf" "$ED/only.conf" || so_m="$so_m [only-tier: $(tail -1 "$ED/vt.out")]"
fi
if [ -z "$so_m" ]; then
    ok "REV-187 r2 set-tiers on snaponly: --add-tier/--drop-tier edit each dataset's use_template in place -- hdd/so/b keeps daily out (config and cron), hdd/so/a keeps it, hand edits stay, a stale template changes nothing, dropping a dataset's only tier is refused"
else
    bad "REV-187 r2 per-dataset tier membership" "$so_m"
fi
# REV-20261104-187 round 3: "Krótka retencja źródła" in the relation GUI. The chain the GUI
# runs: the installed config -> show-tiers --json -> the GUI's own fp_ops (tui/fastprune-lib.sh)
# -> set-tiers -> gen-cron. Every tier that takes snapshots keeps N hours and cleans every hour at
# its own minute; a tier whose interval is at least N loses its monitor thresholds; the hand edits
# (-H240 is replaced by the choice, daily 43 4 and the hourly 100m threshold stay). A STALE hidden
# relacja-rr-fastprune and no such profile give the same bytes; a failing generator changes
# nothing; the display reads N back from the result (fp_cfg). Before round 3 the GUI wrote that
# profile with save-profile and applied it with edit-relation --profile.
so_show() {   # -> show-tiers --json of rr on $ED/vt.conf
    ( CLIENTS_DIR="$ED/clients"; PROFILE_USER_ROOT="${SO_PR:-$ED/no-profiles}"
      cron_context_resolve() { CRON_CTX_FILE="$ED/vt.conf"; }
      assert_cron_config_matches_installed() { :; }
      cmd_show_tiers rr --json ) 2>/dev/null
}
fp_lib() { PY="$PY_OR_PYTHON" bash -c '. "$1/tui/fastprune-lib.sh" && "$2" "$3" ${4:+"$4"}' _ "$REPO" "$@"; }
fp_r=""
cp "$RR/edited.conf" "$ED/vt.conf"
so_show > "$ED/fp.json" && [ -s "$ED/fp.json" ] || fp_r="$fp_r [show-tiers failed]"
declare -A fp_min=()
for t in hourly daily weekly monthly; do fp_min[$t]="$(f_src "$t" prune_schedule | cut -d' ' -f1)"; done
mapfile -t fp_a < <(fp_lib fp_ops "$ED/fp.json" 24)
[ "${#fp_a[@]}" -gt 0 ] || fp_r="$fp_r [fp_ops gave no ops]"
printf '[template:keep_hourly]\n\tsend_schedule = 1 * * * *\n\tprefix = automated_hourly_\n\tretain = -h96\n' > "$ED/stale-profiles/relacja-rr-fastprune.conf"
if so_case "$ED/no-profiles" "${fp_a[@]}"; then
    for t in hourly daily weekly monthly; do
        [ "$(f_src "$t" retain)" = "-h24" ] || fp_r="$fp_r [$t retain=$(f_src "$t" retain)]"
        [ "$(f_src "$t" prune_schedule)" = "${fp_min[$t]} * * * *" ] || fp_r="$fp_r [$t prune=$(f_src "$t" prune_schedule)]"
    done
    [ "$(f_snp hourly monitor_warn)" = "100m" ] || fp_r="$fp_r [hourly warn=$(f_snp hourly monitor_warn)]"
    for t in daily weekly monthly; do
        [ -z "$(f_snp "$t" monitor_warn)$(f_snp "$t" monitor_crit)" ] || fp_r="$fp_r [$t still watched: $(f_snp "$t" monitor_warn)/$(f_snp "$t" monitor_crit)]"
    done
    [ "$(f_snp daily send_schedule)" = "43 4 * * *" ] || fp_r="$fp_r [daily send=$(f_snp daily send_schedule)]"
    grep -q 'automated_hourly_" -h24$' "$ED/vt.cron" && grep -q 'automated_monthly_" -h24$' "$ED/vt.cron" \
        && grep -q '^43 4 \* \* \* .*snapget.sh -s -m "automated_daily_"' "$ED/vt.cron" || fp_r="$fp_r [cron: $(grep -E 'automated_(hourly|monthly)_" -' "$ED/vt.cron" | head -2)]"
    [ "$(so_show > "$ED/fp2.json" && fp_lib fp_cfg "$ED/fp2.json")" = 24 ] || fp_r="$fp_r [fp_cfg reads back '$(fp_lib fp_cfg "$ED/fp2.json")']"
else fp_r="$fp_r [set-tiers refused: $(tail -2 "$ED/vt.out")]"; fi
cp "$ED/vt.conf" "$ED/vt.nostale"
if so_case "$ED/stale-profiles" "${fp_a[@]}"; then
    diff <(grep -v monitor_since "$ED/vt.conf") <(grep -v monitor_since "$ED/vt.nostale") >/dev/null || fp_r="$fp_r [a stale relacja-rr-fastprune changed the result]"
else fp_r="$fp_r [stale: refused]"; fi
cp "$RR/edited.conf" "$ED/vt.conf"
ST_GEN_FAILS=1 so_st_run "${fp_a[@]}" --yes > "$ED/vt.out" 2>&1 && fp_r="$fp_r [a failing generator was accepted]"
cmp -s "$RR/edited.conf" "$ED/vt.conf" || fp_r="$fp_r [a failing generator changed the config]"
if so_st_run --tier=daily --monitor-warn=soon --yes > "$ED/vt.out" 2>&1; then fp_r="$fp_r [--monitor-warn=soon accepted]"; fi
if [ -z "$fp_r" ]; then
    ok "REV-187 r3 short source retention: config -> show-tiers -> the GUI's fp_ops -> set-tiers -- every tier -h24 hourly at its own minute, daily+ lose thresholds, hand edits stay, cron follows, N reads back; a stale or missing fastprune profile changes nothing; a failing generator changes nothing"
else
    bad "REV-187 r3 short source retention from the config" "$fp_r"
fi
# EXPORT / IMPORT (owner campaign 2026-10-18: export refused "not supported yet").
# The replay is add-client --snaponly with the host and the source datasets, then
# activate -- never --mode=snaponly (add-client refuses it beside --snaponly), never
# a seed (nothing is copied).
printf 'CLIENT_NAME=rr\nSTATE=active\nRUX_MODE=snaponly\nPEER_HOST=10.0.0.9\nREQUESTED_DATASETS=hdd/so/a,hdd/so/b\nPROFILE=d7h24\nLOCAL_USER=zfsbackup\nCLIENT_TARGET=\nCRON_CONFIG=%s\n' "$RR/edited.conf" > "$ED/clients/rr.conf"
out=$( ( CLIENTS_DIR="$ED/clients"; SERVER_CONF="$ED/no-such-server-conf"; cmd_export_relation rr --json ) 2>&1 ); rc=$?
printf '%s' "$out" > "$ED/rr.json"
if [ "$rc" -eq 0 ] && grep -qF '"replay":{"verb":"add-client","name":"rr","argv":["--host=10.0.0.9","--snaponly","--datasets=hdd/so/a,hdd/so/b","--profile=d7h24","--local-user=zfsbackup"],"then":["activate"]}' "$ED/rr.json"; then
    ok "snaponly export: replay = add-client --snaponly --host --datasets (+ profile, account), then activate; no --mode, no seed"
else
    bad "snaponly export" "rc=$rc" "$(grep -o '"replay":{[^}]*}' "$ED/rr.json")" "$(printf '%s' "$out" | tail -3)"
fi
out=$( ( export CLIENTS_DIR="$ED/imclients" SERVER_CONF="$ED/no-such-server-conf"; mkdir -p "$CLIENTS_DIR"
         cmd_add_client() { printf 'add-client'; printf '|%s' "$@"; printf '\n'; } ; cmd_seed() { echo "seed|$*"; } ; cmd_activate() { echo "activate|$*"; }
         cmd_import_relation "$ED/rr.json" --yes ) 2>&1 ); rc=$?
if [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -qx 'add-client|rr|--host=10.0.0.9|--snaponly|--datasets=hdd/so/a,hdd/so/b|--profile=d7h24|--local-user=zfsbackup' \
   && printf '%s\n' "$out" | grep -qx 'activate|rr --yes' && ! printf '%s\n' "$out" | grep -q '^seed|'; then
    ok "snaponly import: the file's add-client --snaponly argv verbatim, then activate; no seed"
else
    bad "snaponly import" "rc=$rc" "$out"
fi
# status "sources" of a snaponly relationship = its [snaponly:] sections (a narrowed root and its
# enumerated children), not the requested roots -- the GUI change window rebuilds [-] from it
# (owner 2026-10-25: an excluded child showed as still selected).
SST="$WORK/sst"; rm -rf "$SST"; mkdir -p "$SST"
cat > "$SST/c.conf" <<'CONF'
[snaponly:acc@10.0.0.9:hdd/ct]
	# managed-by: zfs-backup.sh client=r
	recursive    = no
[prune:acc@10.0.0.9:hdd/ct]
	# managed-by: zfs-backup.sh client=r
	recursive    = no
[snaponly:acc@10.0.0.9:hdd/ct/a]
	# managed-by: zfs-backup.sh client=r
	recursive    = no
[snaponly:acc@10.0.0.9:hdd/other]
	# managed-by: zfs-backup.sh client=other
[dataset:hdd/b]
	# managed-by: zfs-backup.sh client=bk
	src          = u@h:hdd/b
CONF
sst_fn=$(sed -n '/^relation_sources() {/,/^}/p; /^status_sources_from_config() {/,/^}/p' "$ZFSBACKUP")
got=$(bash -c "$sst_fn
CRON_CONFIG='$SST/c.conf' status_sources_from_config r; echo; CRON_CONFIG='$SST/c.conf' status_sources_from_config bk" 2>&1 | tr '\n' ';')
if [ "$got" = "acc@10.0.0.9:hdd/ct acc@10.0.0.9:hdd/ct/a;u@h:hdd/b" ]; then
    ok "snaponly: status sources are the relation's [snaponly:] sections (root + enumerated child), not another's; a backup still reads src"
else
    bad "snaponly: status sources" "$got"
fi

fi   # --- koniec sekcji snaponly ---


# --- restore --plan: connection loaded control-only (2026-11-18) ---------------
# F9 Restore opened in 2.5 s for a pull relation (pve10 -> pve9b): the restore
# dispatch loads the relation twice (probe + real) and each load read the source's
# signed scope over three ssh calls -- six ssh, 1.9 s, for a plan that needs only
# the key/host/account. --plan now loads with PAIR_CONTROL_ONLY=1; a real restore
# still resolves the scope (control: same function, without --plan).
RDC="$WORK/restore-dispatch"; mkdir -p "$RDC/clients"
printf 'RUX_MODE=pull\n' > "$RDC/clients/rel1.conf"
for _m in plan real; do
    : > "$RDC/log.$_m"
    _a="rel1 --ask"; [ "$_m" = plan ] && _a="rel1 --plan --json"
    out=$( bash -c "
        source '$ZFSBACKUP'
        CLIENTS_DIR='$RDC/clients'
        load_client_and_connection() { echo \"load:\${PAIR_CONTROL_ONLY:-0}\" >> '$RDC/log.$_m'; LOAD_ACCOUNT=acc; LOAD_HOST=h1; }
        load_ssh_opts() { LOAD_SSH_OPTS=(-o BatchMode=yes); }
        restore_dispatch_connection $_a
        echo \"peer=\$RESTORE_DEST_PEER opts=\$RESTORE_SSH_OPTS\"
    " 2>&1 )
    printf '%s\n' "$out" > "$RDC/out.$_m"
done
if [ "$(tr '\n' ' ' < "$RDC/log.plan")" = "load:1 load:1 " ] && [ "$(tr '\n' ' ' < "$RDC/log.real")" = "load:0 load:0 " ] \
   && grep -q 'peer=acc@h1 opts=-o BatchMode=yes' "$RDC/out.plan" && grep -q 'peer=acc@h1 opts=-o BatchMode=yes' "$RDC/out.real"; then
    ok "restore dispatch: --plan loads the connection control-only (no signed-scope ssh), a real restore resolves the scope; both hand on the same connection"
else
    bad "restore dispatch: --plan control-only load" "plan: $(cat "$RDC/log.plan" | tr '\n' ' ') / $(cat "$RDC/out.plan")" "real: $(cat "$RDC/log.real" | tr '\n' ' ') / $(cat "$RDC/out.real")"
fi

echo "--------------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
