#!/bin/bash
# Tests for deploy.sh --self-update / --rollback / --resume-updates.
#
# Covers REV-20260729-003 F1: the previous implementation was one cron line that
# wrote the CURRENT revision to "last-known-good" every hour, so an hour after a
# bad update the recorded rollback point was the bad revision itself -- and a
# `git reset --hard` was undone by the next hourly pull anyway.
#
# No root, no ZFS, no network: a throwaway origin repo and clone are built in
# $TMPDIR, and REPO_DIR/UPDATE_STATE_DIR/ALERT_SHARED_DIR are pointed at them.
# The update path exits before every deployment phase, which is what makes this
# testable at all -- and is itself a property worth having, since cron runs it
# hourly and a rollback has to work when the thing being rolled back is broken.
#
#   ./test/selfupdate/run.sh
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
DEPLOY="${DEPLOY:-$REPO/deploy.sh}"
[ -r "$DEPLOY" ] || { echo "cannot find deploy.sh at $DEPLOY" >&2; exit 1; }
UPDATE_CONTROL="${UPDATE_CONTROL:-$REPO/update-control.sh}"
[ -r "$UPDATE_CONTROL" ] || { echo "cannot find update-control.sh at $UPDATE_CONTROL" >&2; exit 1; }
. "$SCRIPT_DIR/../harness.sh"   # product_fn, for section 28's twins
TWINS_BASELINE="${TWINS_BASELINE:-$SCRIPT_DIR/controller-twins.sha256}"
BLESS_TWINS=0
for a in "$@"; do
    case "$a" in
        --bless-twins) BLESS_TWINS=1 ;;
        *) echo "unknown option $a (expected --bless-twins)" >&2; exit 1 ;;
    esac
done

# Simulates exactly what deploy.sh's Phase 7 does: sed-template the two
# placeholders and drop the result into the (throwaway) state dir, outside the
# (throwaway) checkout -- so tests 16-19 below can prove the wrapper enforces
# the hold/rollback/resume contract independent of whatever deploy.sh in the
# checkout does or does not know about it (REV-20260730-001 F1).
deploy_wrapper() {
    local repo_dir="$1" state_dir="$2"
    mkdir -p "$state_dir"
    sed -e "s#__REPO_DIR__#$repo_dir#g" -e "s#__UPDATE_STATE_DIR__#$state_dir#g" \
        "$UPDATE_CONTROL" > "$state_dir/update-control.sh"
    chmod +x "$state_dir/update-control.sh"
}

WORK="$(mktemp -d)"
# Point c: every call below -- deploy.sh and the deployed update-control.sh alike -- keeps the
# accounts' copy of the hold inside this test dir, never in the real /etc/zfs-snapshot-all.
export UPDATE_HOLD_MARKER="$WORK/etc-default/update-hold"
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0; SKIP=0
ok()   { echo "PASS $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL $1"; shift; printf '  %s\n' "$@"; FAIL=$((FAIL+1)); }
skip() { echo "SKIP $1"; shift; [ $# -gt 0 ] && printf '  %s\n' "$@"; SKIP=$((SKIP+1)); }

# Some of the REV-20260729-004 (F1/F2) cases below need REAL symlinks and REAL
# POSIX permission-bit enforcement to mean anything. This dev box is Windows
# git-bash/MSYS: `ln -s` silently copies the target instead of linking, and
# `chmod` on the NTFS-backed filesystem does not change what stat reports.
# Probe both up front and SKIP (not fake-pass) whatever cannot be exercised
# for real here -- these must be re-run on a real Linux host (pve0/pve1, or
# any host in the fleet) before the corresponding finding can be called
# verified there too.
CAN_SYMLINK=0
_lp="$WORK/.symlink-probe"
ln -s /nonexistent "$_lp" 2>/dev/null
[ -L "$_lp" ] && CAN_SYMLINK=1
rm -f "$_lp"

CAN_CHMOD=0
_cp="$WORK/.chmod-probe"; mkdir -p "$_cp"
chmod 0700 "$_cp" 2>/dev/null
[ "$(stat -c '%a' "$_cp" 2>/dev/null)" = "700" ] && CAN_CHMOD=1
rmdir "$_cp" 2>/dev/null

# NOT chmod-based: deploy.sh always runs as root, and root ignores DAC
# permission bits entirely (confirmed live on pve0/pve1 2026-07-30 -- a
# `chmod 0500` write-failure case reported a FALSE FAIL there because root
# happily wrote into a directory it supposedly had no permission bits for).
# `chattr +i` (the ext2/3/4 immutable attribute) is enforced at the VFS layer
# regardless of DAC/capabilities, so it is the only portable way to make even
# root's own write genuinely fail.
CAN_IMMUTABLE=0
_ip="$WORK/.immutable-probe"; mkdir -p "$_ip"
if command -v chattr >/dev/null 2>&1 && chattr +i "$_ip" 2>/dev/null; then
    touch "$_ip/probe-file" 2>/dev/null || CAN_IMMUTABLE=1
    chattr -i "$_ip" 2>/dev/null
fi
rm -rf "$_ip" 2>/dev/null

[ "$CAN_SYMLINK" -eq 1 ]   || echo "NOTE: this environment cannot create real symlinks -- F1 symlink-rejection cases will SKIP" >&2
[ "$CAN_CHMOD" -eq 1 ]     || echo "NOTE: this environment does not enforce real permission bits -- F1's group/world-writable case will SKIP" >&2
[ "$CAN_IMMUTABLE" -eq 1 ] || echo "NOTE: this environment cannot make a directory immutable (chattr +i) -- F2's write-failure case will SKIP" >&2

# EVERY SANDBOX REPO NOW SHIPS A STUB deploy.sh.
#
# Since 2026-09-02 a successful change of revision APPLIES itself: update-
# control.sh runs $REPO_DIR/deploy.sh so the scripts generated from its
# heredocs (alert-digest.sh and friends) follow the checkout. Without a
# deploy.sh in the sandbox every scenario would exercise the "missing" branch
# instead of the real one, and --resume-updates would restore its hold on an
# apply that never had a chance to succeed.
#
# The delimiter is QUOTED. Unquoted, every $( ) below expands in THIS shell at
# fixture-writing time, and the stub ships with the suite runner's own paths
# baked in -- the same defect class test/alertmail guards for in deploy.sh.
#
# The marker path comes from the stub's OWN location rather than $REPO_DIR:
# the deployed wrapper keeps REPO_DIR as a shell variable and never exports
# it, so a stub keyed on the environment writes nowhere useful. It is written
# OUTSIDE the checkout as well -- a file inside would leave the repo dirty and
# the next self-update would refuse to fast-forward, which is a property of
# the product worth not breaking by accident in a fixture.
write_stub_deploy() {   # <dir>
    cat > "$1/deploy.sh" <<'STUB'
#!/bin/bash
# stub deploy.sh -- records that the apply step ran, and with what arguments
_d=$(cd "$(dirname "$0")" && pwd)
echo "applied $(git -C "$_d" rev-parse --short HEAD 2>/dev/null) args:$*" >> "${_d}-applied"
exit ${STUB_DEPLOY_RC:-0}
STUB
    chmod +x "$1/deploy.sh"
}

# Builds a fresh throwaway bare origin + clone, isolated from the shared
# CLONE/STATE narrative below, sitting at commit X with a real update (Y)
# already pushed and waiting -- so a self-update is always available without
# disturbing the numbered cases that share $CLONE/$PREV/$HOLD. Two tracked
# files (main_file, other_file) so a test can dirty one without the other
# being touched by the incoming commit -- the exact gap F3 named. Echoes
# "<origin>|<clone>".
mk_scenario() {
    local tag="$1" o s c
    o="$WORK/f-origin-$tag"; s="$WORK/f-seed-$tag"; c="$WORK/f-clone-$tag"
    git init -q --bare "$o"
    mkdir -p "$s"
    ( cd "$s" && git init -q && git config user.email t@t && git config user.name t \
        && git config core.autocrlf false \
        && echo X > main_file && echo O > other_file && write_stub_deploy "$s" \
        && git add main_file other_file deploy.sh && git commit -qm X \
        && git branch -M main && git remote add origin "$o" && git push -q origin main ) >/dev/null 2>&1
    git -C "$o" symbolic-ref HEAD refs/heads/main
    git -c core.autocrlf=false clone -q -b main "$o" "$c" >/dev/null 2>&1
    ( cd "$c" && git config user.email t@t && git config user.name t )
    ( cd "$s" && echo Y >> main_file && git add main_file && git commit -qm Y && git push -q origin main ) >/dev/null 2>&1
    printf '%s|%s' "$o" "$c"
}

ORIGIN="$WORK/origin"
CLONE="$WORK/clone"
STATE="$WORK/state"
mkdir -p "$STATE"

git init -q --bare "$ORIGIN"
seed="$WORK/seed"; mkdir -p "$seed"
(
  cd "$seed"
  git init -q; git config user.email t@t; git config user.name t
  git config core.autocrlf false   # keeps a Windows dev box from printing CRLF warnings
  echo A > file; write_stub_deploy "$seed"; git add file deploy.sh; git commit -qm A
  git branch -M main; git remote add origin "$ORIGIN"; git push -q origin main
)
# -b main, and the bare repo's HEAD moved to match: `git init --bare` defaults
# HEAD to refs/heads/master on this git, so a plain clone of a main-only repo
# checks nothing out and every later rev-parse fails on an empty branch. That
# cost a debugging round -- the symptom was "fatal: ambiguous argument 'HEAD'"
# from the code under test, which looked like the code's fault and was not.
git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main
# -c core.autocrlf=false at CLONE time, not afterwards. Setting it after the
# checkout leaves a worktree whose files have CRLF and whose blobs have LF --
# permanently "modified", so every --ff-only fails and case 2 collapses. That is
# the same CRLF trap this project has hit before, walked into here by a change
# whose only purpose was to silence a warning.
git -c core.autocrlf=false clone -q -b main "$ORIGIN" "$CLONE"
( cd "$CLONE"; git config user.email t@t; git config user.name t )

# The three env overrides are why this is runnable without touching a live host.
#
# The canary: if deploy.sh ever demands root for these modes again, every case
# below would "pass" by never running. That is not hypothetical -- the first
# version of this suite reported PASS on cases 1 and 2 while nothing had
# executed at all. Refuse to keep score in that state.
run() {
    local out rc
    out="$(REPO_DIR="$CLONE" ALERT_SHARED_DIR="$STATE" UPDATE_STATE_DIR="$STATE" UPDATE_HOLD_MARKER="$MARK" \
           bash "$DEPLOY" "$@" 2>&1)"; rc=$?
    if printf '%s' "$out" | grep -q 'run as root'; then
        echo "ABORT: deploy.sh $* refused to run unprivileged -- this suite would score itself on nothing" >&2
        exit 2
    fi
    printf '%s' "$out"
    return "$rc"
}
head_of()  { git -C "$1" rev-parse HEAD; }
advance()  { ( cd "$seed" && echo "$1" >> file && git add file && git commit -qm "$1" && git push -q origin main ); }

PREV="$STATE/previous-revision"
HOLD="$STATE/update-hold"
# Point c (2026-11-04): the world-readable copy of the hold that the delegated accounts'
# pull line checks. Here inside the test dir -- the real one is /etc/zfs-snapshot-all.
MARK="$STATE/marker/update-hold"

# --- 1. A == origin/main: the rollback pointer must not be consumed ----------
A="$(head_of "$CLONE")"
run --self-update >/dev/null
if [ ! -e "$PREV" ]; then
    ok "no-op update records nothing"
else
    bad "no-op update records nothing" "previous-revision was created: $(cat "$PREV")"
fi

# Repeat with a pointer already present: a no-op must leave it alone. This is
# the actual bug -- the old line overwrote it every hour, so the useful target
# survived at most sixty minutes.
printf 'sentinel-value\n' > "$PREV"
run --self-update >/dev/null
if [ "$(cat "$PREV")" = "sentinel-value" ]; then
    ok "no-op update leaves an existing rollback point untouched"
else
    bad "no-op update leaves an existing rollback point untouched" "became: $(cat "$PREV")"
fi
rm -f "$PREV"

# --- 2. A -> B: pointer holds A, checkout becomes B -------------------------
advance B
B_expected="$(git -C "$ORIGIN" rev-parse main)"
run --self-update >/dev/null
if [ "$(head_of "$CLONE")" = "$B_expected" ] && [ "$(cat "$PREV")" = "$A" ]; then
    ok "real update activates B and records A"
else
    bad "real update activates B and records A" \
        "head: $(head_of "$CLONE")" "wanted: $B_expected" "recorded: $(cat "$PREV" 2>/dev/null)"
fi

# --- 3. a dirty worktree leaves the checkout and the pointer usable ---------
# Since REV-20260729-004 F3, this now gets caught by the explicit
# `git status --porcelain` check BEFORE any merge is attempted (the case this
# edits happens to touch the same file the incoming commit changes, but F3's
# check does not care which file -- see cases 9/10 below for the two shapes
# the OLD --ff-only-failure-only check missed entirely).
advance C
printf 'local edit\n' >> "$CLONE/file"      # dirties the worktree
before_head="$(head_of "$CLONE")"
before_prev="$(cat "$PREV")"
out="$(run --self-update)"; rc=$?
if [ "$rc" -ne 0 ] && [ "$(head_of "$CLONE")" = "$before_head" ] \
   && [ "$(cat "$PREV")" = "$before_prev" ]; then
    ok "dirty worktree leaves neither the checkout nor the rollback point changed"
else
    bad "dirty worktree leaves neither the checkout nor the rollback point changed" \
        "rc=$rc head=$(head_of "$CLONE") prev=$(cat "$PREV")"
fi
if printf '%s' "$out" | grep -qi 'not clean'; then
    ok "dirty worktree refusal says WHY (not clean)"
else
    bad "dirty worktree refusal says WHY (not clean)" "got: $(printf '%s' "$out" | tail -1)"
fi
git -C "$CLONE" checkout -q -- file        # clean up so the next case can run
run --self-update >/dev/null               # now at C
C_head="$(head_of "$CLONE")"

# --- 4. rollback B -> A creates a hold --------------------------------------
target="$(cat "$PREV")"
out="$(run --rollback)"
if [ "$(head_of "$CLONE")" = "$target" ] && [ -e "$HOLD" ]; then
    ok "rollback moves the checkout back and creates a hold"
else
    bad "rollback moves the checkout back and creates a hold" \
        "head=$(head_of "$CLONE") wanted=$target hold=$([ -e "$HOLD" ] && echo yes || echo no)"
fi
if printf '%s' "$out" | grep -q -- '--resume-updates'; then
    ok "rollback tells the operator how to resume"
else
    bad "rollback tells the operator how to resume" "got: $(printf '%s' "$out" | tail -1)"
fi

if [ -e "$MARK" ]; then
    ok "point c: rollback writes the accounts' copy of the hold too"
else
    bad "point c: rollback writes the accounts' copy of the hold too" "marker missing: $MARK"
fi
# An hourly run while held puts back a copy that went missing (a hold from an older revision).
rm -f "$MARK"
run --self-update >/dev/null
if [ -e "$MARK" ]; then
    ok "point c: an hourly run while held restores a missing copy of the hold"
else
    bad "point c: an hourly run while held restores a missing copy of the hold" "marker missing after --self-update"
fi

# --- 5. while held, the hourly run must NOT undo the rollback ---------------
# This is the second half of the finding: without a hold, sixty minutes later
# cron pulls the bad revision straight back and the rollback never happened.
held_head="$(head_of "$CLONE")"
run --self-update >/dev/null
if [ "$(head_of "$CLONE")" = "$held_head" ]; then
    ok "an hourly run while held does not restore the rolled-back revision"
else
    bad "an hourly run while held does not restore the rolled-back revision" \
        "moved to $(head_of "$CLONE")"
fi

# --- 6. resume removes the hold and updates deliberately --------------------
out="$(run --resume-updates)"
if [ ! -e "$HOLD" ] && [ "$(head_of "$CLONE")" = "$C_head" ]; then
    ok "resume removes the hold and advances to origin/main"
else
    bad "resume removes the hold and advances to origin/main" \
        "hold=$([ -e "$HOLD" ] && echo present || echo gone) head=$(head_of "$CLONE") wanted=$C_head"
fi

if [ ! -e "$MARK" ]; then
    ok "point c: resume removes the accounts' copy of the hold"
else
    bad "point c: resume removes the accounts' copy of the hold" "marker still present"
fi

# --- 6b. point c: --hold-updates by hand, then --resume-updates ----------------
# Control first: not held, no copy. Then a hand hold writes both; resume removes both.
pre="$([ -e "$HOLD" ] || [ -e "$MARK" ] && echo held || echo free)"
out="$(run --hold-updates)"; hrc=$?
if [ "$pre" = free ] && [ "$hrc" -eq 0 ] && [ -e "$HOLD" ] && [ -e "$MARK" ] && grep -q 'held by hand' "$HOLD" \
   && printf '%s' "$out" | grep -q -- '--resume-updates'; then
    ok "point c: --hold-updates holds root and the accounts, names the way out"
else
    bad "point c: --hold-updates holds root and the accounts" "pre=$pre rc=$hrc hold=$([ -e "$HOLD" ] && echo y) mark=$([ -e "$MARK" ] && echo y)" "$out"
fi
run --resume-updates >/dev/null
if [ ! -e "$HOLD" ] && [ ! -e "$MARK" ]; then
    ok "point c: --resume-updates after a hand hold clears both"
else
    bad "point c: --resume-updates after a hand hold clears both" "hold=$([ -e "$HOLD" ] && echo y) mark=$([ -e "$MARK" ] && echo y)"
fi

# --- 6c. REV-20261214-B16: --enable-beep / --disable-beep ------------------------
# Unlike --hold-updates these are root-only, and `run` above would abort on the root
# refusal -- so deploy.sh is called here with an `id` stand-in that answers 0 for
# `id -u` (the same device as section 29's bare_deploy, the other way round), plus
# `modprobe` / `rmmod` stubs first in PATH. MODULES_LOAD_DIR and BEEP_SYS point at
# temp dirs; the modprobe stub creates the "PC Speaker" input device like the real one.
BP="$WORK/beep"; mkdir -p "$BP/bin" "$BP/modload" "$BP/sys"
BCALLS="$BP/calls"; : > "$BCALLS"
printf '#!/bin/sh\n[ "$#" -eq 1 ] && [ "$1" = -u ] && { echo 0; exit 0; }\nexec /usr/bin/id "$@"\n' > "$BP/bin/id"
printf '#!/bin/sh\necho "modprobe $*" >> "%s"\nif [ "$1" = pcspkr ]; then mkdir -p "%s/input9"; echo "PC Speaker" > "%s/input9/name"; fi\nexit 0\n' "$BCALLS" "$BP/sys" "$BP/sys" > "$BP/bin/modprobe"
printf '#!/bin/sh\necho "rmmod $*" >> "%s"\nrm -rf "%s/input9"\nexit 0\n' "$BCALLS" "$BP/sys" > "$BP/bin/rmmod"
chmod +x "$BP/bin/id" "$BP/bin/modprobe" "$BP/bin/rmmod"
BFILE="$BP/modload/zfs-snapshot-all-beep.conf"
beep_run() {
    PATH="$BP/bin:$PATH" MODULES_LOAD_DIR="$BP/modload" BEEP_SYS="$BP/sys" BEEP_ASOUND="${BEEP_ASOUND_T:-$BP/no-asound}" \
        BEEP_MIXER_SAVE="$BP/mixer-before.state" BEEP_OS_RELEASE="$BP/os-release" \
        REPO_DIR="$CLONE" ALERT_SHARED_DIR="$STATE" UPDATE_STATE_DIR="$STATE" UPDATE_HOLD_MARKER="$MARK" \
        bash "$DEPLOY" "$@" 2>&1
}
beep_n() { grep -c "^$1" "$BCALLS"; }
if [ "$(PATH="$BP/bin:$PATH" bash -c 'id -u')" != 0 ]; then
    skip "B16: the id stand-in does not take -- --enable-beep / --disable-beep not exercised"
else
    # #R1: --beep-status before any set-up: rc 1, names the missing boot file and the speaker,
    # runs nothing (no modprobe), writes nothing.
    out="$(beep_run --beep-status)"; rc=$?
    if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'absent or not ours (pcspkr not loaded at boot)' \
       && printf '%s' "$out" | grep -q 'PC speaker: not present now' && [ ! -e "$BFILE" ] && [ "$(beep_n modprobe)" -eq 0 ]; then
        ok "R1s1: --beep-status on a host not set up: rc 1, names what is missing, changes nothing"
    else
        bad "R1s1: --beep-status on a host not set up" "rc=$rc file=$([ -e "$BFILE" ] && echo y) modprobe=$(beep_n modprobe)" "$out"
    fi
    # a) the plan: nothing changes
    out="$(beep_run --enable-beep)"; rc=$?
    if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'run again with --yes' && [ ! -e "$BFILE" ] \
       && [ "$(beep_n modprobe)" -eq 0 ]; then
        ok "B16a: --enable-beep without --yes is a plan, changes nothing"
    else
        bad "B16a: --enable-beep without --yes is a plan, changes nothing" "rc=$rc file=$([ -e "$BFILE" ] && echo y) modprobe calls=$(beep_n modprobe)" "$out"
    fi
    # b) --yes: the file, one modprobe, the speaker reported present
    out="$(beep_run --enable-beep --yes)"; rc=$?
    want="$(printf '%s\n%s\n' '# zfs-snapshot-all: the PC speaker for rotate_beep (deploy.sh --enable-beep)' pcspkr)"
    if [ "$rc" -eq 0 ] && [ -f "$BFILE" ] && [ "$(cat "$BFILE")" = "$want" ] && [ "$(wc -l < "$BFILE" | tr -d ' ')" -eq 2 ] \
       && [ "$(beep_n 'modprobe pcspkr')" -eq 1 ] && printf '%s' "$out" | grep -q 'PC speaker: present'; then
        ok "B16b: --enable-beep --yes writes the two-line file, modprobes once, finds the speaker"
    else
        bad "B16b: --enable-beep --yes writes the two-line file, modprobes once, finds the speaker" "rc=$rc modprobe calls=$(beep_n modprobe)" "$(cat "$BFILE" 2>/dev/null)" "$out"
    fi
    # #R1: --beep-status after the set-up: rc 0, and it changed nothing (read only)
    _bs_calls=$(wc -l < "$BCALLS"); out="$(beep_run --beep-status)"; rc=$?
    if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'the beep is set up on this host' && [ "$(wc -l < "$BCALLS")" -eq "$_bs_calls" ]; then
        ok "R1s2: --beep-status after --enable-beep --yes: rc 0, nothing run"
    else
        bad "R1s2: --beep-status after the set-up" "rc=$rc" "$out"
    fi
    # c) again: idempotent
    before="$(cat "$BFILE" 2>/dev/null)"
    out="$(beep_run --enable-beep --yes)"; rc=$?
    if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'already' && [ "$(cat "$BFILE")" = "$before" ]; then
        ok "B16c: a second --enable-beep --yes says already and leaves the file"
    else
        bad "B16c: a second --enable-beep --yes says already and leaves the file" "rc=$rc" "$out"
    fi
    # d) --disable-beep: file gone, rmmod called
    out="$(beep_run --disable-beep)"; rc=$?
    if [ "$rc" -eq 0 ] && [ ! -e "$BFILE" ] && [ "$(beep_n 'rmmod pcspkr')" -eq 1 ]; then
        ok "B16d: --disable-beep removes our file and calls rmmod"
    else
        bad "B16d: --disable-beep removes our file and calls rmmod" "rc=$rc file=$([ -e "$BFILE" ] && echo y) rmmod calls=$(beep_n rmmod)" "$out"
    fi
    # e) a foreign file of that name is not ours: refused, left alone
    printf 'something-else\n' > "$BFILE"
    out="$(beep_run --disable-beep)"; rc=$?
    if [ "$rc" -ne 0 ] && [ "$(cat "$BFILE")" = something-else ]; then
        ok "B16e: --disable-beep refuses a file without our header"
    else
        bad "B16e: --disable-beep refuses a file without our header" "rc=$rc file=$(cat "$BFILE" 2>/dev/null)" "$out"
    fi
    rm -f "$BFILE"

    # REV-20261214-B17: a sound card with an internal speaker (the HP in A-TASSA: pcspkr does not
    # reach the speaker, the codec does). --enable-beep installs alsa-utils when amixer/alsactl/aplay
    # are missing (Owner A: yes), saves the mixer once, sets Master and Speaker to 100% unmuted,
    # stores it for the boot and plays the beep once; --disable-beep restores the saved mixer.
    # Stubs: apt-get "installs" amixer/alsactl/aplay stubs into $BP/bin; each logs its call.
    mkdir -p "$BP/tpl" "$BP/asnd/card1"
    echo '  Pin Default 0x90170110: [Fixed] Speaker at Int N/A' > "$BP/asnd/card1/codec#0"
    echo PCH > "$BP/asnd/card1/id"
    printf '#!/bin/sh\necho "amixer $*" >> "%s"\n' "$BCALLS" > "$BP/tpl/amixer"
    # REV-20261214-B17 r2: ALSA_FSTORE_RC fails a save (after a partial write), ALSA_RESTORE_RC a restore, ALSA_STORE_RC a store.
    printf '#!/bin/sh\necho "alsactl $*" >> "%s"\nif [ "$1" = -f ]; then\n  if [ "$3" = store ]; then echo state > "$2"; exit ${ALSA_FSTORE_RC:-0}; fi\n  exit ${ALSA_RESTORE_RC:-0}\nfi\n[ "$1" = store ] && exit ${ALSA_STORE_RC:-0}\nexit 0\n' "$BCALLS" > "$BP/tpl/alsactl"
    printf '#!/bin/sh\necho "aplay $*" >> "%s"\ncat > "%s/pcm"\n' "$BCALLS" "$BP" > "$BP/tpl/aplay"
    # REV-20261214-B19: APT_PLAIN_RC fails every install without -t (a security update the archive
    # no longer serves: 404), `update` succeeds; APT_RC fails everything.
    printf '#!/bin/sh\necho "apt-get $*" >> "%s"\n[ "${APT_RC:-0}" -eq 0 ] || { echo "E: Unable to fetch some archives"; exit "$APT_RC"; }\ncase " $* " in *" update "*) exit 0 ;; esac\nif [ -n "${APT_PLAIN_RC:-}" ]; then case " $* " in *" -t "*) ;; *) echo "E: Failed to fetch libatopology2 404 Not Found"; exit "$APT_PLAIN_RC" ;; esac; fi\ncp "%s"/tpl/* "%s/bin/"\nchmod +x "%s"/bin/*\n' \
        "$BCALLS" "$BP" "$BP" "$BP" > "$BP/bin/apt-get"
    printf 'PRETTY_NAME="Debian GNU/Linux 11 (bullseye)"\nVERSION_CODENAME=bullseye\n' > "$BP/os-release"
    chmod +x "$BP/tpl/"* "$BP/bin/apt-get"
    BSAVE="$BP/mixer-before.state"
    if command -v amixer >/dev/null 2>&1 || command -v aplay >/dev/null 2>&1; then
        skip "B17: this host has its own amixer/aplay in PATH -- the install path is not exercised"
    else
        export BEEP_ASOUND_T="$BP/asnd"
        : > "$BCALLS"
        # a) the plan names the card, the install, the mixer and the test beep; nothing runs
        out="$(beep_run --enable-beep)"; rc=$?
        if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'sound card 1' && printf '%s' "$out" | grep -q 'apt-get install -y alsa-utils' \
           && printf '%s' "$out" | grep -q 'Master and Speaker to 100%' && [ ! -s "$BCALLS" ] && [ ! -e "$BSAVE" ]; then
            ok "B17a: --enable-beep plan names the sound card, the alsa-utils install, the mixer at 100% -- runs nothing"
        else
            bad "B17a: --enable-beep plan with a sound card" "rc=$rc calls=$(cat "$BCALLS")" "$out"
        fi
        # b) --yes: install, save once, 100% unmuted, store, one beep of 144000 bytes on plughw:1,0
        out="$(beep_run --enable-beep --yes)"; rc=$?
        if [ "$rc" -eq 0 ] && [ "$(beep_n 'apt-get install -y alsa-utils')" -eq 1 ] && [ -s "$BSAVE" ] \
           && [ "$(beep_n "alsactl -f $BSAVE store 1")" -eq 1 ] \
           && [ "$(beep_n 'amixer -c 1 -q sset Master 100% unmute')" -eq 1 ] && [ "$(beep_n 'amixer -c 1 -q sset Speaker 100% unmute')" -eq 1 ] \
           && [ "$(beep_n 'alsactl store 1')" -eq 1 ] && [ "$(beep_n 'aplay -q -D plughw:1,0 -f S16_LE -r 48000 -c 1')" -eq 1 ] \
           && [ "$(wc -c < "$BP/pcm" | tr -d ' ')" -eq 144000 ] && printf '%s' "$out" | grep -q 'played the beep on sound card 1'; then
            ok "B17b: --enable-beep --yes installs alsa-utils, saves the mixer, Master/Speaker 100% unmuted, stores it, plays the beep once"
        else
            bad "B17b: --enable-beep --yes with a sound card" "rc=$rc" "$(cat "$BCALLS")" "$out"
        fi
        # c) again: tools there, the first saved mixer kept (not overwritten by the 100% one)
        : > "$BCALLS"
        out="$(beep_run --enable-beep --yes)"; rc=$?
        if [ "$rc" -eq 0 ] && [ "$(beep_n apt-get)" -eq 0 ] && [ "$(beep_n "alsactl -f $BSAVE store")" -eq 0 ] \
           && printf '%s' "$out" | grep -q "kept $BSAVE"; then
            ok "B17c: a second --enable-beep --yes installs nothing and keeps the first saved mixer"
        else
            bad "B17c: second --enable-beep --yes" "rc=$rc" "$(cat "$BCALLS")" "$out"
        fi
        # REV-20261215-B22 F1: --beep-status reads the card's mixer NOW. The amixer stub answers
        # `sget` with $AMIXER_SGET (rc $AMIXER_SGET_RC); the installed stub is put back after.
        cp "$BP/bin/amixer" "$BP/amixer.keep"
        printf '#!/bin/sh\necho "amixer $*" >> "%s"\n[ "$3" = sget ] || exit 0\n[ "${AMIXER_SGET_RC:-0}" = 0 ] || exit "$AMIXER_SGET_RC"\nprintf "%%s\\n" "Simple mixer control '"'"'$4'"'"',0" "$AMIXER_SGET"\n' "$BCALLS" > "$BP/bin/amixer"
        chmod +x "$BP/bin/amixer"
        out="$(AMIXER_SGET='  Mono: Playback 0 [0%] [off]' beep_run --beep-status)"; rc=$?
        if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'sound card 1: mixer: Master muted or at 0%, Speaker muted or at 0%'; then
            ok "B22a: --beep-status, the mixer muted now (the Reviewer's case): rc 1, says so"
        else
            bad "B22a: --beep-status, muted mixer" "rc=$rc" "$out"
        fi
        out="$(AMIXER_SGET='  Front Left: Playback 87 [100%] [0.00dB] [on]' beep_run --beep-status)"; rc=$?
        if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'the beep is set up on this host'; then
            ok "B22b: --beep-status, the mixer at 100% [on], the save of this card: rc 0"
        else
            bad "B22b: --beep-status, mixer playing" "rc=$rc" "$out"
        fi
        out="$(AMIXER_SGET_RC=1 beep_run --beep-status)"; rc=$?
        if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q 'mixer UNVERIFIED'; then
            ok "B22c: --beep-status, the mixer cannot be read: rc 1, UNVERIFIED (never 'set up')"
        else
            bad "B22c: --beep-status, unreadable mixer" "rc=$rc" "$out"
        fi
        cp "$BSAVE.card" "$BP/card.keep"; echo HDMI > "$BSAVE.card"; cp "$BSAVE" "$BP/save.keep"
        out="$(AMIXER_SGET='  Front Left: Playback 87 [100%] [0.00dB] [on]' beep_run --beep-status)"; rc=$?
        if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -q "belongs to card 'HDMI', not 'PCH'"; then
            ok "B22d: --beep-status, the saved mixer is another card's: rc 1"
        else
            bad "B22d: --beep-status, another card's save" "rc=$rc" "$out"
        fi
        : > "$BCALLS"
        out="$(beep_run --enable-beep --yes)"; rc=$?
        if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "holds the mixer of sound card 'HDMI', not of 'PCH'" \
           && cmp -s "$BSAVE" "$BP/save.keep" && [ "$(cat "$BSAVE.card")" = HDMI ] && [ "$(beep_n amixer)" -eq 0 ]; then
            ok "B22e: --enable-beep --yes refuses another card's save: nothing changed, the save kept"
        else
            bad "B22e: --enable-beep with another card's save" "rc=$rc" "$(cat "$BCALLS")" "$out"
        fi
        cp "$BP/card.keep" "$BSAVE.card"; cp "$BP/amixer.keep" "$BP/bin/amixer"; : > "$BCALLS"
        # g) r2 F1: the restore works, storing it for the boot fails -> nonzero, the save and its card
        #    id kept (the only copy of the mixer before), the PC speaker file not touched yet
        : > "$BCALLS"
        out="$(ALSA_STORE_RC=1 beep_run --disable-beep)"; rc=$?
        if [ "$rc" -ne 0 ] && [ -s "$BSAVE" ] && [ "$(cat "$BSAVE.card" 2>/dev/null)" = PCH ] && [ -e "$BFILE" ] \
           && printf '%s' "$out" | grep -q "kept"; then
            ok "B17g: --disable-beep whose alsactl store fails keeps the saved mixer and its card id, rc != 0"
        else
            bad "B17g: --disable-beep with a failing store" "rc=$rc save=$([ -e "$BSAVE" ] && echo y) card=$(cat "$BSAVE.card" 2>/dev/null)" "$(cat "$BCALLS")" "$out"
        fi
        # d) --disable-beep: the saved mixer restored to the card it was saved from (its id, not a
        #    guessed number) and stored, the save and its card id removed
        : > "$BCALLS"
        out="$(beep_run --disable-beep)"; rc=$?
        if [ "$rc" -eq 0 ] && [ "$(beep_n "alsactl -f $BSAVE restore PCH")" -eq 1 ] && [ "$(beep_n 'alsactl store PCH')" -eq 1 ] \
           && [ ! -e "$BSAVE" ] && [ ! -e "$BSAVE.card" ]; then
            ok "B17d: --disable-beep restores the mixer saved before to its card (id PCH), stores it, removes the save"
        else
            bad "B17d: --disable-beep with a saved mixer" "rc=$rc save=$([ -e "$BSAVE" ] && echo y)" "$(cat "$BCALLS")" "$out"
        fi
        # e) apt fails: refused with what to do; no mixer change, no save
        rm -f "$BP/bin/amixer" "$BP/bin/alsactl" "$BP/bin/aplay" "$BFILE"; : > "$BCALLS"
        out="$(APT_RC=100 beep_run --enable-beep --yes)"; rc=$?
        if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'install alsa-utils by hand' && [ "$(beep_n amixer)" -eq 0 ] && [ ! -e "$BSAVE" ]; then
            ok "B17e: a failed alsa-utils install refuses, says to install it by hand, touches no mixer"
        else
            bad "B17e: failed alsa-utils install" "rc=$rc" "$(cat "$BCALLS")" "$out"
        fi
        # k) REV-20261214-B19 (two production hosts: bullseye-security 404 for libatopology2): the
        #    install fails, apt-get update, fails again, then the release's own packages (-t
        #    bullseye from os-release) install it, with a warning; the beep goes on
        rm -f "$BP/bin/amixer" "$BP/bin/alsactl" "$BP/bin/aplay" "$BFILE" "$BSAVE" "$BSAVE.card"; : > "$BCALLS"
        out="$(APT_PLAIN_RC=100 beep_run --enable-beep --yes)"; rc=$?
        if [ "$rc" -eq 0 ] && [ "$(beep_n 'apt-get install -y alsa-utils')" -eq 2 ] && [ "$(beep_n 'apt-get update')" -eq 1 ] \
           && [ "$(beep_n 'apt-get install -y -t bullseye alsa-utils')" -eq 1 ] && [ "$(beep_n 'aplay -q -D plughw:1,0')" -eq 1 ] \
           && [ -s "$BSAVE" ] && printf '%s' "$out" | grep -q -- "-t bullseye"; then
            ok "B19k: alsa-utils whose security update cannot be fetched: update, then -t <release> installs it, with a warning; the beep plays"
        else
            bad "B19k: alsa-utils install fallback" "rc=$rc" "$(cat "$BCALLS")" "$out"
        fi
        # l) no codename in os-release: no -t guess, the refusal as before (nothing changed)
        rm -f "$BP/bin/amixer" "$BP/bin/alsactl" "$BP/bin/aplay" "$BFILE" "$BSAVE" "$BSAVE.card"; : > "$BCALLS"
        printf 'PRETTY_NAME="x"\n' > "$BP/os-release"
        out="$(APT_PLAIN_RC=100 beep_run --enable-beep --yes)"; rc=$?
        printf 'PRETTY_NAME="Debian GNU/Linux 11 (bullseye)"\nVERSION_CODENAME=bullseye\n' > "$BP/os-release"
        if [ "$rc" -ne 0 ] && [ "$(beep_n 'apt-get install -y -t')" -eq 0 ] && printf '%s' "$out" | grep -q 'install alsa-utils by hand' \
           && [ "$(beep_n amixer)" -eq 0 ] && [ ! -e "$BSAVE" ]; then
            ok "B19l: no release codename -> no -t, refused as before, no mixer change"
        else
            bad "B19l: alsa-utils fallback without a codename" "rc=$rc" "$(cat "$BCALLS")" "$out"
        fi
        rm -f "$BFILE"
        # f) no card with an internal speaker: the PC speaker only, as before
        export BEEP_ASOUND_T="$BP/no-asound"; rm -f "$BFILE"; : > "$BCALLS"
        out="$(beep_run --enable-beep --yes)"; rc=$?
        if [ "$rc" -eq 0 ] && [ "$(beep_n apt-get)" -eq 0 ] && [ "$(beep_n amixer)" -eq 0 ] && [ "$(beep_n 'modprobe pcspkr')" -eq 1 ] \
           && printf '%s' "$out" | grep -q 'no sound card with an internal speaker'; then
            ok "B17f: no sound card with an internal speaker -> PC speaker only, nothing installed"
        else
            bad "B17f: no sound card" "rc=$rc" "$(cat "$BCALLS")" "$out"
        fi
        # h) r2 F2: a foreign modules-load file is refused BEFORE anything changes: no install, no
        #    mixer, no sound, no save
        export BEEP_ASOUND_T="$BP/asnd"; rm -f "$BP/bin/amixer" "$BP/bin/alsactl" "$BP/bin/aplay" "$BSAVE" "$BSAVE.card"
        printf 'something-else\n' > "$BFILE"; : > "$BCALLS"
        out="$(beep_run --enable-beep --yes)"; rc=$?
        if [ "$rc" -ne 0 ] && [ ! -s "$BCALLS" ] && [ ! -e "$BSAVE" ] && [ "$(cat "$BFILE")" = something-else ]; then
            ok "B17h: --enable-beep --yes with a foreign modules-load file refuses before installing, touching the mixer or playing"
        else
            bad "B17h: foreign file refused only after changes" "rc=$rc" "$(cat "$BCALLS")" "$out"
        fi
        rm -f "$BFILE"
        # i) r2 F1: a save without its card id (an incomplete earlier save) is not reused: --enable-beep
        #    refuses before the mixer, --disable-beep refuses and keeps it
        cp "$BP/tpl/"* "$BP/bin/"; chmod +x "$BP/bin/"*
        echo partial > "$BSAVE"; : > "$BCALLS"
        out="$(beep_run --enable-beep --yes)"; rc=$?
        out2="$(beep_run --disable-beep)"; rc2=$?
        if [ "$rc" -ne 0 ] && [ "$rc2" -ne 0 ] && [ "$(beep_n amixer)" -eq 0 ] && [ "$(beep_n aplay)" -eq 0 ] \
           && [ "$(beep_n 'alsactl -f')" -eq 0 ] && [ "$(cat "$BSAVE")" = partial ]; then
            ok "B17i: a saved mixer without its card id is refused by --enable-beep (no mixer change) and --disable-beep (kept)"
        else
            bad "B17i: incomplete saved mixer" "enable rc=$rc disable rc=$rc2" "$(cat "$BCALLS")" "$out" "$out2"
        fi
        rm -f "$BSAVE" "$BSAVE.card" "$BFILE"
        # j) r2 F1: the first save fails (a partial file written) -> refused, no file left, no mixer change
        : > "$BCALLS"
        out="$(ALSA_FSTORE_RC=1 beep_run --enable-beep --yes)"; rc=$?
        if [ "$rc" -ne 0 ] && [ ! -e "$BSAVE" ] && [ ! -e "$BSAVE.card" ] && [ "$(beep_n amixer)" -eq 0 ] && [ "$(beep_n aplay)" -eq 0 ]; then
            ok "B17j: a failed first save of the mixer leaves no partial file and changes no mixer"
        else
            bad "B17j: failed first save" "rc=$rc save=$([ -e "$BSAVE" ] && echo y)" "$(cat "$BCALLS")" "$out"
        fi
        unset BEEP_ASOUND_T; rm -f "$BFILE" "$BSAVE" "$BSAVE.card" "$BP/bin/amixer" "$BP/bin/alsactl" "$BP/bin/aplay"
    fi
fi

# --- 7. cron-line matcher: normalizes every known shape to ONE current line -
# REV-20260729-004 F4: the old matcher checked `grep -qF -- "--self-update"`
# GLOBALLY with no $REPO_DIR anchor, so (a) an unrelated line for a different
# program/repo that merely contained that substring made the whole check pass
# without looking at this repo at all, and (b) once a current-shaped line
# existed anywhere, an old duplicate alongside it was left in place forever
# (the first matching branch always won). This mirrors deploy.sh's
# is_this_repo_updater_line() exactly -- keep both in sync if either changes.
is_this_repo_updater_line() {
    case "$1" in
        *"$CLONE/deploy.sh --self-update"*) return 0 ;;
        *"$STATE/update-control.sh --self-update"*) return 0 ;;
        *"cd $CLONE"*"git pull --ff-only origin main"*) return 0 ;;
    esac
    return 1
}
normalize_counts() {
    # Lines on stdin -> "match_count exact_count" against $line_new.
    local m=0 e=0 l
    while IFS= read -r l; do
        [ -n "$l" ] || continue
        if is_this_repo_updater_line "$l"; then
            m=$((m + 1))
            [ "$l" = "$line_new" ] && e=$((e + 1))
        fi
    done
    echo "$m $e"
}
normalize_lines() {
    # Lines on stdin -> every non-matching line, then exactly one $line_new --
    # the same shape deploy.sh's Phase 7 pipes into `crontab -`.
    local l
    while IFS= read -r l; do
        [ -n "$l" ] || continue
        is_this_repo_updater_line "$l" || printf '%s\n' "$l"
    done
    echo "$line_new"
}
check_counts() {
    local desc="$1" want_m="$2" want_e="$3"; shift 3
    local got got_m got_e
    got=$(printf '%s\n' "$@" | normalize_counts)
    got_m=${got% *}; got_e=${got#* }
    if [ "$got_m" = "$want_m" ] && [ "$got_e" = "$want_e" ]; then
        ok "$desc"
    else
        bad "$desc" "got match=$got_m exact=$got_e, wanted match=$want_m exact=$want_e"
    fi
}
check_normalizes_to_one() {
    local desc="$1"; shift
    local kept
    kept=$(printf '%s\n' "$@" | normalize_lines | grep -c 'deploy\.sh --self-update\|git pull --ff-only origin main')
    if [ "$kept" -eq 1 ]; then
        ok "$desc"
    else
        bad "$desc" "$kept updater-shaped line(s) survived normalization"
    fi
}

line_new="15 * * * * $CLONE/deploy.sh --self-update >>/root/scripts/git-pull.log 2>&1"
line_old1="15 * * * * cd $CLONE && git pull --ff-only origin main >>/root/scripts/git-pull.log 2>&1"
line_old2="15 * * * * cd $CLONE && git rev-parse HEAD > /var/lib/zfs-snapshot-all/last-known-good 2>/dev/null; git pull --ff-only origin main >>/root/scripts/git-pull.log 2>&1"
line_unrelated="15 * * * * /root/scripts/some-other-project/run.sh --self-update >>/root/scripts/other.log 2>&1"

check_counts "no existing line -- nothing matches"                                    0 0
check_counts "one current line -- already normalized"                                 1 1 "$line_new"
check_counts "one old (bare git pull) line -- matches, not exact"                      1 0 "$line_old1"
check_counts "one old (rev-parse-then-pull) line -- matches, not exact"                1 0 "$line_old2"
check_counts "current + old together -- BOTH match (old is not left behind)"          2 1 "$line_new" "$line_old1"
check_counts "two current lines -- both match, both exact (a duplicate is detected)"   2 2 "$line_new" "$line_new"
check_counts "an unrelated --self-update line for another repo does not match"         0 0 "$line_unrelated"
check_counts "unrelated line coexists with this repo's old line -- only ours matches"  1 0 "$line_unrelated" "$line_old1"

check_normalizes_to_one "old (bare git pull) shape is replaced, not duplicated"          "$line_old1"
check_normalizes_to_one "old (rev-parse-then-pull) shape is replaced, not duplicated"    "$line_old2"
check_normalizes_to_one "current + old together normalize to exactly one line"          "$line_new" "$line_old1"
check_normalizes_to_one "two current duplicates normalize to exactly one line"          "$line_new" "$line_new"

# --- 8. `set -u` canary for the whole top of the script ---------------------
# Every case above passes ALERT_SHARED_DIR in the environment, so the code path
# that computes the state directory from its DEFAULT was never executed -- and a
# reference to a variable defined further down the file therefore shipped, making
# every plain `deploy.sh` invocation die on "ALERT_SHARED_DIR: unbound
# variable". bash -n cannot see it and no suite ran deploy.sh without overrides.
#
# So: run with only REPO_DIR set and assert nothing is unbound. The run itself is
# expected to fail (the default state dir is not writable unprivileged); what is
# asserted is HOW it fails.
out="$(REPO_DIR="$CLONE" bash "$DEPLOY" --self-update 2>&1)"
if printf '%s' "$out" | grep -q 'unbound variable'; then
    bad "no unbound variable with defaults in play" "$(printf '%s' "$out" | grep 'unbound variable' | head -1)"
else
    ok "no unbound variable with defaults in play"
fi
# Same question for a plain run, which reaches further into the file than any
# other case here does before it needs root.
out="$(REPO_DIR="$CLONE" bash "$DEPLOY" --check-only 2>&1)"
if printf '%s' "$out" | grep -q 'unbound variable'; then
    bad "no unbound variable on a plain --check-only" "$(printf '%s' "$out" | grep 'unbound variable' | head -1)"
else
    ok "no unbound variable on a plain --check-only"
fi

# --- 9. F3: an untracked file blocks --self-update --------------------------
# The old code only ran `git status --porcelain` implicitly via --ff-only's
# own refusal, which does NOT cover an untracked file with no path collision
# against the incoming commit -- git happily fast-forwards past it.
pair=$(mk_scenario f3a); F3A_CLONE=${pair#*|}
S9="$WORK/state-f3a"; mkdir -p "$S9"
before_head="$(head_of "$F3A_CLONE")"
echo "untracked junk" > "$F3A_CLONE/untracked.txt"
out="$(REPO_DIR="$F3A_CLONE" ALERT_SHARED_DIR="$S9" UPDATE_STATE_DIR="$S9" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && [ "$(head_of "$F3A_CLONE")" = "$before_head" ] && [ ! -e "$S9/previous-revision" ]; then
    ok "F3: an untracked file blocks --self-update (real update available)"
else
    bad "F3: an untracked file blocks --self-update" \
        "rc=$rc head_before=$before_head head_after=$(head_of "$F3A_CLONE") prev=$([ -e "$S9/previous-revision" ] && echo present || echo absent)"
fi

# --- 10. F3: a local edit in a file the incoming commit never touches -------
# The exact gap the reviewer named: commit Y only changes main_file, so a
# local edit in other_file does not collide with the fast-forward's own diff
# and old `--ff-only` would apply it silently, leaving the edit in place.
pair=$(mk_scenario f3b); F3B_CLONE=${pair#*|}
S10="$WORK/state-f3b"; mkdir -p "$S10"
before_head="$(head_of "$F3B_CLONE")"
echo "unrelated local edit" >> "$F3B_CLONE/other_file"
out="$(REPO_DIR="$F3B_CLONE" ALERT_SHARED_DIR="$S10" UPDATE_STATE_DIR="$S10" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && [ "$(head_of "$F3B_CLONE")" = "$before_head" ] && [ ! -e "$S10/previous-revision" ]; then
    ok "F3: a local edit in a file the incoming commit never touches blocks --self-update"
else
    bad "F3: a local edit in a file the incoming commit never touches blocks --self-update" \
        "rc=$rc head_before=$before_head head_after=$(head_of "$F3B_CLONE") prev=$([ -e "$S10/previous-revision" ] && echo present || echo absent)"
fi

# --- 11. F1: a symlinked UPDATE_STATE_DIR is refused, not followed ----------
if [ "$CAN_SYMLINK" -eq 1 ]; then
    pair=$(mk_scenario f1dir); F1DIR_CLONE=${pair#*|}
    real_target="$WORK/f1dir-real-target"; mkdir -p "$real_target"
    state_link="$WORK/f1dir-state-link"
    ln -s "$real_target" "$state_link"
    out="$(REPO_DIR="$F1DIR_CLONE" ALERT_SHARED_DIR="$state_link" UPDATE_STATE_DIR="$state_link" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
    if [ "$rc" -ne 0 ] && [ ! -e "$real_target/previous-revision" ] && printf '%s' "$out" | grep -qi symlink; then
        ok "F1: a symlinked UPDATE_STATE_DIR is refused, not followed"
    else
        bad "F1: a symlinked UPDATE_STATE_DIR is refused, not followed" \
            "rc=$rc out_tail=$(printf '%s' "$out" | tail -1)"
    fi
else
    skip "F1: a symlinked UPDATE_STATE_DIR is refused" \
        "this environment's ln -s does not create real symlinks (Windows/MSYS) -- verify on a Linux host"
fi

# --- 12. F1: a symlinked previous-revision is refused, target untouched -----
if [ "$CAN_SYMLINK" -eq 1 ]; then
    pair=$(mk_scenario f1prev); F1PREV_CLONE=${pair#*|}
    S12="$WORK/state-f1prev"; mkdir -p "$S12"
    victim="$WORK/f1prev-victim"; echo "do not touch" > "$victim"
    ln -s "$victim" "$S12/previous-revision"
    before_head="$(head_of "$F1PREV_CLONE")"
    out="$(REPO_DIR="$F1PREV_CLONE" ALERT_SHARED_DIR="$S12" UPDATE_STATE_DIR="$S12" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
    if [ "$rc" -ne 0 ] && [ "$(head_of "$F1PREV_CLONE")" = "$before_head" ] && [ "$(cat "$victim")" = "do not touch" ]; then
        ok "F1: a symlinked previous-revision is refused, victim file untouched"
    else
        bad "F1: a symlinked previous-revision is refused, victim file untouched" \
            "rc=$rc victim=$(cat "$victim" 2>/dev/null) head_after=$(head_of "$F1PREV_CLONE")"
    fi
else
    skip "F1: a symlinked previous-revision is refused" \
        "this environment's ln -s does not create real symlinks (Windows/MSYS) -- verify on a Linux host"
fi

# --- 13. F1: a symlinked update-hold is refused, target untouched ----------
if [ "$CAN_SYMLINK" -eq 1 ]; then
    pair=$(mk_scenario f1hold); F1HOLD_CLONE=${pair#*|}
    S13="$WORK/state-f1hold"; mkdir -p "$S13"
    victim2="$WORK/f1hold-victim"; echo "do not touch either" > "$victim2"
    ln -s "$victim2" "$S13/update-hold"
    out="$(REPO_DIR="$F1HOLD_CLONE" ALERT_SHARED_DIR="$S13" UPDATE_STATE_DIR="$S13" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
    if [ "$rc" -ne 0 ] && [ "$(cat "$victim2")" = "do not touch either" ]; then
        ok "F1: a symlinked update-hold is refused, victim file untouched"
    else
        bad "F1: a symlinked update-hold is refused, victim file untouched" \
            "rc=$rc victim=$(cat "$victim2" 2>/dev/null)"
    fi
else
    skip "F1: a symlinked update-hold is refused" \
        "this environment's ln -s does not create real symlinks (Windows/MSYS) -- verify on a Linux host"
fi

# --- 14. F1: a group/world-writable UPDATE_STATE_DIR is refused ------------
if [ "$CAN_CHMOD" -eq 1 ]; then
    pair=$(mk_scenario f1perm); F1PERM_CLONE=${pair#*|}
    S14="$WORK/state-f1perm"; mkdir -p "$S14"; chmod 0777 "$S14"
    before_head="$(head_of "$F1PERM_CLONE")"
    out="$(REPO_DIR="$F1PERM_CLONE" ALERT_SHARED_DIR="$S14" UPDATE_STATE_DIR="$S14" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
    chmod 0700 "$S14" 2>/dev/null
    if [ "$rc" -ne 0 ] && [ "$(head_of "$F1PERM_CLONE")" = "$before_head" ] && printf '%s' "$out" | grep -qi writable; then
        ok "F1: a group/world-writable UPDATE_STATE_DIR is refused"
    else
        bad "F1: a group/world-writable UPDATE_STATE_DIR is refused" \
            "rc=$rc out_tail=$(printf '%s' "$out" | tail -1)"
    fi
else
    skip "F1: a group/world-writable UPDATE_STATE_DIR is refused" \
        "this environment's chmod does not enforce real POSIX mode bits (Windows/MSYS) -- verify on a Linux host"
fi

# --- 15. F2: a state-write failure refuses to activate B --------------------
# `chattr +i`, not chmod: deploy.sh always runs as root, and root ignores its
# own DAC permission bits, so a chmod-based "unwritable directory" is not
# actually unwritable to the process under test (confirmed live on pve0/pve1,
# 2026-07-30 -- this case false-FAILed there before the fix, because root
# wrote into the "read-only" directory anyway). The immutable attribute is
# enforced below the permission-bit layer and blocks root too, so it is the
# only portable way to make write_state_file's mktemp genuinely fail -- the
# acceptance criterion is that B is never activated without a durably
# recorded A.
if [ "$CAN_IMMUTABLE" -eq 1 ]; then
    pair=$(mk_scenario f2write); F2_CLONE=${pair#*|}
    S15="$WORK/state-f2write"; mkdir -p "$S15"; chattr +i "$S15" 2>/dev/null
    before_head="$(head_of "$F2_CLONE")"
    out="$(REPO_DIR="$F2_CLONE" ALERT_SHARED_DIR="$S15" UPDATE_STATE_DIR="$S15" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
    chattr -i "$S15" 2>/dev/null
    if [ "$rc" -ne 0 ] && [ "$(head_of "$F2_CLONE")" = "$before_head" ]; then
        ok "F2: a write failure on the state dir refuses to activate B (checkout unchanged)"
    else
        bad "F2: a write failure on the state dir refuses to activate B" \
            "rc=$rc head_before=$before_head head_after=$(head_of "$F2_CLONE")"
    fi
else
    skip "F2: a write failure on the state dir refuses to activate B" \
        "this environment cannot make a directory immutable (chattr +i not supported/available, e.g. Windows/MSYS or a non-ext filesystem) -- verify on a Linux host with ext2/3/4"
fi

# --- 16. REV-20260730-001 F1: a deployed wrapper enforces an existing hold --
# even though the fixture's deploy.sh is only a stub -- the exact independence
# the finding requires: the enforcement point must not depend on what is
# checked out in $REPO_DIR.
pair=$(mk_scenario f1wrap); F1WRAP_ORIGIN=${pair%%|*}; F1WRAP_CLONE=${pair#*|}
S16="$WORK/state-f1wrap"
deploy_wrapper "$F1WRAP_CLONE" "$S16"
printf 'held for test\n' > "$S16/update-hold"
before_head="$(head_of "$F1WRAP_CLONE")"
out="$(bash "$S16/update-control.sh" --self-update 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(head_of "$F1WRAP_CLONE")" = "$before_head" ] && printf '%s' "$out" | grep -qi 'HELD'; then
    ok "F1: the deployed wrapper honors an existing hold with no deploy.sh present in the checkout"
else
    bad "F1: the deployed wrapper honors an existing hold with no deploy.sh present in the checkout" \
        "rc=$rc head_before=$before_head head_after=$(head_of "$F1WRAP_CLONE") out_tail=$(printf '%s' "$out" | tail -1)"
fi

# --- 17. F1: resume via the wrapper advances the checkout, same independence -
out="$(bash "$S16/update-control.sh" --resume-updates 2>&1)"; rc=$?
Y_expected="$(git -C "$F1WRAP_ORIGIN" rev-parse main)"
if [ "$rc" -eq 0 ] && [ ! -e "$S16/update-hold" ] && [ "$(head_of "$F1WRAP_CLONE")" = "$Y_expected" ]; then
    ok "F1: --resume-updates via the deployed wrapper removes the hold and advances"
else
    bad "F1: --resume-updates via the deployed wrapper removes the hold and advances" \
        "rc=$rc hold=$([ -e "$S16/update-hold" ] && echo present || echo gone) head=$(head_of "$F1WRAP_CLONE") wanted=$Y_expected"
fi

# --- 18. F1: rollback via the wrapper works the same way -- same independence
out="$(bash "$S16/update-control.sh" --rollback 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ -e "$S16/update-hold" ] && [ "$(head_of "$F1WRAP_CLONE")" = "$before_head" ]; then
    ok "F1: --rollback via the deployed wrapper moves the checkout back and re-holds"
else
    bad "F1: --rollback via the deployed wrapper moves the checkout back and re-holds" \
        "rc=$rc hold=$([ -e "$S16/update-hold" ] && echo present || echo gone) head=$(head_of "$F1WRAP_CLONE") wanted=$before_head"
fi

# --- 19. F2: emergency_disable falls back to disabling the wrapper itself ---
# when the hold file cannot be written at all. `source`d (guarded by the
# BASH_SOURCE == $0 check in update-control.sh) so the function can be called
# directly rather than needing to engineer a real mid-update write failure.
#
# `bash -c 'commands'` (no arg0) leaves $0 as the literal string "bash",
# different from BASH_SOURCE[0] (the wrapper's real path) -- which is exactly
# what lets `source` skip the dispatch guard at the bottom of update-control.sh
# instead of hitting its `die "usage: ..."` branch. `emergency_disable` itself
# uses "$SELF" (= BASH_SOURCE[0], set once near the top of update-control.sh),
# NOT "$0", for exactly this reason: an earlier version used "$0" here, and a
# live run on pve0 (2026-07-30) caught the consequence for real -- with $0
# left as the literal "bash", the crontab-removal fallback ran
# `grep -vF "bash"` against the live crontab and silently dropped the
# unrelated `SHELL=/bin/bash` header line (restored by hand immediately
# after). BASH_SOURCE[0] is always bash's own resolved path to whatever file
# is currently being read, sourced or executed alike, so it does not have
# this ambiguity.
if [ "$CAN_IMMUTABLE" -eq 1 ]; then
    S19="$WORK/state-f2disable"; mkdir -p "$S19"
    deploy_wrapper "$F1WRAP_CLONE" "$S19"
    wrapper19="$S19/update-control.sh"
    chattr +i "$S19" 2>/dev/null
    out="$(REPO_DIR="$F1WRAP_CLONE" UPDATE_STATE_DIR="$S19" bash -c "source '$wrapper19'; emergency_disable 'test reason'" 2>&1)"; rc=$?
    perm_after=$(stat -c '%a' "$wrapper19" 2>/dev/null)
    chattr -i "$S19" 2>/dev/null
    chmod 0755 "$wrapper19" 2>/dev/null
    if [ "$rc" -eq 0 ] && [ "$perm_after" = "0" ]; then
        ok "F2: emergency_disable falls back to disabling the wrapper when the hold write itself fails"
    else
        bad "F2: emergency_disable falls back to disabling the wrapper when the hold write itself fails" \
            "rc=$rc wrapper_perm=$perm_after out_tail=$(printf '%s' "$out" | tail -1)"
    fi
else
    skip "F2: emergency_disable falls back to disabling the wrapper" \
        "this environment cannot make a directory immutable (chattr +i not supported/available) -- verify on a Linux host with ext2/3/4"
fi

# --- 20. F2 test debt (REV-20260730-002): an atomic-RENAME-only failure -----
# distinct from a mktemp/write failure (case 15's `chattr +i` on the whole
# directory blocks BOTH the temp-file create and the final rename, so it
# cannot tell which one actually failed). `chattr +i` on the pre-existing
# DESTINATION FILE, not the directory, isolates exactly the rename: the
# directory stays writable, so mktemp and the write into the tempfile both
# succeed, and only `mv -f tmp dst` fails -- confirmed live on pve0 first
# (2026-07-30): `mv` reports "Operation not permitted" against an immutable
# destination while a plain new file in the same directory writes fine.
#
# This directly tests `write_state_file()`, the shared primitive every
# do_self_update/do_rollback/do_resume_updates state transition goes through,
# rather than one specific caller -- the reviewer's own closure note accepted
# this class of coverage ("code inspection shows these paths converge on the
# tested primitives") as sufficient for the non-blocking P2 debt, while still
# naming the primitive itself as untested in isolation from a directory-wide
# failure. Proves two things atomically: the call reports failure, AND the
# pre-existing content is completely undisturbed (the tempfile never replaces
# it) -- a half-written destination would be worse than an honest failure.
if [ "$CAN_IMMUTABLE" -eq 1 ]; then
    S20="$WORK/state-f2rename"; mkdir -p "$S20"
    wrapper20="$S20/update-control.sh"
    sed -e "s#__REPO_DIR__#/nonexistent#g" -e "s#__UPDATE_STATE_DIR__#$S20#g" "$UPDATE_CONTROL" > "$wrapper20"
    dst20="$S20/update-hold"
    printf 'original content\n' > "$dst20"
    chattr +i "$dst20" 2>/dev/null
    out="$(REPO_DIR=/nonexistent UPDATE_STATE_DIR="$S20" bash -c "source '$wrapper20'; write_state_file '$dst20' 'new content'" 2>&1)"; rc=$?
    chattr -i "$dst20" 2>/dev/null
    content_after="$(cat "$dst20" 2>/dev/null)"
    leftover_tmp="$(find "$S20" -maxdepth 1 -name '.tmp.*' 2>/dev/null | wc -l)"
    if [ "$rc" -ne 0 ] && [ "$content_after" = "original content" ] && printf '%s' "$out" | grep -qi rename; then
        ok "F2 test debt: an atomic-rename-only failure (dir writable, destination immutable) is refused and leaves the destination untouched"
    else
        bad "F2 test debt: an atomic-rename-only failure is refused and leaves the destination untouched" \
            "rc=$rc content_after=$content_after leftover_tmp=$leftover_tmp out_tail=$(printf '%s' "$out" | tail -1)"
    fi
    rm -f "$S20"/.tmp.* 2>/dev/null
else
    skip "F2 test debt: an atomic-rename-only failure is refused" \
        "this environment cannot make a file immutable (chattr +i not supported/available) -- verify on a Linux host with ext2/3/4"
fi


# --- 21. PULLING THE CODE IS NOT DEPLOYING IT ------------------------------
#
# Measured on pve0 and pve1, 2026-09-02: both checkouts sat on the current main
# and both hosts were still mailing alert-digest.sh v9, thirteen versions back.
# Four of the scripts a host RUNS are generated from deploy.sh heredocs and
# installed into /root/scripts -- they are not files in the repo, so a
# fast-forward cannot touch them, and nothing re-ran deploy.sh. deploy.sh
# --check-only had been reporting it on each host for weeks, to nobody.
#
# A successful change of revision now applies itself. The fixture's stub
# deploy.sh records each invocation next to the checkout.
pair=$(mk_scenario apply); APPLY_ORIGIN=${pair%%|*}; APPLY_CLONE=${pair#*|}
S21="$WORK/state-apply"; mkdir -p "$S21"; chmod 700 "$S21"
rm -f "$APPLY_CLONE-applied"
out="$(REPO_DIR="$APPLY_CLONE" UPDATE_STATE_DIR="$S21" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ -s "$APPLY_CLONE-applied" ]; then
    ok "apply: a successful fast-forward re-runs deploy.sh so generated scripts follow the checkout"
else
    bad "apply: a successful fast-forward re-runs deploy.sh so generated scripts follow the checkout" \
        "rc=$rc marker=$([ -s "$APPLY_CLONE-applied" ] && echo present || echo absent)" \
        "out_tail=$(printf '%s' "$out" | tail -2)"
fi

# --- 22. AN APPLY THAT FAILS IS NOT AN UPDATED HOST ------------------------
#
# The discriminating case. The checkout advances either way; the return code
# has to report whether the HOST moved, because a host whose generated scripts
# did not install is exactly the state this whole change exists to end.
# Reporting 0 for it would be the fail-open shape this project keeps finding.
pair=$(mk_scenario applyfail); AF_ORIGIN=${pair%%|*}; AF_CLONE=${pair#*|}
S22="$WORK/state-applyfail"; mkdir -p "$S22"; chmod 700 "$S22"
af_wanted="$(git -C "$AF_ORIGIN" rev-parse main)"
out="$(REPO_DIR="$AF_CLONE" UPDATE_STATE_DIR="$S22" STUB_DEPLOY_RC=7 \
       bash "$DEPLOY" --self-update 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && [ "$(head_of "$AF_CLONE")" = "$af_wanted" ] \
   && printf '%s' "$out" | grep -q 'may still be running the previous generated scripts'; then
    ok "apply: deploy.sh failing makes --self-update fail, even though the checkout advanced"
else
    bad "apply: deploy.sh failing makes --self-update fail, even though the checkout advanced" \
        "rc=$rc head=$(head_of "$AF_CLONE") wanted=$af_wanted" \
        "out_tail=$(printf '%s' "$out" | tail -2)"
fi

# --- 23. THE OPT-OUT IS HONOURED, AND SAYS WHAT IT COSTS -------------------
#
# A host may legitimately want to track the repository without applying it.
# The negative control for case 21: without this file the same scenario runs
# deploy.sh, so "no marker" here means the file was read, not that the apply
# path is simply broken.
pair=$(mk_scenario applyoff); AO_ORIGIN=${pair%%|*}; AO_CLONE=${pair#*|}
S23="$WORK/state-applyoff"; mkdir -p "$S23"; chmod 700 "$S23"
: > "$S23/no-auto-apply"
rm -f "$AO_CLONE-applied"
out="$(REPO_DIR="$AO_CLONE" UPDATE_STATE_DIR="$S23" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$AO_CLONE-applied" ] \
   && printf '%s' "$out" | grep -q 'no-auto-apply'; then
    ok "apply: no-auto-apply skips the deploy and still reports success"
else
    bad "apply: no-auto-apply skips the deploy and still reports success" \
        "rc=$rc marker=$([ -e "$AO_CLONE-applied" ] && echo present || echo absent)" \
        "out_tail=$(printf '%s' "$out" | tail -2)"
fi

# --- 24. A ROLLBACK RE-GENERATES AT THE OLD REVISION -----------------------
#
# The mirrored half of the same defect, and the more dangerous one: a rollback
# that reset the checkout while leaving the NEWER generated scripts installed
# tells the operator the host is back on the old code when it is not.
pair=$(mk_scenario applyback); AB_ORIGIN=${pair%%|*}; AB_CLONE=${pair#*|}
S24="$WORK/state-applyback"; mkdir -p "$S24"; chmod 700 "$S24"
REPO_DIR="$AB_CLONE" UPDATE_STATE_DIR="$S24" bash "$DEPLOY" --self-update >/dev/null 2>&1
rm -f "$AB_CLONE-applied"
out="$(REPO_DIR="$AB_CLONE" UPDATE_STATE_DIR="$S24" bash "$DEPLOY" --rollback 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ -s "$AB_CLONE-applied" ]; then
    ok "apply: a rollback re-runs deploy.sh at the revision it rolled back TO"
else
    bad "apply: a rollback re-runs deploy.sh at the revision it rolled back TO" \
        "rc=$rc marker=$([ -s "$AB_CLONE-applied" ] && echo present || echo absent)" \
        "out_tail=$(printf '%s' "$out" | tail -2)"
fi

# --- 24b. A ROLLBACK WHOSE RE-DEPLOYMENT FAILS IS NOT A ROLLBACK -----------
#
# REV-20261028-181. Same scenario as 24, deploy.sh fails at the old revision:
# the checkout is old, the installed scripts are not. rc must be nonzero, the
# hold must stay and say INCOMPLETE, no "rolled back" success line, and the
# next hourly run must neither retry the apply nor move the checkout.
pair=$(mk_scenario applybackfail); ABF_ORIGIN=${pair%%|*}; ABF_CLONE=${pair#*|}
S24b="$WORK/state-applybackfail"; mkdir -p "$S24b"; chmod 700 "$S24b"
abf_old="$(head_of "$ABF_CLONE")"
REPO_DIR="$ABF_CLONE" UPDATE_STATE_DIR="$S24b" bash "$DEPLOY" --self-update >/dev/null 2>&1
abf_new="$(head_of "$ABF_CLONE")"
rm -f "$ABF_CLONE-applied"
out="$(REPO_DIR="$ABF_CLONE" UPDATE_STATE_DIR="$S24b" STUB_DEPLOY_RC=7 bash "$DEPLOY" --rollback 2>&1)"; rc=$?
abf_marks=$(wc -l < "$ABF_CLONE-applied" 2>/dev/null || echo 0)
out2="$(REPO_DIR="$ABF_CLONE" UPDATE_STATE_DIR="$S24b" bash "$DEPLOY" --self-update 2>&1)"; rc2=$?
if [ "$rc" -ne 0 ] && [ "$abf_new" != "$abf_old" ] && [ "$(head_of "$ABF_CLONE")" = "$abf_old" ] \
   && grep -q "^applied $(git -C "$ABF_CLONE" rev-parse --short "$abf_old") " "$ABF_CLONE-applied" \
   && grep -q 'INCOMPLETE' "$S24b/update-hold" \
   && printf '%s' "$out" | grep -q 'rollback INCOMPLETE' && printf '%s' "$out" | grep -q 'stay HELD' \
   && ! printf '%s' "$out" | grep -q 'rolled back ' \
   && [ "$abf_marks" -eq 1 ] && [ "$(wc -l < "$ABF_CLONE-applied")" -eq 1 ] && [ "$(head_of "$ABF_CLONE")" = "$abf_old" ]; then
    ok "apply: a rollback whose re-deployment fails returns nonzero, keeps the hold (INCOMPLETE), claims no success; the next run neither retries nor pulls"
else
    bad "apply: a failed rollback re-deployment" \
        "rc=$rc old=$abf_old new=$abf_new head=$(head_of "$ABF_CLONE") marks=$abf_marks/$(wc -l < "$ABF_CLONE-applied" 2>/dev/null)" \
        "hold=$(cat "$S24b/update-hold" 2>/dev/null)" "out_tail=$(printf '%s' "$out" | tail -3)" "next rc=$rc2: $(printf '%s' "$out2" | tail -1)"
fi

# --- 25. A CRONTAB CHANGED BY THE APPLY LEAVES ITS PRE-IMAGE --------------
#
# This is deploy.sh running unattended as root, and this tool has wiped a
# crontab before (2026-08, recorded in the deploy facade notes). The recovery
# material has to exist BEFORE anyone reads the warning, so the pre-image is
# written first and the warning names the restore command.
pair=$(mk_scenario applycron); AC_ORIGIN=${pair%%|*}; AC_CLONE=${pair#*|}
S25="$WORK/state-applycron"; mkdir -p "$S25"; chmod 700 "$S25"
acbin="$WORK/bin-applycron"; mkdir -p "$acbin"
# A crontab(1) whose output CHANGES between the two reads -- the situation the
# pre-image exists for, without touching this machine's real crontab.
cat > "$acbin/crontab" <<'CRONSTUB'
#!/bin/sh
n=$(cat /tmp/.zfsapplycron 2>/dev/null || echo 0)
echo $((n + 1)) > /tmp/.zfsapplycron
[ "$n" = "0" ] && { echo "0 5 * * * before-line"; exit 0; }
echo "0 5 * * * after-line"
CRONSTUB
chmod +x "$acbin/crontab"; rm -f /tmp/.zfsapplycron
out="$(PATH="$acbin:$PATH" REPO_DIR="$AC_CLONE" UPDATE_STATE_DIR="$S25" \
       bash "$DEPLOY" --self-update 2>&1)"; rc=$?
_pre=$(ls "$S25"/crontab.pre-* 2>/dev/null | head -1)
if [ -n "$_pre" ] && grep -q 'before-line' "$_pre" \
   && printf '%s' "$out" | grep -q 'crontab CHANGED'; then
    ok "apply: a crontab changed by the deploy leaves a restorable pre-image"
else
    bad "apply: a crontab changed by the deploy leaves a restorable pre-image" \
        "pre=${_pre:-<brak>} out_tail=$(printf '%s' "$out" | tail -2)"
fi
rm -f /tmp/.zfsapplycron

# --- 26. A RECORDED GRANT LIST IS PASSED BACK ON THE NEXT APPLY ------------
#
# Measured live on pve9/pve9b/pve10 (owner's fleet, 2026-09-03): every hourly
# --self-update calls deploy.sh bare, so Phase 8g always fell through to the
# hardcoded Proxmox default ("rpool/data rpool/ROOT/pve-1") -- which does not
# exist on a host whose only pool is "hdd", FATAL every single run since the
# delegated-account migration (2026-08-01). Whatever an operator once typed by
# hand ("--grant-datasets=hdd") was never remembered for the next apply.
#
# $GRANT_DATASETS_FILE is deploy.sh's own record of the last list it actually
# granted something with; apply_repo_to_host now reads it back and passes it
# on, so the SAME list survives every future bare self-update.
pair=$(mk_scenario applygrant); AG_ORIGIN=${pair%%|*}; AG_CLONE=${pair#*|}
S26="$WORK/state-applygrant"; mkdir -p "$S26"; chmod 700 "$S26"
printf 'hdd\n' > "$S26/grant-datasets"
rm -f "$AG_CLONE-applied"
out="$(REPO_DIR="$AG_CLONE" UPDATE_STATE_DIR="$S26" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ -s "$AG_CLONE-applied" ] && grep -qF 'args:--grant-datasets=hdd' "$AG_CLONE-applied"; then
    ok "apply: a recorded grant-datasets file is passed back to deploy.sh as --grant-datasets="
else
    bad "apply: a recorded grant-datasets file is passed back to deploy.sh as --grant-datasets=" \
        "rc=$rc applied=$(cat "$AG_CLONE-applied" 2>/dev/null)" \
        "out_tail=$(printf '%s' "$out" | tail -2)"
fi

# --- 27. ...AND WITHOUT ONE, NOTHING IS INVENTED ---------------------------
#
# Negative control for 26: no grant-datasets file at all -- the ordinary case
# on every host until it first records one -- must call deploy.sh with no
# --grant-datasets, exactly as before this change. A stub that always passed
# something (even blank) would not discriminate the mechanism above.
pair=$(mk_scenario applygrantoff); AH_ORIGIN=${pair%%|*}; AH_CLONE=${pair#*|}
S27="$WORK/state-applygrantoff"; mkdir -p "$S27"; chmod 700 "$S27"
rm -f "$AH_CLONE-applied"
out="$(REPO_DIR="$AH_CLONE" UPDATE_STATE_DIR="$S27" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ -s "$AH_CLONE-applied" ] && ! grep -q -- '--grant-datasets' "$AH_CLONE-applied"; then
    ok "apply: with no recorded grant-datasets file, deploy.sh is called exactly as before (no invented flag)"
else
    bad "apply: with no recorded grant-datasets file, deploy.sh is called exactly as before (no invented flag)" \
        "rc=$rc applied=$(cat "$AH_CLONE-applied" 2>/dev/null)" \
        "out_tail=$(printf '%s' "$out" | tail -2)"
fi


echo "--------------------------------------------"
# --- 28. THE BOOTSTRAP-FALLBACK TWINS ARE IN LOCKSTEP, MEASURED --------------
#
# deploy.sh carries a copy of nine update-control.sh functions: the fallback
# that runs before the controller has been deployed, or after it was removed
# (REV-20260730-001 F2). deps.conf said "kept in lockstep by hand -- there is
# no source edge" and nothing measured that. Measured 2026-09-03: six were
# identical, two differed only by line continuations and by which program the
# resume hint names, and emergency_disable differs in BEHAVIOUR on purpose
# (the controller can chmod 000 itself; deploy.sh must not, it is the whole
# fleet's deployment tool). So:
#
#   * the twinned set is DERIVED from the two files, as test/twins does;
#   * every twin but emergency_disable must be IDENTICAL after normalisation
#     (comments and blank lines out, continuations joined, whitespace
#     squeezed) and ONE documented substitution: the fallback says
#     `bash $REPO_DIR/deploy.sh` where the controller says `$SELF`, because
#     the fallback has no self to name;
#   * emergency_disable is pinned per side, twins-style: a change on one side
#     is red until reviewed and blessed (--bless-twins), and its two
#     structural facts are asserted outright: the fallback has no chmod step,
#     the controller's chmod step comes BEFORE its crontab step.
norm_twin() {   # <file> <fn> -> normalised body on stdout
    product_fn "$1" "$2" \
        | sed -e ':a' -e '/\\$/{N; s/\\\n[[:space:]]*/ /; ba}' \
        | grep -vE '^[[:space:]]*(#|$)' \
        | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//'
}
twin_names_of() { grep -oE '^[A-Za-z_][A-Za-z0-9_]*\(\) \{' "$1" | sed 's/() {$//' | sort -u; }
# log/warn/die are each program's own voice, not update logic: the controller
# prefixes with its own name, deploy.sh with its. Out of the contract by name.
CTWINS="$(comm -12 <(twin_names_of "$DEPLOY") <(twin_names_of "$UPDATE_CONTROL") | grep -vxE 'log|warn|die')"
_nct=$(printf '%s\n' "$CTWINS" | grep -c .)
if [ "$_nct" -ge 9 ]; then ok "28a the fallback twins are derived from both files ($_nct names, the nine of REV-001 included)"
else bad "28a the fallback twins are derived from both files" "only $_nct names -- the derivation, not the files, changed"; fi

for fn in $CTWINS; do
    [ "$fn" = emergency_disable ] && continue
    d_body=$(norm_twin "$DEPLOY" "$fn" | sed 's#bash \$REPO_DIR/deploy\.sh#$SELF#g')
    c_body=$(norm_twin "$UPDATE_CONTROL" "$fn")
    if [ "$d_body" = "$c_body" ]; then
        ok "28b $fn: the fallback copy in deploy.sh is the controller's, modulo the program the hint names"
    else
        bad "28b $fn: the fallback copy in deploy.sh is the controller's, modulo the program the hint names" \
            "$(diff <(printf '%s\n' "$d_body") <(printf '%s\n' "$c_body") | head -8)"
    fi
done

ed_d=$(norm_twin "$DEPLOY" emergency_disable); ed_c=$(norm_twin "$UPDATE_CONTROL" emergency_disable)
if ! printf '%s\n' "$ed_d" | grep -q 'chmod 000'; then ok "28c the fallback's emergency_disable never chmods deploy.sh (the fleet's deployment tool)"
else bad "28c the fallback's emergency_disable never chmods deploy.sh (the fleet's deployment tool)" "$ed_d"; fi
_chmod_at=$(printf '%s\n' "$ed_c" | grep -n 'chmod 000 "\$SELF"' | head -1 | cut -d: -f1)
_cron_at=$(printf '%s\n' "$ed_c" | grep -n 'crontab -l' | head -1 | cut -d: -f1)
if [ -n "$_chmod_at" ] && [ -n "$_cron_at" ] && [ "$_chmod_at" -lt "$_cron_at" ]; then
    ok "28d the controller's emergency_disable disables ITSELF before it touches the crontab"
else
    bad "28d the controller's emergency_disable disables ITSELF before it touches the crontab" "chmod at line ${_chmod_at:-none}, crontab at ${_cron_at:-none}"
fi
h_d=$(printf '%s\n' "$ed_d" | sha256sum | cut -c1-64); h_c=$(printf '%s\n' "$ed_c" | sha256sum | cut -c1-64)
if [ "$BLESS_TWINS" -eq 1 ]; then
    { echo "# emergency_disable, pinned per side after review: <deploy.sh sha256> <update-control.sh sha256>"
      echo "# The two bodies differ ON PURPOSE (see test/selfupdate/run.sh section 28). Regenerate: ./test/selfupdate/run.sh --bless-twins"
      echo "emergency_disable $h_d $h_c"; } > "$TWINS_BASELINE" && echo "blessed $TWINS_BASELINE"
fi
read -r _ want_d want_c < <(grep '^emergency_disable ' "$TWINS_BASELINE" 2>/dev/null || echo "x - -")
if [ "$h_d" = "$want_d" ] && [ "$h_c" = "$want_c" ]; then
    ok "28e emergency_disable unchanged on both sides since the last review"
elif [ "$h_d" != "$want_d" ] && [ "$h_c" != "$want_c" ]; then
    bad "28e emergency_disable changed on BOTH sides" "confirm the two edits are the same decision, then: ./test/selfupdate/run.sh --bless-twins"
elif [ "$h_d" != "$want_d" ]; then
    bad "28e emergency_disable changed in deploy.sh ONLY" "does the controller need the same change? if not, say why, then --bless-twins"
else
    bad "28e emergency_disable changed in update-control.sh ONLY" "does the fallback in deploy.sh need the same change? if not, say why, then --bless-twins"
fi

# --- 29. A DIRECT deploy.sh RUN TAKES THE RECORDED GRANT LIST TOO --------------
#
# PR #292 taught the controller to pass grant-datasets back as
# --grant-datasets= on the hourly apply. A bare `bash deploy.sh` typed at the
# console still used the hardcoded Proxmox default and died in Phase 8g on a
# host whose pool is `hdd` (LAB-DRAFT-CONFIG-WYNIK-2026-09-03, pve9, with a
# correct grant-datasets on disk). The choice is made ABOVE the root gate and
# logged, which is what makes it measurable here as a non-root run that then
# stops at "run as root": the log line is the evidence, its absence the control.
#
# NON-ROOT BY A STAND-IN, on a root host too. Run as root (pve9) these were four REAL installs:
# 22 lines in root's crontab pointing under /tmp, and the accounts' checkouts moved to the dev
# commit under test (found 2026-11-30). `id -u` says 1000 here, so the product's own root gate
# stops the run; when the stand-in does not take, nothing is run at all.
G="$WORK/grant-direct"; mkdir -p "$G/state" "$G/bin"; chmod 700 "$G/state"
printf '#!/bin/sh\n[ "$#" -eq 1 ] && [ "$1" = -u ] && { echo 1000; exit 0; }\nexec /usr/bin/id "$@"\n' > "$G/bin/id"
chmod +x "$G/bin/id"
bare_deploy() {
    [ "$(PATH="$G/bin:$PATH" bash -c 'id -u')" = 1000 ] || { echo "the id stand-in does not take"; return 99; }
    PATH="$G/bin:$PATH" UPDATE_STATE_DIR="$G/state" bash "$DEPLOY" "$@" 2>&1
}
if grep -qE '^[[:space:]]*(export[[:space:]]+)?PATH=' "$DEPLOY"; then
    bad "29 deploy.sh sets no PATH of its own (the stand-in would be bypassed)"
    bare_deploy() { echo "not run"; return 99; }
else
    ok "29 deploy.sh sets no PATH of its own (the stand-in would be bypassed)"
fi
printf 'hdd/lab hdd/other\n' > "$G/state/grant-datasets"
out="$(bare_deploy)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qF "run as root"; then
    ok "29 the bare run stops at the root gate, whoever runs this suite"
else
    bad "29 the bare run stops at the root gate, whoever runs this suite" "rc=$rc" "$(printf '%s' "$out" | tail -3)"
fi
if printf '%s' "$out" | grep -qF "grant-datasets: using the list recorded at $G/state/grant-datasets (hdd/lab hdd/other)"; then
    ok "29a a bare run with a recorded list says it is using it, before the root gate"
else
    bad "29a a bare run with a recorded list says it is using it, before the root gate" "rc=$rc" "$(printf '%s' "$out" | tail -3)"
fi
out="$(bare_deploy --grant-datasets=tank/x)"
if ! printf '%s' "$out" | grep -qF "grant-datasets: using the list recorded"; then
    ok "29b an explicit --grant-datasets wins over the recorded list"
else
    bad "29b an explicit --grant-datasets wins over the recorded list" "$(printf '%s' "$out" | grep -F 'grant-datasets:')"
fi
rm -f "$G/state/grant-datasets"
out="$(bare_deploy)"
if ! printf '%s' "$out" | grep -qF "grant-datasets: using the list recorded"; then
    ok "29c no recorded file: the built-in default stands, silently, as before"
else
    bad "29c no recorded file: the built-in default stands, silently, as before" "$(printf '%s' "$out" | grep -F 'grant-datasets:')"
fi
: > "$G/state/grant-datasets"
out="$(bare_deploy)"
if ! printf '%s' "$out" | grep -qF "grant-datasets: using the list recorded"; then
    ok "29d an EMPTY recorded file is not a list: the default stands"
else
    bad "29d an EMPTY recorded file is not a list: the default stands" "$(printf '%s' "$out" | grep -F 'grant-datasets:')"
fi

# --- A HELD HOST DOES NOT PULL, SO --rollback ACTUALLY ROLLS BACK -----------
#
# update-control.sh honours the hold at its own front door. deploy.sh's phase 2
# did not: it pulled main into the checkout on every direct run and only
# NOTICED the hold ~800 lines later, where it merely warns.
#
# do_rollback is built out of exactly those pieces -- reset the checkout, write
# the hold, then run deploy.sh to regenerate the host's scripts at that
# revision -- so phase 2 pulled main straight back over the reset, inside the
# same command. Measured on pve10 2026-09-04:
#
#   >>> rolled back 8ee40ef7 -> bd23bcc8
#   >>> Phase 2 ... already a git repo, pulling...
#   Updating bd23bcc8..8e8cbe68
#
# The host finished NEWER than it started while the hold file claimed it was
# parked at bd23bcc8: the rollback and its own safety net both reported success
# about a state that did not exist.
#
# The gate is lifted verbatim from deploy.sh and run with a `git` that records
# what it was asked to do, so this asserts the DECISION, not the wording.
mkdir -p "$WORK/hg"
hold_gate() {   # <hold present: 0|1> -> stdout of the gate; git calls in $WORK/hg/calls
    : > "$WORK/hg/calls"
    if [ "$1" = 1 ]; then printf 'lab, 2026-09-04\n' > "$WORK/hg/hold"; else rm -f "$WORK/hg/hold"; fi
    local t; t=$(mktemp)
    { echo 'set -u'
      echo 'log()  { echo "LOG: $*"; }'
      echo 'warn() { echo "WARN: $*"; }'
      echo 'die()  { echo "DIE: $*"; exit 1; }'
      echo 'read_state_file() { cat "$1" 2>/dev/null; }'
      printf 'REPO_DIR=%q\nREPO_URL=%q\nUPDATE_HOLD_FILE=%q\nCALLS=%q\n' \
             "$WORK/hg/repo" "https://example.invalid/r.git" "$WORK/hg/hold" "$WORK/hg/calls"
      # Records every invocation; answers the two reads the block makes.
      cat <<'STUB'
git() {
    printf '%s\n' "$*" >> "$CALLS"
    case "$*" in
        *"remote get-url"*) echo "https://example.invalid/r.git" ;;
        *"rev-parse"*)      echo "deadbee" ;;
    esac
    return 0
}
pull_or_adopt() { printf 'pull_or_adopt %s\n' "$*" >> "$CALLS"; return 0; }
STUB
      echo 'gate() {'
      awk '/# A HOLD STOPS THIS PULL/{f=1} f{print} f&&/^    fi$/{exit}' "$DEPLOY"
      echo '}'
      echo 'gate'; } > "$t"
    bash "$t" 2>&1; rm -f "$t"
}

out="$(hold_gate 1)"
if ! grep -q -- 'pull --ff-only' "$WORK/hg/calls" && ! grep -q '^pull_or_adopt ' "$WORK/hg/calls" \
   && printf '%s' "$out" | grep -q 'NOT pulling'; then
    ok "hold: phase 2 does NOT pull while updates are held"
else
    bad "hold: phase 2 does NOT pull while updates are held" \
        "out=$out calls=$(cat "$WORK/hg/calls")"
fi

# THE POSITIVE CONTROL, and the reason the assertion above means anything: a
# gate that never pulls would pass it just as well.
out="$(hold_gate 0)"
if grep -q '^pull_or_adopt ' "$WORK/hg/calls"; then
    ok "no hold: phase 2 pulls exactly as before"
else
    bad "no hold: phase 2 pulls exactly as before" \
        "out=$out calls=$(cat "$WORK/hg/calls")"
fi

# PLACEMENT IS THE WHOLE FINDING, in both checkouts -- root's and the delegated
# account's. The account copy is what its cron runs; pulling it under a hold
# would leave one host running two revisions.
_g1=$(grep -n 'A HOLD STOPS THIS PULL' "$DEPLOY" | head -1 | cut -d: -f1)
_p1=$(grep -n 'is already a git repo, pulling' "$DEPLOY" | sed -n 1p | cut -d: -f1)
_g2=$(grep -n 'NOT pulling \$ACCOUNT_REPO_DIR either' "$DEPLOY" | head -1 | cut -d: -f1)
_p2=$(grep -n 'is already a git repo, pulling' "$DEPLOY" | sed -n 2p | cut -d: -f1)
if [ -n "$_g1" ] && [ -n "$_p1" ] && [ "$_g1" -lt "$_p1" ]; then
    ok "hold: the gate precedes root's pull in the file"
else
    bad "hold: the gate precedes root's pull in the file" "gate=$_g1 pull=$_p1"
fi
if [ -n "$_g2" ] && [ -n "$_p2" ] && [ "$_g2" -lt "$_p2" ]; then
    ok "hold: the account checkout is gated too"
else
    bad "hold: the account checkout is gated too" "gate=$_g2 pull=$_p2"
fi

# --- A FAILED PULL NAMES WHAT IT SAW, NOT A GUESSED CAUSE -------------------
#
# Both pull sites died with "local repo has diverged, resolve manually" on ANY
# non-zero exit from `git pull --ff-only`, without ever checking. Measured on
# pve10 2026-09-04: a transient blip to GitHub produced that line on a checkout
# sitting exactly at origin/main, clean, with nothing of its own -- and the same
# pull succeeded a minute later. A confident wrong message costs more than a
# vague one: it sends the operator to fix something that is not broken.
#
# Real repositories, three states, one assertion each -- the interesting one is
# `clean`, where the old text was actively false.
pf() {   # <repo dir> [account] -> the failure explanation
    bash -c "
        warn(){ echo \"WARN: \$*\"; }; die(){ echo \"DIE: \$*\"; exit 1; }
        $(awk '/^explain_pull_failure\(\)/{f=1} f{print} f&&/^}$/{exit}' "$DEPLOY")
        explain_pull_failure '$1' '${2:-}'" 2>&1
}
PFW="$WORK/pullfail"; mkdir -p "$PFW"
for _st in clean dirty ahead; do
    _r="$PFW/$_st"; git init -q "$_r"
    ( cd "$_r" && git config user.email t@t && git config user.name t \
      && echo a > f && git add f && git commit -qm base && git branch -f origin/main HEAD ) >/dev/null 2>&1
done
echo zmiana > "$PFW/dirty/f"
( cd "$PFW/ahead" && echo b > g && git add g && git commit -qm mine ) >/dev/null 2>&1

out="$(pf "$PFW/clean")"
if printf '%s' "$out" | grep -q 'NOT a divergence' \
   && printf '%s' "$out" | grep -q 'network, DNS or GitHub' \
   && ! printf '%s' "$out" | grep -q 'really is diverged'; then
    ok "pull failure: a clean checkout is NOT called diverged -- it points at the fetch"
else
    bad "pull failure: a clean checkout is NOT called diverged -- it points at the fetch" "$out"
fi

out="$(pf "$PFW/dirty")"
if printf '%s' "$out" | grep -q 'LOCAL MODIFICATIONS' && printf '%s' "$out" | grep -q ' M f'; then
    ok "pull failure: local modifications are named, and shown"
else
    bad "pull failure: local modifications are named, and shown" "$out"
fi

out="$(pf "$PFW/ahead")"
if printf '%s' "$out" | grep -q 'really is diverged' && printf '%s' "$out" | grep -q 'mine'; then
    ok "pull failure: a REAL divergence is still called one, with the commits"
else
    bad "pull failure: a REAL divergence is still called one, with the commits" "$out"
fi

# Both sites must ROUTE through the explanation, and no site may still die with
# the guessed cause. Matched on the `die` that would execute it, not on the
# words -- the function's own comment quotes the old text on purpose, and an
# assertion that cannot tell a comment from code would fail on that quote.
_old=$(grep -c '|| die "git pull --ff-only failed' "$DEPLOY")
_new=$(grep -c '|| explain_pull_failure "' "$DEPLOY")
if [ "$_old" -eq 0 ] && [ "$_new" -eq 2 ]; then
    ok "pull failure: both pull sites route through the explanation, none still guesses"
else
    bad "pull failure: both pull sites route through the explanation, none still guesses" \
        "stare wywolania=$_old nowe=$_new"
fi

# --- REPUBLISHED RELEASE HISTORY (owner 2026-11-15, the repository split) ----------
# The release repository is recreated with one new root commit whose TREE is the release
# the host runs. merge --ff-only can never succeed there, so self-update adopts the new
# main -- but ONLY with no common commit and an identical tree. Control: a new root commit
# with a DIFFERENT tree is refused and the checkout stays. Both controllers.
repub_case() {   # <tag> <controller> <same|diff>
    local pair o c st before root tree rc out
    pair=$(mk_scenario "$1"); o=${pair%%|*}; c=${pair#*|}
    st="$WORK/state-$1"; mkdir -p "$st"
    before="$(head_of "$c")"
    if [ "$3" = same ]; then tree=$(git -C "$c" rev-parse "HEAD^{tree}")
    else tree=$(git -C "$o" rev-parse "main^{tree}"); fi
    root=$(git -C "$o" -c user.name=t -c user.email=t@t commit-tree "$tree" -m republished)
    git -C "$o" update-ref refs/heads/main "$root"
    if [ "$2" = "$UPDATE_CONTROL" ]; then   # the deployed wrapper, as Phase 7 renders it
        deploy_wrapper "$c" "$st"
        out="$(ALERT_SHARED_DIR="$st" bash "$st/update-control.sh" --self-update 2>&1)"; rc=$?
    else
        out="$(REPO_DIR="$c" ALERT_SHARED_DIR="$st" UPDATE_STATE_DIR="$st" bash "$2" --self-update 2>&1)"; rc=$?
    fi
    if [ "$3" = same ]; then
        if [ "$rc" -eq 0 ] && [ "$(head_of "$c")" = "$root" ] && [ "$(cat "$st/previous-revision" 2>/dev/null)" = "$before" ] \
           && printf '%s' "$out" | grep -q 'adopted the republished release history' && [ -z "$(git -C "$c" status --porcelain)" ]; then
            ok "republished history ($(basename "$2")): no common commit, identical tree -- adopted, rollback point = the old head"
        else
            bad "republished history ($(basename "$2")): identical tree adopted" "rc=$rc head=$(head_of "$c") root=$root prev=$(cat "$st/previous-revision" 2>/dev/null)" "$out"
        fi
    else
        if [ "$rc" -ne 0 ] && [ "$(head_of "$c")" = "$before" ] && ! printf '%s' "$out" | grep -q 'adopted'; then
            ok "republished history ($(basename "$2")): no common commit, DIFFERENT tree -- refused, checkout stays"
        else
            bad "republished history ($(basename "$2")): a different tree must be refused" "rc=$rc head=$(head_of "$c") before=$before" "$out"
        fi
    fi
}
repub_case repub-uc-same "$UPDATE_CONTROL" same
repub_case repub-uc-diff "$UPDATE_CONTROL" diff
repub_case repub-dp-same "$DEPLOY" same
repub_case repub-dp-diff "$DEPLOY" diff

# The deploy-time half: deploy.sh's own pulls (Phase 2 root, Phase 8d the delegated account)
# go through pull_or_adopt, so root's hourly apply re-points the account's checkout too
# (text-checker 2026-11-16: the account's pull was a bare --ff-only). The function is cut
# out of deploy.sh and run against the same scenarios: a normal update fast-forwards; an
# identical tree with no common commit is adopted; a different tree, or the identical tree
# on a dirty checkout, is refused and the checkout stays.
eval "$(awk 'index($0, "pull_or_adopt() {")==1 {f=1} f{print} f&&/^\}$/{exit}' "$DEPLOY")"
poa_case() {   # <tag> <ff|same|diff|dirty> <expected rc: 0|1>
    local pair o c before tree root rc out want
    pair=$(mk_scenario "$1"); o=${pair%%|*}; c=${pair#*|}
    before="$(head_of "$c")"
    if [ "$2" != ff ]; then
        if [ "$2" = diff ]; then tree=$(git -C "$o" rev-parse "main^{tree}"); else tree=$(git -C "$c" rev-parse "HEAD^{tree}"); fi
        root=$(git -C "$o" -c user.name=t -c user.email=t@t commit-tree "$tree" -m republished)
        git -C "$o" update-ref refs/heads/main "$root"
    fi
    [ "$2" = dirty ] && echo "local edit" >> "$c/other_file"
    out="$(pull_or_adopt "$c" 2>&1)"; rc=$?
    case "$2" in
        ff)    want="$(git -C "$o" rev-parse main)" ;;
        same)  want="$root" ;;
        *)     want="$before" ;;
    esac
    if [ "$(( rc != 0 ))" -eq "$3" ] && [ "$(head_of "$c")" = "$want" ]; then
        ok "pull_or_adopt ($2): rc $rc, head as expected"
    else
        bad "pull_or_adopt ($2)" "rc=$rc head=$(head_of "$c") want=$want" "$out"
    fi
}
poa_case poa-ff ff 0
poa_case poa-same same 0
poa_case poa-diff diff 1
poa_case poa-dirty dirty 1
_poa=$(grep -c 'pull_or_adopt "\$REPO_DIR" \\$\|pull_or_adopt "\$ACCOUNT_REPO_DIR" "\$USERNAME" \\$' "$DEPLOY")
[ "$_poa" -eq 2 ] && ok "deploy.sh: Phase 2 and Phase 8d both pull through pull_or_adopt" \
    || bad "deploy.sh: Phase 2 and Phase 8d both pull through pull_or_adopt" "call sites=$_poa"

# #165 (field 2026-12): PVE on Debian keeps / on ext4, so the stock rpool/ROOT/pve-1 is not
# there. Phase 8g says so in a plain line (no "!!!", no PROBLEMS count); with / on ZFS, and for
# any other missing dataset, it still warns. The loop is cut out of deploy.sh with zfs/findmnt
# stubbed; `zfs allow` lines go to a stub that succeeds.
p165() {   # <fstype of /> -> the loop's output + PROBLEMS=<n>
    ( PROBLEMS=0; GRANTED_COUNT=0; USERNAME=u; ZFS_PERMS=p; FS165="$1"
      log() { echo "LOG $*"; }
      warn() { echo "!!! $*"; case "$*" in "    "*) ;; *) PROBLEMS=$((PROBLEMS + 1)) ;; esac; }
      die() { echo "DIE $*"; }
      zfs() { case "$*" in "list -H -o name -- rpool/data") return 0 ;; list*) return 1 ;; *) return 0 ;; esac; }
      findmnt() { echo "$FS165"; }
      DATASETS=(rpool/data rpool/ROOT/pve-1 tank/missing)
      body=$(sed -n '/^    for ds in "\${DATASETS\[@\]}"; do/,/^    done/p' "$DEPLOY" | sed '/zfs allow "\$ds" | grep/d')
      [ -n "$body" ] || { echo "NO-LOOP"; exit 0; }
      eval "$body"
      echo "PROBLEMS=$PROBLEMS" ) 2>&1
}
o165e=$(p165 ext4); o165z=$(p165 zfs)
if printf '%s' "$o165e" | grep -q '^LOG root filesystem is not on ZFS (ext4) -- no rpool/ROOT/pve-1 to delegate, skipped' \
   && ! printf '%s' "$o165e" | grep -q '^!!! dataset rpool/ROOT/pve-1' \
   && printf '%s' "$o165e" | grep -q '^!!! dataset tank/missing does not exist' && printf '%s' "$o165e" | grep -q '^PROBLEMS=1$' \
   && printf '%s' "$o165z" | grep -q '^!!! dataset rpool/ROOT/pve-1 does not exist' && printf '%s' "$o165z" | grep -q '^PROBLEMS=2$'; then
    ok "deploy.sh #165: / on ext4 -- the stock root dataset is a plain line, not a problem; / on ZFS and any other missing dataset still warn"
else
    bad "deploy.sh #165: missing rpool/ROOT/pve-1 on an ext4 root" "ext4: $o165e" "zfs: $o165z"
fi
# #259 (lab pve10 2026-12-19): one held update was counted as 2 problems -- the line naming the
# way out was a second bare warn. The audit block is cut out of deploy.sh with warn counting.
o259=$( ( PROBLEMS=0; REPO_DIR=/r; UPDATE_HOLD_FILE=$(mktemp)
          warn() { echo "!!! $*"; case "$*" in "    "*) ;; *) PROBLEMS=$((PROBLEMS + 1)) ;; esac; }
          read_state_file() { echo "lab test"; }
          body=$(sed -n '/^        if \[ -e "\$UPDATE_HOLD_FILE" \]; then/,/^        fi/p' "$DEPLOY")
          [ -n "$body" ] || { echo "NO-BLOCK"; exit 0; }
          eval "$body"; rm -f "$UPDATE_HOLD_FILE"; echo "PROBLEMS=$PROBLEMS" ) 2>&1 )
if printf '%s' "$o259" | grep -q '^!!! AUTOMATIC UPDATES ARE HELD: lab test' \
   && printf '%s' "$o259" | grep -q 'will not move until' && printf '%s' "$o259" | grep -q '^PROBLEMS=1$'; then
    ok "deploy.sh #259: one held update is one problem (the way out is its continuation line)"
else
    bad "deploy.sh #259: a held update counted more than once" "$o259"
fi


# --- #228. A FAILED APPLY IS RETRIED AT THE SAME REVISION ---------------------
#
# Lab .96, 1.0.54 (2026-12-10): the checkout moved, deploy.sh failed (the delegated account's
# pull hit a full disk), and every later hourly run said "already at ... nothing to update" --
# the account stayed on the old release with no retry. The revision the host was APPLIED at is
# now recorded, and the "already at" path applies again until it matches.
pair=$(mk_scenario re228); R_CLONE=${pair#*|}
S228="$WORK/state-re228"; mkdir -p "$S228"; chmod 700 "$S228"
rm -f "$R_CLONE-applied"
REPO_DIR="$R_CLONE" UPDATE_STATE_DIR="$S228" STUB_DEPLOY_RC=7 bash "$DEPLOY" --self-update >/dev/null 2>&1; rc1=$?
out2="$(REPO_DIR="$R_CLONE" UPDATE_STATE_DIR="$S228" bash "$DEPLOY" --self-update 2>&1)"; rc2=$?
m2=$(wc -l < "$R_CLONE-applied" 2>/dev/null || echo 0)
out3="$(REPO_DIR="$R_CLONE" UPDATE_STATE_DIR="$S228" bash "$DEPLOY" --self-update 2>&1)"; rc3=$?
m3=$(wc -l < "$R_CLONE-applied" 2>/dev/null || echo 0)
if [ "$rc1" -ne 0 ] && [ "$rc2" -eq 0 ] && [ "$m2" -eq 2 ] && printf '%s' "$out2" | grep -q 'not applied at it.*applying again' \
   && [ "$(cat "$S228/applied-revision" 2>/dev/null)" = "$(head_of "$R_CLONE")" ]; then
    ok "#228: deploy.sh failed after the checkout moved -> the next run at the same revision applies again and records it"
else
    bad "#228: deploy.sh failed after the checkout moved -> the next run at the same revision applies again and records it" \
        "rc1=$rc1 rc2=$rc2 marks=$m2 applied=$(cat "$S228/applied-revision" 2>/dev/null)" "out2_tail=$(printf '%s' "$out2" | tail -2)"
fi
if [ "$rc3" -eq 0 ] && [ "$m3" -eq 2 ] && printf '%s' "$out3" | grep -q 'nothing to update'; then
    ok "#228: once applied, the next run at the same revision deploys nothing"
else
    bad "#228: once applied, the next run at the same revision deploys nothing" "rc3=$rc3 marks=$m3" "out3_tail=$(printf '%s' "$out3" | tail -2)"
fi
# REV-20261210-B02 F1 (Reviewer): the re-apply runs deploy.sh as root, so a locally modified
# checkout must not be re-applied. Checkout already at the target, no applied-revision record
# (a normal upgrade), deploy.sh modified locally to leave a marker: nothing runs, nothing recorded.
pair=$(mk_scenario re228dirty); RD_CLONE=${pair#*|}
S228d="$WORK/state-re228dirty"; mkdir -p "$S228d"; chmod 700 "$S228d"
git -C "$RD_CLONE" pull -q --ff-only origin main >/dev/null 2>&1
# Before the stub's own `exit`, right after the line that sets _d.
sed -i '/^_d=/a echo UNREVIEWED >> "${_d}-unreviewed"' "$RD_CLONE/deploy.sh"
rm -f "$RD_CLONE-applied" "$RD_CLONE-unreviewed"
out="$(REPO_DIR="$RD_CLONE" UPDATE_STATE_DIR="$S228d" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$RD_CLONE-unreviewed" ] && [ ! -e "$RD_CLONE-applied" ] && [ ! -e "$S228d/applied-revision" ] \
   && printf '%s' "$out" | grep -q 'refusing to re-apply'; then
    ok "#228 F1: a locally modified checkout at the target is not re-applied -- no deploy.sh run, nothing recorded"
else
    bad "#228 F1: a locally modified checkout at the target is not re-applied" \
        "rc=$rc unreviewed=$([ -e "$RD_CLONE-unreviewed" ] && echo RAN || echo no) applied=$([ -e "$S228d/applied-revision" ] && echo yes || echo no)" "out_tail=$(printf '%s' "$out" | tail -2)"
fi
pair=$(mk_scenario re228off); RO_CLONE=${pair#*|}
S228o="$WORK/state-re228off"; mkdir -p "$S228o"; chmod 700 "$S228o"
rm -f "$RO_CLONE-applied"
REPO_DIR="$RO_CLONE" UPDATE_STATE_DIR="$S228o" STUB_DEPLOY_RC=7 bash "$DEPLOY" --self-update >/dev/null 2>&1
: > "$S228o/no-auto-apply"
out="$(REPO_DIR="$RO_CLONE" UPDATE_STATE_DIR="$S228o" bash "$DEPLOY" --self-update 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(wc -l < "$RO_CLONE-applied")" -eq 1 ] && printf '%s' "$out" | grep -q 'nothing to update'; then
    ok "#228: with no-auto-apply the failed revision is not re-applied (the opt-out keeps its meaning)"
else
    bad "#228: with no-auto-apply the failed revision is not re-applied" "rc=$rc marks=$(wc -l < "$RO_CLONE-applied")" "out_tail=$(printf '%s' "$out" | tail -2)"
fi

# --- B13: crontabs follow a release (REV-20261212-B13) ------------------------
# After a successful apply update-control.sh runs `zfs-backup.sh cron-refresh --yes` from the
# checkout; rc 2/3 leave $UPDATE_STATE_DIR/cron-refresh-pending, which makes the next hourly run
# (nothing to update) compare again. These run the DEPLOYED wrapper (deploy_wrapper), because
# deploy.sh's bootstrap twin has no refresh_crons. The stub zfs-backup.sh sits next to the stub
# deploy.sh, git-ignored through .git/info/exclude (an untracked file would make the checkout
# dirty and the update would refuse), records "$@" OUTSIDE the checkout and exits with
# $STUB_CR_RC. "with" has the `cron-refresh)` line refresh_crons greps for, "without" has not.
write_stub_zfsbackup() {   # <dir> <with|without>
    if [ "$2" = with ]; then
        cat > "$1/zfs-backup.sh" <<'STUB'
#!/bin/bash
_d=$(cd "$(dirname "$0")" && pwd)
echo "$*" >> "${_d}-cronrefresh"
case "${1:-}" in
    cron-refresh) if [ "${STUB_CR_RC:-0}" = kill ]; then kill -9 "$(ps -o ppid= -p "$PPID" | tr -d ' ')"; exit 0; fi
                  exit ${STUB_CR_RC:-0} ;;
esac
exit 99
STUB
    else
        cat > "$1/zfs-backup.sh" <<'STUB'
#!/bin/bash
_d=$(cd "$(dirname "$0")" && pwd)
echo "$*" >> "${_d}-cronrefresh"
exit 0
STUB
    fi
    chmod +x "$1/zfs-backup.sh"
}
cr_scenario() {   # <tag> <with|without> -> CRS_CLONE, CRS_STATE
    local pair; pair=$(mk_scenario "$1"); CRS_CLONE=${pair#*|}
    CRS_STATE="$WORK/state-$1"; mkdir -p "$CRS_STATE"; chmod 700 "$CRS_STATE"
    deploy_wrapper "$CRS_CLONE" "$CRS_STATE"
    echo zfs-backup.sh >> "$CRS_CLONE/.git/info/exclude"
    write_stub_zfsbackup "$CRS_CLONE" "$2"
    rm -f "$CRS_CLONE-cronrefresh" "$CRS_CLONE-applied"
}
cr_update() {   # <stub rc> -> out, rc
    out="$(REPO_DIR="$CRS_CLONE" UPDATE_STATE_DIR="$CRS_STATE" STUB_CR_RC="$1" bash "$CRS_STATE/update-control.sh" --self-update 2>&1)"; rc=$?
}
cr_calls() { if [ -f "$CRS_CLONE-cronrefresh" ]; then grep -c '' "$CRS_CLONE-cronrefresh"; else echo 0; fi; }

# s1 (+ s5): a successful apply runs cron-refresh --yes once; rc 0 leaves no marker; a second run
# with nothing to update and no marker does not call it again.
cr_scenario b13s1 with
cr_update 0
if [ "$rc" -eq 0 ] && [ -s "$CRS_CLONE-applied" ] && [ "$(cr_calls)" -eq 1 ] \
   && [ "$(cat "$CRS_CLONE-cronrefresh")" = "cron-refresh --yes" ] \
   && [ ! -e "$CRS_STATE/cron-refresh-pending" ] && [ -e "$CRS_STATE/last-cron-refresh.log" ]; then
    ok "B13 s1: a successful apply runs 'cron-refresh --yes' once; rc 0 -> no pending marker, last-cron-refresh.log written"
else
    bad "B13 s1: a successful apply runs 'cron-refresh --yes' once; rc 0 -> no pending marker, last-cron-refresh.log written" \
        "rc=$rc calls=$(cr_calls) marker=$([ -e "$CRS_STATE/cron-refresh-pending" ] && echo yes || echo no)" "out_tail=$(printf '%s' "$out" | tail -3)"
fi
cr_update 0
if [ "$rc" -eq 0 ] && grep -q 'nothing to update' <<<"$out" && [ "$(cr_calls)" -eq 1 ]; then
    ok "B13 s5: nothing to update and no marker -> cron-refresh is not called"
else
    bad "B13 s5: nothing to update and no marker -> cron-refresh is not called" "rc=$rc calls=$(cr_calls)" "out_tail=$(printf '%s' "$out" | tail -3)"
fi

# s2: rc 2 leaves the marker; the next run (nothing to update) calls it again because of the marker;
# rc 0 then removes it.
cr_scenario b13s2 with
cr_update 2
_m1=$([ -e "$CRS_STATE/cron-refresh-pending" ] && echo yes || echo no); _c1=$(cr_calls)
cr_update 0
if [ "$_m1" = yes ] && [ "$_c1" -eq 1 ] && [ "$rc" -eq 0 ] && grep -q 'nothing to update' <<<"$out" \
   && [ "$(cr_calls)" -eq 2 ] && [ ! -e "$CRS_STATE/cron-refresh-pending" ]; then
    ok "B13 s2: rc 2 -> pending marker; the next run with nothing to update calls it again; rc 0 -> marker removed"
else
    bad "B13 s2: rc 2 -> pending marker; the next run with nothing to update calls it again; rc 0 -> marker removed" \
        "marker after rc2: $_m1, calls then: $_c1, calls now: $(cr_calls), rc=$rc" "out_tail=$(printf '%s' "$out" | tail -3)"
fi

# s3: rc 1 -> no marker, the apply is still a success, the warning is in the log
cr_scenario b13s3 with
cr_update 1
if [ "$rc" -eq 0 ] && [ -s "$CRS_CLONE-applied" ] && [ "$(cr_calls)" -eq 1 ] && [ ! -e "$CRS_STATE/cron-refresh-pending" ] \
   && grep -q 'not every block was rewritten' <<<"$out" && [ -s "$CRS_STATE/applied-revision" ]; then
    ok "B13 s3: cron-refresh rc 1 -> no marker, the apply stays a success (rc 0, revision recorded), the log says 'not every block was rewritten'"
else
    bad "B13 s3: cron-refresh rc 1 -> no marker, the apply stays a success (rc 0, revision recorded), the log says 'not every block was rewritten'" \
        "rc=$rc calls=$(cr_calls)" "out_tail=$(printf '%s' "$out" | tail -3)"
fi

# s4: the no-auto-apply opt-out: neither deploy.sh nor cron-refresh runs
cr_scenario b13s4 with
: > "$CRS_STATE/no-auto-apply"
cr_update 0
if [ "$rc" -eq 0 ] && [ "$(cr_calls)" -eq 0 ] && [ ! -e "$CRS_CLONE-applied" ] && grep -q 'no-auto-apply' <<<"$out"; then
    ok "B13 s4: no-auto-apply present -> cron-refresh is not called"
else
    bad "B13 s4: no-auto-apply present -> cron-refresh is not called" "rc=$rc calls=$(cr_calls)" "out_tail=$(printf '%s' "$out" | tail -3)"
fi

# s6: a checkout whose zfs-backup.sh has no cron-refresh verb (a rollback to an older release):
# not called, said so, and an old pending marker is dropped (it would be retried every hour).
cr_scenario b13s6 without
printf 'old\n' > "$CRS_STATE/cron-refresh-pending"
cr_update 0
if [ "$rc" -eq 0 ] && [ -s "$CRS_CLONE-applied" ] && [ "$(cr_calls)" -eq 0 ] && grep -q 'has no cron-refresh' <<<"$out" \
   && [ ! -e "$CRS_STATE/cron-refresh-pending" ]; then
    ok "B13 s6: a zfs-backup.sh without cron-refresh -> not called, 'has no cron-refresh', the pending marker removed"
else
    bad "B13 s6: a zfs-backup.sh without cron-refresh -> not called, 'has no cron-refresh', the pending marker removed" \
        "rc=$rc calls=$(cr_calls) marker=$([ -e "$CRS_STATE/cron-refresh-pending" ] && echo yes || echo no)" "out_tail=$(printf '%s' "$out" | tail -3)"
fi

# --- B14: the first release with cron-refresh is applied by an updater without it (REV-20261213-B14)
# Lab 2026-12-13: 1.0.59's update-control.sh applied 1.0.60 and had no refresh_crons, left no
# marker, so no crontab was compared until the next release. The state such an update leaves:
# applied-revision current, no marker, no cron-refresh-rev. The next hourly run (nothing to
# update) compares once and records the revision; the run after it does not compare again.
cr_scenario b14a with
cr_update 0
rm -f "$CRS_STATE/cron-refresh-rev" "$CRS_STATE/cron-refresh-pending" "$CRS_CLONE-cronrefresh"
cr_update 0
_c1=$(cr_calls); _o1=$out
cr_update 0
if [ "$_c1" -eq 1 ] && grep -q 'nothing to update' <<<"$_o1" && [ "$(cr_calls)" -eq 1 ] \
   && [ "$(cat "$CRS_STATE/cron-refresh-rev" 2>/dev/null)" = "$(git -C "$CRS_CLONE" rev-parse HEAD | cut -c1-8)" ]; then
    ok "B14 a: applied by an updater without cron-refresh (no record) -> the next hourly run compares once, records the revision; the one after does not"
else
    bad "B14 a: applied by an updater without cron-refresh (no record) -> the next hourly run compares once, records the revision; the one after does not" \
        "calls after the first hourly run: $_c1, now: $(cr_calls), rev=$(cat "$CRS_STATE/cron-refresh-rev" 2>&1)" "out_tail=$(printf '%s' "$_o1" | tail -3)"
fi
# b: no-auto-apply -- the opt-out holds on the hourly path too: nothing compared, nothing recorded
cr_scenario b14b with
cr_update 0
rm -f "$CRS_STATE/cron-refresh-rev" "$CRS_CLONE-cronrefresh"; : > "$CRS_STATE/no-auto-apply"
cr_update 0
if [ "$(cr_calls)" -eq 0 ] && [ ! -e "$CRS_STATE/cron-refresh-rev" ]; then
    ok "B14 b: no-auto-apply -> the hourly run neither compares nor records a revision"
else
    bad "B14 b: no-auto-apply -> the hourly run neither compares nor records a revision" "calls=$(cr_calls)" "out_tail=$(printf '%s' "$out" | tail -3)"
fi
# c (adversarial pass): the updater is killed during the comparison (reboot, OOM): the revision is
# recorded, so only the marker, laid down before the run, makes the next hourly run compare again.
# STUB_CR_RC=kill: the stub SIGKILLs update-control.sh (its grandparent: update-control -> timeout -> stub).
cr_scenario b14c with
cr_update kill
_m1=$([ -e "$CRS_STATE/cron-refresh-pending" ] && echo yes || echo no); _c1=$(cr_calls)
cr_update 0
if [ "$_m1" = yes ] && [ "$_c1" -eq 1 ] && [ "$(cr_calls)" -eq 2 ] && [ ! -e "$CRS_STATE/cron-refresh-pending" ]; then
    ok "B14 c: the updater killed during the comparison -> the marker stays; the next hourly run compares again and removes it"
else
    bad "B14 c: the updater killed during the comparison -> the marker stays; the next hourly run compares again and removes it" \
        "marker after kill: $_m1, calls then: $_c1, now: $(cr_calls)" "out_tail=$(printf '%s' "$out" | tail -3)"
fi
# d (adversarial pass): a locally modified checkout -- the hourly comparison is refused like a
# re-apply (it installs as root), said so; once the tree is clean it runs.
cr_scenario b14d with
cr_update 0
rm -f "$CRS_STATE/cron-refresh-rev" "$CRS_CLONE-cronrefresh"; echo x > "$CRS_CLONE/local-edit"
cr_update 0
_c1=$(cr_calls); _o1=$out
rm -f "$CRS_CLONE/local-edit"
cr_update 0
if [ "$_c1" -eq 0 ] && grep -q 'not clean -- the crontabs were not compared' <<<"$_o1" && [ "$(cr_calls)" -eq 1 ]; then
    ok "B14 d: a dirty checkout -> not compared, said so; clean again -> compared once"
else
    bad "B14 d: a dirty checkout -> not compared, said so; clean again -> compared once" "calls dirty: $_c1, now: $(cr_calls)" "out_tail=$(printf '%s' "$_o1" | tail -3)"
fi
# e (REV-20261213-B14 round 2, Reviewer F1): fault injection into refresh_crons itself, both twins.
# A run killed right after its FIRST state write, or one whose pending marker cannot be written
# and that dies during the comparison, must leave the marker or no matching record -- never
# "compared" with nothing to retry.
for _twin in "$UPDATE_CONTROL" "$DEPLOY"; do
    for _fault in kill-after-first pending-fails; do
        _t=$(mktemp -d)
        mkdir -p "$_t/repo"; printf '    cron-refresh) ;;\n' > "$_t/repo/zfs-backup.sh"
        (
            eval "$(awk 'index($0, "refresh_crons() {")==1 {f=1} f{print} f&&/^\}$/{exit}' "$_twin")"
            UPDATE_STATE_DIR="$_t"; REPO_DIR="$_t/repo"
            CRON_REFRESH_REV="$_t/cron-refresh-rev"; CRON_REFRESH_PENDING="$_t/cron-refresh-pending"
            warn() { :; }; log() { :; }; remove_state_file() { rm -f "$1"; }
            write_state_file() {
                if [ "$_fault" = pending-fails ] && [ "$1" = "$CRON_REFRESH_PENDING" ]; then return 1; fi
                printf '%s\n' "$2" > "$1"
                [ "$_fault" = kill-after-first ] && kill -KILL "$BASHPID"
                return 0
            }
            timeout() { kill -KILL "$BASHPID"; }
            refresh_crons abcdef01
        ) 2>/dev/null || :
        if [ "$(cat "$_t/cron-refresh-rev" 2>/dev/null)" != abcdef01 ] || [ -e "$_t/cron-refresh-pending" ]; then
            ok "B14 e: ${_twin##*/}, $_fault -> the marker stays or the revision is not recorded (retried next hour)"
        else
            bad "B14 e: ${_twin##*/}, $_fault -> the marker stays or the revision is not recorded (retried next hour)" \
                "rev=$(cat "$_t/cron-refresh-rev" 2>/dev/null) pending=$([ -e "$_t/cron-refresh-pending" ] && echo yes || echo no)"
        fi
        rm -rf "$_t"
    done
done

echo "PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[ "$FAIL" -eq 0 ]
