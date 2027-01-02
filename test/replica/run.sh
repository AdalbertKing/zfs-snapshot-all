#!/bin/bash
# The new replica module (zfs-replica.sh, design A10) against the old one.
#
# No root, no ZFS: the three programs a replica calls are replaced by ones that write down how
# they were called and answer as told. The old module's line and the new module's run are given
# the same situation; the calls and the result must be the same.
#
# Usage: ./test/replica/run.sh [ONLY]     (ONLY = same, run, room, gen, switch, race, anchor)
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
    SECT="same run room gen switch race anchor"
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
: > "$B/answers"
fi

if want room; then
# ---- 2b. #S6: what is over the retention goes before the copy ------------------------
# A zfs that answers from files: $W/z.src, $W/z.dst (name, guid), $W/z.size, $W/z.free; a missing
# file is a failed read. Any other call fails and is written down.
mkdir -p "$W/zbin"; export W
cat > "$W/zbin/zfs" <<'E2'
#!/bin/bash
last="${!#}"
case "$*" in
    "list -H -o name,guid -s createtxg -t filesystem,volume,snapshot,bookmark -r tank/a") cat "$W/z.src" ;;
    "list -H -o name,guid -s createtxg -t snapshot -r usb/rep/tank/a") cat "$W/z.dst" ;;
    "list -H -o name -s createtxg -t snapshot -d 1 "*) grep "^$last@" "$W/z.src" | cut -f1 ;;
    "send -nPc -I @"*) echo "$*" >> "$W/z.sent"; [ -s "$W/z.size" ] && printf 'incremental\tx\ty\t1\nsize\t%s\n' "$(cat "$W/z.size")" ;;
    "get -H -p -o value available usb/rep/tank/a") cat "$W/z.free" ;;
    "get -H -p -o value used usb/rep/tank/a/%recv") cat "$W/z.part" 2>/dev/null ;;
    *) echo "$*" >> "$W/z.other"; exit 1 ;;
esac
E2
printf '#!/bin/bash\nexit 0\n' > "$W/zbin/zpool"; chmod 755 "$W"/zbin/*; PATH0="$PATH"; PATH="$W/zbin:$PATH"
V='\tpassive = yes\n\trecursive = yes\n\tvacuum = daily_:2\n'
tab() { printf '%b' "$1" > "$2"; }
GONE='delsnaps.sh -A -n|0|echo "[DRY-RUN] Would delete snapshot: usb/rep/tank/a@daily_1" >&2\n'
ord() { awk -F'\t' '{ printf "%s ", $1 ($3 == "-n" ? "-n" : "") }' "$B/trace" | sed 's/\.sh//g'; }
tab 'tank/a\t1\ntank/a@daily_3\t13\ntank/a@daily_4\t14\n' "$W/z.src"
tab 'usb/rep/tank/a@daily_1\t11\nusb/rep/tank/a@daily_2\t12\nusb/rep/tank/a@daily_3\t13\n' "$W/z.dst"
conf "$V$NEW"; printf "$GONE" > "$B/answers"; new_run
eq "room: over the retention -> pruned before the copy, and after it as always" \
   "0 delsnaps-n delsnaps-n delsnaps delsnaps snapget delsnaps delsnaps " "$NRC $(ord)"
: > "$B/answers"; new_run
eq "room: nothing over the retention -> nothing removed before the copy" "0 delsnaps-n delsnaps-n snapget delsnaps delsnaps " "$NRC $(ord)"
# The base: the newest snapshot the source still has, here the one the prune would take.
tab 'tank/a\t1\ntank/a@daily_1\t11\ntank/a@daily_4\t14\n' "$W/z.src"
printf "$GONE" > "$B/answers"; new_run
eq "room: the prune would take the base -> the disk is left as it is" "0 delsnaps-n delsnaps-n snapget delsnaps delsnaps " "$NRC $(ord)"
has "room: ...and it says so" "nothing in common with its source" "$(cat "$W/new.out")"
tab 'tank/a\t1\ntank/a#m\t11\ntank/a@daily_4\t14\n' "$W/z.src"; new_run
eq "room: ...also when the source has it only as a bookmark" "0 delsnaps-n delsnaps-n snapget delsnaps delsnaps " "$NRC $(ord)"
tab 'tank/a\t1\ntank/a@daily_1\t99\ntank/a@daily_4\t14\n' "$W/z.src"; new_run
eq "room: nothing in common by GUID, a name does not count -> left as it is" "0 delsnaps-n delsnaps-n snapget delsnaps delsnaps " "$NRC $(ord)"
# A child: its own base decides; one that is gone from the source does not stand in the way.
tab 'tank/a\t1\ntank/a@daily_3\t13\ntank/a/k\t2\ntank/a/k@daily_9\t29\n' "$W/z.src"
tab 'usb/rep/tank/a@daily_1\t11\nusb/rep/tank/a@daily_3\t13\nusb/rep/tank/a/k@daily_2\t22\n' "$W/z.dst"; new_run
eq "room: a child with nothing in common -> left as it is" "0 delsnaps-n delsnaps-n snapget delsnaps delsnaps " "$NRC $(ord)"
tab 'tank/a\t1\ntank/a@daily_3\t13\n' "$W/z.src"; new_run
eq "room: a child the source no longer has -> pruned" "0 delsnaps-n delsnaps-n delsnaps delsnaps snapget delsnaps delsnaps " "$NRC $(ord)"
# Reads that fail, and a plan that fails.
mv "$W/z.src" "$W/z.keep"; new_run
eq "room: the source cannot be read -> nothing before the copy" "0 snapget delsnaps delsnaps " "$NRC $(ord)"
mv "$W/z.keep" "$W/z.src"; mv "$W/z.dst" "$W/z.keep"; new_run
eq "room: no copy on the disk yet -> nothing before the copy" "0 snapget delsnaps delsnaps " "$NRC $(ord)"
mv "$W/z.keep" "$W/z.dst"; printf 'delsnaps.sh -A -n|5|echo "[DRY-RUN] Would delete snapshot: usb/rep/tank/a@daily_1" >&2\n' > "$B/answers"; new_run
eq "room: the plan fails half way -> nothing before the copy" "0 delsnaps-n snapget delsnaps delsnaps " "$NRC $(ord)"
# A plan that is not whole, a base that is held only now, a comparison that cannot be made.
printf 'prev_|0|echo "x - Another instance targeting the same datasets/pattern is already running (lock: x) - skipping this run" >&2\n'"$GONE" > "$B/answers"; new_run
eq "room: one family is being pruned elsewhere -> nothing before the copy" "0 delsnaps-n delsnaps-n snapget delsnaps delsnaps " "$NRC $(ord)"
printf "$GONE" | sed 's/Would delete snapshot: .*daily_1/Would skip snapshot (in-flight, protected by hold x): usb\/rep\/tank\/a@daily_3/' > "$B/answers"; new_run
eq "room: the base is held now, so the plan skips it -> still not pruned" "0 delsnaps-n delsnaps-n snapget delsnaps delsnaps " "$NRC $(ord)"
printf "$GONE" > "$B/answers"; printf '#!/bin/bash\ncase "$*" in *"gone["*) exit 2 ;; esac\nexec "%s" "$@"\n' "$(command -v awk)" > "$W/zbin/awk"; chmod 755 "$W/zbin/awk"; new_run
eq "room: the comparison with the bases fails -> nothing before the copy" "0 delsnaps-n delsnaps-n snapget delsnaps delsnaps " "$NRC $(ord)"
rm -f "$W/zbin/awk"; hash -r
# The copy fails: how much is missing.
tab 'tank/a\t1\ntank/a@daily_3\t13\ntank/a@daily_4\t14\n' "$W/z.src"; tab 'usb/rep/tank/a@daily_3\t13\n' "$W/z.dst"
echo 3221225472 > "$W/z.size"; echo 1073741824 > "$W/z.free"; rm -f "$W/z.sent"
printf 'snapget.sh|9|\n' > "$B/answers"; new_run
has "room: the increment does not fit -> needed, free and missing are said" "needs about 3.0G, 'usb/rep/tank/a' has 1.0G free, short by 2.0G" "$(cat "$W/new.out")"
eq "room: ...measured from the base to the newest snapshot; the copy's own result stays" "9 send -nPc -I @daily_3 tank/a@daily_4" "$NRC $(cat "$W/z.sent")"
echo 0 > "$W/z.free"; echo 1073741824 > "$W/z.part"; new_run
has "room: ...what an interrupted receive holds counts as room" "has 1.0G free, short by 2.0G" "$(cat "$W/new.out")"; rm -f "$W/z.part"
echo 9221225472 > "$W/z.free"; new_run; eq "room: it failed for another reason -> nothing about room" "9 0" "$NRC $(grep -c 'NO ROOM' "$W/new.out")"
: > "$W/z.size"; echo 1 > "$W/z.free"; new_run; eq "room: the size cannot be read -> nothing about room" "9 0" "$NRC $(grep -c 'NO ROOM' "$W/new.out")"
echo 3221225472 > "$W/z.size"; for x in "flags = -X tmp" "flags = -E hourly_"; do conf "$V\t$x\n$NEW"; new_run
eq "room: an exclusion ($x) makes the estimate too high -> nothing about room" "9 0" "$NRC $(grep -c 'NO ROOM' "$W/new.out")"; done
eq "room: no zfs call but the expected ones" "" "$(cat "$W/z.other" 2>/dev/null)"
PATH="$PATH0"; : > "$B/answers"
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

if want switch || want race || want anchor; then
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
# The shipped zfs-job.sh with the shipped zfs-backup.sh beside it. Only the way to the generator is
# the test's (an account's own checkout in its home); the installed config is found in the crontab.
job_programs() {
    rm -f "$B/zfs-job.sh"; cp "$REPO/zfs-job.sh" "$B/zfs-job.sh"
    cat > "$B/zfs-backup.sh" <<E2
#!/bin/bash
[ "\$1 \$2" = "run-replicas --line-ok" ] || exit 9
shift; set -- "\$@"
source "$REPO/zfs-backup.sh"
gencron_as_target_run() { bash "\$GENCRON" "\$@"; }
cmd_run_replicas "\$@"
E2
    chmod 755 "$B/zfs-job.sh" "$B/zfs-backup.sh"
}
P='\tpassive = yes\n\trecursive = yes\n\tmedia = removable\n\tmedia_guids = 11,22\n\tvacuum = daily_:7\n'
fi

if want switch; then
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
# While a run holds the lock: no edit, no restart, no switch.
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
two() { rm -f "$W"/state/*; conf "\tpassive = yes\n\trecursive = yes\n\tnotify = $1\n$2\n[replica:B]\n\tsource = tank/z\n\tdst = usb2/rep\n\tschedule = 1 1 * * *\n\tpassive = yes\n\tnotify = $1\n"; }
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
conf "\tprefix = replica_\n\tmedia = removable\n"; cp "$C" "$W/before"
o=$(zb cmd_replica_module usb1 new --install --yes); rc=$?
eq "switch: an unsupported replica stays on the old module, untouched" "1 same" "$rc $(cmp -s "$C" "$W/before" && echo same)"
# The comparison refuses a module that would do something else (a copy of the checkout, broken).
mkdir "$W/co"; cp "$REPO"/*.sh "$W/co/"; sed -i 's/delsnaps.sh" -A /delsnaps.sh" /' "$W/co/zfs-replica.sh"
conf "$P"; cp "$C" "$W/before"; o=$(REPO="$W/co"; zb cmd_replica_module usb1 new --install --yes); rc=$?
has "switch: a module that would call something else is refused" "would not do the same" "$o"
eq "switch: ...nothing changed" "1 same" "$rc $(cmp -s "$C" "$W/before" && echo same)"
fi


if want race; then
# ---- 5. a run and a change of the replica never overlap, whichever module the run is of --------
# The job wrapper and the bookmark pruner are the shipped ones; the engines are the stubs.
job_programs; : > "$B/answers"
export CRON_LOG="$W/cron.log" NOTIFY_SCRIPT=/bin/true WARN_SCRIPT=/bin/true
line() { gen --replica-full 2>/dev/null | grep -F 'replica copy (' | grep -vF '#on-insert' | head -1 | sed -E 's/^([^ ]+ ){5}//'; }
job() { : > "$B/trace"; MEDIA_STATE_DIR="$W/state" REPO_DIR="$B" PATH="$W/path:$PATH" ZFS_JOB_PROPAGATE_RC=1 bash -c "$1" >/dev/null 2>&1; }
copies() { grep -c '^snapget' "$B/trace"; }
export B
# The crontab's short line, without what zfs-backup.sh does before it hands the run over.
printf '#!/bin/bash\nexec "%s" run usb1 --config="%s"\n' "$REPO/zfs-replica.sh" "$C" > "$W/zfs-backup.sh"; chmod 755 "$W/zfs-backup.sh"
for m in '' '\tmedia = removable\n\tmedia_guids = 11,22\n'; do
    k=fixed; [ -z "$m" ] || k=removable
    conf "\tpassive = yes\n\trecursive = yes\n\tnotify = kopia\n$m"; rm -f "$W"/state/*
    OLD=$(line); export OLD W
    job "$OLD"; eq "race: $k: the old line runs, twice at a time if started twice, as before" "0 1 0" \
        "$? $(copies) $( exec 7<"$W/state/job.$(printf kopia | cksum | cut -d' ' -f1).lock"; flock -s 7; job "$OLD" 7<&-; echo $?)"
    # An old line starts after the switch looked for one, before and after the crontab changes.
    : > "$W/race"
    o=$(ZBHOOK='eval "real_$(declare -f atomic_replace_and_install)"
        late() { : > "$B/trace"; ZFS_JOB_PROPAGATE_RC=1 bash -c "$OLD" >/dev/null 2>&1; echo "$? $(grep -c ^snapget "$B/trace")" >> "$W/race"; }
        atomic_replace_and_install() { late; real_atomic_replace_and_install "$@"; local r=$?; late; return $r; }' \
        zb cmd_replica_module usb1 new --install --yes); rc=$?
    eq "race: $k: an old line that starts during the switch is skipped, copies nothing" "0 75 0 75 0 usb1: new" "$rc $(tr '\n' ' ' < "$W/race")$(zb cmd_replica_module usb1)"
    job "$OLD"; eq "race: $k: ...after the switch it is refused, loudly" "1 0" "$? $(copies)"
    has "race: $k: ...and the log says why" "is on the new module and this is a line of the old one" "$(tail -4 "$W/cron.log")"
    # The new module copies: nothing removes, switches or edits the replica.
    printf 'snapget.sh|0|: > $d/in; while [ -e $d/in ]; do sleep 0.2; done\n' > "$B/answers"; rm -f "$B/in"
    short=$(tab | grep -F 'run-replicas --name=usb1' | sed -E 's/^([^ ]+ ){5}//')
    ( MEDIA_STATE_DIR="$W/state" REPO_DIR="$B" PATH="$W/path:$PATH" ZFS_JOB_PROPAGATE_RC=1 bash "$REPO/zfs-job.sh" "h replica copy (kopia)" --log="$W/cron.log" -- "$W/zfs-backup.sh" run-replicas --name=usb1 --inner ) & jp=$!
    for _ in $(seq 100); do [ -e "$B/in" ] && break; sleep 0.2; done
    cp "$C" "$W/before"; tab > "$W/tab1"
    for v in "cmd_remove_replica usb1 --install --yes" "cmd_replica_module usb1 old --install --yes"; do
        o=$(zb $v); rc=$?
        [ "$rc" -ne 0 ] && [[ "$o" == *"is running now"* ]] && cmp -s "$C" "$W/before" && cmp -s <(tab) "$W/tab1" \
            && ok "race: $k: refused while the new module copies, nothing changed: ${v%% *}" || bad "race: $k: during a copy: $v" "rc=$rc" "$o"
    done
    rm -f "$B/in"; wait "$jp"; eq "race: $k: ...the copy ends well" 0 "$?"
    has "race: $k: the crontab's line is the short one" "--inner" "$short"
    : > "$B/answers"
    o=$(zb cmd_replica_module usb1 old --install --yes); job "$OLD"
    eq "race: $k: back on the old module the old line runs again" "0 1" "$? $(copies)"
    # The other order: the old line copies first.
    printf 'snapget.sh|0|: > $d/in; while [ -e $d/in ]; do sleep 0.2; done\n' > "$B/answers"; rm -f "$B/in"
    job "$OLD" & jp=$!
    for _ in $(seq 100); do [ -e "$B/in" ] && break; sleep 0.2; done
    cp "$C" "$W/before"; o=$(ZBHOOK='pgrep() { return 1; }' zb cmd_replica_module usb1 new --install --yes); rc=$?
    eq "race: $k: an old line that copies refuses the switch by its lock alone" "1 same" \
       "$rc $(cmp -s "$C" "$W/before" && echo same)"
    rm -f "$B/in"; wait "$jp"; : > "$B/answers"
done
# F7 rendered the old line, then the replica was switched, then the line starts.
: > "$B/trace"
o=$(export ZBHOOK='gencron_as_target() { gencron_as_target_run "$@"; local r=$?; case "$*" in *--replica-full*) [ -e "$W/once" ] || { : > "$W/once"; bash "$W/sw" >/dev/null 2>&1; } ;; esac; return $r; }'
    { declare -p W B C REPO PATH; declare -f zb; echo 'export ZBHOOK=; zb cmd_replica_module usb1 new --install --yes'; } > "$W/sw"
    REPO_DIR="$B" zb cmd_run_replicas --name=usb1); rc=$?
eq "race: a run by hand that was rendered before the switch copies once, on the new module" "0 1 usb1: new 0" "$rc $(copies) $(zb cmd_replica_module usb1) $(tail -5 "$CRON_LOG" | grep -c "NOT RUN")"
for v in new old; do
    zb cmd_replica_module usb1 $v --install --yes >/dev/null; : > "$B/trace"
    o=$( exec 7<"$W/state/job.$(printf kopia | cksum | cut -d' ' -f1).lock"; flock 7; REPO_DIR="$B" zb cmd_run_replicas --name=usb1 --inner 7<&- ); rc=$?
    eq "race: --inner by hand, $v module: skipped during a change" "75 0" "$rc $(copies)"
done
k="$W/state/job.$(printf kopia | cksum | cut -d' ' -f1).lock"
o=$( exec 7<"$k"; flock -s 7; zb cmd_remove_replica usb1 --install --yes 7<&- ); eq "race: where the new module was used, a removal on the old one waits for its copy" "1 1" "$? $(grep -c '^\[replica:usb1\]' "$C")"
rm -f "$W/state/replica-module"
o=$( exec 7<"$W/state/job.$(printf kopia | cksum | cut -d' ' -f1).lock"; flock -s 7; zb cmd_remove_replica usb1 --install --yes 7<&- ); rc=$?
eq "race: on the old module a removal does not wait for a copy, as before" "0 0" "$rc $(grep -c '^\[replica:usb1\]' "$C")"
[ "$rc" -eq 0 ] || bad "race: removal output" "$o"
conf "\tpassive = yes\n\trecursive = yes\n\tnotify = kopia\n"
o=$(zb cmd_replica_module usb1 new --install --yes; zb cmd_remove_replica usb1 --install --yes); rc=$?
eq "race: a removal with no copy running" "0 0" "$rc $(grep -c '^\[replica:usb1\]' "$C")"
# No state directory yet: a job makes it, so that a switch sees the job.
rm -rf "$W/none"; : > "$B/trace"
MEDIA_STATE_DIR="$W/none/media" bash "$REPO/zfs-job.sh" "h replica copy (kopia)" --log="$W/cron.log" -- /bin/true
eq "race: a job makes the missing state directory and its lock" 1 "$(ls "$W"/none/media/job.*.lock | wc -l)"
conf "\tpassive = yes\n\trecursive = yes\n\tnotify = kopia\n"; rm -f "$W"/state/*; OLD=$(line)
ln -s "$W/nowhere/x" "$W/jobs.x.conf"
job "$OLD"; eq "race: a config of the host that cannot be read: an old line does not run" "2 0" "$? $(copies)"
rm -f "$W/jobs.x.conf"
# A restart on the old module: no switch beside it (it destroys and renames without the engine).
conf "\tpassive = yes\n\trecursive = yes\n"; k="$W/state/job.$(printf usb1 | cksum | cut -d' ' -f1).lock"; : > "$k"
o=$( exec 7<"$k"; flock 7; zb cmd_replica_restart usb1 --yes 7<&- ); rc=$?
has "race: a restart on the old module does not start during a switch" "is being switched or edited now" "$rc $o"
# The editor does not get round it: neither the module nor a replica on the new one is changed there.
ed() { printf '#!/bin/bash\nsed -i %q "$1"\n' "$1" > "$W/ed"; chmod 755 "$W/ed"; cp "$C" "$W/before"; o=$(EDITOR="$W/ed" VISUAL="" zb cmd_edit_config --yes 2>&1); rc=$?; rm -f "$W"/.zfsbackup-edit.*; }
o=$(zb gencron_as_target -c "$C" --install)
ed 's/^\[replica:usb1\]$/&\n\tmodule = new/'
eq "race: edit-config does not put a replica on the new module" "1 same said" "$rc $(cmp -s "$C" "$W/before" && echo same) $([[ "$o" == *"That is changed with replica-module"* ]] && echo said)"
[ "$rc" -eq 1 ] || bad "race: edit-config output" "$o"
zb cmd_replica_module usb1 new --install --yes >/dev/null
ed 's/^\[replica:usb1\]$/[replica:usb9]/'
eq "race: ...nor remove or change one that is on it" "1 same said" "$rc $(cmp -s "$C" "$W/before" && echo same) $([[ "$o" == *"That is changed with replica-module"* ]] && echo said)"
# B51 round 3: a line that waited in cron through any change of its replica.
K='\tpassive = yes\n\trecursive = yes\n\tnotify = kopia\n'
start() { conf "$K"; rm -f "$W"/state/*; zb gencron_as_target -c "$C" --install >/dev/null; OLD=$(line); }
start; [ -n "$OLD" ] || bad "race: no old line" "$(gen --replica-full 2>&1)"
zb cmd_replica_module usb1 new --install --yes > "$W/sw.out"
o=$(zb cmd_add_replica usb1 --replace --source=tank/a --dst=usb/rep --schedule='30 2 * * *' --passive --fixed --notify=inna --install --yes); rc=$?
job "$OLD"; eq "race: a stale line under the label from before a rename does not run" "0 1 0" "$rc $? $(copies)"
[ "$rc" -eq 0 ] || bad "race: rename output" "$o"
# With its last job gone the account has no config of its own in the crontab: rc 1 or 2 by what the host has at the default place.
o=$(zb cmd_remove_replica usb1 --install --yes); job "$OLD"; rc=$?; eq "race: ...nor after the removal of the replica" "refused 0" "$([ "$rc" -ne 0 ] && echo refused) $(copies)"
start; zb cmd_replica_module usb1 new --install --yes >/dev/null; zb cmd_replica_module usb1 old --install --yes >/dev/null
SRC=tank/z conf "$K"; zb gencron_as_target -c "$C" --install >/dev/null
job "$OLD"; eq "race: back on the old module: a line of an earlier config does not run" "1 0" "$? $(copies)"
job "$(line)"; eq "race: ...today's does" "0 1" "$? $(copies)"
# A change that fails and is rolled back: the config is the old one, and so is what may run.
start; o=$(ZBHOOK='gencron_as_target_run() { case "$*" in *--replicas-locked*) return 1 ;; esac; bash "$GENCRON" "$@"; }' zb cmd_replica_module usb1 new --install --yes); rc=$?
job "$OLD"; eq "race: a switch rolled back: still the old module, its line runs" "1 usb1: old 0 1" "$rc $(zb cmd_replica_module usb1) $? $(copies)"
# The lock file cannot be opened.
start; k="$W/state/job.$(printf kopia | cksum | cut -d' ' -f1).lock"; rm -f "$k"; ln -s "$W/nowhere/x" "$k"
job "$OLD"; eq "race: no lock, no replica on the new module: runs as before" "0 1" "$? $(copies)"
: > "$W/state/replica-module"; job "$OLD"; eq "race: no lock where the new module is used: does not run" "2 0" "$? $(copies)"
o=$(zb cmd_replica_module usb1 new --install --yes); eq "race: ...nor is a switch made" "1 usb1: old" "$? $(zb cmd_replica_module usb1)"
# The bookmark prune and the change of a config exclude each other.
start; : > "$W/state/config.lock"
o=$( exec 7<"$W/state/config.lock"; flock -s 7; zb cmd_replica_module usb1 new --install --yes 7<&- ); rc=$?
eq "race: a prune of bookmarks is running: no switch" "1 usb1: old" "$rc $(zb cmd_replica_module usb1)"
has "race: ...and it says so" "a prune of bookmarks" "$o"
o=$(ZBHOOK='pgrep() { case "$*" in *delsnaps*" .*-B"*|*"delsnaps\\.sh .*-B"*) return 0 ;; esac; return 1; }' zb cmd_replica_module usb1 new --install --yes); rc=$?
eq "race: one without the lock, from an older package: no first switch" "1 usb1: old" "$rc $(zb cmd_replica_module usb1)"
# A copy by an old line whose label and target are gone from the config: no first switch.
o=$(ZBHOOK='pgrep() { case "$*" in *"replica copy \\("*) case "$*" in *kopia*) ;; *) return 0 ;; esac ;; esac; return 1; }' zb cmd_replica_module usb1 new --install --yes); rc=$?
eq "race: a copy under a label no config has any more: no first switch" "1 usb1: old" "$rc $(zb cmd_replica_module usb1)"
# Escapes in a line that has no /bin/sh -c: a shell takes them out before zfs-job.sh sees the words.
conf "$K\tflags = -X ^tank/a/x\$,.*tmp\n"; zb gencron_as_target -c "$C" --install >/dev/null; : > "$W/state/replica-module"
OLD=$(line); job "$OLD"; eq "race: an old line with an exclusion list still runs" "0 1 1" "$? $(copies) $(grep -cF 'x\$' <<< "$OLD")"
rm -f "$W/state/replica-module"; start
# An account's own cron: its crontab names the config, its own checkout renders it, no runuser.
mkdir -p "$W/home"; ln -sfn "$REPO" "$W/home/zfs-snapshot-all"; start; sed "s/^# Source: .*jobs/# Source: ${W//\//\\/}\/jobs/" "$W/tabs/$(id -un)" > "$W/tabs/acct"
acct() { PATH="$W/path:$PATH" MEDIA_STATE_DIR="$W/state" bash -c '
    source "$1/zfs-backup.sh"; shift; H="$1"; shift; f="$1"; shift
    id() { case "$1" in -un) echo acct ;; *) echo 1000 ;; esac; }
    getent() { echo "acct:x:1000:1000::$H:/bin/bash"; }; runuser() { return 1; }
    "$f" "$@"' _ "$REPO" "$W/home" "$@" 2>&1; }
l=$(REPO_DIR="$W/home/zfs-snapshot-all" bash "$REPO/gen-cron.sh" -c "$C" --replica-full 2>/dev/null | grep -F 'replica copy (kopia)' | head -1); l="${l#* -- }"
if [[ "$l" == "/bin/sh -c '"* ]]; then l="${l#*\'}"; set -- /bin/sh -c "${l%\'}"; else eval "set -- $l"; fi
o=$(acct cmd_run_replicas --line-ok "h replica copy (kopia)" "$@"); eq "race: an account's own line is checked against the account's config" "0 " "$? $o"
o=$(acct cmd_run_replicas --line-ok "h replica copy (kopia)" /bin/true); has "race: ...another command under its label is not its line" "1 this line is not in the installed config any more ($W/jobs.h.conf)" "$? $o"
# Only zfs-backup.sh installs such a config, and only from where the others look for it.
zb cmd_replica_module usb1 new --install --yes >/dev/null
o=$(PATH="$W/path:$PATH" gen --install 2>&1); rc=$?; has "race: gen-cron --install by hand is refused" "installed by zfs-backup.sh only" "$rc $o"
o=$(SCHEDULE_CONF_GLOB="$W/elsewhere/jobs.*.conf" zb cmd_add_replica usb1 --replace --source=tank/a --dst=usb/rep --schedule='30 3 * * *' --passive --fixed --notify=kopia --install --yes); rc=$?
eq "race: ...nor is a config the others would not find" "1 0" "$rc $(grep -c '30 3' "$C")"
# The pattern of that place is expanded, not matched: a config one directory deeper is not in it.
mkdir -p "$W/jobs.x"; C0="$C"; C="$W/jobs.x/replica.conf"; conf "$K"
o=$(zb cmd_replica_module usb1 new --install --yes); rc=$?
eq "race: a config in a directory of a matching name: no switch" "1 0" "$rc $(grep -c 'module' "$C")"; has "race: ...and why" "is not one of" "$o"
conf "$K$NEW"; o=$(PATH="$W/path:$PATH" gen --install --replicas-locked 2>&1); rc=$?
has "race: ...nor an install of it" "1 gen-cron.sh: error: a replica on the new module needs its config among" "$rc $o"
C="$C0"; rm -rf "$W/jobs.x"
unset CRON_LOG NOTIFY_SCRIPT WARN_SCRIPT OLD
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
# The prune as the config has it: added after the switch, rendered by the generator, run.
prune() {   # <scope> <pattern> <recursive yes|no> -> $G = what it destroyed
    local l; : > "$W/z/gone"
    cp "$C" "$W/keep.conf"; printf '\n[prune-bookmarks:%s]\n\tschedule = 5 5 * * *\n\tage = -d30\n\tpattern = %s\n\trecursive = %s\n' "$1" "$2" "$3" >> "$C"
    l=$(REPO_DIR="$REPO" bash "$REPO/gen-cron.sh" -c "$C" 2>/dev/null | grep -F 'delsnaps.sh -B'); cp "$W/keep.conf" "$C"
    l="${l#*\"}"; l="${l#*\"}"; l="${l#* -- }"
    [ -n "$l" ] || { G="no line"; return; }
    PATH="$W/z:$W/path:$PATH" LOCKDIR="$W" MEDIA_STATE_DIR="$W/state" bash -c "$l" > "$W/prune.out" 2>&1; PRC=$?
    G=$(sort "$W/z/gone" | sed "s/$Ta/A/; s/$Tk/K/; s/$Tz/Z/" | tr '\n' ' ')
}
conf "$P"
prune tank med- yes; eq "anchor: on the old module nothing is different: all go" "0 tank/a#med-11-A tank/a#med-22-A tank/a#med-33-A tank/a/kid#med-22-K tank/z#med-11-Z " "$PRC $G"
o=$(zb cmd_replica_module usb1 new --install --yes); eq "anchor: switched" 0 "$?"
eq "anchor: the switch names each disk without a bookmark" 2 "$(grep -c "has no bookmark for disk" <<< "$o")"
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
dsb tank/z med- -d30; eq "anchor: the lock cannot be opened, the new module is used: nothing" "1 " "$PRC $G"
rm -f "$W/state/config.lock"; ln -s "$W/nowhere/x" "$W/jobs.x.conf"
dsb tank/z med- -d30; eq "anchor: a config cannot be read: nothing" "1 " "$PRC $G"; rm -f "$W/jobs.x.conf"
cp "$C" "$W/c.keep"; printf '\n[replica:bad]\n\tcolour = red\n' >> "$C"
dsb tank/z med- -d30; eq "anchor: a config cannot be rendered: nothing" "1 " "$PRC $G"; cp "$W/c.keep" "$C"
# The directory of the configs is away: known to be empty only where the new module was never used.
export SCHEDULE_CONF_GLOB="$W/etc/jobs.*.conf"
dsb tank/a med- -d30; eq "anchor: the configs' directory is missing where the new module was used: nothing" "1 " "$PRC $G"
mkdir "$W/etc"; dsb tank/z med- -d30; eq "anchor: ...there and empty (the last config was removed): the prune works" "0 tank/z#med-11-$Tz " "$PRC $G"
rmdir "$W/etc"; mv "$W/state/replica-module" "$W/used"; dsb tank/z med- -d30; eq "anchor: ...missing on a host that never used it: the prune works" "0 tank/z#med-11-$Tz " "$PRC $G"
mv "$W/used" "$W/state/replica-module"; export SCHEDULE_CONF_GLOB="$W/jobs.*.conf"
o=$(zb cmd_add_replica usb1 --replace --source=tank/a --dst=usb/rep --schedule='30 2 * * *' --passive --removable --media-guid=11 --vacuum='daily_:7' --install --yes); rc=$?
prune tank/a med- no; eq "anchor: a disk withdrawn from the replica is no longer kept" "0 0 tank/a#med-22-A tank/a#med-33-A " "$rc $PRC $G"
[ "$rc" -eq 0 ] || bad "anchor: withdrawal output" "$o"
conf "$P$NEW"; sed -i '/media_guids/d' "$C"; : > "$B/answers"; new_run
prune tank/a med- no; eq "anchor: a run writes it too (no list of disks: every disk's stays)" "0 0 " "$NRC $PRC $G"
o=$(zb cmd_replica_module usb1 old --install --yes)
prune tank/a med- no; eq "anchor: back on the old module as before" "0 tank/a#med-11-A tank/a#med-22-A tank/a#med-33-A " "$PRC $G"
rm -f "$W/state/config.lock"; ln -s "$W/nowhere/x" "$W/state/config.lock"; dsb tank/z med- -d30; eq "anchor: ...also when the lock cannot be opened" "0 tank/z#med-11-$Tz " "$PRC $G"
eq "both copies of replicas_on_new_module are the same" "$(sed -n '/^replicas_on_new_module() {/,/^}/p' "$REPO/zfs-job.sh")" "$(sed -n '/^replicas_on_new_module() {/,/^}/p' "$REPO/delsnaps.sh")"
fi

echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
