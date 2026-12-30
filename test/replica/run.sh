#!/bin/bash
# The new replica module (zfs-replica.sh, design A10) against the old one.
#
# No root, no ZFS: the three programs a replica calls are replaced by ones that write down how
# they were called and answer as told. The old module's line and the new module's run are given
# the same situation; the calls and the result must be the same.
#
# Usage: ./test/replica/run.sh [ONLY]     (ONLY = same, run, gen, switch)
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export QUIESCE_PVE_DIR=/nonexistent-pve
export ZFS_CRON_SPOOL_DIRS=/nonexistent-spool SCHEDULE_CONF_GLOB=/nonexistent-conf
unset REPO_DIR CRON_LOG NOTIFY_SCRIPT WARN_SCRIPT DIGEST_SCRIPT 2>/dev/null || :
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/locks"; export CRON_LOCK_DIR="$W/locks" CRON_INVENTORY_DIR="$W/locks" ZFS_CRON_INVENTORY_ROOT_UID="$(id -u)"
# As deploy.sh and root's own publication leave it: a CI runner's install cannot make these.
chmod 1755 "$W/locks"; for f in cron-inventory.lock jobs.root.names; do : > "$W/locks/$f"; done
printf 'root\n' > "$W/locks/inventory.accounts"; chmod 0644 "$W"/locks/*
ONLY="${1:-}"
PASS=0; FAIL=0
ok()  { echo "PASS $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; shift; printf '%s\n' "$@" | sed 's/^/     /' | head -40; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want: $2" "got:  $3"; fi; }
has() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "no '$2' in:" "$3" ;; esac; }
want() { [ -z "$ONLY" ] || [ "$ONLY" = "$1" ]; }

# ---- the three programs ------------------------------------------------------
# Each call is one line in $B/trace. $B/answers: "<text the call contains>|<rc>|<shell>", first
# match wins; nothing matching = rc 0.
B="$W/bin"; mkdir -p "$B" "$W/state"
cat > "$B/snapget.sh" <<'E2'
#!/bin/bash
d="${0%/*}"
{ printf '%s' "${0##*/}"; printf '\t%s' "$@"; printf '\n'; } >> "$d/trace"
line=" ${0##*/} $* "
while IFS='|' read -r t rc cmd; do
    [ -n "$t" ] || continue
    case "$line" in *"$t"*) [ -z "$cmd" ] || eval "$cmd"; exit "$rc" ;; esac
done < "$d/answers"
exit 0
E2
cp "$B/snapget.sh" "$B/delsnaps.sh"; cp "$B/snapget.sh" "$B/zfs-media-gate.sh"; chmod 755 "$B"/*.sh
C="$W/jobs.conf"
conf() {   # <extra lines of the section>, sources in $SRC
    { printf '[defaults]\n\thost_label = h\n\n[replica:usb1]\n\tsource    = %s\n\tdst       = usb/rep\n\tschedule  = 30 2 * * *\n' "${SRC:-tank/a}"
      printf '%b' "$1"; } > "$C"
}
NEW='\tmodule = new\n'
gen() { REPO_DIR="$B" bash "$REPO/gen-cron.sh" -c "$C" "$@"; }
old_run() {   # the line the old module has, as cron's shell runs it
    local l; : > "$B/trace"
    l=$(gen --replica-full 2>/dev/null | grep -F 'replica copy (usb1)"' | grep -F zfs-job.sh | head -1)
    l="${l#*\"}"; l="${l#*\"}"; l="${l#* -- }"
    /bin/sh -c "$l" > "$W/old.out" 2>&1; ORC=$?
    OT=$(cat "$B/trace")
}
new_run() {
    : > "$B/trace"
    # Only stderr is kept: it is all zfs-job.sh puts in the log and the alert.
    REPO_DIR="$B" MEDIA_STATE_DIR="$W/state" bash "$REPO/zfs-replica.sh" run usb1 --config="$C" 2> "$W/new.out" >/dev/null; NRC=$?
    NT=$(cat "$B/trace")
}

if want same; then
# ---- 1. the same calls and the same result ------------------------------------
REM='\tmedia = removable\n'; BASE='\tpassive = yes\n\trecursive = yes\n'
shapes=(
    "mirror|$BASE"
    "mirror with history|$BASE\tfirst_copy = second-oldest\n"
    "mirror, newest only|$BASE\thistory = newest\n"
    "own history|$BASE\tvacuum = daily_:7 weekly_:4 monthly_:12\n"
    "own history, prev_ count, second-oldest|$BASE\tvacuum = daily_:7 prev_:3\n\tfirst_copy = second-oldest\n"
    "exclusions and raw|$BASE\tflags = -X ^tank/a/x\$ -X tmp[0-9]+ -E hourly_\n\traw = yes\n"
)
answers=(
    "all well|"
    "the disk is away|zfs-media-gate.sh attach|1|"
    "the wrong disk|zfs-media-gate.sh attach|2|"
    "another run holds the disk|zfs-media-gate.sh attach|75|"
    "the first copy fails|snapget.sh|9|sed -i '/snapget/d' \$d/answers"
    "the last prune fails|prev_|4|"
    "a prune fails|daily_|5|"
    "detach fails|zfs-media-gate.sh detach|2|"
)
# One process per shape (own directory each), side by side: 432 situations in a quarter of the time.
if [ -z "${SAME_SHAPE:-}" ]; then
    for i in "${!shapes[@]}"; do SAME_SHAPE=$i bash "$0" same > "$W/shape$i" 2>&1 & done; wait
    n=$(awk '/^compared /{ s += $2 } END { print s + 0 }' "$W"/shape*); diffs=$(grep -hv '^compared ' "$W"/shape*)
else
n=0; diffs=""
for sh in "${shapes[$SAME_SHAPE]}"; do
  for med in "$REM" "$REM\tmedia_guids = 11,22\n" ""; do
    for SRC in tank/a tank/a,tank/b,pool/c tank/a:x,tank/b; do
      conf "${sh#*|}$med$NEW"
      for an in "${answers[@]}"; do
        printf '%s\n' "${an#*|}" > "$B/answers"; old_run
        printf '%s\n' "${an#*|}" > "$B/answers"; new_run
        n=$((n+1))
        [ -n "$OT" ] && [ "$OT" = "$NT" ] && [ "$ORC" = "$NRC" ] && continue
        diffs="$diffs
== ${sh%%|*}, ${med:-fixed}, $SRC, ${an%%|*}: old rc $ORC, new rc $NRC
$(diff <(printf '%s\n' "$OT") <(printf '%s\n' "$NT")) $(tail -2 "$W/new.out")"
      done
    done
  done
done
printf 'compared %s\n' "$n"; [ -z "$diffs" ] || printf '%s\n' "$diffs"
exit 0
fi
unset SRC
eq "same: $n situations were compared" 432 "$n"
if [ -z "$diffs" ]; then ok "same: the new module makes the old one's calls, in its order, with its result, in all of them"
else bad "same: the modules differ" "$diffs"; fi
# The comparison must be able to fail: three sources, the first copy fails.
SRC=tank/a,tank/b,pool/c; conf "$BASE$REM\tvacuum = daily_:7\n$NEW"; unset SRC
printf 'snapget.sh|9|sed -i /snapget/d $d/answers\n' > "$B/answers"; new_run
eq "same: ...every source is tried after a failed one, the failed one is not pruned, detach is told" \
   "9 3 4 1" "$NRC $(grep -c '^snapget' <<< "$NT") $(grep -c '^delsnaps' <<< "$NT") $(grep -c -- '--engine-rc.9$' <<< "$NT")"
fi

if want run; then
grep -qxF zfs-replica.sh "$REPO/release/MANIFEST" && ok "run: the module is in the published package" || bad "run: zfs-replica.sh is not in release/MANIFEST"
# ---- 2. what only the new module has -------------------------------------------
P='\tpassive = yes\n\trecursive = yes\n\tmedia = removable\n'
: > "$B/answers"
calls() { cut -f1,2 "$B/trace" | awk -F'\t' '{ printf "%s ", ($1 == "zfs-media-gate.sh" ? $2 : $1) }'; }
# The config changes between the first and the second reading (the attach is between them).
for ch in "s/^\\tsource .*/\\tsource = tank\/other/" "s/usb\/rep/usb\/rep2/" "s/^\\tpassive.*/&\\n\\tvacuum = daily_:2/" \
          "s/^\\tmedia .*/&\\n\\tmedia_guids = 7/" "s/^\\tpassive.*/&\\n\\tmonitor_warn = 1d\\n\\tmonitor_crit = 9d/"; do
    conf "$P$NEW"; printf 'attach|0|sed -i %q %q\n' "$ch" "$C" > "$B/answers"; new_run
    eq "run: changed while starting ($ch) -> nothing copied, disk put away, rc 75" "75 attach detach " "$NRC $(calls)"
done
conf "$P$NEW"; printf 'attach|0|rm %q\n' "$C" > "$B/answers"; new_run
eq "run: config gone while starting -> nothing copied, disk put away, rc 2" "2 attach detach " "$NRC $(calls)"
conf "$P$NEW"; printf 'attach|0|sed -i "/module/d" %q\n' "$C" > "$B/answers"; new_run
eq "run: put back on the old module while starting -> nothing copied" "2 attach detach " "$NRC $(calls)"
: > "$B/answers"
conf "$P"; new_run
eq "run: a replica of the old module is refused, nothing is called" "2 " "$NRC $(calls)"
has "run: ...and says why" "is on the old module" "$(cat "$W/new.out")"
conf "$P$NEW\tnonsense = 1\n"; new_run
eq "run: a config that cannot be read is an error, not a quiet skip" "2 " "$NRC $(calls)"
rm -f "$C"; new_run; eq "run: no config" "2 " "$NRC $(calls)"
# The lock: a run or an edit in progress.
conf "$P$NEW"
( exec 7<"$W/state/usb1.module.lock"; flock 7; new_run; echo "$NRC $(calls)" > "$W/r" ); eq "run: a second run is skipped, the disk untouched" "75 " "$(cat "$W/r")"
new_run; eq "run: ...and runs when the first has ended" "0 attach snapget.sh detach " "$NRC $(calls)"
# A signal between two sources: no further source, the disk is put away.
SRC=tank/a,tank/b; conf "$P$NEW"; unset SRC
printf 'snapget.sh|0|kill -TERM $PPID\n' > "$B/answers"; new_run
eq "run: stopped during the first of two sources -> the second is not started, the disk is put away" "143 attach snapget.sh detach " "$NRC $(calls)"
has "run: ...as a failed run" "--engine-rc	143" "$NT"
# The whole job is stopped (TERM to its processes, as `timeout` or a logout does it).
printf 'snapget.sh|0|kill -TERM $PPID $(ps -o ppid= -p $PPID)\n' > "$B/answers"; new_run
eq "run: the whole job stopped -> the disk is still put away" "143 attach snapget.sh detach " "$NRC $(calls)"
: > "$B/answers"; conf "$P$NEW\n[prune-bookmarks:tank/a]\n\tschedule = 5 5 * * *\n\tage = -d30\n\tpattern = med-\n"; new_run
has "run: a job added later that can delete a disk's bookmark is named in the log" "WARNING: [prune-bookmarks:tank/a]" "$(cat "$W/new.out")"
: > "$B/answers"
fi

if want gen; then
# ---- 3. the generator ------------------------------------------------------------
P='\tpassive = yes\n\trecursive = yes\n\tmedia = removable\n\ton_insert = yes\n\trotate_every = 7d\n\tnotify = kopia\n'
strip() { grep -v '^# Source:\|^# Generated' ; }
conf "$P"; g0=$(gen 2>&1 | strip); f0=$(gen --replica-full 2>&1 | strip)
conf "$P\tmodule = old\n"; eq "gen: module = old renders what no module line renders" "$g0" "$(gen 2>&1 | strip)"
conf "$P$NEW"; g1=$(gen 2>&1 | strip)
eq "gen: the full line, which the guards read, is the same on both modules" "$f0" "$(gen --replica-full 2>&1 | strip)"
eq "gen: on the new module only the command of the copy lines changes (schedule and on insert)" "2 2" \
   "$(diff <(printf '%s\n' "$g0") <(printf '%s\n' "$g1") | grep -c '^<') $(diff <(printf '%s\n' "$g0") <(printf '%s\n' "$g1") | grep -c "^>.*zfs-job.sh \"h replica copy (kopia)\".* -- $B/zfs-backup.sh run-replicas --name=usb1 --inner$")"
refuse() {   # <what> <section> <text>
    local o rc; conf "$2"; o=$(gen 2>&1); rc=$?
    if [ "$rc" -ne 0 ]; then has "gen: refused: $1" "$3" "$o"; else bad "gen: $1 was accepted" "$o"; fi
}
refuse "own snapshots (prefix)"  "\tprefix = replica_\n\trecursive = yes\n$NEW" "makes its own snapshots"
refuse "keep"                    "\tprefix = replica_\n\tkeep = 3\n\trecursive = yes\n$NEW" "makes its own snapshots"
refuse "recursive = no"          "\tpassive = yes\n$NEW" "recursive is not 'yes'"
refuse "history = auto:N"        "\tpassive = yes\n\trecursive = yes\n\thistory = auto:3\n$NEW" "auto:N"
refuse "a flag it does not know" "\tpassive = yes\n\trecursive = yes\n\tflags = -b 10M\n$NEW" "flags carry -b"
refuse "a long option"           "\tpassive = yes\n\trecursive = yes\n\tflags = --source-keep=1\n$NEW" "long option"
refuse "a value that is neither" "\tpassive = yes\n\trecursive = yes\n\tmodule = tape\n" "expected new or old"
conf "$P$NEW"; o=$(gen --replica-record=nope 2>&1); rc=$?
eq "gen: the record of a replica that is not there is an error" "1" "$rc"
conf "$P$NEW"; o=$(gen --replica-record=usb1 --install 2>&1); rc=$?
eq "gen: --replica-record never with --install" "1" "$rc"
fi

if want switch; then
# ---- 4. zfs-backup.sh: the switch, edits, runs by hand ----------------------------
mkdir -p "$W/path" "$W/tabs"
cat > "$W/path/crontab" <<E2
#!/bin/bash
u=\$(id -un); [ "\${1:-}" = -u ] && { u="\$2"; shift 2; }
f="$W/tabs/\$u"
case "\${1:-}" in -l) [ -f "\$f" ] || { echo "no crontab for \$u" >&2; exit 1; }; cat "\$f" ;; -) cat > "\$f" ;; *) cat "\$1" > "\$f" ;; esac
E2
# Every dataset exists, is not encrypted and has no children.
cat > "$W/path/zfs" <<'E2'
#!/bin/bash
[ "$1" = list ] || exit 0
d="${!#}"; case " $* " in *" name,"*|*encryption*|*keystatus*) printf '%s\t-\t-\n' "$d" ;; *" -t snapshot"*) ;; *) echo "$d" ;; esac
E2
# No pool here: the disk is in its safe, whatever the host has (a CI runner has no zpool at all).
cat > "$W/path/zpool" <<'E2'
#!/bin/bash
[ "$1" = list ] && [ "${!#}" != usb ] && exit 0
echo "cannot open 'usb': no such pool" >&2; exit 1
E2
chmod 755 "$W/path/crontab" "$W/path/zfs" "$W/path/zpool"
# The shipped script, sourced. The config and the account are the test's. gen-cron is called as
# this account; assert_block_runnable_by asks about programs of a real installation.
zb() {
    PATH="$W/path:$PATH" MEDIA_STATE_DIR="$W/state" ZBCONF="$C" bash -c '
        source "$1/zfs-backup.sh"; shift
        cron_target_user() { id -un; }
        cron_context_resolve() { CRON_CTX_FILE="$ZBCONF"; }
        gencron_as_target_run() { bash "$GENCRON" "$@"; }
        assert_block_runnable_by() { :; }
        warn_if_block_has_other_source() { :; }
        f="$1"; shift; "$f" "$@"' _ "$REPO" "$@" 2>&1
}
tab() { cat "$W/tabs/$(id -un)" 2>/dev/null | grep -v '^# Generated'; }
P='\tpassive = yes\n\trecursive = yes\n\tmedia = removable\n\tmedia_guids = 11,22\n\tvacuum = daily_:7\n'
conf "$P"; cp "$C" "$W/orig"
o=$(PATH="$W/path:$PATH" bash "$REPO/gen-cron.sh" -c "$C" --install 2>&1) || bad "switch: fixture install" "$o"
tab > "$W/tab0"
o=$(zb cmd_replica_module usb1); eq "switch: without new|old it says the current module" "usb1: old" "$o"
o=$(zb cmd_replica_module usb1 new); rc=$?
eq "switch: the plan changes nothing" "0 same same" "$rc $(cmp -s "$C" "$W/orig" && echo same) $(cmp -s <(tab) "$W/tab0" && echo same)"
has "switch: ...and shows what both modules do" "Both modules do the same" "$o"
has "switch: ...with the calls" "snapget.sh -e -R tank/a usb/rep" "$o"
o=$(zb cmd_replica_module usb1 new --install --yes); rc=$?
eq "switch: new, installed" "0 usb1: new" "$rc $(zb cmd_replica_module usb1)"
has "switch: ...the crontab has the short line" "run-replicas --name=usb1 --inner" "$(tab)"
[ "$rc" = 0 ] || bad "switch: output" "$o"
# An edit keeps the module, --replace (the GUI) too.
o=$(zb cmd_add_replica usb1 --replace --source=tank/a --source=tank/b --dst=usb/rep --schedule='30 2 * * *' --passive --removable --media-guid=11 --media-guid=22 --vacuum='daily_:7' --install --yes); rc=$?
eq "switch: add-replica --replace keeps the module" "0 usb1: new tank/a,tank/b" "$rc $(zb cmd_replica_module usb1) $(awk '$1=="source"{print $3}' "$C")"
[ "$rc" = 0 ] || bad "switch: add-replica output" "$o"
# While a run holds the lock: no edit, no restart, no switch. (A removal waits for nothing, as before.)
cp "$C" "$W/before"
for v in "cmd_replica_module usb1 old --install --yes" \
         "cmd_add_replica usb1 --replace --source=tank/c --dst=usb/rep --passive --removable --install --yes" "cmd_replica_restart usb1 --yes"; do
    o=$( exec 7<"$W/state/usb1.module.lock"; flock 7; exec 8<&7; set -f; zb $v 7<&- 8<&- ); rc=$?
    if [ "$rc" -ne 0 ] && cmp -s "$C" "$W/before" && [[ "$o" == *"is running now"* ]]; then ok "switch: refused during a run: ${v%% *}"
    else bad "switch: during a run: $v" "rc=$rc" "$o"; fi
done
# F7 / on insert / the crontab's own line all end in the new module, inside the job envelope.
ln -sf "$REPO/zfs-job.sh" "$B/zfs-job.sh"; : > "$B/answers"; : > "$B/trace"
o=$(REPO_DIR="$B" CRON_LOG="$W/cron.log" NOTIFY_SCRIPT=/bin/true WARN_SCRIPT=/bin/true zb cmd_run_replicas --name=usb1 --inner); rc=$?
eq "switch: run-replicas --inner runs the new module" "0 2" "$rc $(grep -c '^snapget' "$B/trace")"
[ -e "$W/state/usb1.module.lock" ] && : > "$B/trace"
printf 'attach|2|\n' > "$B/answers"
o=$(REPO_DIR="$B" zb cmd_run_replicas --name=usb1 --inner); eq "switch: ...and hands back its result" "2" "$?"
: > "$B/answers"
# By hand (F7) and by udev, the whole way: the job envelope, then the command of the crontab. The
# label is the section's notify, not the name; the second replica must not run.
conf "\tpassive = yes\n\trecursive = yes\n\ton_insert = yes\n\tnotify = kopia\n$NEW\n[replica:kopia]\n\tsource = tank/z\n\tdst = usb2/rep\n\tschedule = 1 1 * * *\n\tpassive = yes\n\tnotify = druga\n"
for v in --name=usb1 --on-insert; do
    : > "$B/trace"; o=$(REPO_DIR="$B" REPLICA_INSERT_WAIT=0 CRON_LOG="$W/cron.log" NOTIFY_SCRIPT=/bin/true WARN_SCRIPT=/bin/true zb cmd_run_replicas "$v"); rc=$?
    eq "switch: run-replicas $v runs that replica, once, on the new module" "0 snapget.sh -e -M -R tank/a usb/rep" "$rc $(tr '\t\n' '  ' < "$B/trace" | sed 's/ $//')"
    [ -s "$B/trace" ] || bad "switch: output of $v" "$o" "$(tail -5 "$W/cron.log")"
done
grep -q 'ZFS-JOB BEGIN' "$W/cron.log" && ok "switch: ...inside the job envelope" || bad "switch: no job envelope" "$(cat "$W/cron.log")"
conf "$P$NEW"; cat "$C" > "$W/new.conf"
# Two fixed replicas with one label: it is not known whose line it is.
two() { conf "\tpassive = yes\n\trecursive = yes\n\tnotify = $1\n$2\n[replica:B]\n\tsource = tank/z\n\tdst = usb2/rep\n\tschedule = 1 1 * * *\n\tpassive = yes\n\tnotify = $1\n"; }
rr() { : > "$B/trace"; o=$(REPO_DIR="$B" CRON_LOG="$W/cron.log" NOTIFY_SCRIPT=/bin/true WARN_SCRIPT=/bin/true zb cmd_run_replicas "$@"); rc=$?; t=$(awk -F'\t' '{ printf "%s ", $(NF-1) }' "$B/trace"); }
two kopia "$NEW"; o=$(gen 2>&1); rc=$?; has "switch: one label for two replicas, one on the new module -> refused" "same job label" "$rc $o"
two kopia ""; rr; eq "switch: ...on the old module each runs once" "0 tank/a tank/z " "$rc $t"
rr --name=usb1; [ "$rc" -ne 0 ] && [ -z "$t" ] && ok "switch: ...by name neither runs instead of the other, it is refused" || bad "switch: one label, --name" "rc=$rc [$t]"
rr --name=kopia; eq "switch: ...by the label both, as before" "0 tank/a tank/z " "$rc $t"
two B ""; sed -i '/^\[replica:B\]/,$s/notify = B/notify = x/' "$C"; rr --name=B
eq "switch: --name of a replica whose name is another one's label runs that replica only" "0 tank/z " "$rc $t"
# A checkout runs its own programs, whatever repo_dir the config carries.
mkdir "$W/own"; cp "$REPO"/*.sh "$W/own/"; cp "$B"/{snapget,delsnaps,zfs-media-gate}.sh "$W/own/"; : > "$W/own/answers"
conf "$P$NEW"; sed -i 's|^\[defaults\]$|&\n\trepo_dir = /root/other|' "$C"
MEDIA_STATE_DIR="$W/state" bash "$W/own/zfs-replica.sh" run usb1 --config="$C" >/dev/null 2>&1; rc=$?
eq "switch: another checkout's path in the config does not send the run to its programs" "0 5" "$rc $(grep -c . "$W/own/trace")"
# The old line of a fixed replica is copying: it knows no lock and has no gate record.
conf "\tpassive = yes\n\trecursive = yes\n"; mkdir "$W/slow"; printf '#!/bin/bash\nsleep 60 & wait\n' > "$W/slow/snapget.sh"
bash "$W/slow/snapget.sh" -e -M -R tank/a usb/rep & sp=$!
cp "$C" "$W/before"; o=$(zb cmd_replica_module usb1 new --install --yes); rc=$?
has "switch: refused while the old line of a fixed replica copies" "a copy onto usb/rep is running now" "$o"
eq "switch: ...nothing changed" "1 same" "$rc $(cmp -s "$C" "$W/before" && echo same)"
pkill -P "$sp"; wait "$sp" 2>/dev/null
o=$(zb cmd_replica_module usb1 new --install --yes); eq "switch: ...and allowed when it has ended" 0 "$?"
# Back: the config and the crontab as before the edit's own change.
o=$(zb cmd_replica_module usb1 old --install --yes); rc=$?
eq "switch: back on the old module" "0 usb1: old 0" "$rc $(zb cmd_replica_module usb1) $(tab | grep -c 'run-replicas')"
conf "$P"; o=$(zb cmd_replica_module usb1 new --install --yes; zb cmd_replica_module usb1 old --install --yes)
eq "switch: there and back leaves the config and the crontab byte for byte" "same same" "$(cmp -s "$C" "$W/orig" && echo same) $(cmp -s <(tab) "$W/tab0" && echo same)"
# A job that can delete the bookmark a disk comes back by.
bm() { conf "$P"; printf '\n[prune-bookmarks:%s]\n\tschedule = 5 5 * * *\n\tage = -d30\n%b' "$1" "${2:-}" >> "$C"; cp "$C" "$W/before"; o=$(zb cmd_replica_module usb1 new --install --yes); rc=$?; }
rm -f "$W"/state/usb1.disk.*
bm tank/a;                              has "switch: tgt- prune, no disk has its own bookmark yet -> refused" "can delete a bookmark (tgt-" "$rc $o"
eq "switch: ...nothing changed" "1 same" "$rc $(cmp -s "$C" "$W/before" && echo same)"
: > "$W/state/usb1.disk.11"; bm tank/a; has "switch: ...one of two disks still has none -> refused" "can delete a bookmark (tgt-" "$rc $o"
: > "$W/state/usb1.disk.22"; bm tank/a; eq "switch: ...every disk has its own -> allowed" 0 "$rc"
bm tank '\tpattern = med-\n\trecursive = yes\n'; has "switch: a med- prune over the source -> refused" "can delete a bookmark (med-" "$rc $o"
bm tank '\tpattern = med-\n';           eq "switch: ...not over it (no recursion) -> allowed" 0 "$rc"
bm tank/a/kid '\tpattern = m\n';        has "switch: ...on a child of the source -> refused" "can delete a bookmark (med-" "$rc $o"
conf "\tprefix = replica_\n\tmedia = removable\n"; cp "$C" "$W/before"
o=$(zb cmd_replica_module usb1 new --install --yes); rc=$?
eq "switch: an unsupported replica stays on the old module, untouched" "1 same" "$rc $(cmp -s "$C" "$W/before" && echo same)"
# The comparison refuses a module that would do something else (a copy of the checkout, broken).
mkdir "$W/co"; cp "$REPO"/*.sh "$W/co/"; sed -i 's/delsnaps.sh" -A /delsnaps.sh" /' "$W/co/zfs-replica.sh"
conf "$P"; cp "$C" "$W/before"; o=$(REPO="$W/co"; zb cmd_replica_module usb1 new --install --yes); rc=$?
has "switch: a module that would call something else is refused" "would not do the same" "$o"
eq "switch: ...nothing changed" "1 same" "$rc $(cmp -s "$C" "$W/before" && echo same)"
fi

echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
