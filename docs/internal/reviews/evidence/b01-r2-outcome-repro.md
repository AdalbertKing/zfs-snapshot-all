# B01 round 2 — publisher outcome reproduction

Reviewer-owned, 2026-11-14. Run this Bash block from a full project checkout or set `REPO`. It refuses if the publisher/direct-publisher/test subjects differ from submitted `c1ee7e6d23414b1d1af4232068d4dbd5f0527dbb`. Git/SSH/copy/push and the name list are synthetic; no real release, host, private data or credentials are touched.

Expected on the rejected candidate: 15 submitted controls pass; an accepted push followed by a failed acknowledgement prints `nothing published` despite `pushed=yes`; a missing account-discovery result prints `lab1: ok`; the actual direct-publisher freshness guard in the staging `--push` context rejects a non-main dry-run candidate. The last step executes the guard, not full staging; reachability is static from the unconditional stage call to `publish.sh ... --push`. Exit 0 means the rejected outcomes were reproduced. Future assertions must require corrected semantics.

```bash
#!/usr/bin/env bash
set -u
REPO=${REPO:-$(git rev-parse --show-toplevel)}
git -c safe.directory='*' -C "$REPO" diff --quiet c1ee7e6d23414b1d1af4232068d4dbd5f0527dbb -- release/publish-via-pve9.sh release/publish.sh test/release/run.sh || { echo "checkout differs from reviewed candidate" >&2; exit 2; }
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
ok() { echo "PASS $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; shift; printf '%s\n' "$@"; FAIL=$((FAIL+1)); }
# REV-20261113-B01: release/publish-via-pve9.sh with git/plink/pscp/timeout stubbed -- no
# network, no host, synthetic name list. Starting point: the Reviewer's reproduction
# (docs/internal/reviews/evidence/b01-publish-repro.md).
PV="$WORK/pv"; mkdir -p "$PV/bin" "$PV/release"
cp "$REPO/release/publish-via-pve9.sh" "$PV/release/"
printf 'synthetic-proof-name\n' > "$PV/names"
cat > "$PV/bin/git" <<'SH'
#!/usr/bin/env bash
set -eu
if [ "${1:-}" = -C ]; then shift 2; fi
case "$1" in
 fetch|merge-base) exit 0 ;;
 clone) mkdir -p "${@: -1}" ;;
 rev-parse) case "${@: -1}" in
   HEAD) cat "$PV_DIR/rel-head" ;;
   staged^) echo "$PV_BASE" ;;
   staged) echo "$PV_REL" ;;
   *) echo "$PV_REV" ;; esac ;;
 show) echo "$PV_REV" ;;
 log) echo 'synthetic staged release' ;;
 push) touch "$PV_DIR/pushed" ;;
 ls-remote) case "$2" in
   *zfs-snapshot-all*) [ -s "$PV_DIR/dev-main" ] && printf '%s\trefs/heads/main\n' "$(cat "$PV_DIR/dev-main")" ;;
   *) if [ "$PV_CASE" = readback ] && [ -e "$PV_DIR/pushed" ]; then echo "$PV_BASE"; else echo "$PV_REL"; fi \
        | sed 's/$/\trefs\/heads\/main/' ;; esac ;;
 *) echo "unexpected git $*" >&2; exit 90 ;;
esac
SH
cat > "$PV/bin/plink" <<'SH'
#!/usr/bin/env bash
case "${@: -1}" in
 *publish-stage.sh*)
   case "$PV_CASE" in
     moves) printf '%s\n' cccccccccccccccccccccccccccccccccccccccc > "$PV_DIR/dev-main" ;;
     moves-bad) printf 'garbage\n' > "$PV_DIR/dev-main" ;;
     moves-gone) : > "$PV_DIR/dev-main" ;;
   esac
   printf 'STAGED %s %s\n' "$PV_REL" "$PV_BASE" ;;
 *) case "$PV_CASE" in
     lab-ok) printf 'update-rc:0\nroot:%s\naccount:%s\n' "$PV_REL" "$PV_REL" ;;
     lab-fail) echo 'SIMULATED UPDATE FAILURE'; echo 'update-rc:1'; printf 'root:%s\n' "$PV_BASE" ;;
     lab-stale) printf 'update-rc:0\nroot:%s\naccount:%s\n' "$PV_REL" "$PV_BASE" ;;
     lab-stale-root) printf 'update-rc:0\nroot:%s\n' "$PV_BASE" ;;
     lab-ssh) echo 'FATAL ERROR: Network error' >&2; exit 1 ;;
   esac ;;
esac
SH
printf '#!/bin/sh\nexit 0\n' > "$PV/bin/pscp"
printf '#!/bin/sh\nshift\nexec "$@"\n' > "$PV/bin/timeout"
chmod +x "$PV/bin/"*
pv() {   # <case> <candidate> <dev main ('' = unreadable)> [publisher args...] -> "rc pushed"
    local c="$1" cand="$2" dm="$3"; shift 3
    rm -f "$PV/pushed"; printf '%s' "$dm" > "$PV/dev-main"
    [ -z "$dm" ] || printf '\n' >> "$PV/dev-main"
    printf '%s\n' "${PV_RELHEAD:-$PV_BASE_SHA}" > "$PV/rel-head"
    (PATH="$PV/bin:$PATH" PV_DIR="$PV" PV_CASE="$c" PV_REV="$cand" PV_BASE="$PV_BASE_SHA" \
        PV_REL=2222222222222222222222222222222222222222 ZFS_NAME_DENYLIST="$PV/names" \
        PUBLISH_LAB_HOSTS=lab1 bash "$PV/release/publish-via-pve9.sh" "$cand" "$@") > "$PV/out" 2>&1
    local rc=$?; [ -e "$PV/pushed" ] && echo "$rc yes" || echo "$rc no"
}
PV_BASE_SHA=1111111111111111111111111111111111111111
B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
pvcase() {   # <label> <expected "rc pushed"> <grep in output or ''> <pv args...>
    local label="$1" want="$2" pat="$3"; shift 3
    local got; got="$(pv "$@")"; PV_OUT="$(cat "$PV/out")"
    if [ "$got" = "$want" ] && { [ -z "$pat" ] || printf '%s\n' "$PV_OUT" | grep -q -- "$pat"; }; then
        ok "publish-via-pve9 B01: $label"
    else
        bad "publish-via-pve9 B01: $label" "want '$want' got '$got'" "$PV_OUT"
    fi
}
pvcase "control: current dev main, --no-lab -> published, rc 0" "0 yes" "pushed: zfsbackup main" healthy "$B" "$B" --no-lab
pvcase "an older candidate (not the current main) is refused before the stage, nothing pushed" "1 no" "is not the current dev main" old aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa "$B" --no-lab
pvcase "dev main moving during the stage is refused before the push" "1 no" "moved while pve9 built" moves "$B" "$B" --no-lab
pvcase "an unreadable dev main is refused, nothing pushed" "1 no" "cannot read the dev repository's main" healthy "$B" "" --no-lab
pvcase "a malformed dev main read is refused, nothing pushed" "1 no" "cannot read the dev repository's main" healthy "$B" "not-a-sha" --no-lab
PV_RELHEAD=3333333333333333333333333333333333333333 pvcase "the release repository moved since the stage: refused, nothing pushed" "1 no" "release repository moved" healthy "$B" "$B" --no-lab
pvcase "--dry-run accepts a commit that is not main, pushes nothing" "0 no" "dry-run: not pushed" old aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa "$B" --dry-run
pvcase "lab hosts at the published commit (root and account) -> rc 0" "0 yes" "lab1: ok" lab-ok "$B" "$B"
pvcase "a failed lab update -> rc 3, published, the host named" "3 yes" "lab1: FAILED" lab-fail "$B" "$B"
pvcase "a stale but readable account checkout -> rc 3, published" "3 yes" "account checkout 1111111" lab-stale "$B" "$B"
pvcase "ssh/timeout to a lab host -> rc 3, published" "3 yes" "ssh/timeout rc" lab-ssh "$B" "$B"
pvcase "a stale but readable root checkout (no account) -> rc 3, published" "3 yes" "root checkout 1111111" lab-stale-root "$B" "$B"
pvcase "a malformed dev main at the second read (before the push) is refused, nothing pushed" "1 no" "cannot read the dev repository's main" moves-bad "$B" "$B" --no-lab
pvcase "an unreadable dev main at the second read is refused, nothing pushed" "1 no" "cannot read the dev repository's main" moves-gone "$B" "$B" --no-lab
pvcase "a release read-back that differs after the push -> rc 3, published" "3 yes" "does not read back" readback "$B" "$B" --no-lab

echo "submitted control cases PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
mv "$PV/bin/git" "$PV/bin/git-original"
cat > "$PV/bin/git" <<'SH'
#!/usr/bin/env bash
if [ "$PV_CASE" = push-ack-lost ]; then
  for a in "$@"; do
    if [ "$a" = push ]; then touch "$PV_DIR/pushed"; exit 1; fi
  done
fi
exec "$PV_DIR/bin/git-original" "$@"
SH
chmod +x "$PV/bin/git"
got=$(pv push-ack-lost "$B" "$B" --no-lab)
echo "push accepted then ack lost: actual '$got'"
grep 'nothing published' "$PV/out" || exit 1
[ "$got" = "1 yes" ] || exit 1
mv "$PV/bin/plink" "$PV/bin/plink-original"
cat > "$PV/bin/plink" <<'SH'
#!/usr/bin/env bash
case "${@: -1}" in
 *publish-stage.sh*) exec "$PV_DIR/bin/plink-original" "$@";;
 *) printf 'update-rc:0\nroot:%s\n' "$PV_REL";;
esac
SH
chmod +x "$PV/bin/plink"
got=$(pv account-probe-unknown "$B" "$B")
echo "account probe result omitted: actual '$got'"
grep 'lab1: ok' "$PV/out" || exit 1
[ "$got" = "0 yes" ] || exit 1
# Execute the real direct-publisher freshness guard in the --push context used by stage.
awk '/^    dmu=/ {p=1} /^    git -C .*push origin HEAD:main/ {exit} p {print}' "$REPO/release/publish.sh" > "$WORK/fresh-guard"
set +e
(
  push=1; rev=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  git() { printf '%s\trefs/heads/main\n' bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; }
  die() { echo "$*" >&2; exit 1; }
  source "$WORK/fresh-guard"
) > "$WORK/guard-out" 2>&1
rc=$?
set -e
printf 'actual stage publisher --push guard for non-main dry-run candidate: rc=%s\n' "$rc"
cat "$WORK/guard-out"
[ "$rc" -eq 1 ]
echo 'REPRODUCED: all external operations modeled; no release, host or private data touched.'
```

