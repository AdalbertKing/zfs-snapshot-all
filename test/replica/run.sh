#!/bin/bash
# The replicas: zfs-replica.sh, its record, its locks (design A10).
#
# No root, no ZFS: the three programs a replica calls are replaced by ones that write down how
# they were called and answer as told. The whole line, which the capacity and growth guards read,
# and the run itself are given
# the same situation; the calls and the result must be the same.
#
# Usage: ./test/replica/run.sh [ONLY]     (ONLY = same, run, gen, edit, race, anchor)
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
# All of it: one process per section, side by side; each has its own directory.
if [ -z "$ONLY" ]; then
    SECT="same run gen edit race anchor"
    for s in $SECT; do bash "$0" "$s" > "$W/sect.$s" 2>&1 & done; wait
    for s in $SECT; do cat "$W/sect.$s"; grep -q ' passed, ' "$W/sect.$s" || echo "FAIL $s: ended early"; done > "$W/all"
    grep -v ' passed, ' "$W/all"; f=$(grep -c '^FAIL' "$W/all")
    echo "$(grep -c '^PASS' "$W/all") passed, $f failed"
    [ "$f" -eq 0 ]; exit
fi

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
C="$W/jobs.h.conf"; export SCHEDULE_CONF_GLOB="$W/jobs.*.conf"
conf() {   # <extra lines of the section>, sources in $SRC
    { printf '[defaults]\n\thost_label = h\n\n[replica:usb1]\n\tsource    = %s\n\tdst       = usb/rep\n\tschedule  = 30 2 * * *\n' "${SRC:-tank/a}"
      printf '%b' "$1"; } > "$C"
}
gen() { REPO_DIR="$B" bash "$REPO/gen-cron.sh" -c "$C" "$@"; }
old_run() {   # the whole line (--replica-full), as a shell runs it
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
      conf "${sh#*|}$med"
      for an in "${answers[@]}"; do
        printf '%s\n' "${an#*|}" > "$B/answers"; old_run
        printf '%s\n' "${an#*|}" > "$B/answers"; new_run
        n=$((n+1))
        [ -n "$OT" ] && [ "$OT" = "$NT" ] && [ "$ORC" = "$NRC" ] && continue
        diffs="$diffs
== ${sh%%|*}, ${med:-fixed}, $SRC, ${an%%|*}: line rc $ORC, run rc $NRC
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
if [ -z "$diffs" ]; then ok "same: a run makes the calls of the line the guards read, in its order, with its result, in all of them"
else bad "same: the line and the run differ" "$diffs"; fi
# The comparison must be able to fail: three sources, the first copy fails.
SRC=tank/a,tank/b,pool/c; conf "$BASE$REM\tvacuum = daily_:7\n"; unset SRC
printf 'snapget.sh|9|sed -i /snapget/d $d/answers\n' > "$B/answers"; new_run
eq "same: ...every source is tried after a failed one, the failed one is not pruned, detach is told" \
   "9 3 4 1" "$NRC $(grep -c '^snapget' <<< "$NT") $(grep -c '^delsnaps' <<< "$NT") $(grep -c -- '--engine-rc.9$' <<< "$NT")"
fi

if want run; then
grep -qxF zfs-replica.sh "$REPO/release/MANIFEST" && ok "run: the module is in the published package" || bad "run: zfs-replica.sh is not in release/MANIFEST"
# ---- 2. what only the run has -------------------------------------------
P='\tpassive = yes\n\trecursive = yes\n\tmedia = removable\n'
: > "$B/answers"
calls() { cut -f1,2 "$B/trace" | awk -F'\t' '{ printf "%s ", ($1 == "zfs-media-gate.sh" ? $2 : $1) }'; }
# The config changes between the first and the second reading (the attach is between them).
for ch in "s/^\\tsource .*/\\tsource = tank\/other/" "s/usb\/rep/usb\/rep2/" "s/^\\tpassive.*/&\\n\\tvacuum = daily_:2/" \
          "s/^\\tmedia .*/&\\n\\tmedia_guids = 7/" "s/^\\tpassive.*/&\\n\\tmonitor_warn = 1d\\n\\tmonitor_crit = 9d/"; do
    conf "$P"; printf 'attach|0|sed -i %q %q\n' "$ch" "$C" > "$B/answers"; new_run
    eq "run: changed while starting ($ch) -> nothing copied, disk put away, rc 75" "75 attach detach " "$NRC $(calls)"
done
conf "$P"; printf 'attach|0|rm %q\n' "$C" > "$B/answers"; new_run
eq "run: config gone while starting -> nothing copied, disk put away, rc 2" "2 attach detach " "$NRC $(calls)"
: > "$B/answers"
conf '\tprefix = replica_\n\trecursive = yes\n'; new_run
eq "run: a replica with its own snapshots is refused, nothing is called" "2 " "$NRC $(calls)"
has "run: ...and says why" "belongs to a replica that takes its own snapshots" "$(cat "$W/new.out")"
conf "$P\tnonsense = 1\n"; new_run
eq "run: a config that cannot be read is an error, not a quiet skip" "2 " "$NRC $(calls)"
rm -f "$C"; new_run; eq "run: no config" "2 " "$NRC $(calls)"
# The lock: a run or an edit in progress.
conf "$P"
( exec 7<"$W/state/usb1.module.lock"; flock 7; new_run; echo "$NRC $(calls)" > "$W/r" ); eq "run: a second run is skipped, the disk untouched" "75 " "$(cat "$W/r")"
new_run; eq "run: ...and runs when the first has ended" "0 attach snapget.sh detach " "$NRC $(calls)"
# A signal between two sources: no further source, the disk is put away.
SRC=tank/a,tank/b; conf "$P"; unset SRC
printf 'snapget.sh|0|kill -TERM $PPID\n' > "$B/answers"; new_run
eq "run: stopped during the first of two sources -> the second is not started, the disk is put away" "143 attach snapget.sh detach " "$NRC $(calls)"
has "run: ...as a failed run" "--engine-rc	143" "$NT"
# The whole job is stopped (TERM to its processes, as `timeout` or a logout does it).
printf 'snapget.sh|0|kill -TERM $PPID $(ps -o ppid= -p $PPID)\n' > "$B/answers"; new_run
eq "run: the whole job stopped -> the disk is still put away" "143 attach snapget.sh detach " "$NRC $(calls)"
: > "$B/answers"
fi

if want gen; then
# ---- 3. the generator ------------------------------------------------------------
P='\tpassive = yes\n\trecursive = yes\n\tmedia = removable\n\ton_insert = yes\n\trotate_every = 7d\n\tnotify = kopia\n'
strip() { grep -v '^# Source:\|^# Generated' ; }
conf "$P"; g0=$(gen 2>&1 | strip)
eq "gen: both copy lines (schedule and on insert) carry the short command" 2 "$(grep -c "zfs-job.sh \"h replica copy (kopia)\".* -- $B/zfs-backup.sh run-replicas --name=usb1 --inner$" <<< "$g0")"
conf "$P\tmodule = new\n"; eq "gen: a line module = new from an older version changes nothing" "$g0" "$(gen 2>&1 | strip)"
refuse() {   # <what> <section> <text>
    local o rc; conf "$2"; o=$(gen 2>&1); rc=$?
    if [ "$rc" -ne 0 ]; then has "gen: refused: $1" "$3" "$o"; else bad "gen: $1 was accepted" "$o"; fi
}
R='\tpassive = yes\n\trecursive = yes\n'
refuse "own snapshots (prefix)"  "\tprefix = replica_\n\trecursive = yes\n" "'prefix' belongs to a replica that takes its own snapshots"
refuse "keep"                    "$R\tkeep = 3\n" "'keep' belongs to a replica that takes its own snapshots"
refuse "no passive"              "\trecursive = yes\n" "say passive = yes"
refuse "recursive = no"          "\tpassive = yes\n" "recursive is not 'yes'"
refuse "history = auto:N"        "$R\thistory = auto:3\n" "expected 'all'"
refuse "a flag it does not know" "$R\tflags = -b 10M\n" "flags carry '-b'"
refuse "-M given by hand"        "$R\tvacuum = daily_:7\n\tflags = -EM x\n" "flags carry 'x'"
refuse "a long option"           "$R\tflags = --source-keep=1\n" "flags carry '--source-keep"
refuse "the old module"          "$R\tmodule = old\n" "there is one module now"
refuse "one label for two"       "$R\tnotify = x\n[replica:B]\n\tsource = tank/z\n\tdst = usb2/rep\n\tschedule = 1 1 * * *\n$R\tnotify = x\n" "same job label"
conf "$P"; o=$(gen --replica-record=nope 2>&1); eq "gen: the record of a replica that is not there is an error" "1" "$?"
o=$(gen --replica-record=usb1 --install 2>&1); eq "gen: --replica-record never with --install" "1" "$?"
fi

if want edit || want race || want anchor; then
# ---- 4. zfs-backup.sh: edits, runs by hand ----------------------------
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
# What waits 60 s for a lock waits 1 s here.
printf '#!/bin/bash\na=("$@"); for i in "${!a[@]}"; do [ "${a[$i]}" = 60 ] && a[$i]=1; done\nexec %s "${a[@]}"\n' "$(command -v flock)" > "$W/path/flock"; chmod 755 "$W/path/flock"
# Only this section's own programs: other sections and other suites run beside it on the host.
printf '#!/bin/bash\n%s -a "$@" | grep -F "%s/"\nexit "${PIPESTATUS[1]}"\n' "$(command -v pgrep)" "$W" > "$W/path/pgrep"
chmod 755 "$W/path/crontab" "$W/path/zfs" "$W/path/zpool" ; chmod 755 "$W/path/pgrep"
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
        [ -z "${ZBHOOK:-}" ] || eval "$ZBHOOK"
        f="$1"; shift; "$f" "$@"' _ "$REPO" "$@" 2>&1
}
tab() { cat "$W/tabs/$(id -un)" 2>/dev/null | grep -v '^# Generated'; }
R='\tpassive = yes\n\trecursive = yes\n'
P='\tpassive = yes\n\trecursive = yes\n\tmedia = removable\n\tmedia_guids = 11,22\n\tvacuum = daily_:7\n'
fi

if want edit; then
inst() { zb gencron_as_target -c "$C" --install --replicas-locked; }
add() { zb cmd_add_replica usb1 --source=tank/a --dst=usb/rep --schedule='30 2 * * *' "$@" --install --yes; }
printf '[defaults]\n\thost_label = h\n' > "$C"
o=$(add); rc=$?; eq "edit: a replica without a type is a mirror" "0 yes yes 1" "$rc $(awk '$1=="passive"||$1=="recursive"{printf "%s ", $3}' "$C")$(tab | grep -c 'run-replicas --name=usb1 --inner')"
[ "$rc" = 0 ] || bad "edit: output" "$o"
cp "$C" "$W/before"; tab > "$W/tab0"
for v in --prefix=replica_ --keep=3 --recursive=no; do
    o=$(add "$v"); rc=$?; [ "$rc" -ne 0 ] && [[ "$o" == *"${v%%=*} is gone"* ]] && cmp -s "$C" "$W/before" && ok "edit: refused, nothing changed: $v" || bad "edit: $v" "rc=$rc" "$o"
done
# A section from an older version: an edit does not turn it into another type in silence.
conf '\tprefix = replica_\n\tkeep = 3\n\tmedia = removable\n\tnotify = kopia\n'; cp "$C" "$W/before"
o=$(zb cmd_add_replica usb1 --schedule='1 1 * * *' --install --yes); rc=$?
eq "edit: a replica with its own snapshots is refused" "1 same" "$rc $(cmp -s "$C" "$W/before" && echo same)"; has "edit: ...and says how" "Add --passive" "$o"
o=$(zb cmd_add_replica usb1 --passive --install --yes); rc=$?
eq "edit: ...with --passive it is a mirror, the rest is kept" "0 0 yes kopia " "$rc $(grep -c 'prefix\|keep' "$C") $(awk '$1=="notify"{printf "%s ", $3} $1=="recursive"{printf "%s ", $3}' "$C")"
[ "$rc" = 0 ] || bad "edit: output" "$o"
conf '\tpassive = yes\n'; o=$(zb cmd_add_replica usb1 --schedule='1 1 * * *' --install --yes); rc=$?
has "edit: a replica of one dataset does not grow to its children in silence" "recursive: 'no' -> 'yes'" "$rc $o"
# While a run holds the lock: no edit, no restart.
conf "$P"; inst >/dev/null; cp "$C" "$W/before"; : > "$W/state/usb1.module.lock"
for v in "cmd_add_replica usb1 --replace --source=tank/c --dst=usb/rep --removable --install --yes" "cmd_replica_restart usb1 --yes" "cmd_remove_replica usb1 --install --yes"; do
    o=$( exec 7<"$W/state/usb1.module.lock"; flock 7; exec 8<&7; set -f; zb $v 7<&- 8<&- ); rc=$?
    if [ "$rc" -ne 0 ] && cmp -s "$C" "$W/before" && [[ "$o" == *"is running now"* ]]; then ok "edit: refused during a run: ${v%% *}"
    else bad "edit: during a run: $v" "rc=$rc" "$o"; fi
done
# The locks of a run that has just ended are kept for a moment by a helper of the engine.
( exec 7<"$W/state/usb1.module.lock"; flock 7; sleep 1 ) & sleep 0.3
o=$(add --removable --notify=x); eq "edit: a lock let go within a moment is waited for" 0 "$?"; wait
# The crontab's own line, by hand (F7) and by udev: the job envelope, then the run.
ln -sf "$REPO/zfs-job.sh" "$B/zfs-job.sh"; : > "$B/answers"; : > "$B/trace"
rr() { : > "$B/trace"; o=$(REPO_DIR="$B" REPLICA_INSERT_WAIT=0 CRON_LOG="$W/cron.log" NOTIFY_SCRIPT=/bin/true WARN_SCRIPT=/bin/true zb cmd_run_replicas "$@"); rc=$?; t=$(awk -F'\t' '/^snapget/{ printf "%s ", $(NF-1) }' "$B/trace"); }
conf "$P"; rr --name=usb1 --inner; eq "edit: run-replicas --inner runs the replica" "0 tank/a " "$rc $t"
printf 'attach|2|\n' > "$B/answers"; rr --name=usb1 --inner; eq "edit: ...and hands back its result" "2 " "$rc $t"; : > "$B/answers"
# The label is the section's notify, not the name; the second replica must not run.
conf "$R\ton_insert = yes\n\tnotify = kopia\n\n[replica:kopia]\n\tsource = tank/z\n\tdst = usb2/rep\n\tschedule = 1 1 * * *\n$R\tnotify = druga\n"
for v in --name=usb1 --on-insert; do
    rr "$v"; eq "edit: run-replicas $v runs that replica, once" "0 tank/a " "$rc $t"; [ -n "$t" ] || bad "edit: output of $v" "$o" "$(tail -5 "$W/cron.log")"
done
rr --name=kopia; eq "edit: ...a name that is another one's label runs the one of that name" "0 tank/z " "$rc $t"
rr; eq "edit: ...without a name each runs once" "0 tank/a tank/z " "$rc $t"
grep -q 'ZFS-JOB BEGIN' "$W/cron.log" && ok "edit: ...inside the job envelope" || bad "edit: no job envelope" "$(cat "$W/cron.log")"
# A checkout runs its own programs, whatever repo_dir the config carries.
mkdir "$W/own"; cp "$REPO"/*.sh "$W/own/"; cp "$B"/{snapget,delsnaps,zfs-media-gate}.sh "$W/own/"; : > "$W/own/answers"
conf "$P"; sed -i 's|^\[defaults\]$|&\n\trepo_dir = /root/other|' "$C"
MEDIA_STATE_DIR="$W/state" bash "$W/own/zfs-replica.sh" run usb1 --config="$C" >/dev/null 2>&1; rc=$?
eq "edit: another checkout's path in the config does not send the run to its programs" "0 5" "$rc $(grep -c . "$W/own/trace")"
# A line of an older version is copying: it knows no lock and has no gate record.
conf "$R"; mkdir "$W/slow"; printf '#!/bin/bash\nsleep 60 & wait\n' > "$W/slow/snapget.sh"
bash "$W/slow/snapget.sh" -e -M -R tank/a usb/rep & sp=$!
cp "$C" "$W/before"; o=$(add --fixed --notify=y); rc=$?
has "edit: refused while a line of an older version copies" "a copy onto usb/rep is running now" "$o"
eq "edit: ...nothing changed" "1 same" "$rc $(cmp -s "$C" "$W/before" && echo same)"
pkill -P "$sp"; wait "$sp" 2>/dev/null
o=$(add --fixed --notify=y); eq "edit: ...and allowed when it has ended" 0 "$?"
fi

if want race; then
# ---- 5. a run and a change of the replica never overlap ----------------------------------------
# The job wrapper is the shipped one; the engines are the stubs.
cp "$REPO/zfs-job.sh" "$B/zfs-job.sh"; : > "$B/answers"
printf '#!/bin/bash\nexec bash "%s" run usb1 --config="%s"\n' "$REPO/zfs-replica.sh" "$C" > "$B/zfs-backup.sh"; chmod 755 "$B"/zfs-*.sh
export B W CRON_LOG="$W/cron.log" NOTIFY_SCRIPT=/bin/true WARN_SCRIPT=/bin/true
line() { gen "$@" 2>/dev/null | grep -F 'replica copy (' | grep -vF '#on-insert' | head -1 | sed -E 's/^([^ ]+ ){5}//'; }
job() { : > "$B/trace"; MEDIA_STATE_DIR="$W/state" REPO_DIR="$B" PATH="$W/path:$PATH" ZFS_JOB_PROPAGATE_RC=1 timeout 60 bash -c "$1" >/dev/null 2>&1; }
copies() { grep -c '^snapget' "$B/trace"; }
inst() { zb gencron_as_target -c "$C" --install --replicas-locked; }
E="cmd_add_replica usb1 --replace --source=tank/a --source=tank/b --dst=usb/rep --notify=kopia --install --yes"
k="$W/state/job.$(printf kopia | cksum | cut -d' ' -f1).lock"
for m in '' '\tmedia = removable\n\tmedia_guids = 11,22\n'; do
    kind=fixed; v="$E --fixed"; [ -z "$m" ] || { kind=removable; v="$E --removable --media-guid=11"; }
    conf "$R\tnotify = kopia\n$m"; rm -f "$W"/state/*; inst >/dev/null; LINE=$(line); export LINE; OLD=$(line --replica-full)
    job "$LINE"; eq "race: $kind: the line runs" "0 1" "$? $(copies)"
    job "$OLD"; eq "race: $kind: a line of an older version is refused, loudly" "1 0" "$? $(copies)"
    has "race: $kind: ...and the log says why" "is from an older version" "$(tail -4 "$W/cron.log")"
    job "${LINE/zfs-backup.sh run-replicas/snapget.sh run-replicas}"; eq "race: $kind: another program with that word is refused too" "1 0" "$? $(copies)"
    # The line starts beside an edit, before and after the crontab changes.
    : > "$W/race"
    o=$(ZBHOOK='eval "real_$(declare -f atomic_replace_and_install)"
        late() { : > "$B/trace"; ZFS_JOB_PROPAGATE_RC=1 timeout 20 bash -c "$LINE" >/dev/null 2>&1; echo "$? $(grep -c ^snapget "$B/trace")" >> "$W/race"; }
        atomic_replace_and_install() { late; real_atomic_replace_and_install "$@"; local r=$?; late; return $r; }' zb $v); rc=$?
    eq "race: $kind: a line that starts during an edit is skipped, copies nothing" "0 75 0 75 0 " "$rc $(tr '\n' ' ' < "$W/race")"
    [ "$rc" -eq 0 ] || bad "race: output" "$o"
    job "$LINE"; eq "race: $kind: ...after it, the same line copies what the config says now" "0 2" "$? $(copies)"
    # A copy runs: nothing removes or edits the replica.
    printf 'snapget.sh|0|: > $d/in; while [ -e $d/in ]; do sleep 0.2; done\n' > "$B/answers"; rm -f "$B/in"
    job "$LINE" & jp=$!
    for _ in $(seq 100); do [ -e "$B/in" ] && break; sleep 0.2; done
    printf 'snapget.sh|0|\n' > "$B/answers"; cp "$C" "$W/before"; tab > "$W/tab1"
    for a in "cmd_remove_replica usb1 --install --yes" "$v --schedule=auto"; do
        o=$(ZBHOOK='pgrep() { return 1; }' zb $a); rc=$?
        [ "$rc" -ne 0 ] && [[ "$o" == *"is running now"* ]] && cmp -s "$C" "$W/before" && cmp -s <(tab) "$W/tab1" \
            && ok "race: $kind: refused during a copy by the lock alone, nothing changed: ${a%% *}" || bad "race: $kind: during a copy: $a" "rc=$rc" "$o"
    done
    rm -f "$B/in"; wait "$jp"; eq "race: $kind: ...the copy ends well" 0 "$?"
done
for a in "cmd_run_replicas --name=usb1 --inner" "cmd_replica_restart usb1 --yes"; do
    : > "$B/trace"; o=$( exec 7<"$k"; flock 7; REPO_DIR="$B" zb $a 7<&- ); rc=$?
    [ "$rc" -ne 0 ] && [ "$(copies)" = 0 ] && ok "race: not during a change: $a" || bad "race: $a" "rc=$rc" "$o"
done
# No state directory yet: a job makes it, so that a change sees the job.
MEDIA_STATE_DIR="$W/none/media" bash "$REPO/zfs-job.sh" "h replica copy (kopia)" --log="$W/cron.log" -- /bin/true run-replicas
eq "race: a job makes the missing state directory and its lock" "0 1" "$? $(ls "$W"/none/media/job.*.lock | wc -l)"
# The lock file cannot be opened: no run, no change.
rm -f "$k"; ln -s "$W/nowhere/x" "$k"; job "$LINE"; eq "race: the lock cannot be opened: the line does not run" "2 0" "$? $(copies)"
cp "$C" "$W/before"; o=$(zb cmd_remove_replica usb1 --install --yes); eq "race: ...nor is a change made" "1 same" "$? $(cmp -s "$C" "$W/before" && echo same)"; rm -f "$k"
# The bookmark prune and the change of a config exclude each other.
: > "$W/state/config.lock"
o=$( exec 7<"$W/state/config.lock"; flock -s 7; zb $E --fixed 7<&- ); rc=$?
eq "race: a prune of bookmarks is running: no change" "1 same" "$rc $(cmp -s "$C" "$W/before" && echo same)"; has "race: ...and it says so" "a prune of bookmarks" "$o"
# A change that fails and is rolled back.
o=$(ZBHOOK='gencron_as_target_run() { case "$*" in *--replicas-locked*) return 1 ;; esac; bash "$GENCRON" "$@"; }' zb $E --fixed); rc=$?
job "$LINE"; eq "race: an edit rolled back: the config is as before, its line runs" "1 same 0" "$rc $(cmp -s "$C" "$W/before" && echo same) $?"
# The editor does not get round the locks.
ed() { printf '#!/bin/bash\nsed -i %q "$1"\n' "$1" > "$W/ed"; chmod 755 "$W/ed"; cp "$C" "$W/before"; o=$(EDITOR="$W/ed" VISUAL="" zb cmd_edit_config --yes 2>&1); rc=$?; rm -f "$W"/.zfsbackup-edit.*; }
ed 's/^\[replica:usb1\]$/[replica:usb9]/'
eq "race: edit-config does not change a replica" "1 same said" "$rc $(cmp -s "$C" "$W/before" && echo same) $([[ "$o" == *"is changed with its window"* ]] && echo said)"
# Only zfs-backup.sh installs such a config, and only from where the others look for it.
o=$(PATH="$W/path:$PATH" gen --install 2>&1); rc=$?; has "race: gen-cron --install by hand is refused" "installed by zfs-backup.sh only" "$rc $o"
mkdir -p "$W/jobs.x"; C0="$C"; C="$W/jobs.x/replica.conf"; conf "$R"
o=$(PATH="$W/path:$PATH" gen --install --replicas-locked 2>&1); rc=$?
has "race: ...nor from a directory of a matching name" "1 gen-cron.sh: error: a replica needs its config among" "$rc $o"
C="$C0"; rm -rf "$W/jobs.x"
# A removal with no copy running.
o=$(zb cmd_remove_replica usb1 --install --yes); eq "race: a removal with no copy running" "0 0" "$? $(grep -c '^\[replica:usb1\]' "$C")"
unset CRON_LOG NOTIFY_SCRIPT WARN_SCRIPT LINE
fi

if want anchor; then
# ---- 6. the bookmark a disk comes back by is not pruned, whatever its age ----------------------
# The shipped delsnaps.sh -B on a stub zfs in which every bookmark is from 1970.
mkdir "$W/z"; cat > "$W/z/zfs" <<'E2'
#!/bin/bash
d="${0%/*}"; t="${!#}"
case "$1 $*" in
    get*) echo 1000 ;;
    destroy*) echo "$t" >> "$d/gone" ;;
    list*bookmark*) grep "^$t#" "$d/marks"; exit 0 ;;
    list*) printf 'tank\ntank/a\ntank/a/kid\ntank/z\n' | grep -E "^$t(/|\$)" ;;
esac
E2
chmod 755 "$W/z/zfs"
tag() { printf '%s\0' "$1" | md5sum | cut -c1-8; }
Ta=$(tag usb/rep/tank/a); Tk=$(tag usb/rep/tank/a/kid); Tz=$(tag usb/rep/tank/z)
printf '%s\n' "tank/a#med-11-$Ta" "tank/a#med-22-$Ta" "tank/a#med-33-$Ta" "tank/a#tgt-$Ta" "tank/a#tgt-0badf00d" "tank/a/kid#med-22-$Tk" "tank/z#med-11-$Tz" > "$W/z/marks"
# The prune as the config has it: added after the install, rendered by the generator, run.
prune() {   # <scope> <pattern> <recursive yes|no> -> $G = what it destroyed
    local l; : > "$W/z/gone"
    cp "$C" "$W/keep.conf"; printf '\n[prune-bookmarks:%s]\n\tschedule = 5 5 * * *\n\tage = -d30\n\tpattern = %s\n\trecursive = %s\n' "$1" "$2" "$3" >> "$C"
    l=$(REPO_DIR="$REPO" bash "$REPO/gen-cron.sh" -c "$C" 2>/dev/null | grep -F 'delsnaps.sh -B'); cp "$W/keep.conf" "$C"
    l="${l#*\"}"; l="${l#*\"}"; l="${l#* -- }"
    [ -n "$l" ] || { G="no line"; return; }
    PATH="$W/z:$W/path:$PATH" LOCKDIR="$W" MEDIA_STATE_DIR="$W/state" bash -c "$l" > "$W/prune.out" 2>&1; PRC=$?
    G=$(sort "$W/z/gone" | sed "s/$Ta/A/; s/$Tk/K/; s/$Tz/Z/" | tr '\n' ' ')
}
o=$(zb cmd_add_replica usb1 --replace --source=tank/a --dst=usb/rep --schedule='30 2 * * *' --removable --media-guid=11 --media-guid=22 --install --yes); rc=$?; eq "anchor: installed" 0 "$rc"
[ "$rc" -eq 0 ] || bad "anchor: output" "$o"
eq "anchor: the install names each disk without a bookmark" 2 "$(grep -c "has no bookmark for disk" <<< "$o")"
prune tank med- yes;  eq "anchor: a recursive prune above the source: the listed disks' stay, others go" "0 tank/a#med-33-A tank/z#med-11-Z " "$PRC $G"
prune tank/a med- no; eq "anchor: a prune of the source itself" "0 tank/a#med-33-A " "$PRC $G"
prune tank/a/kid m no; eq "anchor: a prune of a child, a shorter pattern" "0 " "$PRC $G"
prune tank/a tgt- no; eq "anchor: the bookmark from before disks had their own stays, another job's goes" "0 tank/a#tgt-0badf00d " "$PRC $G"
prune tank/z med- no; eq "anchor: elsewhere nothing is different" "0 tank/z#med-11-Z " "$PRC $G"
# The base under its two other names: a re-anchoring cut short, and a restart (copied beside, renamed).
Tr=$(tag usb/rep/restart-tmp/tank/a); cp "$W/z/marks" "$W/marks.keep"
printf '%s\n' "tank/a#med-22-$Ta-new" "tank/a#tgt-$Ta-new" "tank/a#med-33-$Ta-new" "tank/a#med-22-$Tr" "tank/a#med-33-$Tr" > "$W/z/marks"
prune tank/a med- no; eq "anchor: ...also the one a cut run left as -new and the one of a restart" "0 tank/a#med-33-$Tr tank/a#med-33-A-new " "$PRC $G"
prune tank/a tgt- no; eq "anchor: ...the same for tgt-" "0 " "$PRC $G"
cp "$W/marks.keep" "$W/z/marks"
# Bookmarks are pruned on their own host only; ':' in a dataset's own name is not a host.
printf '#!/bin/bash\n: > "%s/ssh.called"\n' "$W" > "$W/z/ssh"; chmod 755 "$W/z/ssh"
dsb() { : > "$W/z/gone"; o=$(PATH="$W/z:$W/path:$PATH" LOCKDIR="$W" MEDIA_STATE_DIR="$W/state" bash "$REPO/delsnaps.sh" -B "$@" 2>&1); PRC=$?; G=$(sort "$W/z/gone" | tr '\n' ' '); }
dsb "tank/z,root@h2:tank/a" med- -d30
eq "anchor: a bookmark prune on another host: refused, nothing pruned here either, no ssh" "1 0" "$PRC ${G}$([ -e "$W/ssh.called" ] && echo ssh || echo 0)"
printf '%s\n' "tank/a:x#med-33-$Ta" >> "$W/z/marks"; dsb "tank/a:x" med- -d30; eq "anchor: a ':' after a '/' is a local dataset" "0 tank/a:x#med-33-$Ta " "$PRC $G"
cp "$W/marks.keep" "$W/z/marks"
cp "$C" "$W/c.keep"; printf '\n[prune-bookmarks:root@h2:tank/a]\n\tschedule = 5 5 * * *\n\tage = -d30\n' >> "$C"
has "anchor: ...the generator refuses such a section" "is on another host" "$(gen 2>&1)"; cp "$W/c.keep" "$C"
# Not known = nothing destroyed.
: > "$W/state/config.lock"
( exec 7<"$W/state/config.lock"; flock 7; dsb tank/z med- -d30 7<&-; printf '%s' "$PRC $G" > "$W/r" ); eq "anchor: during a change of a config: nothing is destroyed" "1 " "$(cat "$W/r")"
rm -f "$W/state/config.lock"; ln -s "$W/nowhere/x" "$W/state/config.lock"
dsb tank/z med- -d30; eq "anchor: the lock cannot be opened: nothing" "1 " "$PRC $G"
rm -f "$W/state/config.lock"; ln -s "$W/nowhere/x" "$W/jobs.x.conf"
dsb tank/z med- -d30; eq "anchor: a config cannot be read: nothing" "1 " "$PRC $G"; rm -f "$W/jobs.x.conf"
cp "$C" "$W/c.keep"; printf '\n[replica:bad]\n\tcolour = red\n' >> "$C"
dsb tank/z med- -d30; eq "anchor: a config cannot be rendered: nothing" "1 " "$PRC $G"; cp "$W/c.keep" "$C"
# The directory of the configs is away: known to be empty only where no replica was ever installed.
export SCHEDULE_CONF_GLOB="$W/etc/jobs.*.conf"
dsb tank/a med- -d30; eq "anchor: the configs' directory is missing where a replica was installed: nothing" "1 " "$PRC $G"
mkdir "$W/etc"; dsb tank/z med- -d30; eq "anchor: ...there and empty (the last config was removed): the prune works" "0 tank/z#med-11-$Tz " "$PRC $G"
rmdir "$W/etc"; mv "$W/state/replica-module" "$W/used"; dsb tank/z med- -d30; eq "anchor: ...missing on a host that never had one: the prune works" "0 tank/z#med-11-$Tz " "$PRC $G"
mv "$W/used" "$W/state/replica-module"; export SCHEDULE_CONF_GLOB="$W/jobs.*.conf"
o=$(zb cmd_add_replica usb1 --replace --source=tank/a --dst=usb/rep --schedule='30 2 * * *' --passive --removable --media-guid=11 --vacuum='daily_:7' --install --yes); rc=$?
prune tank/a med- no; eq "anchor: a disk withdrawn from the replica is no longer kept" "0 0 tank/a#med-22-A tank/a#med-33-A " "$rc $PRC $G"
[ "$rc" -eq 0 ] || bad "anchor: withdrawal output" "$o"
conf "$P"; sed -i '/media_guids/d' "$C"; : > "$B/answers"; new_run
prune tank/a med- no; eq "anchor: a run writes it too (no list of disks: every disk's stays)" "0 0 " "$NRC $PRC $G"
printf '[defaults]\n\thost_label = h\n' > "$C"; dsb tank/a med-11 -d30; eq "anchor: no replica in any config: its bookmarks go by age" "0 tank/a#med-11-$Ta " "$PRC $G"
fi

echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
