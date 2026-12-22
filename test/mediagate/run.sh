#!/bin/bash
# zfs-media-gate.sh -- the import/export bracket around a replica onto removable
# media.
#
# WHAT THIS CAN HONESTLY COVER. `zpool` and `zfs` are stubbed, so what is
# asserted is the DECISION LOGIC -- which branch is taken, what exit status it
# carries, and above all which pools get exported and which do not. That ZFS
# imports and exports as expected is a property of ZFS and belongs on a host
# with a real removable disk; the live half is recorded in PROJECT_STATUS.
#
# The assertion that matters most is the one about NOT exporting: a pool this
# run did not import belongs to whoever did, and exporting it would pull the
# floor out from under them. That is checked here in both directions, because a
# guard that only ever sees the safe case is not a guard.
#
# Runs anywhere: no root, no ZFS, no pools.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
GATE="${GATE:-$REPO/zfs-media-gate.sh}"
[ -r "$GATE" ] || { echo "cannot read zfs-media-gate.sh at $GATE" >&2; exit 1; }

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
BIN="$TMPD/bin"; STATE="$TMPD/state"; mkdir -p "$BIN" "$STATE"

PASS=0; FAIL=0
ok()  { echo "PASS $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; [ $# -gt 1 ] && echo "     $2"; FAIL=$((FAIL+1)); }
check() { if [ "$3" = "$2" ]; then ok "$1"; else bad "$1" "want [$2] got [$3]"; fi; }
has() { case "$2" in *"$1"*) return 0 ;; *) return 1 ;; esac; }

# The stubs. POOLS lists what is currently imported; IMPORTABLE lists what
# `zpool import` would find; EXPORTED records every export actually attempted,
# which is how the "only what we took" rule is checked rather than assumed.
cat > "$BIN/zpool" <<'ZP'
#!/bin/sh
# The name is the LAST argument, not $4 -- `zpool list -H -o name POOL` puts
# "name" there. The first version of this stub read $4 and reported every pool
# as absent, which made five assertions fail in ways that looked like code bugs.
for a in "$@"; do last="$a"; done
# `zpool get -H -o value guid POOL`. POOL_GUID lets a test put a DIFFERENT disk
# of the same name in the slot, which is what separates "our interrupted run"
# from "we still owe an export on another medium".
case "$1 $2" in
  "get -H")
      # The property is an argument, not a position: guid and failmode both
      # arrive as `zpool get -H -o value <prop> <pool>`.
      for a in "$@"; do
          [ "$a" = failmode ] && { echo "${POOL_FAILMODE:-continue}"; exit 0; }
      done
      # REV-20261129-B02 B1: GUID_FILE, when it holds a GUID, is the disk in the slot NOW --
      # `wait` can swap it (WAIT_SWAP_GUID), as a rotated disk imported meanwhile would.
      # REV-20261214-B15 round 2: ZP_GUID_RC / ZP_GUID_OUT -- the guid read fails or answers garbage.
      [ -n "${ZP_GUID_RC:-}${ZP_GUID_OUT+set}" ] && { [ -n "${ZP_GUID_OUT:-}" ] && echo "$ZP_GUID_OUT"; [ -n "${ZP_GUID_RC:-}" ] && echo "cannot get guid" >&2; exit "${ZP_GUID_RC:-0}"; }
      [ -n "${GUID_FILE:-}" ] && [ -s "$GUID_FILE" ] && { cat "$GUID_FILE"; exit 0; }
      echo "${POOL_GUID:-11111111}"; exit 0 ;;
  "list -H")
      # REV-20261214-B15: as ZFS 2.4.4 (lab .95, 2026-12-14): a pool that is not there is rc 1 with
      # "no such pool"; ZP_LIST_ERR is any other failure of the call.
      [ -n "${ZP_LIST_ERR:-}" ] && { echo "$ZP_LIST_ERR" >&2; exit 1; }
      for p in $POOLS; do [ "$p" = "$last" ] || continue
          case " $* " in *" health "*) [ -n "${NO_HEALTH:-}" ] || echo "${POOL_HEALTH:-ONLINE}" ;; esac; exit 0; done
      echo "cannot open '$last': no such pool" >&2; exit 1 ;;
  "list -Hp")
      # #S3: `zpool list -Hp -o size,alloc POOL` -- the disk's space for its record.
      for p in $POOLS; do [ "$p" = "$last" ] && { printf '%s\t%s\n' "${POOL_SIZE:-1000000}" "${POOL_ALLOC:-250000}"; exit 0; }; done
      echo "cannot open '$last': no such pool" >&2; exit 1 ;;
  "list -v")
      # #R1: `zpool list -v -H -P POOL` -- the pool line, then its device (MEDIUM_DEV).
      # MEDIUM_STALL=N: a disk that stops answering (B06 round 2) -- the call hangs N seconds.
      [ -z "${MEDIUM_STALL:-}" ] || sleep "$MEDIUM_STALL"
      [ -n "${MEDIUM_DEV:-}" ] || exit 0
      printf '%s\t1G\t-\n\t%s\t1G\t-\n' "$last" "$MEDIUM_DEV"; exit 0 ;;
esac
# #29 scrub. The scan line is SCAN_LINE, or what the last `zpool scrub` left in SCAN_STATE
# (SCAN_AFTER). Default: a scrub that finished today -- not due -- so no other case scrubs.
case "$1" in
  status)
      if [ -n "${SCAN_STATE:-}" ] && [ -s "$SCAN_STATE" ]; then s=$(cat "$SCAN_STATE")
      else s="${SCAN_LINE:-scrub repaired 0B in 00:00:01 with 0 errors on $(LC_ALL=C date)}"; fi
      printf '  pool: %s\n state: ONLINE\n  scan: %s\n' "$last" "$s"
      # #A3: the progress line of a running scrub, as ZFS 2.1 prints it
      [ -z "${SCAN_PCT:-}" ] || printf '\t0B repaired, %s done, 01:14:00 to go\n' "$SCAN_PCT"
      exit 0 ;;
  scrub)
      echo "$*" >> "${SCRUB_LOG:-/dev/null}"
      [ "${2:-}" != -p ] && [ -n "${SCAN_AFTER:-}" ] && [ -n "${SCAN_STATE:-}" ] && echo "$SCAN_AFTER" > "$SCAN_STATE"
      [ "${2:-}" = -p ] && exit "${PAUSE_RC:-0}"
      exit "${SCRUB_RC:-0}" ;;
  wait)
      [ -n "${WAIT_HANGS:-}" ] && sleep 5
      [ -n "${WAIT_SWAP_GUID:-}" ] && [ -n "${GUID_FILE:-}" ] && echo "$WAIT_SWAP_GUID" > "$GUID_FILE"
      # #A3: WAIT_PROBE runs while the gate waits (what is visible then); WAIT_SETS_SCAN ends the
      # scrub that was already running (SCAN_AFTER becomes the scan line).
      [ -z "${WAIT_PROBE:-}" ] || sh -c "$WAIT_PROBE"
      [ -z "${WAIT_SETS_SCAN:-}" ] || echo "$SCAN_AFTER" > "$SCAN_STATE"
      exit "${WAIT_RC:-0}" ;;
esac
case "$1" in
  import)
      # The real scan prints `id: <guid>` under each pool, which is how a
      # medium is identified WITHOUT importing it.
      # An IMPORTABLE entry may be NAME:GUID -- two disks of one name, told apart by
      # id (W11b). An import names either the pool or its id; the log keeps the
      # NAME, and IMPORT_ARG_LOG what the gate actually asked for.
      # REV-20261214-B15: the scan as ZFS 2.4.4 (lab .95, 2026-12-14) -- nothing importable is rc 0
      # with "no pools available to import" on stderr; ZP_SCAN_RC=<n> is a scan that failed,
      # ZP_SCAN_MUTE a scan that ends rc 0 and says nothing at all.
      [ -z "${2:-}" ] && [ -n "${ZP_SCAN_RC:-}" ] && { echo "internal error: scan failed" >&2; exit "$ZP_SCAN_RC"; }
      [ -z "${2:-}" ] && [ -n "${ZP_SCAN_MUTE:-}" ] && exit 0
      [ -z "${2:-}" ] && [ -z "$IMPORTABLE" ] && { echo "no pools available to import" >&2; exit 0; }
      [ -z "${2:-}" ] && { for p in $IMPORTABLE; do g="${p#*:}"; [ "$g" = "$p" ] && g="${POOL_GUID:-11111111}"; echo "  pool: ${p%%:*}"; echo "    id: $g"; done; exit 0; }
      for p in $IMPORTABLE; do
          g="${p#*:}"; [ "$g" = "$p" ] && g="${POOL_GUID:-11111111}"
          if [ "${p%%:*}" = "$2" ] || [ "$g" = "$2" ]; then
              # Round 5 B1: SWAP_AT_IMPORT=<guid> -- another disk is under the name right after it.
              # A-M1: IMPORT_FAILS -- the scan lists the pool, the import itself refuses.
              [ -n "${IMPORT_FAILS:-}" ] && { echo "cannot import '$2': I/O error" >&2; exit 1; }
              [ -n "${SWAP_AT_IMPORT:-}" ] && [ -n "${GUID_FILE:-}" ] && printf '%s\n' "$SWAP_AT_IMPORT" > "$GUID_FILE"
              echo "${p%%:*}" >> "$IMPORTED_LOG"; [ -n "${IMPORT_ARG_LOG:-}" ] && echo "$2" >> "$IMPORT_ARG_LOG"; exit 0
          fi
      done
      exit 1 ;;
  export)
      echo "$2" >> "$EXPORTED_LOG"
      # A pull-while-imported does not make export FAIL -- it makes it never
      # return. Slept, so the real `timeout` in the gate is what is under test.
      [ -n "${EXPORT_HANGS:-}" ] && sleep 5
      [ -n "${EXPORT_FAILS:-}" ] && exit 1
      exit 0 ;;
esac
exit 0
ZP
cat > "$BIN/zfs" <<'ZF'
#!/bin/sh
for a in "$@"; do last="$a"; done
# REV-20261129-B02 round 3 B1: SWAP_AT_CHECK=<guid> -- the attach's dataset check (`zfs list
# -H -o name <dataset>`) is where another disk of the same name takes the slot: from then on
# GUID_FILE says that guid. Between the allowlist acceptance and the published pin.
if [ -n "${SWAP_AT_CHECK:-}" ] && [ -n "${GUID_FILE:-}" ] && [ "$*" = "list -H -o name $last" ]; then
    printf '%s\n' "$SWAP_AT_CHECK" > "$GUID_FILE"
fi
case "$*" in
  # #D8: what the gate records at an export (record_tree). TREE_DS / TREE_SNAPS = files holding
  # the two listings (unset = nothing printed); TREE_SNAP_RC makes the snapshot listing fail.
  *"list -H -p -o name,used -t filesystem,volume -r"*) [ -n "${TREE_DS:-}" ] && cat "$TREE_DS"; exit 0 ;;
  *"list -H -p -o name,creation -t snapshot -r"*) [ -n "${TREE_SNAPS:-}" ] && cat "$TREE_SNAPS"; exit "${TREE_SNAP_RC:-0}" ;;
  # The pre-check walks the subtree, finds each dataset's newest snapshot of the
  # replica family, and asks how much has been written since it. SRC_TREE lists
  # the subtree, SRC_SNAP is the family snapshot (empty = none, the first-seed
  # case), SRC_WRITTEN is the byte count.
  # PER-DATASET OVERRIDES. A replica job may name several sources, and the
  # cases that matter are the ones where they DISAGREE -- one current, one
  # behind. A single global SRC_SNAP cannot express that, so each of the three
  # is looked up as SRC_<thing>_<dataset with non-alphanumerics as _> first and
  # falls back to the global. Every existing case sets only the globals and is
  # unaffected.
  # #153: what the MEDIUM holds, read recursively from its pool. MED_SNAPS (space-separated
  # names) when set, even empty; unset = a copy of each source the suite uses has arrived
  # (tank/empty is a container: its child holds the snapshot).
  *"list -H -t snapshot -o name -r"*)
      if [ "${MED_SNAPS+set}" = set ]; then for s in $MED_SNAPS; do echo "$s"; done
      else printf '%s\n' "$last/replica/tank/src@replica_s2" "$last/replica/tank/other@replica_s2" "$last/replica/tank/empty/a@replica_s2"; fi
      exit 0 ;;
  *"list -H -o name -r"*)
      v=$(printf '%s' "$last" | tr -c 'A-Za-z0-9' '_')
      eval "t=\${SRC_TREE_$v-__u__}"; [ "$t" = "__u__" ] && t="${SRC_TREE:-}"
      # R194 F4: TREE_RC makes the listing fail after whatever it printed.
      for d in $t; do echo "$d"; done; exit "${TREE_RC:-0}" ;;
  # R194 F2: the lineage check reads name+guid. SNAPS_<ds>="name:guid ..." lists
  # several; otherwise the one SRC_SNAP name, with SNAP_GUID_<ds> or -- unset -- a
  # guid derived from the name, so the same name means the same snapshot, as on a
  # real pool. SNAPLIST_FAIL_<ds> makes the read fail.
  *"list -H -t snapshot -o name,guid -d 1"*)
      v=$(printf '%s' "$last" | tr -c 'A-Za-z0-9' '_')
      eval "f=\${SNAPLIST_FAIL_$v-}"; [ -n "$f" ] && exit 1
      eval "l=\${SNAPS_$v-__u__}"
      if [ "$l" = "__u__" ]; then
          eval "s=\${SRC_SNAP_$v-__u__}"; [ "$s" = "__u__" ] && s="${SRC_SNAP:-}"
          [ -z "$s" ] && exit 0
          eval "gd=\${SNAP_GUID_$v-}"; [ -n "$gd" ] || gd=$(printf '%s' "$s" | cksum | cut -d' ' -f1)
          l="$s:$gd"
      fi
      for p in $l; do printf '%s@%s\t%s\n' "$last" "${p%%:*}" "${p#*:}"; done; exit 0 ;;
  # SNAPS_<ds> and SNAPLIST_FAIL_<ds> hold for the name-only and guid-only reads too,
  # so a gate that reads the snapshots another way sees the same pool (negative control).
  *"list -H -t snapshot -o name -d 1"*)
      v=$(printf '%s' "$last" | tr -c 'A-Za-z0-9' '_')
      eval "f=\${SNAPLIST_FAIL_$v-}"; [ -n "$f" ] && exit 1
      eval "l=\${SNAPS_$v-__u__}"
      if [ "$l" != "__u__" ]; then for p in $l; do echo "$last@${p%%:*}"; done; exit 0; fi
      eval "s=\${SRC_SNAP_$v-__u__}"; [ "$s" = "__u__" ] && s="${SRC_SNAP:-}"
      [ -n "$s" ] && echo "$last@${s}"; exit 0 ;;
  # B01: GUIDs for the lineage check's bookmark anchor. SNAP_GUID_<ds> = the guid of
  # that dataset's snapshot, BM_GUID_<ds> = the guid of its bookmark. Unset = none.
  *"list -H -t snapshot -o guid -d 1"*)
      v=$(printf '%s' "$last" | tr -c 'A-Za-z0-9' '_')
      eval "f=\${SNAPLIST_FAIL_$v-}"; [ -n "$f" ] && exit 1
      eval "l=\${SNAPS_$v-__u__}"
      if [ "$l" != "__u__" ]; then for p in $l; do echo "${p#*:}"; done; exit 0; fi
      eval "s=\${SNAP_GUID_$v-}"; [ -n "$s" ] && echo "$s"; exit 0 ;;
  *"list -H -t bookmark -o guid -d 1"*)
      v=$(printf '%s' "$last" | tr -c 'A-Za-z0-9' '_')
      eval "f=\${BM_FAIL_$v-}"; [ -n "$f" ] && exit 1
      eval "s=\${BM_GUID_$v-}"; [ -n "$s" ] && echo "$s"; exit 0 ;;
  *"get -H -p -o value written@"*)
      v=$(printf '%s' "$last" | tr -c 'A-Za-z0-9' '_')
      eval "w=\${SRC_WRITTEN_$v-__u__}"; [ "$w" = "__u__" ] && w="${SRC_WRITTEN:-0}"
      echo "$w"; exit 0 ;;
  # W19b: an encrypted medium. KEYSTATUS is what the dataset reports before
  # load-key (unset = not encrypted, "-"); KEY_LOADS=1 makes load-key succeed,
  # after which keystatus reads "available" from $KEY_STATE.
  # U183: sizes for the first-copy space check. Unset = no output (the gate skips the check).
  *"get -H -p -o value used "*)
      [ -n "${SRC_USED:-}" ] && echo "$SRC_USED"; exit 0 ;;
  *"get -H -p -o value usedbydataset,usedbysnapshots "*)
      [ -n "${SRC_UDS:-}" ] && printf '%s\n%s\n' "$SRC_UDS" "${SRC_USN:-0}"; exit 0 ;;
  *"get -H -p -o value available "*)
      [ -n "${MED_AVAIL:-}" ] && echo "$MED_AVAIL"; exit 0 ;;
  *"get -H -o value keystatus"*)
      if [ -n "${KEY_STATE:-}" ] && [ -s "$KEY_STATE" ]; then cat "$KEY_STATE"; else echo "${KEYSTATUS:--}"; fi; exit 0 ;;
  *"get -H -o value encryptionroot"*)
      echo "${ENCROOT:--}"; exit 0 ;;
  *"get -H -o value keylocation"*)
      echo "file:///etc/zfs-snapshot-all/keys/test.key"; exit 0 ;;
  "load-key "*)
      echo "$last" >> "${LOADKEY_LOG:-/dev/null}"
      [ "${KEY_LOADS:-0}" = 1 ] && [ -n "${KEY_STATE:-}" ] && { echo available > "$KEY_STATE"; exit 0; }
      exit 1 ;;
  *"list -H -o name"*)
      for d in $DATASETS; do [ "$d" = "$last" ] && exit 0; done; exit 1 ;;
esac
exit 0
ZF
# #R1: lsblk names the disk under MEDIUM_DEV: its parent, then that parent's model and serial.
cat > "$BIN/lsblk" <<'LB'
#!/bin/sh
for a in "$@"; do last="$a"; done
echo "lsblk $*" >> "${LSBLK_LOG:-/dev/null}"
case "$*" in
  *PKNAME*) [ "$last" = "${MEDIUM_DEV:-}" ] && echo "${MEDIUM_PARENT:-}"; exit 0 ;;
  *MODEL,SERIAL*) [ "$last" = "/dev/${MEDIUM_PARENT:-}" ] && printf '%s\n' "${MEDIUM_MODEL_SERIAL:-}"; exit 0 ;;
  # #S3: the gate reads them one by one (a serial is one word; a model may have spaces).
  *MODEL*) [ "$last" = "/dev/${MEDIUM_PARENT:-}" ] && [ -n "${MEDIUM_MODEL_SERIAL:-}" ] && printf '%s\n' "${MEDIUM_MODEL_SERIAL% *}"; exit 0 ;;
  *SERIAL*) [ "$last" = "/dev/${MEDIUM_PARENT:-}" ] && [ -n "${MEDIUM_MODEL_SERIAL:-}" ] && printf '%s\n' "${MEDIUM_MODEL_SERIAL##* }"; exit 0 ;;
esac
exit 0
LB
chmod +x "$BIN/zpool" "$BIN/zfs" "$BIN/lsblk"

export IMPORTED_LOG="$TMPD/imported" EXPORTED_LOG="$TMPD/exported"
export POOLS IMPORTABLE DATASETS EXPORT_FAILS="" POOL_GUID POOL_FAILMODE EXPORT_HANGS SRC_TREE SRC_SNAP SRC_WRITTEN
: > "$IMPORTED_LOG"; : > "$EXPORTED_LOG"

# Every call in its own short-lived parent, as separate cron runs are: since A11/A13
# the gate names a run by $PPID, and a call straight from this shell would make the
# suite itself a live run holding the medium. '; exit' keeps bash from exec'ing it.
g() { ( PATH="$BIN:$PATH" MEDIA_STATE_DIR="$STATE" bash "$GATE" "$@" 2>&1; exit $? ); }

# ---------------------------------------------------------------------------
# 1. The refusals that happen before anything is touched
# ---------------------------------------------------------------------------
POOLS="hdd"; IMPORTABLE=""; DATASETS="hdd"
out="$(g)"; check "cli: no arguments is a usage error" "2" "$?"
out="$(g attach)"; check "cli: a verb alone is not enough" "2" "$?"
out="$(g nosuchverb p l)"
has "unknown verb" "$out" && ok "cli: an unknown verb is refused" || bad "cli: an unknown verb is refused" "$out"
out="$(g attach "zly/pool" lab)"
has "not a valid pool name" "$out" && ok "cli: a pool name with a slash is refused" || bad "cli: a pool name with a slash is refused" "$out"
out="$(g attach pool "zla/etykieta")"
has "not a valid label" "$out" && ok "cli: a label with a slash is refused" || bad "cli: a label with a slash is refused" "$out"

# ---------------------------------------------------------------------------
# 2. THE MEDIUM IS AWAY -- the whole point: this is not an error
# ---------------------------------------------------------------------------
: > "$EXPORTED_LOG"
POOLS="hdd"; IMPORTABLE=""; DATASETS="hdd"
out="$(g attach rotpool rep)"; rc=$?
check "away: attach exits 1, the caller's signal to skip" "1" "$rc"
has "SKIPPED" "$out" && ok "away: ...and says SKIPPED, not failed" || bad "away: ...and says SKIPPED, not failed" "$out"
has "nothing is wrong" "$out" && ok "away: ...and says so in as many words" || bad "away: ...and says so in as many words" "$out"
check "away: nothing was exported" "" "$(cat "$EXPORTED_LOG")"

# A-M1 (audit 2026-12-04): THE DISK IS IN THE SLOT BUT WILL NOT IMPORT. The scan lists
# `pool: rotpool`, the import itself fails (a damaged pool, a missing vdev, newer features).
# That was "SKIPPED ... nothing is wrong" (exit 1, no alarm); it is a failure (exit 2).
: > "$IMPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd"
out="$(IMPORT_FAILS=1 g attach rotpool rep)"; rc=$?
check "A-M1 a medium the scan sees but that will not import fails the attach (exit 2)" "2" "$rc"
if has "FAILED" "$out" && has "I/O error" "$out" && ! has "nothing is wrong" "$out"; then
    ok "A-M1 ...says FAILED with ZFS's own words, never 'nothing is wrong'"
else
    bad "A-M1 ...says FAILED with ZFS's own words, never 'nothing is wrong'" "$out"
fi
POOLS="hdd"; IMPORTABLE=""; DATASETS="hdd"

# THE LINE AN OPERATOR READS MOST OFTEN. detach sits OUTSIDE the generated
# `if`, so it runs on every night the disk is in a safe -- far more often than
# on any night it is plugged in. It used to answer that with "leaving 'rotpool'
# imported: this run did not import it", because it asked who owned the pool
# before asking whether the pool was there at all.
#
# It is not a cosmetic slip. It names the one state in which unplugging the
# disk corrupts the replica, so it teaches whoever reads the log that the real
# warning means nothing. Found live on pve0, 2026-08-29.
out="$(g detach rotpool rep)"; rc=$?
check "away: detach exits 0" "0" "$rc"
check "away: nothing was exported by detach either" "" "$(cat "$EXPORTED_LOG")"
has "not imported" "$out" && ok "AWAY: DETACH SAYS THE POOL IS NOT IMPORTED" || bad "AWAY: DETACH SAYS THE POOL IS NOT IMPORTED" "$out"
has "leaving" "$out" && bad "AWAY: AND DOES NOT CLAIM IT LEFT ONE IMPORTED" "$out" || ok "AWAY: AND DOES NOT CLAIM IT LEFT ONE IMPORTED"

# #R1 (2026-12-10, two disks in rotation): the log names WHICH disk took the copy -- after
# the import and before the export, the pool GUID and the disk's model, serial and device.
# The 'exported ... can be unplugged.' line itself stays as it was (alert-digest matches it).
# Section 3 below resets every log and variable these cases touch.
: > "$EXPORTED_LOG"; : > "$IMPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica"
out="$(MEDIUM_DEV=/dev/sdz1 MEDIUM_PARENT=sdz MEDIUM_MODEL_SERIAL="KINGSTON SXS1000 50026B7686B1D2C3" \
       g attach rotpool rep --dataset rotpool/replica)"; rc=$?
r1_want="medium in 'rotpool': guid 11111111, disk KINGSTON SXS1000 50026B7686B1D2C3 (/dev/sdz1)"
if [ "$rc" = 0 ] && has "$r1_want" "$out"; then
    ok "#R1: attach names the medium -- guid, model, serial, device"
else
    bad "#R1: attach names the medium -- guid, model, serial, device" "rc=$rc out: $out"
fi
# #S3: the same one reading goes into the disk's own record (rep.disk.<guid>).
s3_rec="$(cat "$STATE/rep.disk.11111111" 2>/dev/null)"
if printf '%s\n' "$s3_rec" | grep -qx 'model=KINGSTON SXS1000' && printf '%s\n' "$s3_rec" | grep -qx 'serial=50026B7686B1D2C3' \
   && printf '%s\n' "$s3_rec" | grep -qE '^seen=[0-9]+$'; then
    ok "#S3: attach writes the disk's record -- model, serial, seen"
else
    bad "#S3: attach writes the disk's record" "[$s3_rec]"
fi
POOLS="hdd rotpool"
out="$(MEDIUM_DEV=/dev/sdz1 MEDIUM_PARENT=sdz MEDIUM_MODEL_SERIAL="KINGSTON SXS1000 50026B7686B1D2C3" \
       g detach rotpool rep)"; rc=$?
r1_ex="exporting the medium in 'rotpool': guid 11111111, disk KINGSTON SXS1000 50026B7686B1D2C3 (/dev/sdz1)"
if [ "$rc" = 0 ] && has "$r1_ex" "$out" && printf '%s\n' "$out" | tail -1 | grep -q "exported 'rotpool' -- the disk can be unplugged\.$"; then
    ok "#R1: detach names the medium before the export; 'exported ... can be unplugged.' is still the last line, unchanged"
else
    bad "#R1: detach names the medium before the export" "rc=$rc out: $out"
fi
# #S3: detach adds the space while the pool is imported; what attach wrote stays.
s3_rec="$(cat "$STATE/rep.disk.11111111" 2>/dev/null)"
if printf '%s\n' "$s3_rec" | grep -qx 'size=1000000' && printf '%s\n' "$s3_rec" | grep -qx 'alloc=250000' \
   && printf '%s\n' "$s3_rec" | grep -qx 'model=KINGSTON SXS1000'; then
    ok "#S3: detach adds size and alloc to the disk's record; model stays"
else
    bad "#S3: detach adds the space to the disk's record" "[$s3_rec]" "$out"
fi
# #S3: a record that cannot be written is a note; the attach still answers 0.
rm -f "$STATE/rep.disk.11111111"; mkdir -p "$STATE/rep.disk.11111111"
: > "$EXPORTED_LOG"; : > "$IMPORTED_LOG"; POOLS="hdd"; IMPORTABLE="rotpool"
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
if [ "$rc" = 0 ] && has "note: could not record disk 11111111 of 'rep'" "$out"; then
    ok "#S3: an unwritable disk record is a note -- attach still 0"
else
    bad "#S3: an unwritable disk record is a note" "rc=$rc out: $out"
fi
POOLS="hdd rotpool"; g detach rotpool rep >/dev/null 2>&1
rm -rf "$STATE/rep.disk.11111111"
# A device lsblk knows nothing about (a file or loop vdev): the GUID and the path, no error.
: > "$EXPORTED_LOG"; : > "$IMPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool"
out="$(MEDIUM_DEV=/dev/loop7 g attach rotpool rep --dataset rotpool/replica)"; rc=$?
if [ "$rc" = 0 ] && has "medium in 'rotpool': guid 11111111 (/dev/loop7)" "$out"; then
    ok "#R1: a device with no model or serial -- the GUID and the path, attach still 0"
else
    bad "#R1: a device with no model or serial" "rc=$rc out: $out"
fi
POOLS="hdd rotpool"; g detach rotpool rep >/dev/null 2>&1
# REV-20261210-B06 round 2 F1: the description must never hold the run. A disk whose
# `zpool list -v` hangs 30 s: attach still answers, detach still reaches the bounded export
# and says the disk can be unplugged only because it was exported -- each within a few
# seconds of MEDIA_DESC_TIMEOUT=1, never the 30 s of the hang. The line keeps the GUID.
: > "$EXPORTED_LOG"; : > "$IMPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool"
r1_t0=$SECONDS
out="$(MEDIUM_STALL=30 MEDIA_DESC_TIMEOUT=1 MEDIUM_DEV=/dev/sdz1 g attach rotpool rep --dataset rotpool/replica)"; rc=$?
r1_ta=$((SECONDS - r1_t0))
if [ "$rc" = 0 ] && [ "$r1_ta" -lt 15 ] && has "medium in 'rotpool': guid 11111111" "$out"; then
    ok "#R1 B06r2: a hanging 'zpool list -v' does not hold the attach (${r1_ta}s, timeout 1 s); the line keeps the GUID"
else
    bad "#R1 B06r2: a hanging 'zpool list -v' held the attach" "rc=$rc ${r1_ta}s out: $out"
fi
POOLS="hdd rotpool"
r1_t0=$SECONDS
out="$(MEDIUM_STALL=30 MEDIA_DESC_TIMEOUT=1 MEDIUM_DEV=/dev/sdz1 g detach rotpool rep)"; rc=$?
r1_td=$((SECONDS - r1_t0))
if [ "$rc" = 0 ] && [ "$r1_td" -lt 15 ] && [ "$(cat "$EXPORTED_LOG")" = rotpool ] \
   && has "exporting the medium in 'rotpool': guid 11111111" "$out" && has "can be unplugged" "$out"; then
    ok "#R1 B06r2: a hanging 'zpool list -v' does not hold the detach (${r1_td}s): the bounded export still runs, then 'can be unplugged'"
else
    bad "#R1 B06r2: a hanging 'zpool list -v' held the detach" "rc=$rc ${r1_td}s exported='$(cat "$EXPORTED_LOG")' out: $out"
fi

# ---------------------------------------------------------------------------
# 3. THE MEDIUM IS HERE -- imported by us, and given back
# ---------------------------------------------------------------------------
: > "$EXPORTED_LOG"; : > "$IMPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica"
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
check "here: attach exits 0" "0" "$rc"
check "here: ...having imported it" "rotpool" "$(cat "$IMPORTED_LOG")"
has "will export it again" "$out" && ok "here: ...and says it will put it back" || bad "here: ...and says it will put it back" "$out"

POOLS="hdd rotpool"   # it is imported now
out="$(g detach rotpool rep)"; rc=$?
check "here: detach exits 0" "0" "$rc"
check "here: ...and EXPORTED the pool it imported" "rotpool" "$(cat "$EXPORTED_LOG")"
has "can be unplugged" "$out" && ok "here: ...and says the disk can be pulled" || bad "here: ...and says the disk can be pulled" "$out"

# ---------------------------------------------------------------------------
# 4. ONLY WHAT WE TOOK -- the assertion this file exists for
#
# A pool that was ALREADY imported when attach ran belongs to whoever imported
# it. Exporting it would pull the floor out from under them.
# ---------------------------------------------------------------------------
: > "$EXPORTED_LOG"
POOLS="hdd rotpool"; IMPORTABLE=""; DATASETS="hdd rotpool/replica"
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
check "not ours: attach still exits 0 -- the medium IS usable" "0" "$rc"
has "ALREADY imported" "$out" && ok "not ours: ...and says it did not import it" || bad "not ours: ...and says it did not import it" "$out"

out="$(g detach rotpool rep)"; rc=$?
check "not ours: detach exits 0" "0" "$rc"
check "NOT OURS: THE POOL WAS NOT EXPORTED" "" "$(cat "$EXPORTED_LOG")"
has "not this run's call" "$out" && ok "not ours: ...and says whose call it was not" || bad "not ours: ...and says whose call it was not" "$out"

# ---------------------------------------------------------------------------
# 5. The wrong medium in the slot -- NOT a skip
# ---------------------------------------------------------------------------
: > "$EXPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd"     # pool imports, dataset absent
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
check "wrong medium: exits 2, not 1 -- a human is needed" "2" "$rc"
has "wrong one" "$out" && ok "wrong medium: ...and says it is the wrong disk, not an absent one" || bad "wrong medium: ...and says it is the wrong disk, not an absent one" "$out"
check "wrong medium: ...and the pool it imported is put back" "rotpool" "$(cat "$EXPORTED_LOG")"

# ---------------------------------------------------------------------------
# 6. Two disks with the same name -- rotated media usually share one
# ---------------------------------------------------------------------------
: > "$EXPORTED_LOG"
: > "$IMPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool rotpool"; DATASETS="hdd"
out="$(g attach rotpool rep)"; rc=$?
check "ambiguous: exits 2 rather than choosing" "2" "$rc"
has "will not choose for you" "$out" && ok "ambiguous: ...and says it will not pick" || bad "ambiguous: ...and says it will not pick" "$out"
check "ambiguous: nothing was imported" "" "$(cat "$IMPORTED_LOG")"

# ---------------------------------------------------------------------------
# 7. An export that FAILS must be loud -- last moment before the disk is pulled
# ---------------------------------------------------------------------------
POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica"
out="$(g attach rotpool rep --dataset rotpool/replica)"
POOLS="hdd rotpool"; EXPORT_FAILS=1
out="$(g detach rotpool rep)"; rc=$?
check "export fails: exits 2" "2" "$rc"
has "DO NOT UNPLUG" "$out" && ok "export fails: ...and says DO NOT UNPLUG THE DISK" || bad "export fails: ...and says DO NOT UNPLUG THE DISK" "$out"
EXPORT_FAILS=""

# ---------------------------------------------------------------------------
# 8. REV-20260829-123 F2 -- a successful import whose ownership cannot be
#    recorded must NOT report success.
#
# Without the marker, detach reads the pool as somebody else's, leaves it
# imported and exits 0 -- so a successful bracket would end with a pool active
# while the job says it is done, exactly when an operator believes the disk is
# safe to unplug. Both compensating outcomes are covered, because the one that
# cannot put the pool back is the one that must shout.
# ---------------------------------------------------------------------------
: > "$EXPORTED_LOG"; : > "$IMPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica"
UNWRITABLE="$TMPD/nope/deeper"
: > "$TMPD/nope"          # a FILE where the state dir would have to be
# A state dir that cannot be written now stops attach at the run claim, BEFORE
# the import (REV-20261106-189): same refusal, nothing to put back.
out="$(PATH="$BIN:$PATH" MEDIA_STATE_DIR="$UNWRITABLE" bash "$GATE" attach rotpool rep --dataset rotpool/replica 2>&1)"; rc=$?
check "F2: an attach whose state cannot be recorded is NOT success" "2" "$rc"
has "will not proceed" "$out" && ok "F2: ...and says why it stops" || bad "F2: ...and says why it stops" "$out"
check "F2: ...and imports nothing" "" "$(cat "$IMPORTED_LOG")"

# The marker itself unwritable (a directory in its place), the claim fine: the
# import happens and ownership cannot be recorded -- the original F2 path.
: > "$EXPORTED_LOG"; rm -f "$STATE/rep.imported-by-us"; mkdir "$STATE/rep.imported-by-us"
: > "$IMPORTED_LOG"
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
check "F2: an import whose ownership cannot be recorded is NOT success" "2" "$rc"
has "will not proceed" "$out" && ok "F2: ...and says why it stops (marker)" || bad "F2: ...and says why it stops (marker)" "$out"
check "F2: ...and the pool it imported is exported again" "rotpool" "$(cat "$EXPORTED_LOG")"
has "as it was before this run" "$out" && ok "F2: ...and says the machine was put back" || bad "F2: ...and says the machine was put back" "$out"

# ...and when the compensating export ALSO fails, the disk must not be pulled.
: > "$EXPORTED_LOG"
EXPORT_FAILS=1
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
check "F2: ...and if it cannot be exported either, still nonzero" "2" "$rc"
has "DO NOT UNPLUG" "$out" && ok "F2: ...carrying DO NOT UNPLUG" || bad "F2: ...carrying DO NOT UNPLUG" "$out"
EXPORT_FAILS=""
rmdir "$STATE/rep.imported-by-us"; rm -f "$STATE"/rep.running

# ---------------------------------------------------------------------------
# G. THE GENERATED LINE, RUN WHOLE
#
# Everything above tests the gate. Nothing above tested the CRON LINE the
# generator wraps around it, and that gap hid two defects that a passing suite
# happily shipped:
#
#   * the bracket was emitted as a bare `if ...; fi; detach` sequence into a
#     slot job_cron_line builds for ONE command (`CMD 2>"$e"; rc=$?`), so both
#     halves of the wrapper bound to `detach` alone. The engine's stderr missed
#     the log and went to cron's own stderr, and a failed transfer reported
#     success. Measured on pve0: engine rc=1, line rc=0;
#   * the gate was handed the LANDING path, which the engine creates, so a
#     freshly prepared disk was refused as the wrong medium on its first sync.
#
# So this section renders the real line with the real generator and RUNS it,
# stubbing only the gate and the engine so their statuses can be dictated.
# ---------------------------------------------------------------------------
GEN="${GEN:-$REPO/gen-cron.sh}"
STUB="$TMPD/stubrepo"; mkdir -p "$STUB"
cat > "$STUB/zfs-media-gate.sh" <<'SG'
#!/bin/bash
case "$1" in
  attach) echo "GATE-ATTACH" >&2; exit "${STUB_ATTACH_RC:-0}" ;;
  detach) echo "GATE-DETACH" >&2; exit "${STUB_DETACH_RC:-0}" ;;
esac
exit 0
SG
cat > "$STUB/snapsend.sh" <<'SE'
#!/bin/bash
echo "ENGINE-RAN" >&2
exit "${STUB_ENGINE_RC:-0}"
SE
# A local copy onto the medium runs on snapget.sh since 2026-10-20 (gen-cron.sh
# emit_send) -- the same fake engine under its name.
cp "$STUB/snapsend.sh" "$STUB/snapget.sh"
cat > "$STUB/notify.sh" <<'SN'
#!/bin/bash
echo "NOTIFIED" >> "$NOTIFY_LOG"
SN
# The REAL envelope, beside the stubs. Since 2026-08-30 the generated line
# calls $REPO_DIR/zfs-job.sh instead of carrying 336 characters of inline
# echo/mktemp/notify, so a harness that stubs everything BUT that is testing a
# line it has made unrunnable. Copying the real one means these cases exercise
# the envelope as cron does, with only the gate and the engine faked.
cp "$REPO/zfs-job.sh" "$STUB/zfs-job.sh"
chmod +x "$STUB"/*.sh

cat > "$TMPD/media.conf" <<'MC'
[defaults]
	host_label = lab

[template:hourly]
	send_schedule  = 5 * * * *
	prefix         = automated_hourly_
	notify_word    = replica
	prune_schedule = 35 * * * *
	pattern        = automated_hourly
	keep           = 24

[dataset:tank/a]
	use_template = hourly
	notify       = a
	dst          = rotpool/replica
	media        = removable
MC

BLOCKOUT="$(REPO_DIR="$STUB" CRON_LOG="$TMPD/cron.log" NOTIFY_SCRIPT="$STUB/notify.sh" \
           bash "$GEN" -c "$TMPD/media.conf" 2>&1)"
CRONOUT="$(printf '%s\n' "$BLOCKOUT" | grep 'zfs-media-gate.sh attach' | head -1)"
[ -n "$CRONOUT" ] && ok "G: the generator emits a bracketed line for media=removable" \
                  || bad "G: the generator emits a bracketed line for media=removable"

# The gate is handed the BASE the admin prepares, never the leaf the engine makes.
# The needle carries no leading dashes: `has` is a plain case-glob, not getopt,
# and the first cut of this passed "--" as the needle, matching every time.
has "dataset rotpool/replica;" "$CRONOUT" \
    && ok "G: THE GATE CHECKS THE BASE, NOT THE LANDING PATH" \
    || bad "G: THE GATE CHECKS THE BASE, NOT THE LANDING PATH" "$CRONOUT"

# Strip the five schedule fields; what is left is exactly what cron runs.
LINE="$(printf '%s\n' "$CRONOUT" | sed -E 's/^([^ ]+ ){5}//')"

# Sets LINE_RC and LINE_LOG in the caller.
runline() {   # <attach rc> <engine rc> <detach rc>
    : > "$TMPD/cron.log"; : > "$TMPD/notify.log"
    STUB_ATTACH_RC="$1" STUB_ENGINE_RC="$2" STUB_DETACH_RC="$3" \
    NOTIFY_LOG="$TMPD/notify.log" bash -c "$LINE" >/dev/null 2>&1
    LINE_LOG="$(cat "$TMPD/cron.log" 2>/dev/null)"
    LINE_NOTIFIED="$(cat "$TMPD/notify.log" 2>/dev/null)"
    # NOT the shell's exit status. The wrapper ends in `rm -f "$e"`, so the
    # line itself always exits 0 and cron's own status is meaningless here --
    # what decides whether anyone is told is the `rc` job_cron_line captures
    # from the command and writes into the log. Asserting $? instead was this
    # section's first mistake, and it made all four cases look identical.
    LINE_RC="$(printf '%s' "$LINE_LOG" | grep -o 'rc=[0-9][0-9]*' | tail -1 | cut -d= -f2)"
}

# 1. THE DISK IS IN A SAFE. The one silence this field exists to buy.
runline 1 0 0
check "G1: disk away -> the job records success" "0" "$LINE_RC"
check "G1: ...and nobody is mailed" "" "$LINE_NOTIFIED"

# 2. THE DISK IS IN AND THE TRANSFER FAILED. This must NOT be silent -- it is
#    the defect the live run found: engine 1, line 0.
runline 0 1 0
check "G2: THE ENGINE'S FAILURE IS THE LINE'S FAILURE" "1" "$LINE_RC"
has "ENGINE-RAN" "$LINE_LOG" && ok "G2: ...and the engine's stderr reached the job log" \
                             || bad "G2: ...and the engine's stderr reached the job log" "$LINE_LOG"
[ -n "$LINE_NOTIFIED" ] && ok "G2: ...and somebody is mailed" \
                        || bad "G2: ...and somebody is mailed"

# 3. THE WRONG DISK IS IN THE SLOT. Not an absent medium; it alerts.
runline 2 0 0
check "G3: the wrong medium alerts rather than skipping" "2" "$LINE_RC"

# 4. THE TRANSFER WORKED BUT THE POOL WOULD NOT EXPORT. DO NOT UNPLUG.
runline 0 0 2
check "G4: a stuck export is reported, not swallowed" "2" "$LINE_RC"

# 5. Everything worked.
runline 0 0 0
check "G5: a clean run is clean" "0" "$LINE_RC"

# ---------------------------------------------------------------------------
# H. THE ANCHOR AND THE THING THAT PRUNES IT
#
# `record_send_bookmark` leaves one tgt-<hash> bookmark on the SOURCE. For a
# removable replica that bookmark is the entire feature: after the collector's
# retention has eaten the last common snapshot, it is the only thing left
# anchoring an incremental send, and the media lab measured exactly that.
#
# -B exists to prune bookmarks nobody refreshed. A disk in a safe is refreshed
# only when it is plugged in, so to -B a quarterly medium and a decommissioned
# VM look identical. Two things had to be true and neither was:
#
#   * a pause must stop it -- bookmark prune was the ONE prune shape that never
#     emitted -L, so the shape that destroys anchors was the shape that ignored
#     the pause. Its tuple gained pair_label and three readers were left one
#     name short, which does not fail: `read` puts the remainder in the LAST
#     name, so the label was glued onto ssh_flags and rendered as a port;
#   * the generator must SAY when a prune scope covers a removable source. It
#     warns; it does not refuse and does not silently exclude, because which
#     disks rotate how often is the administrator's fact, not the generator's.
# ---------------------------------------------------------------------------
mkconf() {   # <file> <media|-> <bm-scope> <bm-pattern> <recursive 0|1> <pair_label|->
    {
        printf '[defaults]\n\thost_label = lab\n\n'
        printf '[template:hourly]\n\tsend_schedule  = 5 * * * *\n'
        printf '\tprefix         = automated_hourly_\n\tnotify_word    = snapshot\n'
        printf '\tprune_schedule = 35 * * * *\n\tpattern        = automated_hourly\n\tkeep           = 24\n\n'
        printf '[dataset:tank/a]\n\tuse_template = hourly\n\tnotify       = a\n'
        printf '\tdst          = rotpool/replica\n'
        [ "$2" != "-" ] && printf '\tmedia        = %s\n' "$2"
        [ "$6" != "-" ] && printf '\tpair_label   = %s\n' "$6"
        printf '\n[prune-bookmarks:%s]\n\tschedule   = 45 4 * * *\n\tage        = -d30\n' "$3"
        printf '\tpattern    = %s\n\tnotify     = bookmarks\n\tssh_flags  = -p 2222\n' "$4"
        [ "$5" = "1" ] && printf '\trecursive  = yes\n'
        [ "$6" != "-" ] && printf '\tpair_label = %s\n' "$6"
    } > "$1"
}
gen() {   # <conf> -> stdout in GEN_OUT, stderr in GEN_ERR
    GEN_OUT="$(env -u REPO_DIR -u NOTIFY_SCRIPT -u WARN_SCRIPT -u DIGEST_SCRIPT \
                   -u CRON_LOG -u DIGEST_SCHEDULE bash "$GEN" -c "$1" 2>"$TMPD/gen.err")"
    GEN_ERR="$(cat "$TMPD/gen.err")"
}
warned() { case "$GEN_ERR" in *"the source of a replica onto REMOVABLE media"*) return 0 ;; *) return 1 ;; esac; }

# H1. The collision itself.
mkconf "$TMPD/h1.conf" removable tank/a "tgt-" 0 -
gen "$TMPD/h1.conf"
warned && ok "H1: A PRUNE SCOPE OVER A REMOVABLE SOURCE IS REPORTED" \
        || bad "H1: A PRUNE SCOPE OVER A REMOVABLE SOURCE IS REPORTED" "$GEN_ERR"
case "$GEN_ERR" in
    *"FULL re-seed"*) ok "H1: ...naming the consequence, not just the overlap" ;;
    *) bad "H1: ...naming the consequence, not just the overlap" "$GEN_ERR" ;;
esac
case "$GEN_ERR" in
    *"nothing has been excluded for you"*) ok "H1: ...and saying it decided nothing on the admin's behalf" ;;
    *) bad "H1: ...and saying it decided nothing on the admin's behalf" "$GEN_ERR" ;;
esac
[ -n "$GEN_OUT" ] && ok "H1: ...and the config is still generated -- a warning, not a refusal" \
                  || bad "H1: ...and the config is still generated -- a warning, not a refusal"

# H2/H3/H4. THE NEGATIVE SIDE. A guard that only ever fires is not a guard.
mkconf "$TMPD/h2.conf" - tank/a "tgt-" 0 -
gen "$TMPD/h2.conf"
warned && bad "H2: an ordinary target is NOT warned about" "$GEN_ERR" \
       || ok "H2: an ordinary target is NOT warned about"

mkconf "$TMPD/h3.conf" removable tank/a "automated_" 0 -
gen "$TMPD/h3.conf"
warned && bad "H3: a pattern that cannot match tgt- is NOT warned about" "$GEN_ERR" \
       || ok "H3: a pattern that cannot match tgt- is NOT warned about"

mkconf "$TMPD/h4.conf" removable tank "tgt-" 0 -
gen "$TMPD/h4.conf"
warned && bad "H4: a PARENT scope without recursive does not reach the child" "$GEN_ERR" \
       || ok "H4: a PARENT scope without recursive does not reach the child"

# #Z20261222-1: a medium's anchor is med-<pool GUID>-<tag>. "tgt-" now reaches only the
# anchors made before (said as such); a pattern that can match med- is said as the danger.
gen "$TMPD/h1.conf"
case "$GEN_ERR" in
    *"a tgt- anchor made before anchors were per disk"*) ok "Z1: pattern tgt- -- the warning names the old anchors only" ;;
    *) bad "Z1: pattern tgt- -- the warning names the old anchors only" "$GEN_ERR" ;;
esac
mkconf "$TMPD/z1m.conf" removable tank/a "med-" 0 -
gen "$TMPD/z1m.conf"
case "$GEN_ERR" in
    *"med- anchor bookmark each disk of that replica depends on"*) ok "Z1: pattern med- -- warned about the disks' own anchors" ;;
    *) bad "Z1: pattern med- -- warned about the disks' own anchors" "$GEN_ERR" ;;
esac
mkconf "$TMPD/z1e.conf" removable tank/a "m" 0 -
gen "$TMPD/z1e.conf"
warned && ok "Z1: a pattern that is a prefix of med- is warned about" \
       || bad "Z1: a pattern that is a prefix of med- is warned about" "$GEN_ERR"

# H5. ...but with recursive it does, and that is the shape a real config uses.
mkconf "$TMPD/h5.conf" removable tank "tgt-" 1 -
gen "$TMPD/h5.conf"
warned && ok "H5: a recursive parent scope DOES reach the child" \
        || bad "H5: a recursive parent scope DOES reach the child" "$GEN_ERR"

# H6/H7. The tuple readers. Measured on the rendered line, because that is where
# the glued field showed itself: `-p 2222relacja1` as a port.
mkconf "$TMPD/h6.conf" removable tank/a "tgt-" 0 relacja1
gen "$TMPD/h6.conf"
BMLINE="$(printf '%s\n' "$GEN_OUT" | grep -o 'delsnaps\.sh -B[^|]*' | head -1)"
case "$BMLINE" in
    *"-L relacja1"*) ok "H6: BOOKMARK PRUNE CARRIES -L, SO THE PAUSE REACHES IT" ;;
    *) bad "H6: BOOKMARK PRUNE CARRIES -L, SO THE PAUSE REACHES IT" "$BMLINE" ;;
esac
case "$BMLINE" in
    *"-p 2222 "*) ok "H7: ...and ssh_flags survive intact, with no field glued on" ;;
    *) bad "H7: ...and ssh_flags survive intact, with no field glued on" "$BMLINE" ;;
esac

# ---------------------------------------------------------------------------
# I. REV-20260829-124 F1 -- THE INTERRUPTED RUN
#
# Every case above looks at one run in isolation. This one is a LIFECYCLE: our
# attach succeeds, the run dies before detach (kill, reboot, overlapping retry),
# and a later run finds the pool already imported.
#
# `attach` used to open its already-imported branch with `rm -f "$OURS"`, on the
# reasoning that a pool already imported was somebody else's decision. True
# exactly once -- when we never imported it. After our OWN interrupted run the
# marker is the only fact saying the pool is ours to put away, and deleting it
# turned a package-owned import into an apparently foreign one: the following
# detach reported success without exporting, and so did every retry after it.
# The disk stayed live indefinitely while the job said it was safe to unplug.
# ---------------------------------------------------------------------------
: > "$EXPORTED_LOG"; : > "$IMPORTED_LOG"
rm -f "$STATE/rep.imported-by-us" 2>/dev/null || :
POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica"; POOL_GUID=11111111

# 1. our attach, which imports it and takes ownership
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
check "I: our attach imports it" "0" "$rc"
[ -f "$STATE/rep.imported-by-us" ] && ok "I: ...and records ownership" || bad "I: ...and records ownership"

# 2. ...and now the run DIES. No detach. The pool stays imported.
POOLS="hdd rotpool"; IMPORTABLE=""

# 3. the retry finds it imported. The marker must survive.
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
check "I: the retry's attach still exits 0" "0" "$rc"
[ -f "$STATE/rep.imported-by-us" ] \
    && ok "I1: THE OWNERSHIP MARKER SURVIVES THE RETRY" \
    || bad "I1: THE OWNERSHIP MARKER SURVIVES THE RETRY"
has "interrupted before it could export" "$out" \
    && ok "I2: ...and the run says WHY it still owns it" \
    || bad "I2: ...and the run says WHY it still owns it" "$out"

# 4. and this time detach must actually export.
: > "$EXPORTED_LOG"
out="$(g detach rotpool rep)"; rc=$?
check "I: the retry's detach exits 0" "0" "$rc"
check "I3: THE POOL IS EXPORTED, NOT LEFT LIVE" "rotpool" "$(cat "$EXPORTED_LOG")"
[ -f "$STATE/rep.imported-by-us" ] \
    && bad "I4: ...and the marker is cleared only AFTER that export" "marker still there" \
    || ok "I4: ...and the marker is cleared only AFTER that export"

# 5. THE OTHER SIDE. A foreign import with no marker of ours is still foreign.
: > "$EXPORTED_LOG"
rm -f "$STATE/rep.imported-by-us" 2>/dev/null || :
POOLS="hdd rotpool"; IMPORTABLE=""
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
check "I5: a foreign import is still recognised as foreign" "0" "$rc"
has "ALREADY imported" "$out" && ok "I5: ...and says so" || bad "I5: ...and says so" "$out"
out="$(g detach rotpool rep)"; rc=$?
check "I5: AND IS STILL NOT EXPORTED" "" "$(cat "$EXPORTED_LOG")"

# 6. A marker we cannot match to the pool in the slot. Rotated media share a
#    name, so this is a DIFFERENT disk while we still owe an export on another.
#    Fail closed: exporting would hit the wrong disk, and clearing the marker
#    would throw away the only record that an export is owed.
: > "$EXPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool"; POOL_GUID=11111111
g attach rotpool rep --dataset rotpool/replica >/dev/null 2>&1
POOLS="hdd rotpool"; IMPORTABLE=""; POOL_GUID=99999999    # a different disk, same name
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
check "I6: AN UNMATCHABLE MARKER FAILS CLOSED" "2" "$rc"
check "I6: ...exporting nothing" "" "$(cat "$EXPORTED_LOG")"
[ -f "$STATE/rep.imported-by-us" ] \
    && ok "I6: ...and keeping the evidence that an export is still owed" \
    || bad "I6: ...and keeping the evidence that an export is still owed"

# I7. THE HALF THAT WAS MISSING, and the reviewer was right that its absence made
#     I6 prove less than it looked like it proved.
#
#     `detach` runs OUTSIDE the generated bracket's `if` -- deliberately, so a
#     failed transfer still puts the pool back. So the run does not stop at
#     attach's refusal: detach executes two statements later, on the very medium
#     attach just refused. It used to ask only whether the marker FILE existed,
#     and would therefore export that wrong disk and delete the marker recording
#     what we still owe an export on. The refusal was undone by the next line.
#
#     Driven through the REAL gate, both verbs, with the wrong medium still in
#     the slot -- not through the bracket's stubs, which cannot show an export
#     that should not have happened.
: > "$EXPORTED_LOG"
out="$(g detach rotpool rep)"; rc=$?
check "I7: DETACH REFUSES THE MEDIUM ATTACH JUST REFUSED" "2" "$rc"
check "I7: ...AND EXPORTS NOTHING" "" "$(cat "$EXPORTED_LOG")"
[ -f "$STATE/rep.imported-by-us" ] \
    && ok "I7: ...and the ownership marker SURVIVES the refusal" \
    || bad "I7: ...and the ownership marker SURVIVES the refusal" "it was deleted"
has "does not match the pool currently imported" "$out" \
    && ok "I7: ...saying which guid it holds and which it found" \
    || bad "I7: ...saying which guid it holds and which it found" "$out"

# I8. The medium was pulled while we still held it. Nothing can be exported --
#     the pool went with the disk -- but an unclean removal is exactly the event
#     that can leave that copy needing a scrub, and nothing else would mention
#     it. The marker is still cleared, or every later run would fail closed for
#     a disk that no longer exists.
: > "$EXPORTED_LOG"
POOLS="hdd"; IMPORTABLE=""; POOL_GUID=11111111
printf 'pool=rotpool\nguid=11111111\n' > "$STATE/rep.imported-by-us"
out="$(g detach rotpool rep)"; rc=$?
check "I8: a medium pulled while held is not an error" "0" "$rc"
has "removed without a detach" "$out" \
    && ok "I8: ...but it IS said out loud" \
    || bad "I8: ...but it IS said out loud" "$out"
[ -f "$STATE/rep.imported-by-us" ] \
    && bad "I8: ...and the marker is cleared, or every later run fails closed" "still there" \
    || ok "I8: ...and the marker is cleared, or every later run fails closed"

rm -f "$STATE/rep.imported-by-us" 2>/dev/null || :
POOL_GUID=11111111

# ---------------------------------------------------------------------------
# J. WHAT A MEDIUM PULLED MID-RUN DOES, and why detach must be bounded
#
# Measured on pve9, 2026-08-29, by actually pulling the device out from under a
# running kernel (`echo 1 > /sys/block/sdX/device/delete`, which is as close to a
# yanked cable as a VM gets):
#
#   * pulled between runs, pool exported     no harm
#   * pulled with the pool imported, idle    `zpool export` sat in
#                                            uninterruptible sleep for ELEVEN
#                                            MINUTES, unkillable; re-inserting
#                                            the disk did not free it, because
#                                            the kernel gave it a NEW device node
#   * pulled DURING a 300 MB write           the whole HOST went unreachable and
#                                            needed a hard reset
#
# The third is arithmetic, not fragility: zfs_txg_timeout was 5s and
# zfs_dirty_data_max 393 MB on that host, so the entire payload was in RAM with
# nowhere to go when the vdev vanished.
#
# What makes the second one a PACKAGE problem rather than a ZFS one: `detach`
# runs OUTSIDE the generated bracket's `if`, so a cron job that meets it hangs
# forever -- holding its flock, refusing every later run as contended, and never
# alerting, because a job that never exits never reports a status.
# ---------------------------------------------------------------------------
: > "$EXPORTED_LOG"
POOLS="hdd rotpool"; IMPORTABLE=""; DATASETS="hdd rotpool/replica"; POOL_GUID=11111111
printf 'pool=rotpool\nguid=11111111\n' > "$STATE/rep.imported-by-us"
EXPORT_HANGS=1
out="$(MEDIA_EXPORT_TIMEOUT=1 g detach rotpool rep)"; rc=$?
EXPORT_HANGS=""
check "J1: AN EXPORT THAT NEVER RETURNS IS ABANDONED, NOT WAITED ON" "2" "$rc"
has "DO NOT UNPLUG" "$out" && ok "J1: ...still saying DO NOT UNPLUG" \
                           || bad "J1: ...still saying DO NOT UNPLUG" "$out"
has "did not finish within" "$out" && ok "J1: ...and that it was a timeout, not a refusal" \
                                   || bad "J1: ...and that it was a timeout, not a refusal" "$out"
has "pulled DURING a run" "$out" && ok "J1: ...naming the cause an operator can act on" \
                                 || bad "J1: ...naming the cause an operator can act on" "$out"
rm -f "$STATE/rep.imported-by-us" 2>/dev/null || :

# J2. failmode. Warned on import, never rewritten: it is a property of the
#     administrator's pool, and silently changing how someone else's data behaves
#     under failure is not this tool's call.
: > "$EXPORTED_LOG"; : > "$IMPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool"; POOL_FAILMODE=wait
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
check "J2: a wait-failmode medium still imports" "0" "$rc"
has "failmode=wait" "$out" && ok "J2: ...but the foot-gun is named" \
                           || bad "J2: ...but the foot-gun is named" "$out"
has "zpool set failmode=continue" "$out" && ok "J2: ...with the command that changes it" \
                                         || bad "J2: ...with the command that changes it" "$out"
POOLS="hdd rotpool"; IMPORTABLE=""
g detach rotpool rep >/dev/null 2>&1

# J3. THE NEGATIVE SIDE. A pool already set to continue is not nagged about it.
: > "$IMPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool"; POOL_FAILMODE=continue
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
has "failmode=wait" "$out" && bad "J3: a pool already on continue is NOT nagged" "$out" \
                           || ok "J3: a pool already on continue is NOT nagged"
POOLS="hdd rotpool"; IMPORTABLE=""
g detach rotpool rep >/dev/null 2>&1
POOL_FAILMODE=""

# K. THE SENTENCE FOR THE PERSON STANDING AT THE MACHINE.
#
# Nothing in software can make a surprise removal safe -- the lab spent three
# host resets establishing that, and upstream OpenZFS has open issues for it.
# What CAN be done is to say which side of the window you are on, in words, so
# that "is it safe to pull this?" has an answer that is not a guess.
: > "$EXPORTED_LOG"
POOLS="hdd rotpool"; IMPORTABLE=""; DATASETS="hdd rotpool/replica"
out="$(g status rotpool rep --dataset rotpool/replica)"
has "DO NOT UNPLUG" "$out" && ok "K: an IMPORTED medium says DO NOT UNPLUG" \
                           || bad "K: an IMPORTED medium says DO NOT UNPLUG" "$out"
has "hang this host" "$out" && ok "K: ...and what pulling it now would cost" \
                            || bad "K: ...and what pulling it now would cost" "$out"
POOLS="hdd"; IMPORTABLE="rotpool"
out="$(g status rotpool rep --dataset rotpool/replica)"
has "SAFE TO UNPLUG" "$out" && ok "K: A MEDIUM WHOSE POOL IS NOT IMPORTED SAYS SAFE TO UNPLUG" \
                            || bad "K: A MEDIUM WHOSE POOL IS NOT IMPORTED SAYS SAFE TO UNPLUG" "$out"
has "DO NOT UNPLUG" "$out" && bad "K: ...and does NOT also say the opposite" "$out" \
                           || ok "K: ...and does NOT also say the opposite"

# ---------------------------------------------------------------------------
# L. SHORTENING THE WINDOW -- but only on a fact about THIS medium
#
# The window in which pulling a disk can hang the host is exactly the window in
# which its pool is imported, so a run with nothing to send should not open one.
# The first cut of this asked only whether the SOURCE was quiet and skipped on
# that alone -- and REV-20260829-126 F1 showed what that costs in the shape this
# feature exists for, rotation:
#
#   medium A is synced through replica_s1 and carried off;
#   medium B is inserted and takes the source to replica_s2;
#   the source goes quiet, so written@replica_s2 is zero;
#   medium A comes back -- and was skipped, for ever, while still at s1.
#
# A quiet source is necessary and not sufficient. The fast path now also needs
# the disk in the slot to BE the one a verified transfer recorded, and that
# record to still name the newest snapshot of the family. Everything else fails
# open to the engine.
# ---------------------------------------------------------------------------
SYNCFILE="$STATE/rep.synced"
POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica tank/src tank/src/a"
SRC_TREE="tank/src tank/src/a"; SRC_SNAP="replica_s2"; SRC_WRITTEN=0; POOL_GUID=11111111

# L1. THE OPTIMISATION ITSELF: a medium independently proved current.
: > "$IMPORTED_LOG"
printf 'guid=11111111\nsnap:tank/src=replica_s2\n' > "$SYNCFILE"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
check "L1: a medium proved current is skipped" "1" "$rc"
check "L1: AND IS NEVER IMPORTED" "" "$(cat "$IMPORTED_LOG")"
has "already current for every source" "$out" && ok "L1: ...saying the medium is current for every source" \
                           || bad "L1: ...saying the medium is current for every source" "$out"
has "tank/src" "$out" && ok "L1: ...and naming them, so the log says WHAT was proved" \
                      || bad "L1: ...and naming them, so the log says WHAT was proved" "$out"
has "pulled safely" "$out" && ok "L1: ...and why leaving it alone is worth doing" \
                           || bad "L1: ...and why leaving it alone is worth doing" "$out"

# L2. THE FINDING. Rotation: this disk is the one recorded, but the family has
#     moved on since it was last here. It is BEHIND and must be brought up.
: > "$IMPORTED_LOG"
printf 'guid=11111111\nsnap:tank/src=replica_s1\n' > "$SYNCFILE"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
check "L2: A ROTATED MEDIUM BEHIND THE FAMILY IS IMPORTED, NOT SKIPPED" "0" "$rc"
check "L2: ...and it really was imported" "rotpool" "$(cat "$IMPORTED_LOG")"
has "it is behind" "$out" && ok "L2: ...saying it is behind, and by what" \
                          || bad "L2: ...saying it is behind, and by what" "$out"
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
POOLS="hdd"; IMPORTABLE="rotpool"

# L3. The other rotation half: the right snapshot, but a DIFFERENT disk in the
#     slot. Two media of one pool name is the normal rotated shape.
: > "$IMPORTED_LOG"
printf 'guid=99999999\nsnap:tank/src=replica_s2\n' > "$SYNCFILE"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
check "L3: A DIFFERENT DISK OF THE SAME POOL NAME IS IMPORTED" "0" "$rc"
has "NOT the one this record describes" "$out" && ok "L3: ...saying both guids" \
                                               || bad "L3: ...saying both guids" "$out"
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
POOLS="hdd"; IMPORTABLE="rotpool"

# L4/L5/L6. EVERY OTHER SHAPE FAILS OPEN. Absent, unreadable, and a source that
#     is not quiet -- none of them may ever read as "current".
: > "$IMPORTED_LOG"; rm -f "$SYNCFILE"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
check "L4: no record at all -> imported" "0" "$rc"
has "no record of what" "$out" && ok "L4: ...and says the record is missing" \
                               || bad "L4: ...and says the record is missing" "$out"
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
POOLS="hdd"; IMPORTABLE="rotpool"

: > "$IMPORTED_LOG"
printf 'garbage\n' > "$SYNCFILE"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
check "L5: an unreadable record -> imported" "0" "$rc"
has "unreadable" "$out" && ok "L5: ...and says so" || bad "L5: ...and says so" "$out"
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
POOLS="hdd"; IMPORTABLE="rotpool"

: > "$IMPORTED_LOG"
printf 'guid=11111111\nsnap:tank/src=replica_s2\n' > "$SYNCFILE"
SRC_WRITTEN=4096
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
check "L6: source not quiet -> imported even with a current record" "0" "$rc"
SRC_WRITTEN=0
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
POOLS="hdd"; IMPORTABLE="rotpool"

# L7. Without --source/--prefix the check does not run at all: opt-in, and every
#     existing caller keeps its behaviour byte for byte.
: > "$IMPORTED_LOG"
out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
check "L7: no --source given -> the check does not run" "0" "$rc"
check "L7: ...and the medium is imported as before" "rotpool" "$(cat "$IMPORTED_LOG")"
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1

# L8. THE RECORD ADVANCES ONLY AFTER A VERIFIED TRANSFER, and is written while
#     the pool is still imported -- the only moment its guid can be read.
POOLS="hdd"; IMPORTABLE="rotpool"; POOL_GUID=11111111
rm -f "$SYNCFILE" "$STATE/rep.imported-by-us"
g attach rotpool rep --dataset rotpool/replica >/dev/null 2>&1
POOLS="hdd rotpool"; IMPORTABLE=""
g detach rotpool rep --source tank/src --prefix replica_ --engine-rc 1 >/dev/null 2>&1
[ -f "$SYNCFILE" ] && bad "L8: A FAILED TRANSFER DOES NOT ADVANCE THE RECORD" "it was written" \
                   || ok "L8: A FAILED TRANSFER DOES NOT ADVANCE THE RECORD"

POOLS="hdd"; IMPORTABLE="rotpool"
g attach rotpool rep --dataset rotpool/replica >/dev/null 2>&1
POOLS="hdd rotpool"; IMPORTABLE=""
g detach rotpool rep --source tank/src --prefix replica_ --engine-rc 0 >/dev/null 2>&1
if [ -f "$SYNCFILE" ] && grep -q '^guid=11111111$' "$SYNCFILE" && grep -q '^snap:tank/src=replica_s2$' "$SYNCFILE"; then
    ok "L8: a verified transfer records this medium's guid AND what it now holds"
else
    bad "L8: a verified transfer records this medium's guid AND what it now holds" "$(cat "$SYNCFILE" 2>/dev/null)"
fi
rm -f "$SYNCFILE" "$STATE/rep.imported-by-us"

# L8f. A MEDIUM FOUND IMPORTED (campaign 2026-10-22, pve10): a disk left attached and imported
#      -- the lab's file pools are the same -- got its copies and the record never advanced
#      (written only on the export path): F6 "Kopia z: brak", the age monitor warning for ever.
#      Not ours: still NOT exported, but a verified transfer records it; a failed one does not.
: > "$EXPORTED_LOG"; rm -f "$SYNCFILE" "$STATE/rep.current" "$STATE/rep.imported-by-us"
POOLS="hdd rotpool"; IMPORTABLE=""
g attach rotpool rep --dataset rotpool/replica >/dev/null 2>&1
g detach rotpool rep --source tank/src --prefix replica_ --engine-rc 1 >/dev/null 2>&1
[ -f "$SYNCFILE" ] && bad "L8f: a failed transfer on a found medium does not record it" "written" || ok "L8f: a failed transfer on a found medium does not record it"
out="$(g detach rotpool rep --source tank/src --prefix replica_ --engine-rc 0)"
if [ -f "$SYNCFILE" ] && grep -q '^guid=11111111$' "$SYNCFILE" && [ -f "$STATE/rep.current" ] \
   && [ ! -s "$EXPORTED_LOG" ] && has "not this run's call" "$out"; then
    ok "L8f: a verified transfer on a medium found imported records it (guid, current) and still leaves it imported"
else
    bad "L8f: found medium recorded" "$(cat "$SYNCFILE" 2>/dev/null)" "exported: $(cat "$EXPORTED_LOG")" "$out"
fi
# #S3: the copy is also recorded on THAT disk (current=), the one list-replicas shows per disk.
grep -qE '^current=[0-9]+$' "$STATE/rep.disk.11111111" 2>/dev/null \
    && ok "#S3: a verified copy writes current= into the disk's record" \
    || bad "#S3: a verified copy writes current= into the disk's record" "$(cat "$STATE/rep.disk.11111111" 2>/dev/null)"
rm -f "$SYNCFILE" "$STATE/rep.current" "$STATE/rep.imported-by-us"

# L8c. A CONTAINER SOURCE (campaign 2026-10-22, pve10): a whole-pool replica names hdd/backups,
#      which has no snapshot of its own. The skip record stays all-or-nothing (not written),
#      but the copy itself marks the medium current -- F6 said "brak" for ever before.
rm -f "$SYNCFILE" "$STATE/rep.current" "$STATE/rep.imported-by-us"
POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica tank/src tank/src/a tank/empty"
g attach rotpool rep --dataset rotpool/replica >/dev/null 2>&1
POOLS="hdd rotpool"; IMPORTABLE=""
out="$(SRC_TREE_tank_empty=tank/empty SRC_SNAP_tank_empty= g detach rotpool rep --source tank/src --source tank/empty --prefix - --engine-rc 0)"
# U187 (Site-C 2026-11-11): a passive replica never skips, so the missing skip record
# is no failure and gets no "could not record" note -- every good run printed one.
if [ -e "$STATE/rep.current" ] && [ ! -f "$SYNCFILE" ] && ! has "could not record" "$out"; then
    ok "L8c: a source with no snapshot of its own -- no skip record (all-or-nothing), the medium marked current, and a passive replica says nothing about a record it never uses (U187)"
else
    bad "L8c: container source" "current: $(ls "$STATE")" "$(cat "$SYNCFILE" 2>/dev/null)" "$out"
fi
rm -f "$SYNCFILE" "$STATE/rep.current" "$STATE/rep.imported-by-us"
# L8c2. The same container source on an OWN-family replica: there the record is what a
#       later run skips on, so its absence is still said (control for L8c).
POOLS="hdd"; IMPORTABLE="rotpool"
g attach rotpool rep --dataset rotpool/replica >/dev/null 2>&1
POOLS="hdd rotpool"; IMPORTABLE=""
out="$(SRC_TREE_tank_empty=tank/empty SRC_SNAP_tank_empty= g detach rotpool rep --source tank/src --source tank/empty --prefix replica_ --engine-rc 0)"
if [ -e "$STATE/rep.current" ] && [ ! -f "$SYNCFILE" ] && has "could not record" "$out"; then
    ok "L8c2: an own-family replica that cannot write its skip record still says so (control for L8c)"
else
    bad "L8c2: own-family container source" "current: $(ls "$STATE")" "$(cat "$SYNCFILE" 2>/dev/null)" "$out"
fi
rm -f "$SYNCFILE" "$STATE/rep.current" "$STATE/rep.imported-by-us"
DATASETS="hdd rotpool/replica tank/src tank/src/a"

# L8p. A PASSIVE replica (owner note 20, 2026-10-08) has no family of its own:
#      --prefix - means ANY snapshot. The record and the "current" marker must
#      advance exactly as with a prefix -- without them F6 says "brak kopii" for
#      ever and the age monitor goes red on a medium that is current.
rm -f "$STATE/rep.current"
POOLS="hdd"; IMPORTABLE="rotpool"
g attach rotpool rep --dataset rotpool/replica >/dev/null 2>&1
POOLS="hdd rotpool"; IMPORTABLE=""
g detach rotpool rep --source tank/src --prefix - --engine-rc 0 >/dev/null 2>&1
if [ -f "$SYNCFILE" ] && grep -q '^guid=11111111$' "$SYNCFILE" && grep -q '^snap:tank/src=replica_s2$' "$SYNCFILE" \
   && [ -e "$STATE/rep.current" ]; then
    ok "L8p: --prefix - (passive replica) records the medium and marks it current, from the newest snapshot of ANY family"
else
    bad "L8p: --prefix - records the medium" "$(cat "$SYNCFILE" 2>/dev/null)" "$(ls "$STATE")"
fi
# L8q. ...but a passive replica NEVER takes the no-work fast path. With the record
#      just written (the medium proved current for the root's newest snapshot) and
#      every source quiet, an own-family replica skips (L1's case); a passive one
#      must import and run -- its children's new snapshots are received ones, which
#      the quiet test cannot see. Control: the same state with --prefix replica_ skips.
POOLS="hdd"; IMPORTABLE="rotpool"; : > "$IMPORTED_LOG"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc_own=$?
POOLS="hdd"; IMPORTABLE="rotpool"; : > "$IMPORTED_LOG"; rm -f "$STATE/rep.imported-by-us"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix -)"; rc_pas=$?
if [ "$rc_own" = 1 ] && [ "$rc_pas" = 0 ] && grep -qx rotpool "$IMPORTED_LOG"; then
    ok "L8q: a passive replica (--prefix -) never skips as 'already current' -- it imports and runs; control: --prefix replica_ skips"
else
    bad "L8q: passive fast path" "own rc=$rc_own (want 1), passive rc=$rc_pas (want 0)" "imported: $(cat "$IMPORTED_LOG")" "$out"
fi
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
rm -f "$SYNCFILE" "$STATE/rep.imported-by-us"
# L8e. #153 (lab 2026-12-06): THE ENGINE'S rc 0 IS NOT A COPY. A source with no snapshot yet
#      makes the engine say "nothing to copy" and succeed; the medium was marked current and
#      the age monitor stayed green on an empty disk. Current needs the medium to hold a
#      snapshot of the family under .../<source> for at least one source (#205; was: every
#      source) -- on the export path
#      (this run imported it) and on the found-imported path alike.
l8e() {   # <name> <want: current|not> <MED_SNAPS> <found: 0|1> <detach args...>
    local n="$1" want="$2" ms="$3" found="$4" out; shift 4
    rm -f "$SYNCFILE" "$STATE/rep.current" "$STATE/rep.imported-by-us"
    if [ "$found" = 1 ]; then POOLS="hdd rotpool"; IMPORTABLE=""; else POOLS="hdd"; IMPORTABLE="rotpool"; fi
    g attach rotpool rep --dataset rotpool/replica >/dev/null 2>&1
    POOLS="hdd rotpool"; IMPORTABLE=""
    out="$(MED_SNAPS="$ms" g detach rotpool rep "$@" --engine-rc 0)"
    if [ "$want" = current ] && [ -e "$STATE/rep.current" ] && ! has "not marking" "$out"; then
        ok "L8e: $n -- marked current"
    elif [ "$want" = not ] && [ ! -e "$STATE/rep.current" ] && [ ! -f "$SYNCFILE" ] && has "not marking 'rotpool' current" "$out"; then
        ok "L8e: $n -- not marked current, no skip record, and the run says why"
    else
        bad "L8e: $n (want $want)" "state: $(ls "$STATE")" "$out"
    fi
}
l8e "empty medium, exported by this run" not "" 0 --source tank/src --prefix replica_
l8e "empty medium, found imported" not "" 1 --source tank/src --prefix replica_
l8e "only another family on the medium" not "rotpool/replica/tank/src@other_1" 0 --source tank/src --prefix replica_
l8e "two sources, neither copied" not "rotpool/replica/tank/srcx@replica_s2" 0 --source tank/src --source tank/other --prefix replica_
l8e "a sibling whose name begins with the source's" not "rotpool/replica/tank/srcx@replica_s2" 0 --source tank/src --prefix replica_
l8e "the family arrived (control)" current "rotpool/replica/tank/src@replica_s2" 0 --source tank/src --prefix replica_
l8e "a container whose child arrived, passive (control)" current "rotpool/replica/tank/empty/a@x_1" 0 --source tank/empty --prefix -
# #205 (A-TASSA 2026-12-08): ONE source copied is enough -- a source with no snapshot of its
# own (an empty rpool/data) left the relationship never current. The source without a copy
# is named; the copied one is not.
rm -f "$SYNCFILE" "$STATE/rep.current" "$STATE/rep.imported-by-us"
POOLS="hdd"; IMPORTABLE="rotpool"; g attach rotpool rep --dataset rotpool/replica >/dev/null 2>&1
POOLS="hdd rotpool"; IMPORTABLE=""
out205="$(MED_SNAPS="rotpool/replica/tank/src@replica_s2" g detach rotpool rep --source tank/src --source tank/other --prefix replica_ --engine-rc 0)"
if [ -e "$STATE/rep.current" ] && has "marking 'rotpool' current, but the medium holds no snapshot '@replica_*' of tank/other --" "$out205" \
   && ! has "not marking" "$out205" && ! has "of tank/src" "$out205"; then
    ok "L8e #205: one of two sources copied -- marked current, the source without a copy named"
else
    bad "L8e #205: one of two sources copied (want current + the missing one named)" "state: $(ls "$STATE")" "$out205"
fi
rm -f "$SYNCFILE" "$STATE/rep.current" "$STATE/rep.imported-by-us"
# L8r. THE DISKS OF A REPLICA BY GUID (P5, owner 2026-10-09: "replika powinna
#      jednoznacznie rozpoznawac dyski po ID ... dysk z innej firmy tez bedzie mial
#      repl"). --guids: a disk in the slot whose pool has the right NAME but another
#      GUID is never imported (rc 2, loud); one on the list imports as before; an
#      imported foreign pool is neither used nor exported. Control: without --guids
#      the same foreign disk imports (name + base, as before P5).
POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica"; : > "$IMPORTED_LOG"; : > "$EXPORTED_LOG"
rm -f "$STATE"/rep.disk.*
out_f="$(POOL_GUID=99999 g attach rotpool rep --dataset rotpool/replica --guids 11111111,22222222)"; rc_f=$?
imp_f="$(cat "$IMPORTED_LOG")"; s3_rf="$(ls "$STATE"/rep.disk.* 2>/dev/null)"
: > "$IMPORTED_LOG"
POOL_GUID=22222222 g attach rotpool rep --dataset rotpool/replica --guids 11111111,22222222 >/dev/null 2>&1; rc_a=$?
imp_a="$(cat "$IMPORTED_LOG")"; s3_ra="$(ls "$STATE"/rep.disk.* 2>/dev/null)"; s3_sa="$(cat "$STATE/rep.disk.22222222" 2>/dev/null)"
POOLS="hdd rotpool"; IMPORTABLE=""; POOL_GUID=22222222 g detach rotpool rep >/dev/null 2>&1
rm -f "$STATE/rep.imported-by-us"; : > "$EXPORTED_LOG"
POOLS="hdd rotpool"; IMPORTABLE=""
out_i="$(POOL_GUID=99999 g attach rotpool rep --dataset rotpool/replica --guids 11111111)"; rc_i=$?
exp_i="$(cat "$EXPORTED_LOG")"; s3_ri="$(ls "$STATE"/rep.disk.99999 2>/dev/null)"
POOLS="hdd"; IMPORTABLE="rotpool"; : > "$IMPORTED_LOG"
POOL_GUID=99999 g attach rotpool rep --dataset rotpool/replica >/dev/null 2>&1; rc_c=$?
imp_c="$(cat "$IMPORTED_LOG")"
POOLS="hdd rotpool"; IMPORTABLE=""; POOL_GUID=99999 g detach rotpool rep >/dev/null 2>&1
rm -f "$STATE/rep.imported-by-us" "$SYNCFILE"
if [ "$rc_f" = 2 ] && [ -z "$imp_f" ] && has "not one of the disks" "$out_f" \
   && [ "$rc_a" = 0 ] && [ "$imp_a" = rotpool ] \
   && [ "$rc_i" = 2 ] && [ -z "$exp_i" ] && has "not one of the disks" "$out_i" \
   && [ "$rc_c" = 0 ] && [ "$imp_c" = rotpool ]; then
    ok "L8r: --guids -- a foreign disk with the replica's pool name is not imported (nor used/exported when imported); a listed one imports; control: no --guids imports by name"
else
    bad "L8r: --guids" "foreign rc=$rc_f imp=[$imp_f]; allowed rc=$rc_a imp=[$imp_a]; imported-foreign rc=$rc_i exp=[$exp_i]; control rc=$rc_c imp=[$imp_c]" "$out_f $out_i"
fi
# #S3: a record per disk is written only for a disk the checks accepted -- the refused one
# (99999, not on --guids) gets none, the listed one (22222222) gets its own, with 'seen'.
if [ -z "$s3_rf" ] && [ -z "$s3_ri" ] && [ "$s3_ra" = "$STATE/rep.disk.22222222" ] \
   && printf '%s\n' "$s3_sa" | grep -qE '^seen=[0-9]+$'; then
    ok "#S3: a disk record only for an accepted disk -- none for the refused GUID, rep.disk.22222222 with seen= for the listed one"
else
    bad "#S3: disk record only for an accepted disk" "refused: [$s3_rf] [$s3_ri]; accepted: [$s3_ra] [$s3_sa]"
fi
rm -f "$STATE"/rep.disk.*
# #Z20261222-2: a run started from a line older than the withdrawal still lists the disk in
# --guids. The mark add-replica left refuses it: not imported, no record -- also when it was
# the only GUID on that line (an emptied list is not "any disk"). Another replica's mark does
# not count, and forget takes the marks away.
wd_try() {   # <guids> -> "rc imported record"
    POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica"; : > "$IMPORTED_LOG"; rm -f "$STATE"/rep.disk.* "$STATE/rep.imported-by-us" "$STATE/rep.running"
    wd_out="$(POOL_GUID=22222222 g attach rotpool rep --dataset rotpool/replica --guids "$1")"; local rc=$?
    wd_got="$rc $(cat "$IMPORTED_LOG") $(ls "$STATE"/rep.disk.* 2>/dev/null | sed 's/.*\.//')"
}
date +%s > "$STATE/rep.withdrawn.22222222"
wd_try 11111111,22222222; check "#Z20261222-2: a withdrawn disk on an old --guids list is not used" "2  " "$wd_got"
has "disk 22222222 was withdrawn from 'rep'" "$wd_out" && ok "#Z20261222-2: ...and the run says why" || bad "#Z20261222-2: ...and the run says why" "$wd_out"
wd_try 22222222; check "#Z20261222-2: ...also when it is the only disk on the list" "2  " "$wd_got"
POOLS="hdd"; IMPORTABLE=""; g forget rotpool rep >/dev/null 2>&1
check "#Z20261222-2: forget removes the mark" "" "$(ls "$STATE"/rep.withdrawn.* 2>/dev/null)"
date +%s > "$STATE/other.withdrawn.22222222"
wd_try 11111111,22222222; check "#Z20261222-2: control -- no mark of this replica, the listed disk is used" "0 rotpool 22222222" "$wd_got"
# A run that began before the withdrawal puts its medium away after it: exported, no record
# comes back. Control: without the mark the same detach writes the record.
for wd_m in rep other; do
    rm -f "$STATE"/*.withdrawn.22222222; wd_try 11111111,22222222; rm -f "$STATE"/rep.disk.*
    date +%s > "$STATE/$wd_m.withdrawn.22222222"; : > "$EXPORTED_LOG"
    POOLS="hdd rotpool"; IMPORTABLE=""; POOL_GUID=22222222 g detach rotpool rep --engine-rc 2 >/dev/null 2>&1
    wd_got="$(cat "$EXPORTED_LOG") $(ls "$STATE"/rep.disk.* 2>/dev/null | sed 's/.*\.//')"
    if [ "$wd_m" = rep ]; then check "#Z20261222-2: detach after the withdrawal exports and writes no record" "rotpool " "$wd_got"
    else check "#Z20261222-2: control -- detach of a disk not withdrawn writes its record" "rotpool 22222222" "$wd_got"; fi
done
rm -f "$STATE"/rep.disk.* "$STATE/rep.imported-by-us" "$STATE"/*.withdrawn.22222222 "$SYNCFILE"
# L9e. AN ENCRYPTED MEDIUM (W19b, owner 2026-10-11/13). Import does not load keys:
#      attach loads the key of the dataset's encryption root and goes on; a key that
#      cannot be loaded is refused in words and the pool goes back out. Control: a
#      medium that is not encrypted never calls load-key. Measured live on pve9b the
#      same day (file pools): key loaded, data md5 equal; key moved away -> rc 2,
#      exported; the gate on main imported and left the key unloaded.
export KEY_STATE="$TMPD/keystate" LOADKEY_LOG="$TMPD/loadkey"
POOLS="hdd"; IMPORTABLE="encp"; DATASETS="hdd encp/replica"; : > "$IMPORTED_LOG"; : > "$EXPORTED_LOG"; : > "$LOADKEY_LOG"; rm -f "$KEY_STATE"
out_k="$(KEYSTATUS=unavailable ENCROOT=encp/replica KEY_LOADS=1 g attach encp rep --dataset encp/replica)"; rc_k=$?
lk_k="$(cat "$LOADKEY_LOG")"
POOLS="hdd encp"; IMPORTABLE=""; g detach encp rep >/dev/null 2>&1
rm -f "$STATE/rep.imported-by-us" "$SYNCFILE" "$KEY_STATE"
POOLS="hdd"; IMPORTABLE="encp"; : > "$EXPORTED_LOG"; : > "$LOADKEY_LOG"
out_n="$(KEYSTATUS=unavailable ENCROOT=encp/replica KEY_LOADS=0 g attach encp rep --dataset encp/replica)"; rc_n=$?
ex_n="$(cat "$EXPORTED_LOG")"
rm -f "$STATE/rep.imported-by-us" "$SYNCFILE"
POOLS="hdd"; IMPORTABLE="encp"; : > "$LOADKEY_LOG"
g attach encp rep --dataset encp/replica >/dev/null 2>&1; rc_c=$?
lk_c="$(cat "$LOADKEY_LOG")"
POOLS="hdd encp"; IMPORTABLE=""; g detach encp rep >/dev/null 2>&1; rm -f "$STATE/rep.imported-by-us" "$SYNCFILE"
if [ "$rc_k" = 0 ] && [ "$lk_k" = encp/replica ] && has "key of encp/replica loaded" "$out_k" \
   && [ "$rc_n" = 2 ] && has "is encrypted and its key could not be loaded" "$out_n" && [ "$ex_n" = encp ] \
   && [ "$rc_c" = 0 ] && [ -z "$lk_c" ]; then
    ok "L9e: encrypted medium -- attach loads the key of its encryption root; an unloadable key is refused in words and the pool exported; control: unencrypted never calls load-key"
else
    bad "L9e: encrypted medium" "key rc=$rc_k load=[$lk_k]; no key rc=$rc_n exported=[$ex_n]; control rc=$rc_c load=[$lk_c]" "$out_k / $out_n"
fi
unset KEY_STATE LOADKEY_LOG

# L8s. TWO DISKS OF ONE NAME, ONE OF THEM THIS REPLICA'S (W11b, pve9b 2026-10-11:
#      the old usb1 disk and a newly formatted one, both pool 'repl'). With --guids
#      the gate imports ITS disk by id; two of its own at once is still refused;
#      control: without --guids the shared name is refused as before.
export IMPORT_ARG_LOG="$TMPD/import-args"
POOLS="hdd"; IMPORTABLE="rotpool:99999999 rotpool:22222222"; DATASETS="hdd rotpool/replica"; : > "$IMPORTED_LOG"; : > "$IMPORT_ARG_LOG"
POOL_GUID=22222222 g attach rotpool rep --dataset rotpool/replica --guids 22222222 >/dev/null 2>&1; rc_o=$?
arg_o="$(cat "$IMPORT_ARG_LOG")"
POOLS="hdd rotpool"; IMPORTABLE=""; POOL_GUID=22222222 g detach rotpool rep >/dev/null 2>&1
rm -f "$STATE/rep.imported-by-us" "$SYNCFILE"
POOLS="hdd"; IMPORTABLE="rotpool:11111111 rotpool:22222222"; : > "$IMPORT_ARG_LOG"
out_2="$(g attach rotpool rep --dataset rotpool/replica --guids 11111111,22222222)"; rc_2=$?
arg_2="$(cat "$IMPORT_ARG_LOG")"
IMPORTABLE="rotpool:99999999 rotpool:22222222"; : > "$IMPORT_ARG_LOG"
out_c="$(g attach rotpool rep --dataset rotpool/replica)"; rc_c=$?
arg_c="$(cat "$IMPORT_ARG_LOG")"
if [ "$rc_o" = 0 ] && [ "$arg_o" = 22222222 ] && [ "$rc_2" = 2 ] && [ -z "$arg_2" ] && has "disks of 'rep' are in at once" "$out_2" \
   && [ "$rc_c" = 2 ] && [ -z "$arg_c" ] && has "will not choose for you" "$out_c"; then
    ok "L8s: two disks named rotpool -- with --guids the replica's own one is imported BY ID; two of its own refused; control: no --guids refuses the shared name"
else
    bad "L8s: by id" "own rc=$rc_o arg=[$arg_o]; two own rc=$rc_2 arg=[$arg_2]; control rc=$rc_c arg=[$arg_c]" "$out_2 / $out_c"
fi
unset IMPORT_ARG_LOG
IMPORTABLE=""
DATASETS="hdd"

# ---------------------------------------------------------------------------
# M. SEVERAL SOURCES, ONE MEDIUM, ONE WINDOW
#
# Owner requirement, 2026-08-30: a replica job must be able to carry a second
# dataset. The window in which pulling the disk can hang the host is exactly
# the window in which its pool is imported, so N sources must share ONE
# import/export -- bracketing each separately would open N windows to save
# nothing.
#
# That makes the fast path a conjunction. The sources advance independently, so
# a medium can be current for one and a week behind on another, and skipping is
# only correct when EVERY source is quiet and EVERY source is proved. M2 is the
# carrying case: it is exactly L1 with a second source that is behind, and an
# implementation that checks only the first passes everything else here.
# ---------------------------------------------------------------------------
SRC_TREE_tank_src="tank/src"; SRC_TREE_tank_other="tank/other"
export SRC_TREE_tank_src SRC_TREE_tank_other
SRC_SNAP_tank_src="replica_s2"; SRC_SNAP_tank_other="replica_s2"
export SRC_SNAP_tank_src SRC_SNAP_tank_other
SRC_WRITTEN_tank_src=0; SRC_WRITTEN_tank_other=0
export SRC_WRITTEN_tank_src SRC_WRITTEN_tank_other
DATASETS="hdd rotpool/replica tank/src tank/other"
POOLS="hdd"; IMPORTABLE="rotpool"; POOL_GUID=11111111

# M1. Both sources quiet AND both proved -> skipped, no import.
: > "$IMPORTED_LOG"
printf 'guid=11111111\nsnap:tank/src=replica_s2\nsnap:tank/other=replica_s2\n' > "$SYNCFILE"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --source tank/other --prefix replica_)"; rc=$?
check "M1: two sources, both proved current -> skipped" "1" "$rc"
check "M1: ...and the pool was never imported" "" "$(cat "$IMPORTED_LOG")"
has "tank/other" "$out" && ok "M1: ...and the log names every source it proved" \
                        || bad "M1: ...and the log names every source it proved" "$out"

# M2. THE CARRYING CASE. First source current, SECOND one behind on this medium.
#     A gate that stops at the first source skips here and the second dataset
#     never advances again.
: > "$IMPORTED_LOG"
printf 'guid=11111111\nsnap:tank/src=replica_s2\nsnap:tank/other=replica_s1\n' > "$SYNCFILE"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --source tank/other --prefix replica_)"; rc=$?
check "M2: ONE SOURCE BEHIND ON THIS MEDIUM -> IMPORTED, NOT SKIPPED" "0" "$rc"
check "M2: ...and it really was imported" "rotpool" "$(cat "$IMPORTED_LOG")"
has "tank/other" "$out" && ok "M2: ...naming the source that is behind" \
                        || bad "M2: ...naming the source that is behind" "$out"
has "replica_s1" "$out" && ok "M2: ...and what it is behind at" \
                        || bad "M2: ...and what it is behind at" "$out"
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
POOLS="hdd"; IMPORTABLE="rotpool"

# M3. One source NOT quiet is enough to open the window, however current the
#     record is for both.
: > "$IMPORTED_LOG"
SRC_WRITTEN_tank_other=8192
printf 'guid=11111111\nsnap:tank/src=replica_s2\nsnap:tank/other=replica_s2\n' > "$SYNCFILE"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --source tank/other --prefix replica_)"; rc=$?
check "M3: one source with work -> imported" "0" "$rc"
SRC_WRITTEN_tank_other=0
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
POOLS="hdd"; IMPORTABLE="rotpool"

# M4. A record that names only ONE of the two proves nothing about the other.
#     This is also the pre-multi-source record shape: it fails open.
: > "$IMPORTED_LOG"
printf 'guid=11111111\nsnap:tank/src=replica_s2\n' > "$SYNCFILE"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --source tank/other --prefix replica_)"; rc=$?
check "M4: a record silent about one source -> imported" "0" "$rc"
has "does not say what it holds" "$out" && ok "M4: ...and says the record is silent about it" \
                                        || bad "M4: ...and says the record is silent about it" "$out"
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
POOLS="hdd"; IMPORTABLE="rotpool"

# M5. A verified transfer records EVERY source, in one file, keyed by dataset.
rm -f "$SYNCFILE" "$STATE/rep.imported-by-us"
g attach rotpool rep --dataset rotpool/replica >/dev/null 2>&1
POOLS="hdd rotpool"; IMPORTABLE=""
g detach rotpool rep --source tank/src --source tank/other --prefix replica_ --engine-rc 0 >/dev/null 2>&1
if grep -q '^snap:tank/src=replica_s2$' "$SYNCFILE" 2>/dev/null \
   && grep -q '^snap:tank/other=replica_s2$' "$SYNCFILE" 2>/dev/null; then
    ok "M5: a verified transfer records every source separately"
else
    bad "M5: a verified transfer records every source separately" "$(cat "$SYNCFILE" 2>/dev/null)"
fi

# M6. A source with no snapshot of the family cannot be recorded as delivered,
#     and a PARTIAL record is worse than none -- it would let the next run skip
#     on the sources it does name. Nothing is written at all.
rm -f "$SYNCFILE" "$STATE/rep.imported-by-us"
POOLS="hdd"; IMPORTABLE="rotpool"
g attach rotpool rep --dataset rotpool/replica >/dev/null 2>&1
POOLS="hdd rotpool"; IMPORTABLE=""
SRC_SNAP_tank_other=""
g detach rotpool rep --source tank/src --source tank/other --prefix replica_ --engine-rc 0 >/dev/null 2>&1
if [ -s "$SYNCFILE" ]; then
    bad "M6: a source with nothing to record leaves NO partial record" "$(cat "$SYNCFILE")"
else
    ok "M6: a source with nothing to record leaves NO partial record"
fi
SRC_SNAP_tank_other="replica_s2"

# M8. TWO MEDIA IN THE SLOT MUST REFUSE, EVEN WHEN THE RECORD LOOKS CURRENT.
#
# REV-20260829-126 round 2. The ambiguity refusal used to sit AFTER this fast
# path, and scan_guid() prints the FIRST candidate and exits -- so with a record
# matching that first GUID the gate answered SKIPPED and never reached the
# refusal. Two disks in at once produced a silent skip attributed to whichever
# one ZFS happened to list first.
#
# The preconditions are the discriminator. M7 and the ambiguity case elsewhere
# each pass on the broken build: one has two media but no current record, the
# other a current record but one medium. Only both together expose the order.
SRC_SNAP_tank_src="replica_s2"; export SRC_SNAP_tank_src
SRC_TREE_tank_src="tank/src"; export SRC_TREE_tank_src
SRC_WRITTEN_tank_src=0; export SRC_WRITTEN_tank_src
DATASETS="hdd rotpool/replica tank/src"
POOLS="hdd"; IMPORTABLE="rotpool rotpool"; POOL_GUID=11111111
: > "$IMPORTED_LOG"
printf 'guid=11111111
snap:tank/src=replica_s2
' > "$SYNCFILE"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
check "M8: TWO MEDIA + A CURRENT RECORD -> REFUSE, not skip" "2" "$rc"
has "are available to import" "$out" && ok "M8: ...with the ambiguity refusal"                                      || bad "M8: ...with the ambiguity refusal" "$out"
has "SKIPPED" "$out" && bad "M8: ...and NEVER the no-work skip" "$out"                      || ok "M8: ...and NEVER the no-work skip"
check "M8: ...and nothing was imported" "" "$(cat "$IMPORTED_LOG")"
IMPORTABLE="rotpool"
rm -f "$SYNCFILE"
# ...and hand the section state back exactly as M7 expects to find it.
DATASETS="hdd rotpool/replica tank/src tank/other"
SRC_TREE_tank_other="tank/other"; export SRC_TREE_tank_other
SRC_SNAP_tank_other="replica_s2"; export SRC_SNAP_tank_other
SRC_WRITTEN_tank_other=0; export SRC_WRITTEN_tank_other

# M7. THE COMMA LIST IS THE SAME THING SAID SHORTER, and it exists for a
#     measured reason: the generated cron line is checked against cron's
#     1000-byte command limit, and `--source ` in front of every dataset, twice
#     per line, is 18 bytes per source spent on nothing. Measured on pve9
#     2026-08-30 -- the ONE-source replica line was already 934 characters and
#     a second source took it to 1160, which cron refused outright.
#
#     M7b is the carrying case: the comma form must be as strict as the
#     repeated form, not merely accepted.
SRC_SNAP_tank_other="replica_s2"
POOLS="hdd"; IMPORTABLE="rotpool"; POOL_GUID=11111111
: > "$IMPORTED_LOG"
printf 'guid=11111111\nsnap:tank/src=replica_s2\nsnap:tank/other=replica_s2\n' > "$SYNCFILE"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src,tank/other --prefix replica_)"; rc=$?
check "M7: a comma list skips exactly as two --source flags do" "1" "$rc"
check "M7: ...and the pool was never imported" "" "$(cat "$IMPORTED_LOG")"

: > "$IMPORTED_LOG"
printf 'guid=11111111\nsnap:tank/src=replica_s2\nsnap:tank/other=replica_s1\n' > "$SYNCFILE"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src,tank/other --prefix replica_)"; rc=$?
check "M7b: A COMMA LIST IS AS STRICT: one member behind -> IMPORTED" "0" "$rc"
has "tank/other" "$out" && ok "M7b: ...naming the member that is behind" \
                        || bad "M7b: ...naming the member that is behind" "$out"
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
POOLS="hdd"; IMPORTABLE="rotpool"

# ---------------------------------------------------------------------------
# N. A MEDIUM CARRYING A DIFFERENT LINEAGE IS REFUSED, IN THOSE WORDS.
#
# Measured on pve9, 2026-08-30, on a clean teardown-and-rebuild: the disk still
# held the replica of the relationship that had just been removed, the rebuilt
# collector datasets carried a brand new snapshot family, and the two shared
# nothing. The engine can neither send an increment (no common snapshot) nor
# seed afresh (the target has snapshots), so the operator got, nightly:
#
#     cannot receive new filesystem stream: destination has snapshots
#     (eg. ...@replica_2026-08-30_11-18-29) must destroy them to overwrite it
#
# True, about ZFS, and silent on the decision in front of them.
#
# N2 is the control and it is the one that matters: a target sharing ANY
# snapshot of the family is an ordinary incremental, and a check that fired on
# "the newest names differ" would break every second run of every replica.
SRC_TREE_tank_src="tank/src"; export SRC_TREE_tank_src
SRC_SNAP_tank_src="replica_new"; export SRC_SNAP_tank_src
SRC_WRITTEN_tank_src=0; export SRC_WRITTEN_tank_src
DATASETS="hdd rotpool/replica rotpool/replica/tank/src tank/src"
POOLS="hdd"; IMPORTABLE="rotpool"; POOL_GUID=11111111
rm -f "$SYNCFILE" "$STATE/rep.imported-by-us"

# N1. The medium holds a family the source has never heard of.
SRC_SNAP_rotpool_replica_tank_src="replica_old"; export SRC_SNAP_rotpool_replica_tank_src
: > "$IMPORTED_LOG"; : > "$EXPORTED_LOG"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
check "N1: A MEDIUM HOLDING A DIFFERENT LINEAGE IS REFUSED" "2" "$rc"
has "REFUSING" "$out" && ok "N1: ...in those words" || bad "N1: ...in those words" "$out"
has "replica_old" "$out" && ok "N1: ...naming what the medium holds" || bad "N1: ...naming what the medium holds" "$out"
has "replica_new" "$out" && ok "N1: ...and where the source is" || bad "N1: ...and where the source is" "$out"
has "different --dst" "$out" && ok "N1: ...and the two choices, without making either"                              || bad "N1: ...and the two choices, without making either" "$out"
# The disk must not be left imported by a refusal: attach found it exported and
# has to leave it that way, or a run that refused would also be a run that
# armed the hang it exists to avoid.
has "rotpool" "$(cat "$EXPORTED_LOG")" && ok "N1: ...and the pool is exported again, so the disk is safe to pull"                                        || bad "N1: ...and the pool is exported again, so the disk is safe to pull" "$(cat "$EXPORTED_LOG")"

# N1b. AND THE EXPORT AFTERWARDS MAY FAIL.
#
# REV-20260829-126 F2. The refusal ran `bounded_export || :` and then deleted
# the ownership marker unconditionally -- an ATTEMPT read as a success. With a
# failing export the pool stays imported while the evidence is gone, so the
# bracket's detach can no longer prove this run imported it and must not export
# it: a temporary failure becomes a permanently imported removable pool with no
# retry path.
#
# N1 above covers only the successful-export branch, which is why exact-head CI
# was green on the defect.
POOLS="hdd"; IMPORTABLE="rotpool"
rm -f "$STATE/rep.imported-by-us"
: > "$EXPORTED_LOG"
EXPORT_FAILS=1
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
EXPORT_FAILS=""
check "N1b: a lineage refusal whose export FAILS still exits 2" "2" "$rc"
if [ -f "$STATE/rep.imported-by-us" ]; then
    ok "N1b: THE OWNERSHIP MARKER SURVIVES, so detach can still export it"
else
    bad "N1b: THE OWNERSHIP MARKER SURVIVES, so detach can still export it" "marker deleted"
fi
has "DO NOT UNPLUG" "$out" && ok "N1b: ...and the operator is warned the pool is still imported"                            || bad "N1b: ...and the operator is warned the pool is still imported" "$out"
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
POOLS="hdd"; IMPORTABLE="rotpool"
rm -f "$STATE/rep.imported-by-us"

# N1c. REV-20261111-B01 (found during F2): the medium came back after retention pruned its
#      snapshot on the source. The source still has the BOOKMARK with that snapshot's guid,
#      and the engine sends the increment from it. This is the same lineage, so it is not
#      refused. Control (N1d): a bookmark with a DIFFERENT guid is still refused.
export SNAP_GUID_rotpool_replica_tank_src=777 BM_GUID_tank_src=777
: > "$EXPORTED_LOG"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
check "N1c: a medium whose snapshot survives only as a source BOOKMARK is not refused" "0" "$rc"
has "REFUSING" "$out" && bad "N1c: ...and nothing is said about lineage" "$out" || ok "N1c: ...and nothing is said about lineage"
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
POOLS="hdd"; IMPORTABLE="rotpool"; rm -f "$STATE/rep.imported-by-us"
export BM_GUID_tank_src=778
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
check "N1d: control -- a bookmark of another guid does not count, still refused" "2" "$rc"
unset SNAP_GUID_rotpool_replica_tank_src BM_GUID_tank_src
POOLS="hdd"; IMPORTABLE="rotpool"; rm -f "$STATE/rep.imported-by-us"

# N2. THE CONTROL. Same shape, but the medium's newest snapshot IS one the
#     source still has -- an ordinary incremental, which must proceed.
SRC_SNAP_rotpool_replica_tank_src="replica_new"; export SRC_SNAP_rotpool_replica_tank_src
: > "$IMPORTED_LOG"; : > "$EXPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool"
rm -f "$STATE/rep.imported-by-us"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
check "N2: a target sharing a snapshot is NOT refused" "0" "$rc"
has "REFUSING" "$out" && bad "N2: ...and nothing is said about lineage" "$out"                       || ok "N2: ...and nothing is said about lineage"
POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
POOLS="hdd"; IMPORTABLE="rotpool"
unset SRC_SNAP_rotpool_replica_tank_src

rm -f "$SYNCFILE" "$STATE/rep.imported-by-us"
unset SRC_TREE_tank_src SRC_TREE_tank_other SRC_SNAP_tank_src SRC_SNAP_tank_other
unset SRC_WRITTEN_tank_src SRC_WRITTEN_tank_other
SRC_TREE=""; SRC_SNAP=""; SRC_WRITTEN=""; POOL_GUID=11111111

# ---------------------------------------------------------------------------
# AG. AGE (2026-10-08): how long since a medium was last PROVED current, for the
# staleness monitor of a replica. Same exit codes as check-snap-age. The record
# is <label>.current (written on a recorded copy AND on a proved-current skip);
# a medium recorded before it existed falls back to .synced's mtime.
# ---------------------------------------------------------------------------
POOLS="hdd"; IMPORTABLE=""; DATASETS="hdd"
rm -f "$STATE"/agerep.*
out="$(g age agepool agerep --warn 2d --crit 4d)"; rc=$?
check "AG1: no record yet, first watched now: OK (rc 0), not a WARNING from the first minute (#104)" "0" "$rc"
has "no copy yet" "$out" && ok "AG1: ...and says no copy yet" || bad "AG1: ...and says no copy yet" "$out"
[ -s "$STATE/agerep.watched-since" ] && ok "AG1: ...and remembers when it was first watched" || bad "AG1: ...watched-since written" "$(ls "$STATE")"
echo $(( $(date +%s) - 3 * 86400 )) > "$STATE/agerep.watched-since"
out="$(g age agepool agerep --warn 2d --crit 4d)"; rc=$?
check "AG1b: no copy for 3 days of watching against 2d/4d is a WARNING (rc 1)" "1" "$rc"
has "no copy has ever been recorded" "$out" && ok "AG1b: ...and says so" || bad "AG1b: ...and says so" "$out"
echo $(( $(date +%s) - 5 * 86400 )) > "$STATE/agerep.watched-since"
out="$(g age agepool agerep --warn 2d --crit 4d)"; rc=$?
check "AG1c: ...and CRITICAL (rc 2) past crit" "2" "$rc"
rm -f "$STATE/agerep.watched-since"
touch -d "3 days ago" "$STATE/agerep.synced"
out="$(g age agepool agerep --warn 2d --crit 4d)"; rc=$?
check "AG2: an older .synced record falls back to its mtime -- 3 days against 2d/4d is a WARNING" "1" "$rc"
out="$(g age agepool agerep --warn 5d --crit 9d)"; rc=$?
check "AG3: ...and OK under a wider threshold" "0" "$rc"
echo $(( $(date +%s) - 15 * 86400 )) > "$STATE/agerep.current"
out="$(g age agepool agerep --warn 9d --crit 14d)"; rc=$?
check "AG4: .current 15 days old against 9d/14d is CRITICAL (rc 2) -- and wins over the fresher .synced" "2" "$rc"
has "last_current=" "$out" && ok "AG4: ...naming when it was last proved current" || bad "AG4: ...naming when" "$out"
echo $(( $(date +%s) - 3600 )) > "$STATE/agerep.current"
out="$(g age agepool agerep --warn 9d --crit 14d)"; rc=$?
check "AG5: a fresh .current is OK" "0" "$rc"
out="$(g age agepool agerep --warn 14d --crit 9d)"; rc=$?
check "AG6: warn not below crit is refused as UNKNOWN (rc 3)" "3" "$rc"
out="$(g age agepool agerep --warn 9x --crit 14d)"; rc=$?
check "AG7: a threshold without a known unit is UNKNOWN (rc 3)" "3" "$rc"
rm -f "$STATE"/agerep.*

# AG8. The proved-current SKIP writes .current -- a quiet source makes no new
# copy, and its medium must not read as stale for it.
POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica tank/src tank/src/a"
SRC_TREE="tank/src tank/src/a"; SRC_SNAP="replica_s2"; SRC_WRITTEN=0; POOL_GUID=11111111
rm -f "$STATE/rep.current"
printf 'guid=11111111\nsnap:tank/src=replica_s2\n' > "$STATE/rep.synced"
out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
check "AG8: the no-work skip still skips" "1" "$rc"
[ -s "$STATE/rep.current" ] && ok "AG8: ...and records the medium as proved current (.current)" \
                            || bad "AG8: ...and records the medium as proved current (.current)" "$(ls "$STATE")"
SRC_TREE=""; SRC_SNAP=""; SRC_WRITTEN=""; POOL_GUID=11111111

# RT. ROTATION (rotate_every, owner 2026-12-12): has the disk been swapped within D? The
# record is <label>.rotation = "<guid> <since epoch> <here|away>". The disk is in the slot
# (IMPORTABLE, not imported) or imported (POOLS); POOL_GUID is its guid.
POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd"; POOL_GUID=11111111
RTREC="$STATE/rtrep.rotation"
rt_read() { _rg=""; _rs=""; _rw=""; read -r _rg _rs _rw < "$RTREC" 2>/dev/null; }
rm -f "$RTREC"

# rotate_every (owner 2026-12-12) RT1: a disk in the slot, no record yet -- in use since now.
RT_T0=$(date +%s)
out="$(g rotation rotpool rtrep --every 1h)"; rc=$?
check "RT1: a disk in the slot with no record is OK (rc 0), in use since now" "0" "$rc"
rt_read
check "RT1: ...and the record is '<guid> <epoch> here'" "11111111|here|ok" \
      "$_rg|$_rw|$([ "${_rs:-0}" -ge "$RT_T0" ] 2>/dev/null && [ "${_rs:-0}" -le $(( $(date +%s) + 1 )) ] && echo ok || echo "since=$_rs")"

# rotate_every (owner 2026-12-12) RT2: the same disk recorded two hours ago, 1h allowed.
RT_T1=$(( $(date +%s) - 7200 ))
echo "11111111 $RT_T1 here" > "$RTREC"
out="$(g rotation rotpool rtrep --every 1h)"; rc=$?
check "RT2: the same disk since 2 h against --every 1h is CRITICAL (rc 2)" "2" "$rc"
case "$out" in CRITICAL\ replica=rtrep*) ok "RT2: ...the line starts CRITICAL replica=rtrep" ;; *) bad "RT2: ...the line starts CRITICAL replica=rtrep" "$out" ;; esac
has "without a swap" "$out" && ok "RT2: ...and says 'without a swap'" || bad "RT2: ...and says 'without a swap'" "$out"
rt_read
check "RT2: ...and the recorded since stands" "$RT_T1" "$_rs"

# rotate_every (owner 2026-12-12) RT3: no disk in the server -- nothing to say, the record turns 'away'.
POOLS="hdd"; IMPORTABLE=""
echo "11111111 $RT_T1 here" > "$RTREC"
out="$(g rotation rotpool rtrep --every 1h)"; rc=$?
check "RT3: no disk of the replica in the server is OK (rc 0)" "0" "$rc"
has "no disk of this replica" "$out" && ok "RT3: ...and says so" || bad "RT3: ...and says so" "$out"
rt_read
check "RT3: ...one empty look only marks it gone (a copy may be importing it), guid and since unchanged" "11111111|$RT_T1|gone" "$_rg|$_rs|$_rw"
g rotation rotpool rtrep --every 1h >/dev/null; rt_read
check "RT3: ...the second empty look in a row makes it away" "11111111|$RT_T1|away" "$_rg|$_rs|$_rw"
POOLS="hdd"; IMPORTABLE="rotpool"

# rotate_every, fresh-context 1b (2026-12-12) RT4b: ONE disk seen again after a single empty look
# (gone) was never out -- since stands, 30 days against 7d stays CRITICAL.
echo "11111111 $(( $(date +%s) - 30 * 86400 )) gone" > "$RTREC"
out="$(g rotation rotpool rtrep --every 7d --guids 11111111)"; rc=$?
check "RT4b: a single disk back after ONE empty look is not a swap (rc 2)" "2" "$rc"

# rotate_every, fresh-context 1a (2026-12-12) RT4d: a FOREIGN disk of the same pool name listed
# before ours -- ours is still found (it was "no disk", then a false swap of a single disk).
echo "11111111 $(( $(date +%s) - 30 * 86400 )) here" > "$RTREC"
IMPORTABLE="rotpool:99999999 rotpool:11111111"
out="$(g rotation rotpool rtrep --every 7d --guids 11111111)"; rc=$?
rt_read
check "RT4d: our disk behind a foreign one of the same name is found: still here, 30 days -> rc 2" "2|here" "$rc|$_rw"
IMPORTABLE="rotpool"

# rotate_every, fresh-context 3 (2026-12-12) RT4c: a since in the future (the clock went back)
# is pulled to now -- not an alarm held off until the clock catches up.
echo "11111111 $(( $(date +%s) + 30 * 86400 )) here" > "$RTREC"
out="$(g rotation rotpool rtrep --every 7d)"; rc=$?
rt_read
check "RT4c: a since in the future becomes now" "0|ok" "$rc|$([ "${_rs:-0}" -le $(( $(date +%s) + 1 )) ] && echo ok || echo "since=$_rs")"

# rotate_every (owner 2026-12-12) RT4: ONE disk (--guids has one guid) back after it was away
# is its swap: since is reset. Without the reset 30 days against 7d would be CRITICAL.
RT_T30=$(( $(date +%s) - 30 * 86400 ))
echo "11111111 $RT_T30 away" > "$RTREC"
out="$(g rotation rotpool rtrep --every 7d --guids 11111111)"; rc=$?
check "RT4: a single disk back after away is OK (rc 0), not 30 days old" "0" "$rc"
rt_read
check "RT4: ...since is reset to now, and the record says here" "ok|here" \
      "$([ "${_rs:-0}" -ge $(( $(date +%s) - 5 )) ] && echo ok || echo "since=$_rs")|$_rw"

# rotate_every (owner 2026-12-12) RT5: TWO disks (--guids G,111) -- the same disk back after
# away is not a swap by itself (the other one was meant to come): since stands.
RT_T2=$(( $(date +%s) - 7200 ))
echo "11111111 $RT_T2 away" > "$RTREC"
out="$(g rotation rotpool rtrep --every 1h --guids 11111111,111)"; rc=$?
check "RT5: two disks, the same one back after away, 2 h against 1h is CRITICAL (rc 2)" "2" "$rc"
rt_read
check "RT5: ...since is kept, the record says here" "$RT_T2|here" "$_rs|$_rw"

# rotate_every (owner 2026-12-12) RT6: another disk than the recorded one -- in use since now.
echo "22222222 $RT_T30 here" > "$RTREC"
out="$(g rotation rotpool rtrep --every 7d --guids 11111111,22222222)"; rc=$?
check "RT6: a different disk than the recorded one is OK (rc 0)" "0" "$rc"
rt_read
check "RT6: ...the record is the new guid, since reset" "11111111|ok" \
      "$_rg|$([ "${_rs:-0}" -ge $(( $(date +%s) - 5 )) ] && echo ok || echo "since=$_rs")"

# rotate_every (owner 2026-12-12) RT7: the disk in the slot is not one of --guids -- not this
# replica's, counts as no disk.
echo "11111111 $RT_T2 here" > "$RTREC"
out="$(g rotation rotpool rtrep --every 1h --guids 99999999)"; rc=$?
check "RT7: a disk whose guid is not in --guids is OK (rc 0), however old the record" "0" "$rc"
has "no disk of this replica" "$out" && ok "RT7: ...and says no disk of this replica" || bad "RT7: ...and says no disk of this replica" "$out"

# rotate_every (owner 2026-12-12) RT8: a duration that is not N[hdw] is UNKNOWN.
for _v in 7x 0d ""; do
    out="$(g rotation rotpool rtrep --every "$_v")"; rc=$?
    check "RT8: --every '$_v' is UNKNOWN (rc 3)" "3" "$rc"
    case "$out" in UNKNOWN*) ok "RT8: ...'$_v' says UNKNOWN" ;; *) bad "RT8: ...'$_v' says UNKNOWN" "$out" ;; esac
done

# rotate_every (owner 2026-12-12) RT9: the record cannot be written (a path under a regular file).
: > "$TMPD/rtnofile"
out="$(PATH="$BIN:$PATH" MEDIA_STATE_DIR="$TMPD/rtnofile/deeper" bash "$GATE" rotation rotpool rtrep --every 7d 2>&1)"; rc=$?
check "RT9: a record that cannot be written is UNKNOWN (rc 3), not OK" "3" "$rc"
has "cannot write" "$out" && ok "RT9: ...and says cannot write" || bad "RT9: ...and says cannot write" "$out"

# REV-20261214-B15 RT10: a look that failed is "cannot tell" (rc 3), never "no disk": two such
# looks would count one disk as taken out. The record must stay as it was.
# a) zpool list fails otherwise than "no such pool"; b) the scan fails (rc 1);
# c) the scan is rc 0 and says nothing (not even "no pools available"); d) a --dir that does
# not exist (ZFS 2.4.4 reads it as "no pools available to import", rc 0).
POOLS="hdd"; IMPORTABLE=""
for _case in "a|ZP_LIST_ERR=internal error" "b|ZP_SCAN_RC=1" "c|ZP_SCAN_MUTE=1" "d|"; do
    _k="${_case%%|*}"; _e="${_case#*|}"
    echo "11111111 $RT_T1 here" > "$RTREC"
    if [ "$_k" = d ]; then
        out="$(g rotation rotpool rtrep --every 1h --dir "$TMPD/no-such-dir")"; rc=$?
    else
        out="$(env "$_e" PATH="$BIN:$PATH" MEDIA_STATE_DIR="$STATE" bash "$GATE" rotation rotpool rtrep --every 1h 2>&1)"; rc=$?
    fi
    check "RT10$_k: a look that failed is UNKNOWN (rc 3), not 'no disk'" "3" "$rc"
    case "$out" in UNKNOWN\ replica=rtrep*) ok "RT10$_k: ...the line starts UNKNOWN replica=rtrep" ;; *) bad "RT10$_k: ...the line starts UNKNOWN replica=rtrep" "$out" ;; esac
    rt_read
    check "RT10$_k: ...and the record is unchanged (still here)" "11111111|$RT_T1|here" "$_rg|$_rs|$_rw"
done
# e) the real "nothing importable" (rc 0, "no pools available to import") is still "no disk".
echo "11111111 $RT_T1 here" > "$RTREC"
out="$(g rotation rotpool rtrep --every 1h)"; rc=$?
rt_read
check "RT10e: the scan's 'no pools available to import' is still no disk (rc 0, record gone)" "0|gone" "$rc|$_rw"

# REV-20261214-B15 round 2 (Reviewer F1) RT11: the pool is imported but its guid read fails (rc 1),
# is empty (rc 0) or not a number -- UNKNOWN, record unchanged; a real foreign guid stays "no disk".
POOLS="hdd rotpool"; IMPORTABLE=""
for _case in "a|ZP_GUID_RC=1" "b|ZP_GUID_OUT=" "c|ZP_GUID_OUT=abc"; do
    _k="${_case%%|*}"; _e="${_case#*|}"
    echo "11111111 $RT_T1 here" > "$RTREC"
    out="$(env "$_e" PATH="$BIN:$PATH" MEDIA_STATE_DIR="$STATE" bash "$GATE" rotation rotpool rtrep --every 1h 2>&1)"; rc=$?
    check "RT11$_k: an imported pool whose guid cannot be read is UNKNOWN (rc 3)" "3" "$rc"
    rt_read
    check "RT11$_k: ...and the record is unchanged (still here)" "11111111|$RT_T1|here" "$_rg|$_rs|$_rw"
done
echo "11111111 $RT_T1 here" > "$RTREC"
out="$(g rotation rotpool rtrep --every 1h --guids 99999999)"; rc=$?
rt_read
check "RT11d: an imported pool with a readable foreign guid is still no disk of this replica (rc 0, gone)" "0|gone" "$rc|$_rw"
POOLS="hdd"

# REV-20261214-B16 RT12: --beep HH-HH. A disk not swapped (rc 2) beeps Monday to Friday within the
# hours, when the host has the PC speaker; the line says so. MEDIA_BEEP_AT / _SYS / _TTY: fake
# clock, /sys/class/input and console.
POOLS="hdd"; IMPORTABLE="rotpool"
mkdir -p "$TMPD/bsys/input5"; echo "PC Speaker" > "$TMPD/bsys/input5/name"; : > "$TMPD/btty"
rt_beep() {   # <weekday hour> <sys dir>  -> out, rc; the tty file collects the BELs
    echo "11111111 $RT_T1 here" > "$RTREC"; : > "$TMPD/btty"
    out="$(MEDIA_BEEP_AT="$1" MEDIA_BEEP_SYS="$2" MEDIA_BEEP_TTY="$TMPD/btty" MEDIA_BEEP_ASOUND="${3:-$TMPD/no-asound}" \
           MEDIA_BEEP_APLAY="$TMPD/aplay" PATH="$BIN:$PATH" MEDIA_STATE_DIR="$STATE" \
           bash "$GATE" rotation rotpool rtrep --every 1h --beep 08-16 2>&1)"; rc=$?
}
# REV-20261214-B17: a fake aplay -- it keeps its arguments and counts the bytes it is fed.
printf '#!/bin/sh\necho "$*" > "%s/aplay.args"\ncat > "%s/aplay.pcm"\nexit ${APLAY_RC:-0}\n' "$TMPD" "$TMPD" > "$TMPD/aplay"
chmod +x "$TMPD/aplay"
rt_beep "3 10" "$TMPD/bsys"
check "RT12a: Wednesday 10:00, speaker present -> rc 2, one BEL written, 'beep sent'" "2|1|1" \
      "$rc|$(tr -cd '\a' < "$TMPD/btty" | wc -c | tr -d ' ')|$(has 'beep sent' "$out" && echo 1 || echo 0)"
rt_beep "6 10" "$TMPD/bsys"
check "RT12b: Saturday -> rc 2, no BEL, nothing about a beep" "2|0|0" \
      "$rc|$(tr -cd '\a' < "$TMPD/btty" | wc -c | tr -d ' ')|$(has 'beep' "$out" && echo 1 || echo 0)"
rt_beep "3 16" "$TMPD/bsys"
check "RT12c: Wednesday 16:00 (the end of 08-16) -> no BEL" "2|0" "$rc|$(tr -cd '\a' < "$TMPD/btty" | wc -c | tr -d ' ')"
rt_beep "3 10" "$TMPD/no-such-sys"
check "RT12d: no speaker at all -> rc 2 still, no BEL, says no speaker and deploy.sh --enable-beep" "2|0|1" \
      "$rc|$(tr -cd '\a' < "$TMPD/btty" | wc -c | tr -d ' ')|$(has 'no beep: no speaker on this host (deploy.sh --enable-beep)' "$out" && echo 1 || echo 0)"
echo "11111111 $(date +%s) here" > "$RTREC"; : > "$TMPD/btty"
out="$(MEDIA_BEEP_AT="3 10" MEDIA_BEEP_SYS="$TMPD/bsys" MEDIA_BEEP_TTY="$TMPD/btty" MEDIA_BEEP_ASOUND="$TMPD/no-asound" PATH="$BIN:$PATH" MEDIA_STATE_DIR="$STATE" \
       bash "$GATE" rotation rotpool rtrep --every 1h --beep 08-16 2>&1)"; rc=$?
check "RT12e: a disk within its time (rc 0) never beeps" "0|0" "$rc|$(tr -cd '\a' < "$TMPD/btty" | wc -c | tr -d ' ')"
for _bv in 16-08 8-16 08-25; do
    out="$(g rotation rotpool rtrep --every 1h --beep "$_bv")"; rc=$?
    check "RT12f: --beep '$_bv' is UNKNOWN (rc 3)" "3" "$rc"
done
# REV-20261214-B17 RT13: the sound card. A codec with an internal speaker ("[Fixed] Speaker at Int"
# in /proc/asound/cardN/codec#M; HP EliteDesk in A-TASSA: pcspkr does not reach the speaker, the
# codec does) gets three 0.3 s tones of 1 kHz through aplay, next to the BEL (both ways, Owner
# 2026-12-14). 48 kHz mono S16_LE: 3 x (14400 + 9600) samples = 144000 bytes.
mkdir -p "$TMPD/basnd/card1"; echo 'Node 0x17 [Pin Complex] wcaps 0x40050c: Mono Amp-Out' > "$TMPD/basnd/card1/codec#0"
echo '  Pin Default 0x90170110: [Fixed] Speaker at Int N/A' >> "$TMPD/basnd/card1/codec#0"
mkdir -p "$TMPD/bhdmi/card0"; echo '  Pin Default 0x18560010: [Jack] Digital Out at Int HDMI' > "$TMPD/bhdmi/card0/codec#0"
pcm_n() { [ -f "$TMPD/aplay.pcm" ] && wc -c < "$TMPD/aplay.pcm" | tr -d ' ' || echo 0; }
rm -f "$TMPD/aplay.pcm" "$TMPD/aplay.args"
rt_beep "3 10" "$TMPD/bsys" "$TMPD/basnd"
check "RT13a: card with an internal speaker and PC speaker -> both: 144000 bytes to plughw:1,0, one BEL, 'beep sent (sound card, PC speaker)'" \
      "2|144000|1|1|1" "$rc|$(pcm_n)|$(grep -c -- '-D plughw:1,0 -f S16_LE -r 48000 -c 1' "$TMPD/aplay.args" 2>/dev/null)|$(tr -cd '\a' < "$TMPD/btty" | wc -c | tr -d ' ')|$(has 'beep sent (sound card, PC speaker)' "$out" && echo 1 || echo 0)"
rm -f "$TMPD/aplay.pcm"
rt_beep "3 10" "$TMPD/no-such-sys" "$TMPD/basnd"
check "RT13b: card only -> the tones, no BEL, 'beep sent (sound card)'" "2|144000|0|1" \
      "$rc|$(pcm_n)|$(tr -cd '\a' < "$TMPD/btty" | wc -c | tr -d ' ')|$(has 'beep sent (sound card)' "$out" && ! has 'PC speaker' "$out" && echo 1 || echo 0)"
rm -f "$TMPD/aplay.pcm"
rt_beep "3 10" "$TMPD/bsys" "$TMPD/bhdmi"
check "RT13c: only an HDMI codec (no internal speaker) -> no aplay, BEL only, 'beep sent (PC speaker)'" "2|0|1|1" \
      "$rc|$(pcm_n)|$(tr -cd '\a' < "$TMPD/btty" | wc -c | tr -d ' ')|$(has 'beep sent (PC speaker)' "$out" && echo 1 || echo 0)"
rm -f "$TMPD/aplay.pcm"
APLAY_RC=1 rt_beep "3 10" "$TMPD/bsys" "$TMPD/basnd"
check "RT13d: aplay fails -> rc 2 still, BEL sent, 'beep FAILED (sound card: aplay rc 1)'" "2|1|1|1" \
      "$rc|$(tr -cd '\a' < "$TMPD/btty" | wc -c | tr -d ' ')|$(has 'beep sent (PC speaker)' "$out" && echo 1 || echo 0)|$(has 'beep FAILED (sound card: aplay rc 1)' "$out" && echo 1 || echo 0)"
rm -f "$TMPD/aplay.pcm"
rt_beep "6 10" "$TMPD/bsys" "$TMPD/basnd"
check "RT13e: Saturday -> no tones either" "2|0" "$rc|$(pcm_n)"
rm -rf "$TMPD/basnd" "$TMPD/bhdmi" "$TMPD/aplay.pcm" "$TMPD/aplay.args"
rm -rf "$TMPD/bsys" "$TMPD/btty"; rm -f "$STATE"/rtrep.*
POOLS="hdd"; IMPORTABLE=""

# rotate_every (owner 2026-12-12) ST1: status tells a disk left in the slot from one that is away.
POOLS="hdd"; IMPORTABLE="rotpool"
out="$(g status rotpool rtrep)"; rc=$?
check "ST1: status, disk in the slot but not imported: rc 1" "1" "$rc"
has "in the slot but not imported" "$out" && ok "ST1: ...says 'in the slot but not imported'" || bad "ST1: ...says 'in the slot but not imported'" "$out"
has "is away" "$out" && bad "ST1: ...and not 'is away'" "$out" || ok "ST1: ...and not 'is away'"
IMPORTABLE=""
out="$(g status rotpool rtrep)"; rc=$?
check "ST1: status, no disk at all: rc 1" "1" "$rc"
has "is away" "$out" && ok "ST1: ...says 'is away'" || bad "ST1: ...says 'is away'" "$out"
has "in the slot but not imported" "$out" && bad "ST1: ...and not 'in the slot'" "$out" || ok "ST1: ...and not 'in the slot'"

# rotate_every (owner 2026-12-12) FG1: forget removes <label>.rotation with the other records.
echo "11111111 $RT_T2 here" > "$RTREC"
out="$(g forget rotpool rtrep)"; rc=$?
check "FG1: forget is rc 0 and removes rtrep.rotation" "0|" "$rc|$([ -e "$RTREC" ] && echo left)"
rm -f "$STATE"/rtrep.* "$TMPD/rtnofile"
POOLS="hdd"; IMPORTABLE=""; DATASETS="hdd"; POOL_GUID=11111111

# RU. ONE REPLICA, ONE RUN AT A TIME (A11/A13, SITE-C 2026-11-06). A live
# process holds the medium (its pid and start time in rep.running, as attach
# writes them); every gate call here runs under a DIFFERENT parent.
sleep 120 & RU_PID=$!
RU_ST=$(awk '{print $22}' "/proc/$RU_PID/stat" 2>/dev/null)
if [ -z "$RU_ST" ]; then
    echo "SKIP RU: no /proc/<pid>/stat on this host"
else
    printf '%s %s %s\n' "$RU_PID" "$RU_ST" "$(( $(date +%s) - 7200 ))" > "$STATE/rep.running"
    : > "$IMPORTED_LOG"; : > "$EXPORTED_LOG"
    POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica"
    out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
    check "RU1: a second run of a replica that is copying exits 75 (skipped)" "75" "$rc"
    check "RU1: ...without importing anything" "" "$(cat "$IMPORTED_LOG")"
    has "already running since" "$out" && ok "RU1: ...and says since when" || bad "RU1: ...and says since when" "$out"
    # The first run imported the pool and holds the imported-by-us marker for it:
    # a second run's detach used to call that pool its own and export it.
    POOLS="hdd rotpool"; IMPORTABLE=""
    printf 'guid=%s\n' "$POOL_GUID" > "$STATE/rep.imported-by-us"
    out="$(g detach rotpool rep --engine-rc 75)"; rc=$?
    check "RU2: that run's detach succeeds" "0" "$rc"
    check "RU2: ...and does NOT export the pool under the running copy" "" "$(cat "$EXPORTED_LOG")"
    out="$(g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU3: age during a running copy is OK, not 'no copy ever recorded'" "0" "$rc"
    has "a copy is running since" "$out" && ok "RU3: ...and says the copy is running" || bad "RU3: ...says running" "$out"
    # B20 round 2 (live on the lab, 15.12): a scrub-media run holds the medium too, and age said
    # "a copy is running". Its kind is recorded beside the claim, pinned to the same holder.
    printf 'scrub %s %s\n' "$RU_PID" "$RU_ST" > "$STATE/rep.running.kind"
    out="$(g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU3b scrub-media holds the medium: age says a scrub without a copy, not a copy" "0|1|" \
          "$rc|$(has 'a scrub of this disk without a copy (scrub-media) is running since' "$out" && echo 1)|$(has 'a copy is running' "$out" && echo bad)"
    printf 'scrub 999999 1\n' > "$STATE/rep.running.kind"
    out="$(g age rotpool rep --warn 3d --crit 5d)"
    check "RU3c a kind record of another holder is ignored: a copy is running" "1" "$(has 'a copy is running since' "$out" && echo 1)"
    rm -f "$STATE/rep.running.kind"
    # Owner rule 2026-11-25 (#26, point 4): age counts from the last COMPLETED copy, and a
    # copy that writes nothing is its own alarm. RU4 pinned "running longer than crit =
    # WARNING" -- a long copy that moves is not a finding; a stalled one is.
    ZFS_PROGRESS_DIR="$TMPD/ruprog"; export ZFS_PROGRESS_DIR; mkdir -p "$ZFS_PROGRESS_DIR"
    _rurec() { printf '{"dataset":"tank/src","target":"rotpool/replica/src","label":"","mode":"full","base":"","job":"j","wire_bytes":%s,"peer":"","direction":"pull","total_bytes":%s,"done_bytes":%s,"rate_bps":3000000,"eta_seconds":7200,"started_epoch":1,"updated_epoch":%s,"pid":%s,"state":"running"}\n' "${3:--1}" "${2:-287347200000}" "$1" "$(date +%s)" "$RU_PID" > "$ZFS_PROGRESS_DIR/j.json"; }
    _ruflow() { read -r _a _b _c < "$STATE/rep.flow"; printf '%s %s %s\n' "$_a" "$(( $(date +%s) - $1 ))" "$_c" > "$STATE/rep.flow"; }
    printf '%s %s %s\n' "$RU_PID" "$RU_ST" "$(( $(date +%s) - 6 * 86400 ))" > "$STATE/rep.running"
    date +%s > "$STATE/rep.current"; rm -f "$STATE/rep.flow"; _rurec 247000000000
    out="$(g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU4: a copy running 6 days that MOVES, last completed copy fresh: OK" "0" "$rc"
    has "the last completed copy; a copy is running since" "$out" && has "230.0G of 267.6G at 2M/s" "$out" \
        && ok "RU4: ...says both, with the progress" || bad "RU4: ...says both, with the progress" "$out"
    _ruflow 7200
    out="$(g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU5: the same bytes for 2 h is a WARNING (kopia stoi)" "1" "$rc"
    has "STALLED:" "$out" && has "no bytes written for 2h" "$out" && ok "RU5: ...says STALLED and for how long" || bad "RU5: ...says STALLED" "$out"
    _ruflow 25200
    out="$(g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU5: ...for 7 h it is CRITICAL" "2" "$rc"
    _rurec 248000000000
    out="$(g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU5: control -- the bytes move again: OK, the stall clock restarts" "0" "$rc"
    # #49 (pve0 2026-11-27): zfs send -v stops printing once pvesr renames the sent snapshot
    # under it -- done_bytes froze for hours while mbuffer's wire count kept rising.
    _ruflow 25200; _rurec 248000000000 "" 75000000000
    out="$(g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU5b: done_bytes frozen 7 h but wire_bytes moves: OK, not STALLED" "0" "$rc"
    _ruflow 25200
    out="$(g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU5b: control -- both counters frozen 7 h is CRITICAL" "2" "$rc"
    # Reviewer on #1408: the stall record is keyed by "pid:start". The same PID with another
    # start time (a reused PID), or an old-format record (pid alone), carrying the same
    # signature and an 8 h old clock, is not this run's stall: the clock restarts.
    read -r _a _b _c < "$STATE/rep.flow"
    check "RU8: the stall record names the holder as pid:start" "$RU_PID:$RU_ST" "$_a"
    printf '%s %s %s\n' "$RU_PID:1" "$(( $(date +%s) - 30001 ))" "$_c" > "$STATE/rep.flow"
    out="$(ZFS_STALL_STOP=0 g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU8b: a record of the same PID with another start time does not carry its stall: OK" "0" "$rc"
    printf '%s %s %s\n' "$RU_PID" "$(( $(date +%s) - 30001 ))" "$_c" > "$STATE/rep.flow"
    out="$(ZFS_STALL_STOP=0 g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU8c: an old-format record (pid alone) restarts the clock: OK" "0" "$rc"
    printf '%s %s %s\n' "$RU_PID:$RU_ST" "$(( $(date +%s) - 30001 ))" "$_c" > "$STATE/rep.flow"
    out="$(ZFS_STALL_STOP=0 g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU8d: control -- the same pid:start 8 h unchanged is CRITICAL" "2" "$rc"
    _rurec 248000000000
    rm -f "$ZFS_PROGRESS_DIR/j.json"; _ruflow 25200
    out="$(g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU5: control -- no progress record visible is not 'stalled'" "0" "$rc"
    has "progress not visible here" "$out" && ok "RU5: ...and says it cannot see the progress" || bad "RU5: ...says not visible" "$out"
    echo "$(( $(date +%s) - 6 * 86400 ))" > "$STATE/rep.current"; _rurec 249000000000
    out="$(g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU6: last COMPLETED copy 6 days ago is CRITICAL though a copy runs" "2" "$rc"
    has "age=6d" "$out" && ok "RU6: ...counted from the last completed copy" || bad "RU6: ...age from last completed" "$out"
    rm -f "$STATE/rep.current" "$STATE/rep.synced"
    out="$(g age rotpool rep --warn 3d --crit 5d)"; rc=$?
    check "RU7: the FIRST copy running is OK, not 'no copy ever recorded'" "0" "$rc"
    has "first copy: a copy is running since" "$out" && has "dataset ends ~" "$out" \
        && ok "RU7: ...says first copy, with the end estimate" || bad "RU7: ...first copy + estimate" "$out"
    # Lab pve10 2026-11-25: an 80 MB dataset read "0G of 0G" -- below 1 GiB the size is in MiB.
    _rurec 56235224 84043376
    out="$(g age rotpool rep --warn 3d --crit 5d)"
    has "src: 53M of 80M at 2M/s" "$out" && ok "RU7b: below 1 GiB the progress says MiB (53M of 80M), not 0G of 0G" || bad "RU7b: MiB below 1 GiB" "$out"
    # #63 (lab pve9b 2026-11-27): wire_bytes ahead of done_bytes is named, and under 1 MiB/s the
    # rate is KiB ("at 0M/s" before). Control: RU7b (no wire count) has no "on the wire".
    printf '{"dataset":"tank/src","target":"rotpool/replica/src","label":"","mode":"full","base":"","job":"j","wire_bytes":575000000,"peer":"","direction":"pull","total_bytes":1000000000,"done_bytes":381000000,"rate_bps":500000,"eta_seconds":7200,"started_epoch":1,"updated_epoch":%s,"pid":%s,"state":"running"}\n' "$(date +%s)" "$RU_PID" > "$ZFS_PROGRESS_DIR/j.json"
    out7c="$(g age rotpool rep --warn 3d --crit 5d)"
    has "src: 363M of 953M (548M on the wire) at 488K/s" "$out7c" && ! has "on the wire" "$out" \
        && ok "RU7c: wire bytes ahead of done bytes are named; under 1 MiB/s the rate is K/s" || bad "RU7c: wire bytes and K/s" "$out7c"
    rm -f "$ZFS_PROGRESS_DIR/j.json" "$STATE/rep.flow"; unset ZFS_PROGRESS_DIR
    # U178: `running` says so; U169: `forget` under a running copy keeps that run's records.
    out="$(g running rotpool rep)"; rc=$?
    check "RU-F1: running -- a live copy is 0" "0" "$rc"
    has "is running since" "$out" && ok "RU-F1: ...and says since when" || bad "RU-F1: ...says since when" "$out"
    for f in current synced last-seen; do echo x > "$STATE/rep.$f"; done
    : > "$STATE/rep.running.lock"
    out="$(g forget rotpool rep)"; rc=$?
    check "RU-F2: forget during a running copy is 75" "75" "$rc"
    check "RU-F2: ...the run's records stay, the rest is gone" "rep.imported-by-us rep.running rep.running.lock" \
        "$(cd "$STATE" && ls rep.* 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//')"
    # Control: the holder dies -- its record is a dead run's and blocks nothing.
    kill "$RU_PID" 2>/dev/null; wait "$RU_PID" 2>/dev/null
    rm -f "$STATE/rep.imported-by-us"
    POOLS="hdd"; IMPORTABLE="rotpool"; : > "$IMPORTED_LOG"
    out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
    check "RU5: a record left by a dead run does not block (attach imports)" "0" "$rc"
    check "RU5: ...the pool is imported" "rotpool" "$(cat "$IMPORTED_LOG")"
    POOLS="hdd rotpool"; IMPORTABLE=""
    g detach rotpool rep >/dev/null
    rm -f "$STATE"/rep.running "$STATE"/rep.imported-by-us
    # U169: no live copy -- running is 1, forget removes every state file of the label;
    # an imported pool keeps its imported-by-us marker. Another label's files stay.
    out="$(g running rotpool rep)"; rc=$?
    check "RU-F3: running -- no live copy is 1" "1" "$rc"
    for f in current synced last-seen running running.lock imported-by-us; do echo x > "$STATE/rep.$f"; done
    echo x > "$STATE/other.current"
    POOLS="hdd"; out="$(g forget rotpool rep)"; rc=$?
    check "RU-F4: forget with no copy running is 0" "0" "$rc"
    check "RU-F4: ...every state file of the label is gone" "" "$(cd "$STATE" && ls rep.* 2>/dev/null)"
    check "RU-F4: ...another label's file stays" "x" "$(cat "$STATE/other.current" 2>/dev/null)"
    printf 'guid=%s\n' "$POOL_GUID" > "$STATE/rep.imported-by-us"
    POOLS="hdd rotpool"; out="$(g forget rotpool rep)"; rc=$?
    check "RU-F5: forget keeps imported-by-us while the pool is imported" "rep.imported-by-us" "$(cd "$STATE" && ls rep.* 2>/dev/null)"
    rm -f "$STATE/rep.imported-by-us" "$STATE/other.current"

    # FAIL CLOSED (REV-20261106-189). A claim that cannot be written (a directory
    # where rep.running belongs) or a lock that cannot be created must stop
    # attach BEFORE the import; and a second run must not then export the
    # medium the first run holds.
    POOLS="hdd"; IMPORTABLE="rotpool"; : > "$IMPORTED_LOG"; : > "$EXPORTED_LOG"
    rm -f "$STATE/rep.running"; mkdir "$STATE/rep.running"
    out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
    check "RU6: a run claim that cannot be written stops attach (rc 2)" "2" "$rc"
    check "RU6: ...before anything is imported" "" "$(cat "$IMPORTED_LOG")"
    has "will not proceed" "$out" && ok "RU6: ...and says why" || bad "RU6: ...and says why" "$out"
    # The other run's medium: imported, its marker matches -- a detach that
    # cannot read the record must not export it.
    POOLS="hdd rotpool"; IMPORTABLE=""
    printf 'guid=%s\n' "$POOL_GUID" > "$STATE/rep.imported-by-us"
    out="$(g detach rotpool rep --engine-rc 75)"; rc=$?
    check "RU7: detach with an unreadable run record does not export" "" "$(cat "$EXPORTED_LOG")"
    check "RU7: ...and is not reported as success" "2" "$rc"
    has "DO NOT UNPLUG" "$out" && ok "RU7: ...and says DO NOT UNPLUG" || bad "RU7: ...and says DO NOT UNPLUG" "$out"
    rmdir "$STATE/rep.running"; rm -f "$STATE/rep.imported-by-us"
    # Garbage in the record is the same unknown.
    echo "not a record" > "$STATE/rep.running"
    printf 'guid=%s\n' "$POOL_GUID" > "$STATE/rep.imported-by-us"
    out="$(g detach rotpool rep)"; rc=$?
    check "RU8: detach with a garbage run record does not export" "" "$(cat "$EXPORTED_LOG")"
    echo "12345" > "$STATE/rep.running"      # numeric, but not pid + start + since
    out="$(g detach rotpool rep)"; rc=$?
    check "RU8: ...nor with a truncated one (one field)" "" "$(cat "$EXPORTED_LOG")"
    rm -f "$STATE/rep.running" "$STATE/rep.imported-by-us"
    # A lock that cannot be created (a directory in its place).
    POOLS="hdd"; IMPORTABLE="rotpool"; : > "$IMPORTED_LOG"
    rm -f "$STATE/rep.running.lock"; mkdir "$STATE/rep.running.lock"
    out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
    check "RU9: a run lock that cannot be created stops attach (rc 2)" "2" "$rc"
    check "RU9: ...before anything is imported" "" "$(cat "$IMPORTED_LOG")"
    rmdir "$STATE/rep.running.lock"
    # Control: healthy state again -- attach imports, its own detach exports.
    out="$(g attach rotpool rep --dataset rotpool/replica)"; rc=$?
    check "RU10: control -- with a sound state dir attach imports" "0" "$rc"
    POOLS="hdd rotpool"; IMPORTABLE=""; : > "$EXPORTED_LOG"
    rm -f "$STATE/rep.running"   # a separate g() call is a different run; clear the claim as its end would
    out="$(g detach rotpool rep)"; rc=$?
    check "RU10: ...and with no record detach exports as before" "rotpool" "$(cat "$EXPORTED_LOG")"
    rm -f "$STATE"/rep.running "$STATE"/rep.imported-by-us

    # #107: the cron bracket's own shape -- attach in the INNER subshell, detach in the OUTER
    # one (gen-cron media_bracket). The run's record must be gone after its detach; it stayed
    # after every run (a firm's replica 2026-12-04, the lab's too).
    POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica"; : > "$IMPORTED_LOG"
    _br="( trap : TERM INT HUP; ( trap \"exit 143\" TERM INT HUP; bash \"\$GATE\" attach rotpool rep --dataset rotpool/replica; a=\$?; if [ \$a -eq 0 ]; then m=0; elif [ \$a -eq 1 ]; then m=0; else m=\$a; fi; exit \$m ); m=\$?; bash \"\$GATE\" detach rotpool rep --engine-rc \$m; d=\$?; [ \$m -ne 0 ] && exit \$m; exit \$d )"
    out="$(PATH="$BIN:$PATH" MEDIA_STATE_DIR="$STATE" GATE="$GATE" sh -c "$_br" 2>&1)"; rc=$?
    check "#107 bracket: attach imported" "rotpool" "$(cat "$IMPORTED_LOG")"
    [ ! -e "$STATE/rep.running" ] && ok "#107 bracket: the run's record is gone after its detach" \
                                  || bad "#107 bracket: the run's record is gone after its detach" "$(cat "$STATE/rep.running") | $out"
    # A dead run's record left by an older package goes with the next detach.
    printf '%s %s %s\n' 999999 1 "$(date +%s)" > "$STATE/rep.running"
    POOLS="hdd"; IMPORTABLE=""
    out="$(g detach rotpool rep)"
    [ ! -e "$STATE/rep.running" ] && ok "#107 a dead run's leftover record goes with the next detach" \
                                  || bad "#107 a dead run's leftover record goes with the next detach" "$out"
    # Control: a LIVE holder's record survives another run's detach.
    sleep 60 & _lp=$!   # its own: RU_PID's sleep may have ended by now
    printf '%s %s %s\n' "$_lp" "$(awk '{print $22}' "/proc/$_lp/stat")" "$(date +%s)" > "$STATE/rep.running"
    out="$(g detach rotpool rep)"
    check "#107 control: a live run's record stays" "$_lp" "$(cut -d' ' -f1 "$STATE/rep.running" 2>/dev/null)"
    kill "$_lp" 2>/dev/null; wait "$_lp" 2>/dev/null
    rm -f "$STATE"/rep.running "$STATE"/rep.imported-by-us
fi
POOLS="hdd"; IMPORTABLE=""

# ---------------------------------------------------------------------------
# USB queue depth at every attach (owner direction 2026-11-09, pve1 measurement:
# usb-storage disk nr_requests=2 -> zfs recv 10 MB/s; 128 -> 65 MB/s).
# A fake /sys/block: sdb and sdd are USB (the real device path has a usbN
# component), sdc is USB but already deep, sda is SATA. The gate must raise ONLY
# the shallow USB disks, before the import, and must not fail when sysfs is absent.
# ---------------------------------------------------------------------------
FS="$TMPD/sys"; mkdir -p "$FS/block"
for spec in "sda:pci0/ata1:2" "sdb:pci0/usb2/2-1:2" "sdc:pci0/usb2/2-2:256" "sdd:pci0/usb3/3-1:1"; do
    n="${spec%%:*}"; rest="${spec#*:}"; path="${rest%%:*}"; v="${rest##*:}"
    mkdir -p "$FS/dev/$path/$n/queue"; echo "$v" > "$FS/dev/$path/$n/queue/nr_requests"
    ln -s "$FS/dev/$path/$n" "$FS/block/$n" 2>/dev/null
done
case "$(readlink -f "$FS/block/sdb" 2>/dev/null)" in
*/usb2/*)
    POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool rotpool/replica"; : > "$IMPORTED_LOG"; : > "$EXPORTED_LOG"
    out="$(MEDIA_SYS_BLOCK="$FS/block" g attach rotpool rep --dataset rotpool/replica)"; rc=$?
    check "USBQ1: attach with a shallow USB disk still succeeds" "0" "$rc"
    check "USBQ2: a USB disk at nr_requests=2 is raised to 128 before the import" "128" "$(cat "$FS/dev/pci0/usb2/2-1/sdb/queue/nr_requests")"
    check "USBQ3: a USB disk at nr_requests=1 is raised too" "128" "$(cat "$FS/dev/pci0/usb3/3-1/sdd/queue/nr_requests")"
    check "USBQ4: a non-USB disk is NOT touched" "2" "$(cat "$FS/dev/pci0/ata1/sda/queue/nr_requests")"
    check "USBQ5: a USB disk already deeper than 128 is NOT lowered" "256" "$(cat "$FS/dev/pci0/usb2/2-2/sdc/queue/nr_requests")"
    has "USB disk sdb nr_requests 2 -> 128" "$out" && ok "USBQ6: the raise is logged" || bad "USBQ6: the raise is logged" "$out"
    # ordering: the log line comes before the import's own "imported" bookkeeping
    check "USBQ7: the medium was imported after the raise" "rotpool" "$(cat "$IMPORTED_LOG")"
    rm -f "$STATE"/rep.running "$STATE"/rep.imported-by-us
    POOLS="hdd"; IMPORTABLE=""; DATASETS="hdd"
    out="$(MEDIA_SYS_BLOCK="$TMPD/no-such-sysfs" g attach rotpool rep)"; rc=$?
    check "USBQ8: no sysfs at all is a no-op, the gate carries on (absent medium = 1, not a crash)" "1" "$rc"
    has "nr_requests" "$out" && bad "USBQ9: nothing about nr_requests is logged without sysfs" "$out" || ok "USBQ9: nothing about nr_requests is logged without sysfs"
    ;;
*) echo "SKIP USBQ: this host cannot make symlinks into a fake /sys/block" ;;
esac
# the gate sources lib-backup-common.sh from its own directory; without it: rc 2, said plainly
mkdir -p "$TMPD/nolib" && cp "$GATE" "$TMPD/nolib/zfs-media-gate.sh"
out="$(PATH="$BIN:$PATH" MEDIA_STATE_DIR="$STATE" bash "$TMPD/nolib/zfs-media-gate.sh" status rotpool rep 2>&1)"; rc=$?
check "USBQ10: a gate without lib-backup-common.sh beside it refuses with rc 2" "2" "$rc"
has "cannot read" "$out" && has "lib-backup-common.sh" "$out" && ok "USBQ11: ...and names the missing library" || bad "USBQ11: ...and names the missing library" "$out"

# U183 (Site-A 2026-11-09): a first copy that cannot fit is refused before the engine
# starts -- rc 2 with both numbers, the medium exported. Passive (--prefix -) so the
# quiet check does not decide first. rotpool/replica exists; rotpool/replica/tank/src
# does not (first copy) unless FIRST=no.
u183() {   # <recursive 0/1> ; env SRC_USED SRC_UDS SRC_USN MED_AVAIL FIRST
    rm -f "$STATE/rep.imported-by-us" "$STATE/rep.running"
    POOLS="hdd"; IMPORTABLE="rotpool"; : > "$IMPORTED_LOG"; : > "$EXPORTED_LOG"
    DATASETS="hdd rotpool/replica tank/src"
    [ "${FIRST:-yes}" = no ] && DATASETS="$DATASETS rotpool/replica/tank/src"
    export SRC_USED SRC_UDS SRC_USN MED_AVAIL
    out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix - $([ "$1" = 1 ] && echo --recursive))"; rc=$?
    POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1
}
SRC_USED=1000000000; SRC_UDS=""; MED_AVAIL=500000000; FIRST=yes; u183 1
if [ "$rc" = 2 ] && has "REFUSING: the first copy of tank/src needs about" "$out" && has "has 477M free" "$out" \
   && grep -qx rotpool "$EXPORTED_LOG"; then
    ok "U183a: recursive first copy bigger than the medium's free space -- refused rc 2 with both sizes, medium exported"
else
    bad "U183a: too small refused" "rc=$rc" "exported: $(cat "$EXPORTED_LOG")" "$out"
fi
MED_AVAIL=5000000000; u183 1
check "U183b: control -- the same copy with room enough is let through" "0" "$rc"
SRC_UDS=300000000; SRC_USN=100000000; MED_AVAIL=500000000; u183 0
check "U183c: not recursive -- sized by that dataset (400M of a 1G tree) and let through" "0" "$rc"
SRC_UDS=""; MED_AVAIL=1; FIRST=no; u183 1
check "U183d: the copy already on the medium is no first copy -- not sized, let through" "0" "$rc"
SRC_USED=""; SRC_UDS=""; MED_AVAIL=""; FIRST=yes; u183 1
check "U183e: sizes unreadable -- the check is skipped, not guessed" "0" "$rc"
unset SRC_USED SRC_UDS SRC_USN MED_AVAIL FIRST
DATASETS="hdd rotpool/replica tank/src tank/src/a"

# ---------------------------------------------------------------------------
# R194 (REV-20261112-194). F4: a tree listing that failed or came back without
# the source is UNKNOWN, never quiet. F2: lineage by GUID, unknown is not foreign.
# F3: a pool imported before this run gets the same lineage and capacity checks,
# and an operator's import is never exported by a refusal.
# ---------------------------------------------------------------------------
r194_reset() {
    rm -f "$STATE/rep.imported-by-us" "$STATE/rep.running" "$STATE/rep.synced"
    : > "$IMPORTED_LOG"; : > "$EXPORTED_LOG"
}
r194_put_back() { POOLS="hdd rotpool"; IMPORTABLE=""; g detach rotpool rep >/dev/null 2>&1; POOLS="hdd"; IMPORTABLE="rotpool"; }

# F4: L1's shape -- a quiet source, a record naming the newest snapshot -- skips
# (rc 1, never imported) only when the tree listing is complete.
POOLS="hdd"; IMPORTABLE="rotpool"; POOL_GUID=11111111
DATASETS="hdd rotpool/replica tank/src tank/src/a"
SRC_TREE="tank/src tank/src/a"; SRC_SNAP="replica_s2"; SRC_WRITTEN=0; export TREE_RC=0
f4() { r194_reset; printf 'guid=11111111\nsnap:tank/src=replica_s2\n' > "$STATE/rep.synced"
       out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
       [ "$rc" = 0 ] && r194_put_back; }
f4; check "R194-F4a: control -- a complete quiet tree is skipped" "1" "$rc"
SRC_TREE_tank_src=""; export SRC_TREE_tank_src
f4; check "R194-F4b: THE ROOT PROBE PASSES, THE TREE LISTING IS EMPTY -- unknown, imported, not skipped" "0" "$rc"
unset SRC_TREE_tank_src; TREE_RC=1; SRC_TREE=""
f4; check "R194-F4c: the tree listing FAILS with no output -- imported, not skipped" "0" "$rc"
SRC_TREE="tank/src"
f4; check "R194-F4d: the tree listing FAILS after partial output -- imported, not skipped" "0" "$rc"
TREE_RC=0; SRC_TREE="tank/src tank/src/a"; SRC_WRITTEN_tank_src_a=4096; export SRC_WRITTEN_tank_src_a
f4; check "R194-F4e: control -- a child with new work is imported" "0" "$rc"
unset SRC_WRITTEN_tank_src_a TREE_RC

# F2: target rotpool/replica/tank/src exists and holds the family.
DATASETS="hdd rotpool/replica rotpool/replica/tank/src tank/src"
SRC_TREE="tank/src"; SRC_WRITTEN=0
f2() { r194_reset
       out="$(g attach rotpool rep --dataset rotpool/replica --source tank/src --prefix replica_)"; rc=$?
       [ "$rc" = 0 ] && r194_put_back; }
export SNAPS_tank_src="replica_new:777" SNAPS_rotpool_replica_tank_src="replica_old:777"
f2; check "R194-F2a: DIFFERENT NAMES, SAME GUID -- the same snapshot, not refused" "0" "$rc"
has "DIFFERENT lineage" "$out" && bad "R194-F2a: ...and no lineage diagnosis" "$out" || ok "R194-F2a: ...and no lineage diagnosis"
export SNAPS_tank_src="replica_new:777" SNAPS_rotpool_replica_tank_src="replica_new:778"
f2; check "R194-F2b: SAME NAME, DIFFERENT GUID -- not the same snapshot, refused" "2" "$rc"
has "rotpool" "$(cat "$EXPORTED_LOG")" && ok "R194-F2b: ...and the medium this run imported is exported" || bad "R194-F2b: ...exported" "$(cat "$EXPORTED_LOG")"
export SNAPS_tank_src="replica_new:900" SNAPS_rotpool_replica_tank_src="replica_old:777" BM_GUID_tank_src=777
f2; check "R194-F2c: the target's LATEST snapshot survives as a source bookmark -- not refused" "0" "$rc"
export SNAPS_rotpool_replica_tank_src="replica_older:777 replica_old:555"
f2; check "R194-F2d: a bookmark of an OLDER target snapshot -- not refused" "0" "$rc"
export BM_GUID_tank_src=556
f2; check "R194-F2e: control -- no GUID in common at all is refused" "2" "$rc"
export SNAPLIST_FAIL_tank_src=1
f2; check "R194-F2f: THE SOURCE'S SNAPSHOT LIST CANNOT BE READ -- unknown, not refused" "0" "$rc"
has "zfs destroy" "$out" && bad "R194-F2f: ...and no destroy advice on a guess" "$out" || ok "R194-F2f: ...and no destroy advice on a guess"
unset SNAPLIST_FAIL_tank_src; export BM_FAIL_tank_src=1
f2; check "R194-F2g: the source's bookmark list cannot be read -- unknown, not refused" "0" "$rc"
unset BM_FAIL_tank_src; export SNAPLIST_FAIL_rotpool_replica_tank_src=1
f2; check "R194-F2h: the target's snapshot list cannot be read -- unknown, not refused" "0" "$rc"
unset SNAPLIST_FAIL_rotpool_replica_tank_src; export SNAPS_rotpool_replica_tank_src="replica_old:-"
f2; check "R194-F2i: a target snapshot listed without a GUID -- unknown, not refused" "0" "$rc"
unset SNAPS_tank_src SNAPS_rotpool_replica_tank_src BM_GUID_tank_src

# F3: the pool is ALREADY imported. "ours" = our marker; "theirs" = no marker.
f3() {   # <ours|theirs> <args...>
    local who="$1"; shift
    r194_reset; POOLS="hdd rotpool"; IMPORTABLE=""
    [ "$who" = ours ] && printf 'pool=rotpool\nguid=11111111\n' > "$STATE/rep.imported-by-us"
    out="$(g attach rotpool rep --dataset rotpool/replica "$@")"; rc=$?
}
# Capacity: tank/src has no copy on the medium yet (a first copy).
DATASETS="hdd rotpool/replica tank/src"; export SRC_USED=1000000000 MED_AVAIL=500000000
f3 ours --source tank/src --prefix - --recursive
check "R194-F3a: OUR OWN EARLIER IMPORT, FIRST COPY TOO BIG -- refused" "2" "$rc"
check "R194-F3a: ...and exported, since we imported it" "rotpool" "$(cat "$EXPORTED_LOG")"
[ -f "$STATE/rep.imported-by-us" ] && bad "R194-F3a: ...and the marker cleared once exported" "marker kept" || ok "R194-F3a: ...and the marker cleared once exported"
EXPORT_FAILS=1; f3 ours --source tank/src --prefix - --recursive; EXPORT_FAILS=""
check "R194-F3b: our import, export FAILS -- still refused" "2" "$rc"
[ -f "$STATE/rep.imported-by-us" ] && ok "R194-F3b: ...the marker SURVIVES for detach" || bad "R194-F3b: ...the marker SURVIVES for detach" "marker deleted"
has "DO NOT UNPLUG" "$out" && ok "R194-F3b: ...with the DO NOT UNPLUG warning" || bad "R194-F3b: ...with the DO NOT UNPLUG warning" "$out"
f3 theirs --source tank/src --prefix - --recursive
check "R194-F3c: AN OPERATOR'S IMPORT, FIRST COPY TOO BIG -- refused" "2" "$rc"
check "R194-F3c: ...AND NOT EXPORTED -- it is not ours" "" "$(cat "$EXPORTED_LOG")"
export MED_AVAIL=5000000000
f3 theirs --source tank/src --prefix - --recursive
check "R194-F3d: control -- an operator's import with room enough is used" "0" "$rc"
check "R194-F3d: ...and not exported" "" "$(cat "$EXPORTED_LOG")"
f3 ours --source tank/src --prefix - --recursive
check "R194-F3e: control -- our own import with room enough is used" "0" "$rc"
unset SRC_USED MED_AVAIL
# Lineage on an already-imported pool.
DATASETS="hdd rotpool/replica rotpool/replica/tank/src tank/src"
export SNAPS_tank_src="replica_new:900" SNAPS_rotpool_replica_tank_src="replica_old:777"
f3 theirs --source tank/src --prefix replica_
check "R194-F3f: AN OPERATOR'S IMPORT HOLDING A FOREIGN LINEAGE -- refused" "2" "$rc"
check "R194-F3f: ...and not exported" "" "$(cat "$EXPORTED_LOG")"
f3 ours --source tank/src --prefix replica_
check "R194-F3g: our own import holding a foreign lineage -- refused" "2" "$rc"
check "R194-F3g: ...and exported" "rotpool" "$(cat "$EXPORTED_LOG")"
unset SNAPS_tank_src SNAPS_rotpool_replica_tank_src
r194_reset; POOLS="hdd"; IMPORTABLE="rotpool"
DATASETS="hdd rotpool/replica tank/src tank/src/a"

# ---------------------------------------------------------------------------
# #29 (owner 2026-11-29): the scrub of the medium, on the detach that exports, after a good
# copy, when the pool's own last scrub is older than 30 days (or missing, paused, unreadable).
# The export waits at most MEDIA_SCRUB_WAIT, then the scrub is paused. Lab: pve10/pve14 live.
# #191 (field 2026-12-07): a paused sequential scrub restarted from its last checkpoint (every
# 7200 s) and a 3600 s window never kept one. The scrub due once in 30 days runs to its end:
# the default is no limit (0).
_sw="$(sed -n 's/^MEDIA_SCRUB_WAIT="\${MEDIA_SCRUB_WAIT:-\([0-9]*\)}".*/\1/p' "$GATE")"
if [ "$_sw" = 0 ]; then ok "#191: the scrub due once in 30 days has no time limit by default (MEDIA_SCRUB_WAIT=0)"
else bad "#191: the due scrub has no time limit by default" "MEDIA_SCRUB_WAIT default [$_sw]"; fi
export SCRUB_LOG="$TMPD/scrub.log" SCAN_STATE="$TMPD/scan"
sc() {   # detach <engine-rc> after an attach of rotpool for label sc; env from the caller
    : > "$EXPORTED_LOG"; : > "$SCRUB_LOG"; rm -f "$STATE/sc."* "$SCAN_STATE"
    POOLS="hdd"; IMPORTABLE="rotpool"
    g attach rotpool sc --dataset rotpool/replica >/dev/null 2>&1
    POOLS="hdd rotpool"; IMPORTABLE=""
    out="$(g detach rotpool sc --engine-rc "$1")"; rc=$?
    POOLS="hdd"; IMPORTABLE="rotpool"
}
_ok="scrub repaired 0B in 00:00:09 with 0 errors on $(LC_ALL=C date)"
SCAN_LINE="none requested" SCAN_AFTER="$_ok" sc 0
check "S29a never scrubbed, good copy: scrub, record done 0 ONLINE, exported" "scrub rotpool|done 0 ONLINE|rotpool|0" \
      "$(cat "$SCRUB_LOG")|$(cut -d' ' -f2- "$STATE/sc.scrub" 2>/dev/null)|$(cat "$EXPORTED_LOG")|$rc"
SCAN_LINE="none requested" SCAN_AFTER="$_ok" sc 1
check "S29b a failed copy: no scrub, exported at once" "|rotpool" "$(cat "$SCRUB_LOG")|$(cat "$EXPORTED_LOG")"
SCAN_LINE="scrub repaired 0B in 00:00:01 with 0 errors on $(LC_ALL=C date -d '-40 days')" SCAN_AFTER="$_ok" sc 0
check "S29c last scrub 40 days ago: due" "scrub rotpool" "$(cat "$SCRUB_LOG")"
SCAN_LINE="scrub repaired 0B in 00:00:01 with 0 errors on $(LC_ALL=C date -d '-10 days')" sc 0
check "S29d last scrub 10 days ago: not due, exported" "|rotpool" "$(cat "$SCRUB_LOG")|$(cat "$EXPORTED_LOG")"
SCAN_LINE="none requested" WAIT_RC=124 sc 0
check "S29e not finished within the wait: paused before the export, record paused" \
      "scrub rotpool scrub -p rotpool|paused|rotpool" \
      "$(tr '\n' ' ' < "$SCRUB_LOG" | sed 's/ $//')|$(cut -d' ' -f2 "$STATE/sc.scrub" 2>/dev/null)|$(cat "$EXPORTED_LOG")"
SCAN_LINE="none requested" WAIT_RC=124 PAUSE_RC=1 sc 0
check "S29f the pause fails: said, record failed, the export still tried" "1|failed|rotpool" \
      "$(has 'could not pause' "$out" && echo 1)|$(cut -d' ' -f2 "$STATE/sc.scrub" 2>/dev/null)|$(cat "$EXPORTED_LOG")"
SCAN_LINE="none requested" SCAN_AFTER="scrub repaired 4K in 00:00:09 with 2 errors on $(LC_ALL=C date)" sc 0
check "S29g errors found: WARNING said, record done 2" "1|done 2 ONLINE" \
      "$(has "found 2 error(s)" "$out" && echo 1)|$(cut -d' ' -f2- "$STATE/sc.scrub" 2>/dev/null)"
SCAN_LINE="resilver in progress since $(LC_ALL=C date)" sc 0
check "S29h a resilver is not touched" "|rotpool" "$(cat "$SCRUB_LOG")|$(cat "$EXPORTED_LOG")"
MEDIA_SCRUB_DAYS=0 SCAN_LINE="none requested" sc 0
check "S29i MEDIA_SCRUB_DAYS=0 turns it off" "" "$(cat "$SCRUB_LOG")"
MEDIA_SCRUB_FORCE=1 SCAN_AFTER="$_ok" sc 0
check "S29j MEDIA_SCRUB_FORCE=1 (scrub-media): a fresh scrub is done again" "scrub rotpool" "$(cat "$SCRUB_LOG")"
SCAN_LINE="scrub repaired 0B in 00:00:01 with 0 errors on Garbage 99" SCAN_AFTER="$_ok" sc 0
check "S29k a date that does not parse: due (a scrub only reads)" "scrub rotpool" "$(cat "$SCRUB_LOG")"
# The age monitor turns a scrub with errors into a WARNING; a clean one only adds its date.
date +%s > "$STATE/sc.current"
echo "$(date +%s) done 0 ONLINE" > "$STATE/sc.scrub"
out="$(g age rotpool sc --warn 7d --crit 14d)"; rc=$?
check "S29l age: a clean scrub stays OK and names its date" "0|1" "$rc|$(has "scrub=$(date +%F):done errors=0" "$out" && echo 1)"
echo "$(date +%s) done 3 DEGRADED" > "$STATE/sc.scrub"
out="$(g age rotpool sc --warn 7d --crit 14d)"; rc=$?
check "S29m age: a scrub with errors is a WARNING (rc 1)" "1|1" "$rc|$(has 'THE LAST SCRUB FOUND A PROBLEM' "$out" && echo 1)"
echo "$(date +%s) failed - -" > "$STATE/sc.scrub"
out="$(g age rotpool sc --warn 7d --crit 14d)"; rc=$?
check "S29q age: a scrub that could not run is a WARNING too (rc 1)" "1|1" "$rc|$(has 'COULD NOT RUN OR REPORT' "$out" && echo 1)"
# The `scrub` verb (scrub-media, the GUI button): on an imported pool, whoever imported it,
# whatever the date; nothing exported. Not imported: rc 1, nothing run.
: > "$EXPORTED_LOG"; : > "$SCRUB_LOG"; rm -f "$STATE/sc."* "$SCAN_STATE"; POOLS="hdd rotpool"
out="$(SCAN_AFTER="$_ok" g scrub rotpool sc)"; rc=$?
check "S29n scrub verb on a pool imported by someone else: scrubbed, recorded, rc 0, not exported" \
      "0|scrub rotpool|done|" "$rc|$(cat "$SCRUB_LOG")|$(cut -d' ' -f2 "$STATE/sc.scrub" 2>/dev/null)|$(cat "$EXPORTED_LOG")"
: > "$SCRUB_LOG"; rm -f "$STATE/sc."*; POOLS="hdd"
out="$(g scrub rotpool sc)"; rc=$?
check "S29o scrub verb, pool not imported: rc 1, nothing run" "1|" "$rc|$(cat "$SCRUB_LOG")"
: > "$SCRUB_LOG"; rm -f "$STATE/sc."* "$SCAN_STATE"; POOLS="hdd rotpool"
out="$(SCRUB_RC=1 g scrub rotpool sc)"; rc=$?
check "S29p scrub verb, the scrub cannot start: rc 2" "2" "$rc"
: > "$SCRUB_LOG"; rm -f "$STATE/sc."* "$SCAN_STATE"
out="$(MEDIA_SCRUB_DAYS=0 SCAN_AFTER="$_ok" g scrub rotpool sc)"; rc=$?
check "S29r scrub verb with the automatic scrub off (DAYS=0): the button still scrubs" "0|scrub rotpool" "$rc|$(cat "$SCRUB_LOG")"
# REV-20261129-B02 B2: a FINISHED resilver stays in the scan line and is no scrub -- due,
# automatic and forced alike. A running one stays untouched (S29h).
_rsv="resilvered 1G in 00:01:00 with 0 errors on $(LC_ALL=C date)"
POOLS="hdd"; IMPORTABLE="rotpool"
SCAN_LINE="$_rsv" SCAN_AFTER="$_ok" sc 0
check "S29s a finished resilver, good copy: scrubbed, then exported" "scrub rotpool|rotpool|0" \
      "$(cat "$SCRUB_LOG")|$(cat "$EXPORTED_LOG")|$rc"
: > "$SCRUB_LOG"; rm -f "$STATE/sc."* "$SCAN_STATE"; POOLS="hdd rotpool"
out="$(SCAN_LINE="$_rsv" SCAN_AFTER="$_ok" g scrub rotpool sc)"; rc=$?
check "S29t scrub verb after a finished resilver: scrubs, rc 0" "0|scrub rotpool" "$rc|$(cat "$SCRUB_LOG")"
: > "$SCRUB_LOG"; rm -f "$SCAN_STATE"
out="$(SCAN_LINE="resilver in progress since $(LC_ALL=C date)" g scrub rotpool sc)"; rc=$?
check "S29t2 scrub verb during a running resilver: not touched" "" "$(cat "$SCRUB_LOG")"
# B1: another disk under the same pool name appears while the scrub waits. The gate does not
# pause it, does not export it, keeps its own marker, says why, and records the refusal.
GUID_FILE="$(mktemp)"; export GUID_FILE
POOLS="hdd"; IMPORTABLE="rotpool"
SCAN_LINE="none requested" WAIT_RC=124 WAIT_SWAP_GUID=99999999 sc 0
check "S29u disk swapped during the wait: no pause, no export, marker kept, rc 2, refusal recorded" \
      "scrub rotpool||1|2|refused|1" \
      "$(cat "$SCRUB_LOG")|$(cat "$EXPORTED_LOG")|$([ -f "$STATE/sc.imported-by-us" ] && echo 1)|$rc|$(cut -d' ' -f2 "$STATE/sc.export" 2>/dev/null)|$(has 'no longer the medium' "$out" && echo 1)"
: > "$GUID_FILE"
SCAN_LINE="none requested" SCAN_AFTER="$_ok" WAIT_SWAP_GUID=99999999 sc 0
check "S29u2 disk swapped during a scrub that finished: no export, rc 2" "|2" "$(cat "$EXPORTED_LOG")|$rc"
: > "$GUID_FILE"
# The button pins the GUID read after its attach: a different disk under the name is refused.
: > "$SCRUB_LOG"; rm -f "$STATE/sc."* "$SCAN_STATE"; POOLS="hdd rotpool"
out="$(MEDIA_SCRUB_GUID=22222222 g scrub rotpool sc)"; rc=$?
check "S29v scrub verb, the disk is not the one scrub-media attached: rc 2, no scrub" "2|" "$rc|$(cat "$SCRUB_LOG")"
# Ours (attach imported it, marker matches), but not the GUID scrub-media pinned: refused.
rm -f "$STATE/sc."*; POOLS="hdd"; IMPORTABLE="rotpool"
g attach rotpool sc --dataset rotpool/replica >/dev/null 2>&1
POOLS="hdd rotpool"; IMPORTABLE=""; : > "$EXPORTED_LOG"
out="$(MEDIA_SCRUB_GUID=22222222 g detach rotpool sc --engine-rc 2)"; rc=$?
check "S29v2 detach for scrub-media, not the disk it attached: no export, marker kept, rc 2" "2||1" \
      "$rc|$(cat "$EXPORTED_LOG")|$([ -f "$STATE/sc.imported-by-us" ] && echo 1)"
rm -f "$GUID_FILE"; unset GUID_FILE
# Note of the review: an incomplete result (no health) is a failed scrub, not a clean one.
POOLS="hdd"; IMPORTABLE="rotpool"
SCAN_LINE="none requested" SCAN_AFTER="$_ok" NO_HEALTH=1 sc 0
check "S29w scrub result without health: record failed, never 'finished'" "failed|" \
      "$(cut -d' ' -f2 "$STATE/sc.scrub" 2>/dev/null)|$(has "scrub of 'rotpool' finished" "$out" && echo 1)"
# B3: a good scrub, then the export fails. The record outlives the run, `age` says DO NOT
# UNPLUG while the pool is imported, and the next import by the gate clears it.
SCAN_LINE="none requested" SCAN_AFTER="$_ok" EXPORT_FAILS=1 sc 0
check "S29x good scrub, export refused: rc 2, export record failed" "2|failed" "$rc|$(cut -d' ' -f2 "$STATE/sc.export" 2>/dev/null)"
date +%s > "$STATE/sc.current"; echo "$(date +%s) done 0 ONLINE" > "$STATE/sc.scrub"
POOLS="hdd rotpool"
out="$(g age rotpool sc --warn 7d --crit 14d)"; rc=$?
check "S29x2 age, pool still imported: WARNING DO NOT UNPLUG (rc 1)" "1|1" "$rc|$(has 'THE LAST EXPORT failed' "$out" && has 'DO NOT UNPLUG' "$out" && echo 1)"
POOLS="hdd"
out="$(g age rotpool sc --warn 7d --crit 14d)"; rc=$?
check "S29x3 age, pool no longer imported: no export warning" "0|" "$rc|$(has 'THE LAST EXPORT' "$out" && echo 1)"
IMPORTABLE="rotpool"; g attach rotpool sc --dataset rotpool/replica >/dev/null 2>&1
check "S29x4 the next import by the gate clears the export record" "" "$([ -f "$STATE/sc.export" ] && echo kept)"
# #A3 (a production host 2026-12-14): the copy ended, the export waits for a scrub left unfinished
# on this disk (#191), and nothing said so. Now: recorded while it lasts, the job's log says
# DO NOT UNPLUG at once, `status`, `age` and the scrubwait verb (F6) say it; gone after.
_run="scrub in progress since $(LC_ALL=C date -d '-14 days')"
: > "$TMPD/joblog"; rm -f "$TMPD/probe.wait"
SCAN_LINE="$_run" SCAN_PCT="25.68%" SCAN_AFTER="$_ok" WAIT_SETS_SCAN=1 WAIT_PROBE="cp '$STATE/sc.scrubwait' '$TMPD/probe.wait'" \
    ZFS_JOB_LOG="$TMPD/joblog" ZFS_JOB_LABEL="job x" sc 0
check "A3a the wait is recorded while it lasts, the job log says it at once, exported, record gone" "1|1|rotpool|" \
      "$([ -s "$TMPD/probe.wait" ] && echo 1)|$(grep -c 'job x: the copy ended .*being scrubbed (25.68% done) -- DO NOT UNPLUG' "$TMPD/joblog")|$(cat "$EXPORTED_LOG")|$(ls "$STATE/sc.scrubwait" 2>/dev/null)"
# B20 round 2 F2: the detach's record says copy, the GUID it pinned and the waiter's pid.
read -r _pw_e _pw_g _pw_k _pw_p _ < "$TMPD/probe.wait" 2>/dev/null
check "A3a2 the detach's wait record: kind copy, pinned GUID, a pid" "11111111|copy|1" \
      "${_pw_g:-}|${_pw_k:-}|$(case "${_pw_p:-}" in ''|*[!0-9]*) ;; *) echo 1 ;; esac)"
# ...and the scrub verb (scrub-media) records kind scrub.
rm -f "$TMPD/probe.wait" "$SCAN_STATE"; POOLS="hdd rotpool"; IMPORTABLE=""
out="$(SCAN_LINE="$_run" SCAN_PCT="25.68%" SCAN_AFTER="$_ok" WAIT_SETS_SCAN=1 WAIT_PROBE="cp '$STATE/sc.scrubwait' '$TMPD/probe.wait'" g scrub rotpool sc)"; rc=$?
check "A3a3 scrub verb: the wait record says scrub, gone after" "scrub|" \
      "$(cut -d' ' -f3 "$TMPD/probe.wait" 2>/dev/null)|$(ls "$STATE/sc.scrubwait" 2>/dev/null)"
POOLS="hdd"; IMPORTABLE="rotpool"
# While it waits (the record and a running scrub on the imported disk):
rm -f "$SCAN_STATE"; POOLS="hdd rotpool"; IMPORTABLE=""; date +%s > "$STATE/sc.current"
# A wait recorded by a live waiter (this shell stands in for the detach): <epoch> <guid> <kind> <pid> <start>.
live_wait() {   # <kind> [guid]
    printf '%s %s %s %s %s\n' "$(date +%s)" "${2-11111111}" "$1" "$$" "$(sed 's/^.*) //' /proc/$$/stat | cut -d' ' -f20)" > "$STATE/sc.scrubwait"
}
echo "$(date +%s) done 0 ONLINE" > "$STATE/sc.scrub"; live_wait copy
out="$(SCAN_LINE="$_run" SCAN_PCT="25.68%" g status rotpool sc)"; rc=$?
check "A3b status during the wait: copy ended, scrub 25.68%, DO NOT UNPLUG" "0|1" \
      "$rc|$(has 'being scrubbed (25.68% done) -- DO NOT UNPLUG: the export follows the scrub' "$out" && echo 1)"
out="$(SCAN_LINE="$_run" SCAN_PCT="25.68%" g age rotpool sc --warn 7d --crit 14d)"; rc=$?
check "A3c age during the wait: scrub=running:25.68% from the disk, not the replica's record" "0|1|" \
      "$rc|$(has 'scrub=running:25.68% -- the copy ended' "$out" && echo 1)|$(has 'scrub=' "${out#*scrub=running}" && echo again)"
out="$(SCAN_LINE="$_run" SCAN_PCT="25.68%" g scrubwait rotpool sc)"; rc=$?
check "A3d scrubwait verb (F6): '<epoch> 25.68%', rc 0" "0|25.68%" "$rc|${out#* }"
rm -f "$STATE/sc.scrubwait"
out="$(SCAN_LINE="$_run" SCAN_PCT="25.68%" g age rotpool sc --warn 7d --crit 14d)"; rc=$?
check "A3e age, a scrub running on the disk with no wait recorded: the disk's state" "0|1" \
      "$rc|$(has 'scrub=running:25.68% (this disk)' "$out" && echo 1)"
out="$(SCAN_LINE="$_run" g scrubwait rotpool sc)"; rc=$?
check "A3f scrubwait with no wait recorded: rc 1" "1" "$rc"
# REV-20261214-B20 round 2 F1: the live scan is text only; the severity of the last scrub's record
# stays (owner note #29: an error is a WARNING). The Reviewer's counterexample first.
rm -f "$SCAN_STATE" "$STATE/sc.scrubwait" "$STATE/sc.export"; date +%s > "$STATE/sc.current"
echo "$(date +%s) failed - -" > "$STATE/sc.scrub"
out="$(SCAN_LINE="scrub in progress since $(LC_ALL=C date -d '-1 day')" SCAN_PCT=25.68% g age rotpool sc --warn 7d --crit 14d)"; rc=$?
check "A3g failed last scrub, a scrub running now: WARNING 'COULD NOT RUN OR REPORT' stays (rc 1)" "1|1|1" \
      "$rc|$(has 'THE LAST SCRUB COULD NOT RUN OR REPORT' "$out" && echo 1)|$(has 'scrub=running:25.68% (this disk)' "$out" && echo 1)"
out="$(SCAN_LINE="scrub paused since $(LC_ALL=C date -d '-1 day')" g age rotpool sc --warn 7d --crit 14d)"; rc=$?
check "A3h failed last scrub, a scrub paused now: WARNING stays (rc 1)" "1|1" "$rc|$(has 'THE LAST SCRUB COULD NOT RUN OR REPORT' "$out" && echo 1)"
echo "$(date +%s) done 3 ONLINE" > "$STATE/sc.scrub"
out="$(SCAN_LINE="$_run" SCAN_PCT=25.68% g age rotpool sc --warn 7d --crit 14d)"; rc=$?
check "A3i errors found by the last scrub, a scrub running now: WARNING 'FOUND A PROBLEM' (rc 1)" "1|1" "$rc|$(has 'THE LAST SCRUB FOUND A PROBLEM' "$out" && echo 1)"
echo "$(date +%s) done 0 DEGRADED" > "$STATE/sc.scrub"; live_wait copy
out="$(SCAN_LINE="$_run" SCAN_PCT=25.68% g age rotpool sc --warn 7d --crit 14d)"; rc=$?
check "A3j last scrub left the pool DEGRADED, the copy's wait now: rc 1, both said" "1|1|1" \
      "$rc|$(has 'THE LAST SCRUB FOUND A PROBLEM' "$out" && echo 1)|$(has 'the copy ended' "$out" && echo 1)"
# F2: a standalone scrub (scrub-media) is not a copy: its wait says so and F6 gets no "copy ready".
echo "$(date +%s) done 0 ONLINE" > "$STATE/sc.scrub"; live_wait scrub
out="$(SCAN_LINE="$_run" SCAN_PCT=25.68% g status rotpool sc)"; rc=$?
check "A3k standalone scrub: status says 'no copy', never 'the copy ended'" "0|1|" \
      "$rc|$(has 'a scrub of this disk without a copy' "$out" && echo 1)|$(has 'the copy ended' "$out" && echo bad)"
out="$(SCAN_LINE="$_run" SCAN_PCT=25.68% g scrubwait rotpool sc)"; rc=$?
check "A3k2 standalone scrub: scrubwait (F6 'kopia gotowa') rc 1" "1" "$rc"
# Fail-closed reads: an empty GUID, a waiter that is gone, a record without kind/pid (older).
for rec in "empty-guid" "dead" "old"; do
    case "$rec" in
        empty-guid) live_wait copy "" ;;
        dead) printf '%s 11111111 copy 999999 1\n' "$(date +%s)" > "$STATE/sc.scrubwait" ;;
        old) printf '%s 11111111\n' "$(date +%s)" > "$STATE/sc.scrubwait" ;;
    esac
    out="$(SCAN_LINE="$_run" SCAN_PCT=25.68% g scrubwait rotpool sc)"; rc=$?
    out2="$(SCAN_LINE="$_run" SCAN_PCT=25.68% g age rotpool sc --warn 7d --crit 14d)"
    check "A3l wait record '$rec': scrubwait rc 1, age shows the disk's scrub, no 'copy ended'" "1|1|" \
          "$rc|$(has 'scrub=running:25.68% (this disk)' "$out2" && echo 1)|$(has 'the copy ended' "$out2" && echo bad)"
done
rm -f "$STATE/sc.scrubwait"
POOLS="hdd"; IMPORTABLE="rotpool"
# ...and the other detach paths that leave the pool imported write it too (text-checker on
# round 2): a marker of another disk under the same name.
rm -f "$STATE/sc."*; printf 'pool=rotpool\nguid=11111111\n' > "$STATE/sc.imported-by-us"
POOLS="hdd rotpool"; IMPORTABLE=""; : > "$EXPORTED_LOG"
out="$(POOL_GUID=99999999 g detach rotpool sc --engine-rc 0)"; rc=$?
check "S29x5 an ambiguous marker: not exported, rc 2, export record refused" "2||refused" \
      "$rc|$(cat "$EXPORTED_LOG")|$(cut -d' ' -f2 "$STATE/sc.export" 2>/dev/null)"
# B3, the GUI's background path: `scrub_media_run` from zfs-backup.sh over a stand-in gate.
# Round 3 (REV-20261129-B02): the pin is the GUID the attach verified (it writes
# MEDIA_ATTACH_GUID_FILE), and "can be unplugged" needs detach rc 0 plus the word `exported`
# that this run's detach wrote (MEDIA_OUTCOME). ATTACH_GUID / DETACH_OUT steer the stand-in.
ZB_SRC="${ZB_SRC:-$REPO/zfs-backup.sh}"
SMR="$TMPD/smr"; mkdir -p "$SMR"
cat > "$SMR/zfs-media-gate.sh" <<EOF
#!/bin/bash
echo "gate \$1 \${MEDIA_SCRUB_GUID:-none}" >> "$SMR/calls"
[ "\$1" = attach ] && echo "\${MEDIA_RUN_KIND:-none}" > "$SMR/attach-kind"
if [ "\$1" = attach ]; then
    [ "\${GATE_ATTACH_RC:-0}" = 0 ] && [ -n "\${MEDIA_ATTACH_GUID_FILE:-}" ] && printf '%s\n' "\${ATTACH_GUID-11111111}" > "\$MEDIA_ATTACH_GUID_FILE"
    exit "\${GATE_ATTACH_RC:-0}"
fi
if [ "\$1" = detach ]; then
    [ -n "\${MEDIA_OUTCOME:-}" ] && [ -n "\${DETACH_OUT-exported}" ] && printf '%s\n' "\${DETACH_OUT-exported}" > "\$MEDIA_OUTCOME"
    exit "\${GATE_DETACH_RC:-0}"
fi
exit 0
EOF
awk '/^scrub_media_run\(\) \{/,/^\}/' "$ZB_SRC" > "$SMR/fn.sh"
awk '/^scrub_media_new_log\(\) \{/,/^\}/' "$ZB_SRC" >> "$SMR/fn.sh"
awk '/^scrub_media_log_ok\(\) \{/,/^\}/' "$ZB_SRC" >> "$SMR/fn.sh"
smr() { : > "$SMR/calls"; ( PATH="$BIN:$PATH"; SCRIPT_DIR="$SMR"; . "$SMR/fn.sh"; scrub_media_run rotpool sc rotpool/replica "" ); }
last_has() { printf '%s\n' "$2" | tail -n 1 | grep -c -- "$1"; }
calls() { tr '\n' ' ' < "$SMR/calls" | sed 's/ $//'; }
POOLS="hdd"
out="$(smr)"; rc=$?
check "S29y scrub-media run, exported: last line ends SAFE TO UNPLUG; GUID pinned" \
      "0|1|gate attach none gate scrub 11111111 gate detach 11111111" \
      "$rc|$(last_has 'exported by this run\. SAFE TO UNPLUG\.$' "$out")|$(calls)"
check "S29y0 scrub-media tells the attach its kind (MEDIA_RUN_KIND=scrub)" "scrub" "$(cat "$SMR/attach-kind" 2>/dev/null)"
POOLS="hdd rotpool"
out="$(GATE_DETACH_RC=2 DETACH_OUT=export_failed smr)"; rc=$?
check "S29y2 scrub-media run, export refused: rc 2, last line DO NOT UNPLUG" "2|1" \
      "$rc|$(last_has 'NOT exported.*DO NOT UNPLUG' "$out")"
# B1 round 3: a swap between the accepted attach and the pin. The pool under the name now has
# another GUID; the pin is still the one the attach verified (round 2 re-read zpool get).
out="$(POOL_GUID=99999999 smr)"; rc=$?
check "S29y3 swap after attach: scrub and detach get the GUID attach verified, not the new disk's" \
      "gate attach none gate scrub 11111111 gate detach 11111111" "$(calls)"
# B1 round 3: the attach handed over no identity (empty, or not a number): no scrub, no detach.
for bad in "" "abc"; do
    out="$(ATTACH_GUID="$bad" smr)"; rc=$?
    check "S29y4 attach handed over '${bad:-<empty>}': rc 2, neither scrub nor detach, DO NOT UNPLUG" "2|gate attach none|1" \
          "$rc|$(calls)|$(last_has 'DO NOT UNPLUG' "$out")"
done
# B3 round 3: detach rc 0 with NO outcome word, and the pool is not listed (a failed query):
# round 2 called that "exported -- the disk can be unplugged".
POOLS="hdd"
out="$(DETACH_OUT="" smr)"; rc=$?
check "S29y5 detach rc 0 with no outcome word: rc 2, never 'SAFE TO UNPLUG'" "2|0|1" \
      "$rc|$(printf '%s\n' "$out" | grep -c 'SAFE TO UNPLUG')|$(last_has 'no export outcome.*DO NOT UNPLUG' "$out")"
# A verified left_alone means DO NOT UNPLUG (the pool was somebody else's import).
POOLS="hdd rotpool"
out="$(DETACH_OUT=left_alone smr)"; rc=$?
check "S29y6 left_alone: rc 0, last line stays imported + DO NOT UNPLUG, never 'SAFE TO UNPLUG'" "0|1|0" \
      "$rc|$(last_has 'stays imported.*DO NOT UNPLUG THE DISK\.$' "$out")|$(printf '%s\n' "$out" | grep -c 'SAFE TO UNPLUG')"
# B3 round 3 (verdict on 12cf227b): the attach refusal (busy 75, failed 2) ended with "this log
# does not say the disk can be unplugged" -- a match for the GUI's "ends with ... can be
# unplugged". Now it ends DO NOT UNPLUG, and the GUI's suffix is a status only success prints.
for arc in 75 2; do
    out="$(GATE_ATTACH_RC=$arc smr)"; rc=$?
    _l=$(printf '%s\n' "$out" | tail -n 1)
    check "S29y7 attach rc $arc: rc 1, no scrub/detach, last line ends DO NOT UNPLUG, never the GUI's success suffix" \
          "1|gate attach none|1|no" \
          "$rc|$(calls)|$(last_has 'DO NOT UNPLUG THE DISK\.$' "$out")|$(case "$_l" in *"SAFE TO UNPLUG.") echo yes ;; *) echo no ;; esac)"
done
_n=$(grep -c "END rc" "$SMR/fn.sh"); _d=$(grep "END rc" "$SMR/fn.sh" | grep -c 'DO NOT UNPLUG THE DISK\."'); _s=$(grep "END rc" "$SMR/fn.sh" | grep -c 'SAFE TO UNPLUG\."')
check "S29y8 every END line of scrub_media_run but one ends DO NOT UNPLUG; exactly one says SAFE TO UNPLUG" \
      "1|1" "$([ "$_n" -ge 6 ] && [ "$_d" -eq $(( _n - 1 )) ] && echo 1)|$_s"
# One run, one log: a PENDING log is created per run; a log with an outcome in it, another
# replica's log, or a missing one is refused; an unwritable log directory starts nothing.
LGD="$TMPD/smrlog"
lg="$( ( . "$SMR/fn.sh"; scrub_media_new_log "$LGD" sc ) 2>&1 )"; rc=$?; lg="${lg#log: }"
check "S29z new log: rc 0, one PENDING line, path of this replica" "0|1|1|1" \
      "$rc|$(grep -c '' "$lg" 2>/dev/null)|$(grep -c '^PENDING run .*DO NOT UNPLUG' "$lg" 2>/dev/null)|$(case "$lg" in "$LGD"/sc.scrub-media.*.log) echo 1 ;; *) echo 0 ;; esac)"
# B3 round 5: the initial state too must not match what the GUI waits for.
check "S29z1 the PENDING line ends DO NOT UNPLUG THE DISK. and does not name the success status" "1|0" \
      "$(tail -n 1 "$lg" 2>/dev/null | grep -c 'DO NOT UNPLUG THE DISK\.$')|$(grep -c 'SAFE TO UNPLUG' "$lg" 2>/dev/null)"
( . "$SMR/fn.sh"; scrub_media_log_ok "$LGD" sc "$lg" ) 2>/dev/null; rc=$?
check "S29z2 a fresh PENDING log is accepted" "0" "$rc"
echo "2026-11-29 22:00:00 scrub-media 'sc' END rc=0: scrub rc=0; 'rotpool' exported by this run. SAFE TO UNPLUG." >> "$lg"
( . "$SMR/fn.sh"; scrub_media_log_ok "$LGD" sc "$lg" ) 2>/dev/null; rc=$?
check "S29z3 a log that already holds an outcome (stale success, second launch) is refused" "1" "$rc"
( . "$SMR/fn.sh"; scrub_media_log_ok "$LGD" other "$lg" ) 2>/dev/null; rc=$?
check "S29z4 another replica's log is refused" "1" "$rc"
( . "$SMR/fn.sh"; scrub_media_log_ok "$LGD" sc "$LGD/sc.scrub-media.none.log" ) 2>/dev/null; rc=$?
check "S29z5 a missing log is refused" "1" "$rc"
: > "$TMPD/notadir"
( . "$SMR/fn.sh"; scrub_media_new_log "$TMPD/notadir/x" sc ) >/dev/null 2>&1; rc=$?
check "S29z6 no writable log directory: rc 1, so no run" "1" "$rc"
# The gate's side. A pin that is SET is required: empty is refused by scrub and by detach.
POOLS="hdd rotpool"; IMPORTABLE=""; : > "$EXPORTED_LOG"
printf 'pool=rotpool\nguid=11111111\n' > "$STATE/sc.imported-by-us"
out="$(MEDIA_SCRUB_GUID="" MEDIA_SCRUB_WAIT=0 g scrub rotpool sc)"; rc=$?
check "S29g1 gate scrub with a set but empty pin: rc 2, refused" "2|1" "$rc|$(has 'missing or malformed' "$out" && echo 1)"
out="$(MEDIA_SCRUB_GUID="" g detach rotpool sc --engine-rc 0)"; rc=$?
check "S29g2 gate detach with a set but empty pin: rc 2, not exported, marker kept" "2||kept" \
      "$rc|$(cat "$EXPORTED_LOG")|$([ -f "$STATE/sc.imported-by-us" ] && echo kept)"
# attach publishes the GUID it accepted; detach writes its outcome word to MEDIA_OUTCOME.
rm -f "$STATE/sc."* "$TMPD/agf" "$TMPD/oc"
POOLS="hdd"; IMPORTABLE="rotpool"
MEDIA_ATTACH_GUID_FILE="$TMPD/agf" g attach rotpool sc --dataset rotpool/replica >/dev/null 2>&1; rc=$?
check "S29g3 attach (our import) publishes the GUID it recorded in the marker" "0|11111111|11111111" \
      "$rc|$(cat "$TMPD/agf" 2>/dev/null)|$(sed -n 's/^guid=//p' "$STATE/sc.imported-by-us" 2>/dev/null)"
POOLS="hdd rotpool"; IMPORTABLE=""
MEDIA_OUTCOME="$TMPD/oc" g detach rotpool sc --engine-rc 1 >/dev/null 2>&1; rc=$?
check "S29g4 detach of our import writes 'exported' to this run's outcome file" "0|exported" "$rc|$(cat "$TMPD/oc" 2>/dev/null)"
rm -f "$TMPD/oc"; POOLS="hdd rotpool"
MEDIA_OUTCOME="$TMPD/oc" g detach rotpool sc --engine-rc 1 >/dev/null 2>&1; rc=$?
check "S29g5 detach of somebody else's import writes 'left_alone'" "0|left_alone" "$rc|$(cat "$TMPD/oc" 2>/dev/null)"
# B1 round 3 (verdict on 12cf227b): another disk of the same name takes the slot between the
# allowlist acceptance and the published pin (SWAP_AT_CHECK: at the attach's dataset check).
# Round 3 re-read the name at publication and published the new disk's GUID.
GUID_FILE="$TMPD/guidr4"; export GUID_FILE; : > "$GUID_FILE"; rm -f "$STATE/sc."* "$TMPD/agf"; : > "$EXPORTED_LOG"
POOLS="hdd rotpool"; IMPORTABLE=""
out="$(SWAP_AT_CHECK=99999999 MEDIA_ATTACH_GUID_FILE="$TMPD/agf" g attach rotpool sc --dataset rotpool/replica --guids 11111111 2>&1)"; rc=$?
check "S29g6 somebody else's import, swapped after the allowlist check: rc 2, no pin published, not exported" \
      "2|none|1|" "$rc|$(cat "$TMPD/agf" 2>/dev/null || echo none)|$(has 'not the disk this attach accepted' "$out" && echo 1)|$(cat "$EXPORTED_LOG")"
: > "$GUID_FILE"; rm -f "$TMPD/agf"
printf 'pool=rotpool\nguid=11111111\n' > "$STATE/sc.imported-by-us"
out="$(SWAP_AT_CHECK=99999999 MEDIA_ATTACH_GUID_FILE="$TMPD/agf" g attach rotpool sc --dataset rotpool/replica --guids 11111111 2>&1)"; rc=$?
check "S29g7 our interrupted import, swapped after the check: rc 2, no pin, marker kept, not exported" \
      "2|none|1|kept|" "$rc|$(cat "$TMPD/agf" 2>/dev/null || echo none)|$(has 'not the disk this attach accepted' "$out" && echo 1)|$([ -f "$STATE/sc.imported-by-us" ] && echo kept)|$(cat "$EXPORTED_LOG")"
: > "$GUID_FILE"; rm -f "$STATE/sc."* "$TMPD/agf"
POOLS="hdd"; IMPORTABLE="rotpool"
out="$(SWAP_AT_CHECK=99999999 MEDIA_ATTACH_GUID_FILE="$TMPD/agf" g attach rotpool sc --dataset rotpool/replica --guids 11111111 2>&1)"; rc=$?
check "S29g8 our new import (by id 11111111), another disk under the name at the dataset check: rc 2, no pin, NOT exported, our guid in the marker" \
      "2|none|1||11111111" "$rc|$(cat "$TMPD/agf" 2>/dev/null || echo none)|$(has 'not the disk this attach accepted' "$out" && echo 1)|$(cat "$EXPORTED_LOG")|$(sed -n 's/^guid=//p' "$STATE/sc.imported-by-us" 2>/dev/null)"
# Round 5 B1: an identity that is not proved is never exported, in any cleanup of the new import.
g8() {   # <case> <expected message> <swap var=guid> [args...]: out/rc of an attach that imports rotpool
    : > "$GUID_FILE"; rm -f "$STATE/sc."* "$TMPD/agf"; : > "$EXPORTED_LOG"; POOLS="hdd"; IMPORTABLE="rotpool"
    local name="$1" msg="$2" sw="$3"; shift 3
    out="$( export "$sw"; MEDIA_ATTACH_GUID_FILE="$TMPD/agf" g attach rotpool sc "$@" 2>&1 )"; rc=$?
    check "$name: rc 2, no pin, NOT exported, export record refused, says DO NOT UNPLUG" "2|none|1||refused|1" \
          "$rc|$(cat "$TMPD/agf" 2>/dev/null || echo none)|$(has "$msg" "$out" && echo 1)|$(cat "$EXPORTED_LOG")|$(awk '{print $2}' "$STATE/sc.export" 2>/dev/null)|$(has 'DO NOT UNPLUG' "$out" && echo 1)"
}
g8 "S29g9 new import, a foreign guid under the name right after it" 'not the disk selected' SWAP_AT_IMPORT=99999999 --dataset rotpool/replica --guids 11111111
check "S29g9 ...and the id that was imported is recorded as owed" "11111111" "$(sed -n 's/^guid=//p' "$STATE/sc.imported-by-us" 2>/dev/null)"
g8 "S29g10 new import, an unreadable guid right after it" 'not the disk selected' SWAP_AT_IMPORT=- --dataset rotpool/replica --guids 11111111
g8 "S29g11 swapped at the dataset check, which then refuses the dataset" 'NOT exporting' SWAP_AT_CHECK=99999999 --dataset rotpool/nosuch --guids 11111111
# ...and with the right disk under the name the same refusal still puts it away.
: > "$GUID_FILE"; rm -f "$STATE/sc."*; : > "$EXPORTED_LOG"; POOLS="hdd"; IMPORTABLE="rotpool"
out="$(g attach rotpool sc --dataset rotpool/nosuch --guids 11111111 2>&1)"; rc=$?
check "S29g12 the same dataset refusal with our own disk: rc 2, exported" "2|rotpool" "$rc|$(tr '\n' ' ' < "$EXPORTED_LOG" | sed 's/ $//')"
# The preflight's refusal (a first copy that does not fit) after a swap at the dataset check:
# a new import and our interrupted one. Not exported, marker kept.
_ds="$DATASETS"; DATASETS="hdd rotpool/replica tank/src"
export SRC_USED=1000000000 SRC_UDS=1000000000 SRC_USN=0 MED_AVAIL=1000
g8 "S29g13 new import, swapped, then the preflight refuses the size" 'NOT exporting' SWAP_AT_CHECK=99999999 --dataset rotpool/replica --source tank/src --prefix - --guids 11111111
check "S29g13 ...it was the size refusal, and the marker is kept" "1|11111111" "$(has 'cannot fit' "$out" && echo 1)|$(sed -n 's/^guid=//p' "$STATE/sc.imported-by-us" 2>/dev/null)"
: > "$GUID_FILE"; rm -f "$STATE/sc."*; : > "$EXPORTED_LOG"; POOLS="hdd rotpool"; IMPORTABLE=""
printf 'pool=rotpool\nguid=11111111\n' > "$STATE/sc.imported-by-us"
out="$(SWAP_AT_CHECK=99999999 g attach rotpool sc --dataset rotpool/replica --source tank/src --prefix - --guids 11111111 2>&1)"; rc=$?
check "S29g14 our interrupted import, the same: rc 2, size refusal, NOT exported, marker kept" "2|1|1||kept" \
      "$rc|$(has 'cannot fit' "$out" && echo 1)|$(has 'NOT exporting' "$out" && echo 1)|$(cat "$EXPORTED_LOG")|$([ -f "$STATE/sc.imported-by-us" ] && echo kept)"
unset SRC_USED SRC_UDS SRC_USN MED_AVAIL; DATASETS="$_ds"
unset GUID_FILE; rm -f "$TMPD/agf"; : > "$EXPORTED_LOG"
POOLS="hdd"; IMPORTABLE="rotpool"
rm -f "$STATE/sc."*; unset SCRUB_LOG SCAN_STATE

# ST. STOPPING A HUNG COPY (#46b, owner 2026-11-29; measured on pve10 the same day). The
# holder in .running is the job's inner sh, its child the engine; only the engine's
# descendants are signalled. Real processes: the engine is a stand-in named snapget.sh.
STD="$TMPD/stop"; mkdir -p "$STD"
cat > "$STD/snapget.sh" <<'EOF'
#!/bin/bash
case "${ST_MODE:-plain}" in
    plain)   sleep 300 | sleep 300; echo "Transfer failed" ;;
    deaf)    bash -c 'trap "" TERM; exec sleep 300' | sleep 300; echo "Transfer failed" ;;
    undying) trap '' TERM; while :; do sleep 1; done ;;
    # As the real engine: TERM is trapped, runs after the transfer, and -R goes on to the next
    # dataset after a failed one.
    many)    trap 'echo "engine $$ interrupted" >> "$ST_LOG"; exit 143' TERM
             for d in a b c d e; do echo "copy $d" >> "$ST_LOG"; sleep 300 | sleep 300; done; exit 1 ;;
esac
EOF
st_start() {   # <mode> <label> -> ST_H: a holder whose child is the engine, its record written
    ST_MODE="$1" bash -c "bash '$STD/snapget.sh' -e -M -R src dst; exit 0" &
    ST_H=$!
    sleep 0.5
    printf '%s %s %s\n' "$ST_H" "$(awk '{print $22}' "/proc/$ST_H/stat")" "$(date +%s)" > "$STATE/$2.running"
}
st_eng() { pgrep -P "$ST_H" 2>/dev/null | head -n 1; }
if [ ! -r /proc/self/stat ] || ! command -v pgrep >/dev/null 2>&1; then
    echo "SKIP ST: no /proc or no pgrep on this host"
else
    export MEDIA_STOP_WAIT=2 MEDIA_STOP_ENGINE_WAIT=5
    st_start plain stp; e=$(st_eng)
    out="$(g stop stppool stp)"; rc=$?
    sleep 0.5
    check "ST1 stop: the engine's children get TERM, the engine ends, rc 0" "0|gone|gone" \
          "$rc|$(kill -0 "$e" 2>/dev/null && echo alive || echo gone)|$(kill -0 "$ST_H" 2>/dev/null && echo alive || echo gone)"
    has "is stopped" "$out" && has "zfssnapall_inflight" "$out" && has "resume" "$out" \
        && ok "ST1 ...and it names the hold that stays and the resume" || bad "ST1 ...names the hold" "$out"
    st_start deaf stp; e=$(st_eng)
    out="$(g stop stppool stp)"; rc=$?
    sleep 0.5
    check "ST2 a child that ignores TERM is KILLed after the wait: rc 0, engine gone" "0|gone" \
          "$rc|$(kill -0 "$e" 2>/dev/null && echo alive || echo gone)"
    rm -f "$STATE/stp.running"
    out="$(g stop stppool stp)"; rc=$?
    check "ST3 nothing running: rc 1, nothing done" "1" "$rc"
    has "nothing to stop" "$out" && ok "ST3 ...and says so" || bad "ST3 ...says so" "$out"
    sleep 300 & ST_H=$!
    printf '%s %s %s\n' "$ST_H" "$(awk '{print $22}' "/proc/$ST_H/stat")" "$(date +%s)" > "$STATE/stp.running"
    out="$(g stop stppool stp)"; rc=$?
    check "ST4 a run with no engine child (attach/detach/scrub): rc 3, the run is not touched" "3|alive" \
          "$rc|$(kill -0 "$ST_H" 2>/dev/null && echo alive || echo gone)"
    kill "$ST_H" 2>/dev/null; wait "$ST_H" 2>/dev/null
    st_start undying stp; e=$(st_eng)
    out="$(MEDIA_STOP_ENGINE_WAIT=2 g stop stppool stp)"; rc=$?
    check "ST5 an engine that outlives the stop: rc 4, said" "4|alive" \
          "$rc|$(kill -0 "$e" 2>/dev/null && echo alive || echo gone)"
    has "still there after the stop" "$out" && ok "ST5 ...and it says the medium hangs" || bad "ST5 ...says" "$out"
    kill -KILL "$e" 2>/dev/null; wait "$ST_H" 2>/dev/null
    rm -f "$STATE/stp.running"
    # ST9, ST10: the whole run. One -R engine with many datasets, and several sources (the cron
    # line's loop starts the next engine after a failed one): rc 0, no transfer left, and the
    # line goes on past the loop.
    export ST_LOG="$STD/many.log"; : > "$ST_LOG"
    st_start many stp; e=$(st_eng)
    out="$(g stop stppool stp)"; rc=$?; sleep 0.5
    check "ST9 stop of a -R engine: rc 0, it ends at the first dataset, no transfer left" "0|gone|1|1" \
          "$rc|$(kill -0 "$e" 2>/dev/null && echo alive || echo gone)|$(grep -c '^copy' "$ST_LOG")|$(grep -c interrupted "$ST_LOG")"
    wait "$ST_H" 2>/dev/null; : > "$ST_LOG"; rm -f "$STD/detached"
    # The detach child is called zfs-media-gate.sh, as in the cron line.
    printf '#!/bin/bash\necho yes > "%s"\nsleep 1\n' "$STD/detached" > "$STD/zfs-media-gate.sh"
    ST_MODE=many bash -c "m=0; for s in x y z; do bash '$STD/snapget.sh' -e -M -R \$s dst; r=\$?; [ \$m -eq 0 ] && m=\$r; done; bash '$STD/zfs-media-gate.sh' detach stppool; exit \$m" &
    ST_H=$!; sleep 0.5
    printf '%s %s %s\n' "$ST_H" "$(awk '{print $22}' "/proc/$ST_H/stat")" "$(date +%s)" > "$STATE/stp.running"
    out="$(g stop stppool stp)"; rc=$?
    check "ST10 stop of a replica of three sources: rc 0, every engine stopped at its first dataset, the job reached its detach" "0|3|3|1" \
          "$rc|$(grep -c '^copy' "$ST_LOG")|$(grep -c interrupted "$ST_LOG")|$([ -s "$STD/detached" ] && echo 1 || { sleep 1; [ -s "$STD/detached" ] && echo 1; })"
    wait "$ST_H" 2>/dev/null; rm -f "$STATE/stp.running" "$STD/zfs-media-gate.sh"
    # ST11: a pin that is given and empty or malformed is refused, never an unpinned stop.
    for _p in "" ":" "12" "12:" ":34" "a:b" "1:2:3"; do
        st_start plain stp; e=$(st_eng)
        out="$(g stop stppool stp --expect "$_p")"; rc=$?
        check "ST11 --expect '$_p': rc 2, refused, the run is untouched" "2|alive" "$rc|$(kill -0 "$e" 2>/dev/null && echo alive || echo gone)"
        pkill -P "$e" 2>/dev/null; wait "$ST_H" 2>/dev/null; rm -f "$STATE/stp.running"
    done
    # ST7 (REV FYI on #1405): the stop is pinned to the run that was assessed. A holder with
    # the same pid but another start time (pid reuse) or another pid is not that run: rc 5,
    # nothing signalled. The right pin stops it.
    st_start plain stp; e=$(st_eng); _hs=$(awk '{print $22}' "/proc/$ST_H/stat")
    out="$(g stop stppool stp --expect "$ST_H:1")"; rc=$?
    check "ST7 pinned stop, same pid but another start time: rc 5, engine untouched" "5|alive" \
          "$rc|$(kill -0 "$e" 2>/dev/null && echo alive || echo gone)"
    has "not the one assessed" "$out" && ok "ST7 ...and it says so" || bad "ST7 ...says so" "$out"
    out="$(g stop stppool stp --expect "1:$_hs")"; rc=$?
    check "ST7b pinned stop, another pid: rc 5, engine untouched" "5|alive" \
          "$rc|$(kill -0 "$e" 2>/dev/null && echo alive || echo gone)"
    out="$(g stop stppool stp --expect "$ST_H:$_hs")"; rc=$?
    sleep 0.5
    check "ST7c pinned stop, the assessed run: rc 0, engine gone" "0|gone" \
          "$rc|$(kill -0 "$e" 2>/dev/null && echo alive || echo gone)"
    wait "$ST_H" 2>/dev/null; rm -f "$STATE/stp.running"
    # ST8: a pid is signalled only while it is the process enumerated (pid + start time).
    grep -E '^(proc_start|same_proc)\(\)' "$REPO/zfs-media-gate.sh" > "$STD/id.sh"
    sleep 300 & _sp=$!; _ss=$(awk '{print $22}' "/proc/$_sp/stat")
    _r1=$( . "$STD/id.sh"; same_proc "$_sp" "$_ss"; echo $?)
    _r2=$( . "$STD/id.sh"; same_proc "$_sp" "$(( _ss + 1 ))"; echo $?)
    _r3=$( . "$STD/id.sh"; same_proc "$_sp" ""; echo $?)
    kill "$_sp" 2>/dev/null; wait "$_sp" 2>/dev/null
    _r4=$( . "$STD/id.sh"; same_proc "$_sp" "$_ss"; echo $?)
    check "ST8 identity: the enumerated start matches; another start, an empty one, a gone pid do not" "0|1|1|1" \
          "$_r1|$_r2|$_r3|$_r4"
    # ST12 (REV-20261130-B01 B1): a tree is walked only under the original engine. The engine's
    # pid (200) is replaced by another process (start 999) with a child of its own (201): before
    # the stop, or during its wait. Nothing of the replacement is signalled; a child proved
    # earlier (202) still is. Discovery, start times, kill and sleep are stand-ins.
    { grep -E '^(proc_start|same_proc)\(\)' "$REPO/zfs-media-gate.sh"
      sed -n '/^stop_desc()/,/^stop_run()/p' "$REPO/zfs-media-gate.sh" | sed '$d'; } > "$STD/eng.sh"
    cat > "$STD/eng-t.sh" <<'EOT'
. "$1"; F=$3
[ "$2" = before ] && echo r > "$F.reused"
r() { [ -e "$F.reused" ]; }
proc_start() { case "$1" in 200) r && echo 999 || echo 777 ;; 201) echo 888 ;; 202) [ -e "$F.k202" ] || echo 555 ;; esac; }
pgrep() { case "$2" in 200) r && echo 201 || echo 202 ;; esac; }
proc_pst() { case "$1" in 201) echo "200 888" ;; 202) echo "200 555" ;; esac; }
awk() { echo S; }
sleep() { echo r > "$F.reused"; }
kill() { echo "$1 $2" >> "$F.sig"; [ "$1 $2" = "-KILL 202" ] && : > "$F.k202"; return 0; }
MEDIA_STOP_WAIT=1 MEDIA_STOP_ENGINE_WAIT=1
stop_engine 200 777; echo "rc $?" >> "$F.sig"
EOT
    for _when in before during; do
        rm -f "$STD/e12".*; bash "$STD/eng-t.sh" "$STD/eng.sh" "$_when" "$STD/e12" 2>/dev/null
        out="$(tr '\n' ',' < "$STD/e12.sig" 2>/dev/null)"
        if [ "$_when" = before ]; then want="rc 0,"; else want="-TERM 200,-TERM 202,-KILL 202,rc 0,"; fi
        check "ST12 engine pid reused $_when the stop: only proved processes are signalled" "$want" "$out"
    done
    # ST13 (REV-20261130-B01 B2): the next source starts 5 s after the first engine ended. A wait
    # longer than the gap stops it too; a wait that runs out with the holder alive and no detach
    # is rc 4, never "stopped".
    for _idle in 10 1; do
        : > "$ST_LOG"
        ST_MODE=many bash -c "bash '$STD/snapget.sh' -e -M -R x dst; sleep 5; bash '$STD/snapget.sh' -e -M -R y dst; exit 0" &
        ST_H=$!; sleep 0.5
        printf '%s %s %s\n' "$ST_H" "$(awk '{print $22}' "/proc/$ST_H/stat")" "$(date +%s)" > "$STATE/stp.running"
        out="$(MEDIA_STOP_IDLE=$_idle g stop stppool stp)"; rc=$?
        if [ "$_idle" = 10 ]; then
            check "ST13 a next source 5 s later, wait 10 s: rc 0, both engines stopped, the job is over" "0|2|gone" \
                  "$rc|$(grep -c interrupted "$ST_LOG")|$(sleep 0.5; kill -0 "$ST_H" 2>/dev/null && echo alive || echo gone)"
        else
            check "ST13 the wait runs out first (1 s): rc 4, not proved stopped, the holder lives" "4|alive" \
                  "$rc|$(kill -0 "$ST_H" 2>/dev/null && echo alive || echo gone)"
            has "NOT proved stopped" "$out" && ok "ST13 ...and it says so" || bad "ST13 ...says so" "$out"
            kill "$ST_H" 2>/dev/null; pkill -P "$ST_H" 2>/dev/null
        fi
        wait "$ST_H" 2>/dev/null; rm -f "$STATE/stp.running"
    done
    # ST6: the monitor at CRITICAL stops it by itself (RU5's stall machinery, label rep).
    if type _rurec >/dev/null 2>&1; then
        POOLS="hdd rotpool"; IMPORTABLE=""
        ZFS_PROGRESS_DIR="$TMPD/ruprog"; export ZFS_PROGRESS_DIR; mkdir -p "$ZFS_PROGRESS_DIR"
        for want in on off; do
            st_start plain rep; e=$(st_eng); RU_PID=$ST_H
            date +%s > "$STATE/rep.current"; rm -f "$STATE/rep.flow"; _rurec 247000000000
            g age rotpool rep --warn 3d --crit 5d >/dev/null 2>&1
            _ruflow 25200
            if [ "$want" = on ]; then
                out="$(g age rotpool rep --warn 3d --crit 5d)"; rc=$?
                sleep 0.5
                check "ST6 age CRITICAL (7 h no bytes) stops the copy by itself: rc 2, engine gone" "2|gone" \
                      "$rc|$(kill -0 "$e" 2>/dev/null && echo alive || echo gone)"
                has "STOPPED automatically" "$out" && ok "ST6 ...and the alarm line says so" || bad "ST6 ...says so" "$out"
            else
                out="$(ZFS_STALL_STOP=0 g age rotpool rep --warn 3d --crit 5d)"; rc=$?
                check "ST6b control: ZFS_STALL_STOP=0 leaves it running (rc 2, engine alive)" "2|alive" \
                      "$rc|$(kill -0 "$e" 2>/dev/null && echo alive || echo gone)"
                has "later runs are skipped behind it" "$out" && ok "ST6b ...the old text" || bad "ST6b ...old text" "$out"
                pkill -P "$e" 2>/dev/null; wait "$ST_H" 2>/dev/null
            fi
        done
        rm -f "$STATE/rep.running" "$ZFS_PROGRESS_DIR/j.json"; unset ZFS_PROGRESS_DIR
    else
        echo "SKIP ST6: the RU stall helpers did not run on this host"
    fi
    unset MEDIA_STOP_WAIT MEDIA_STOP_ENGINE_WAIT
fi

# ---------------------------------------------------------------------------
# #D5 (owner 2026-12-09): the operator HOLDS a medium (hold / release; zfs-backup.sh
# media-attach / media-detach set MEDIA_OPERATOR=1). While the file
# <label>.held-by-operator exists a scheduled run's attach skips (rc 1, nothing imported) and
# its detach leaves the pool and the records alone. Label hd, so no other section's state is read.
# Each case below fails on the code before #D5: `hold` is an unknown verb there (rc 2, no file)
# and attach/detach never look at the file.
# ---------------------------------------------------------------------------
# The scrub section above unsets these on its way out; this one needs them again.
export SCRUB_LOG="$TMPD/scrub.log" SCAN_STATE="$TMPD/scan"
hd_reset() {
    : > "$IMPORTED_LOG"; : > "$EXPORTED_LOG"; : > "$SCRUB_LOG"; rm -f "$STATE/hd."* "$SCAN_STATE"
    POOLS="hdd"; IMPORTABLE="rotpool"; DATASETS="hdd rotpool/replica tank/src tank/src/a"
    POOL_GUID=11111111; EXPORT_FAILS=""; [ -n "${GUID_FILE:-}" ] && : > "$GUID_FILE"
    SRC_TREE=""; SRC_SNAP=""; SRC_WRITTEN=""
}
hd_up() {   # attach; MEDIA_OPERATOR comes from the caller's prefix; leaves out / rc
    POOLS="hdd"; IMPORTABLE="rotpool"
    out="$(g attach rotpool hd --dataset rotpool/replica)"; rc=$?
    POOLS="hdd rotpool"; IMPORTABLE=""
}
hd_det() {  # a good copy's detach; MEDIA_OPERATOR from the caller's prefix; leaves out / rc
    out="$(g detach rotpool hd --source tank/src --prefix replica_ --engine-rc 0)"; rc=$?
}

# HD1: held, a scheduled attach. rc 1, says who holds and that the run is skipped, imports
#      nothing. Old code: `hold` rc 2 and no file, so attach imports (rc 0, import logged).
hd_reset
out="$(g hold rotpool hd)"; rc=$?
check "HD1 hold: rc 0, the file '<epoch> <user>' is written" "0|1" \
      "$rc|$(grep -Eq '^[0-9]+ [^ ]+$' "$STATE/hd.held-by-operator" 2>/dev/null && echo 1)"
has "the operator now holds" "$out" && ok "HD1 ...and says so" || bad "HD1 ...and says so" "$out"
out="$(g attach rotpool hd --dataset rotpool/replica)"; rc=$?
check "HD1 held + scheduled attach: rc 1 (skipped), nothing imported" "1|" "$rc|$(cat "$IMPORTED_LOG")"
has "the operator holds 'hd'" "$out" && has "this run is skipped" "$out" \
    && ok "HD1 ...and names who holds it and that the run is skipped" || bad "HD1 ...names the holder and the skip" "$out"

# HD2: held, the pool is imported by the operator's attach, then a scheduled detach after a
#      good copy. rc 0, 'stays as it is', NOT exported, our marker kept, .current NOT written.
#      Old code: the detach marks current and exports (EXPORTED_LOG = rotpool).
MEDIA_OPERATOR=1 hd_up
check "HD2 the operator's attach while held: rc 0, imported" "0|rotpool" "$rc|$(cat "$IMPORTED_LOG")"
rm -f "$STATE/hd.current"
hd_det
check "HD2 held + scheduled detach after a good copy: rc 0, NOT exported" "0|" "$rc|$(cat "$EXPORTED_LOG")"
has "stays as it is" "$out" && ok "HD2 ...and says the pool stays as it is" || bad "HD2 ...says it stays" "$out"
check "HD2 ...our imported-by-us marker is kept, .current is not refreshed" "1|" \
      "$([ -e "$STATE/hd.imported-by-us" ] && echo 1)|$([ -e "$STATE/hd.current" ] && echo current)"
# HD2b: status while held prints the line; rc as for an imported pool (0).
out="$(g status rotpool hd --dataset rotpool/replica)"; rc=$?
check "HD2b status while held: rc 0 as before, says the operator holds it" "0|1" \
      "$rc|$(has "the operator holds 'hd'" "$out" && echo 1)"

# HD3: the operator's own detach passes the hold and exports (marker is ours), and records
#      the copy (.current) -- the positive control for HD2's absence checks.
#      Old code: no hold file at all (HD1's hold failed), so this passes only with the hold in place.
hd_reset
g hold rotpool hd >/dev/null 2>&1
check "HD3 precondition: the hold file exists" "1" "$([ -f "$STATE/hd.held-by-operator" ] && echo 1)"
MEDIA_OPERATOR=1 hd_up
MEDIA_OPERATOR=1 hd_det
check "HD3 MEDIA_OPERATOR=1 attach then detach while held: imported, then exported, rc 0" "rotpool|rotpool|0" \
      "$(cat "$IMPORTED_LOG")|$(cat "$EXPORTED_LOG")|$rc"
[ -s "$STATE/hd.current" ] && ok "HD3 ...and the operator's detach records the copy (.current)" \
                           || bad "HD3 ...records the copy (.current)" "$(ls "$STATE")"

# HD4: hold refused (rc 75, no file) while a LIVE run holds the medium: its pid and start
#      time in hd.running, as attach writes them. Old code: unknown verb, rc 2.
hd_reset
sleep 120 & HD_PID=$!
HD_ST=$(awk '{print $22}' "/proc/$HD_PID/stat" 2>/dev/null)
if [ -z "$HD_ST" ]; then
    echo "SKIP HD4: no /proc/<pid>/stat on this host"
else
    printf '%s %s %s\n' "$HD_PID" "$HD_ST" "$(( $(date +%s) - 600 ))" > "$STATE/hd.running"
    out="$(g hold rotpool hd)"; rc=$?
    check "HD4 hold while a live copy runs: rc 75, no hold file" "75|" "$rc|$([ -e "$STATE/hd.held-by-operator" ] && echo held)"
    has "is running since" "$out" && ok "HD4 ...and says the copy is running" || bad "HD4 ...says the copy is running" "$out"
    # control: the same call once that run is gone holds (the refusal came from the live run)
    kill "$HD_PID" 2>/dev/null; wait "$HD_PID" 2>/dev/null
    out="$(g hold rotpool hd)"; rc=$?
    check "HD4 control: the run is gone -> hold rc 0, file written" "0|1" "$rc|$([ -f "$STATE/hd.held-by-operator" ] && echo 1)"
fi
kill "$HD_PID" 2>/dev/null; wait "$HD_PID" 2>/dev/null

# HD5: release removes the file (rc 0); the next scheduled attach is normal.
#      Old code: `release` is an unknown verb (rc 2) and the file is not there to begin with.
hd_reset
g hold rotpool hd >/dev/null 2>&1
out="$(g release rotpool hd)"; rc=$?
check "HD5 release: rc 0, the hold file is gone" "0|" "$rc|$([ -e "$STATE/hd.held-by-operator" ] && echo held)"
hd_up
check "HD5 release then a scheduled attach: normal (rc 0, imported)" "0|rotpool" "$rc|$(cat "$IMPORTED_LOG")"

# HD6: forget removes the hold file too. Old code: the file stays.
hd_reset
g hold rotpool hd >/dev/null 2>&1
out="$(g forget rotpool hd)"; rc=$?
check "HD6 forget: rc 0, the hold file is removed with the rest" "0|" "$rc|$([ -e "$STATE/hd.held-by-operator" ] && echo held)"

# REV-20261209-B02 F1 (round 2): hold does not rewrite a hold that is there, release says what it
# found and proves what it did, and release is ordered by the run lock like hold.
# HD10: a second hold. rc 0, outcome already_held, the file byte for byte as it was.
#       Old code: the file was rewritten (new epoch) and the outcome was 'held'.
hd_reset
g hold rotpool hd >/dev/null 2>&1
printf '%s hd-first-holder\n' "$(( $(date +%s) - 3600 ))" > "$STATE/hd.held-by-operator"
_hd10_before="$(cat "$STATE/hd.held-by-operator")"
rm -f "$TMPD/hd.out"
out="$(MEDIA_OUTCOME="$TMPD/hd.out" g hold rotpool hd)"; rc=$?
check "HD10 second hold: rc 0, outcome already_held, the hold file untouched" "0|already_held|1" \
      "$rc|$(head -n 1 "$TMPD/hd.out" 2>/dev/null)|$([ "$(cat "$STATE/hd.held-by-operator")" = "$_hd10_before" ] && echo 1)"
has "already holds" "$out" && ok "HD10 ...and says the operator already holds it" || bad "HD10 ...says already holds" "$out"

# HD14 (REV-20261222-B42 F1): hold --idle, the disk withdrawal's hold. The run has ended (its
#       holder is dead) and its detach has not started: the medium is ours and imported. A hold
#       now would make that detach leave the pool in. Refused, and the detach exports as usual.
#       Controls: once it is out, --idle holds; without --idle (media-attach) nothing changed.
hd14() {   # <args of hold> -> "rc|outcome|hold file"
    rm -f "$TMPD/hd.out"; out="$(MEDIA_OUTCOME="$TMPD/hd.out" g hold rotpool hd "$@")"; rc=$?
    hd14_got="$rc|$(head -n 1 "$TMPD/hd.out" 2>/dev/null)|$([ -e "$STATE/hd.held-by-operator" ] && echo held)"
}
hd_reset; hd_up; printf '999999999 1 %s\n' "$(date +%s)" > "$STATE/hd.running"
hd14 --idle; check "HD14 hold --idle between a run's end and its detach: refused, no hold" "75|still_imported|" "$hd14_got"
hd_det;      check "HD14 ...and that detach exports the medium" "rotpool|0" "$(cat "$EXPORTED_LOG")|$rc"
POOLS="hdd"; hd14 --idle; check "HD14 ...then --idle holds" "0|held|held" "$hd14_got"
hd_reset; hd_up; ZP_LIST_ERR='internal error: I/O error' hd14 --idle
check "HD14 a pool state that cannot be read: refused, no hold" "2|failed|" "$hd14_got"
hd14; check "HD14 control: hold without --idle takes an imported medium as before" "0|held|held" "$hd14_got"

# HD11: release with no hold file. rc 0, outcome not_held, 'nothing to release'.
#       Old code: no outcome word and the plain 'released' text over nothing.
hd_reset
rm -f "$TMPD/hd.out"
out="$(MEDIA_OUTCOME="$TMPD/hd.out" g release rotpool hd)"; rc=$?
check "HD11 release with no hold: rc 0, outcome not_held" "0|not_held" "$rc|$(head -n 1 "$TMPD/hd.out" 2>/dev/null)"
has "nothing to release" "$out" && ok "HD11 ...and says there was nothing to release" || bad "HD11 ...says nothing to release" "$out"

# HD12: the hold file cannot be removed (a non-empty directory of that name: rm -f fails, as root too).
#       rc 2, outcome failed, 'STILL held', the path is still there. Old code: rc 0 and 'released'.
hd_reset
mkdir -p "$STATE/hd.held-by-operator"; : > "$STATE/hd.held-by-operator/x"
rm -f "$TMPD/hd.out"
out="$(MEDIA_OUTCOME="$TMPD/hd.out" g release rotpool hd)"; rc=$?
check "HD12 release over a hold that cannot be removed: rc 2, outcome failed, the path remains" "2|failed|1" \
      "$rc|$(head -n 1 "$TMPD/hd.out" 2>/dev/null)|$([ -e "$STATE/hd.held-by-operator" ] && echo 1)"
has "STILL held" "$out" && ok "HD12 ...and says the medium is STILL held" || bad "HD12 ...says STILL held" "$out"
rm -rf "$STATE/hd.held-by-operator"

# HD13: release waits for the run lock. Another process holds hd.running.lock for 3 s; the release
#       must take >= 2 s, then succeed and remove the file. Old code: release took no lock (~0 s).
hd_reset
g hold rotpool hd >/dev/null 2>&1
if ! command -v flock >/dev/null 2>&1; then
    echo "SKIP HD13: no flock on this host"
else
    flock "$STATE/hd.running.lock" sleep 3 & HD13_PID=$!
    sleep 0.5
    _t0=$(date +%s)
    out="$(g release rotpool hd)"; rc=$?
    _t1=$(date +%s)
    wait "$HD13_PID" 2>/dev/null
    [ $(( _t1 - _t0 )) -ge 2 ] && _hd13_slow=1 || _hd13_slow=0
    check "HD13 release while the run lock is taken: waited >= 2 s, rc 0, the file is gone" "1|0|" \
          "$_hd13_slow|$rc|$([ -e "$STATE/hd.held-by-operator" ] && echo held)"
fi

# ---------------------------------------------------------------------------
# #D6b (field 2026-12-09): a resumed scrub ends "scrub repaired 0B in 213503982313813 days
# 09:16:11 with 0 errors on Thu Jan  1 01:00:00 1970". An end before 2000 made the scrub due on
# every run; now the end this package wrote per medium GUID (<label>.scrubbed.<guid>) decides.
# ---------------------------------------------------------------------------
_s70="scrub repaired 0B in 213503982313813 days 09:16:11 with 0 errors on Thu Jan  1 01:00:00 1970"
_g=11111111
# HD7: the 1970 line and a scrubbed.<guid> written now: NOT due -- no `zpool scrub`, exported.
#      Old code: the 1970 end is 56 years old, due -> SCRUB_LOG = "scrub rotpool".
hd_reset
date +%s > "$STATE/hd.scrubbed.$_g"
SCAN_LINE="$_s70" hd_up
SCAN_LINE="$_s70" hd_det
check "HD7 1970 scan line + our end written now: no scrub started, exported, rc 0" "|rotpool|0" \
      "$(cat "$SCRUB_LOG")|$(cat "$EXPORTED_LOG")|$rc"
# HD8: control -- the same line with NO scrubbed.<guid>: due (a scrub only reads). Passes on the
#      old code too; it shows that HD7's difference is the file and nothing else.
hd_reset
SCAN_LINE="$_s70" hd_up
SCAN_LINE="$_s70" hd_det
check "HD8 control: 1970 scan line, no scrubbed file: due, scrubbed" "scrub rotpool" "$(cat "$SCRUB_LOG")"
# HD8b: control -- our end 40 days old: due. Passes on the old code too.
hd_reset
echo $(( $(date +%s) - 40 * 86400 )) > "$STATE/hd.scrubbed.$_g"
SCAN_LINE="$_s70" hd_up
SCAN_LINE="$_s70" hd_det
check "HD8b control: 1970 scan line, our end 40 days old: due, scrubbed" "scrub rotpool" "$(cat "$SCRUB_LOG")"
# HD9: a scrub that ends with the 1970 line. The printed line drops the false duration and
#      date and says when it finished; the file is written for this GUID. Old code: the line
#      carries "213503982313813 days" and 1970, and no file is written.
hd_reset
SCAN_LINE="$_s70" SCAN_AFTER="$_s70" hd_up
SCAN_LINE="$_s70" SCAN_AFTER="$_s70" hd_det
check "HD9 resumed scrub finished with the 1970 line: scrubbed, exported, rc 0" "scrub rotpool|rotpool|0" \
      "$(cat "$SCRUB_LOG")|$(cat "$EXPORTED_LOG")|$rc"
has "scrub of 'rotpool' finished" "$out" && has "-- finished " "$out" && ! has "1970" "$out" && ! has "213503982313813" "$out" \
    && ok "HD9 ...the log line says finished, with no 1970 and no 213503982313813" \
    || bad "HD9 ...the log line says finished, with no 1970 and no 213503982313813" "$out"
has "no valid duration or end time" "$out" && ok "HD9 ...and says why" || bad "HD9 ...says why" "$out"
_h9="$(head -n 1 "$STATE/hd.scrubbed.$_g" 2>/dev/null)"
case "$_h9" in ''|*[!0-9]*) bad "HD9 ...the end is recorded in hd.scrubbed.<guid> (epoch)" "[$_h9]" ;;
    *) [ $(( $(date +%s) - _h9 )) -lt 120 ] && ok "HD9 ...the end is recorded in hd.scrubbed.<guid> (epoch)" \
                                            || bad "HD9 ...the end is recorded in hd.scrubbed.<guid> (epoch)" "[$_h9]" ;;
esac
hd_reset

# #D8 (REV-20261210-B07): the export records what the medium holds, <label>.tree, for the replica
# views (copies no source feeds any more). Old code: no file is ever written, no 'was not refreshed'.
# (a) the file: the header with the scan time and pool, then per dataset name, used and the creation
# time of its NEWEST snapshot (0 = none); (b) a failing snapshot listing leaves the old file
# byte for byte and says so; (c) forget removes it.
printf 'rotpool\t1000\nrotpool/replica\t900\nrotpool/replica/old\t500\n' > "$TMPD/d8.ds"
printf 'rotpool/replica@s1\t1700000000\nrotpool/replica@s2\t1700000500\nrotpool/replica/old@a\t1600000000\n' > "$TMPD/d8.snaps"
hd_reset; hd_up
out="$(TREE_DS="$TMPD/d8.ds" TREE_SNAPS="$TMPD/d8.snaps" g detach rotpool hd)"; rc=$?
d8_want="$(printf 'rotpool\t1000\t0\nrotpool/replica\t900\t1700000500\nrotpool/replica/old\t500\t1600000000')"
if [ "$rc" = 0 ] && head -n 1 "$STATE/hd.tree" 2>/dev/null | grep -Eq '^# scanned [0-9]+ pool rotpool$' \
   && [ "$(grep -v '^#' "$STATE/hd.tree" 2>/dev/null)" = "$d8_want" ] && ! has "could not record" "$out"; then
    ok "#D8 (a): detach writes hd.tree -- '# scanned <epoch> pool rotpool', then name, used, newest snapshot epoch per dataset"
else
    bad "#D8 (a): detach writes hd.tree" "rc=$rc tree: $(cat "$STATE/hd.tree" 2>/dev/null) out: $out"
fi
# #S3: the same reading gives the disk's newest snapshot (the newest of all its datasets).
s3_nw="$(cat "$STATE"/hd.disk.* 2>/dev/null | sed -n 's/^newest=//p')"
[ "$s3_nw" = 1700000500 ] && ok "#S3: detach writes newest= (the disk's newest snapshot) from the tree reading" \
    || bad "#S3: detach writes newest= from the tree reading" "[$s3_nw] $(ls "$STATE"/hd.disk.* 2>&1)"
cp "$STATE/hd.tree" "$TMPD/d8.before" 2>/dev/null
printf 'rotpool\t1\n' > "$TMPD/d8.ds2"
hd_up
out="$(TREE_DS="$TMPD/d8.ds2" TREE_SNAPS="$TMPD/d8.snaps" TREE_SNAP_RC=1 g detach rotpool hd)"; rc=$?
if [ "$rc" = 0 ] && [ -s "$TMPD/d8.before" ] && cmp -s "$TMPD/d8.before" "$STATE/hd.tree" && [ ! -e "$STATE/hd.tree.new" ] \
   && has "note: the reading of what 'rotpool' holds was not refreshed" "$out"; then
    ok "#D8 (b): a failing snapshot listing keeps the old hd.tree byte for byte and says 'was not refreshed'; the export still ran"
else
    bad "#D8 (b): failed record keeps the old file" "rc=$rc tree: $(cat "$STATE/hd.tree" 2>/dev/null) out: $out"
fi
POOLS="hdd"; out="$(g forget rotpool hd)"; rc=$?
if [ "$rc" = 0 ] && [ -s "$TMPD/d8.before" ] && [ ! -e "$STATE/hd.tree" ] && [ -n "$s3_nw" ] \
   && ! ls "$STATE"/hd.disk.* >/dev/null 2>&1; then
    ok "#D8 (c): forget removes hd.tree (#S3: and the hd.disk.<guid> records)"
else
    bad "#D8 (c): forget removes hd.tree" "rc=$rc left: $(ls "$STATE"/hd.* 2>/dev/null)"
fi
hd_reset

echo "--------------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
