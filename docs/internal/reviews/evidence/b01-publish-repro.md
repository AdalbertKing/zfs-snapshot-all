# REV-20261113-B01 — publisher freshness and lab-result reproduction

Reviewer-owned evidence, 2026-11-14. Copy the Bash block to a temporary script and run it from a full project clone (or set `REPO`). `REV` defaults to exact reviewed implementation `954efd50f6207b7b669f1fb7094dbf01b0076f2d`; the script extracts that revision's actual PC publisher before installing stubs. It never calls real SSH/copy/push/publication or reads a private name list; the list is synthetic. Git/SSH/copy commands and an already-successful staging result are modeled. The modeled old candidate is a valid ancestor, not an invalid Git object. The mutable dev-main state is separately exposed to future exact-ref checks.

This reproduction exits 0 when it reproduces the rejected behavior: healthy control succeeds; stale explicit candidate succeeds; dev main changes during staging but push still succeeds; lab update fails but final rc remains 0. A corrected regression should instead require refusal before push for stale/moved-main cases and an explicit partial-publication/failure status for lab failure. The existing healthy and `--no-lab` controls must remain successful.

```bash
#!/usr/bin/env bash
set -eu
repo=${REPO:-$(git rev-parse --show-toplevel)}
rev=${REV:-954efd50f6207b7b669f1fb7094dbf01b0076f2d}
td=$(mktemp -d); trap 'rm -rf "$td"' EXIT
mkdir -p "$td/bin"
git -c safe.directory='*' -C "$repo" show "$rev:release/publish-via-pve9.sh" > "$td/publisher.sh"
export PROOF_DIR="$td"
export PROOF_BASE=1111111111111111111111111111111111111111
export PROOF_REL=2222222222222222222222222222222222222222
export PROOF_NEW=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
printf 'synthetic-proof-name\n' > "$td/names"
cat > "$td/bin/git" <<'SH'
#!/usr/bin/env bash
set -eu
if [ "${1:-}" = -C ]; then shift 2; fi
case "$1" in
 fetch) exit 0;;
 merge-base) exit 0;; # the selected revision really is an ancestor in this model
 clone) mkdir -p "${@: -1}"; exit 0;;
 rev-parse) case "${@: -1}" in
   HEAD|staged^) echo "$PROOF_BASE";;
   origin/main) cat "$PROOF_DIR/dev-main";;
   staged) echo "$PROOF_REL";;
   *) echo "$PROOF_REV";; esac;;
 show) echo "$PROOF_REV";;
 log) echo 'synthetic staged release';;
 push) touch "$PROOF_DIR/pushed";;
 ls-remote) case "$2" in *zfs-snapshot-all*) printf '%s\trefs/heads/main\n' "$(cat "$PROOF_DIR/dev-main")";; *) printf '%s\trefs/heads/main\n' "$PROOF_REL";; esac;;
 *) echo "unexpected git $*" >&2; exit 90;;
esac
SH
cat > "$td/bin/plink" <<'SH'
#!/usr/bin/env bash
set -eu
case "${@: -1}" in
 *publish-stage.sh*)
   if [ "$PROOF_CASE" = moves ]; then printf '%s\n' cccccccccccccccccccccccccccccccccccccccc > "$PROOF_DIR/dev-main"; fi
   printf 'STAGED %s %s\n' "$PROOF_REL" "$PROOF_BASE";;
 *) echo 'SIMULATED LAB UPDATE FAILURE' >&2; touch "$PROOF_DIR/lab-failed"; exit 1;;
esac
SH
printf '#!/bin/sh\nexit 0\n' > "$td/bin/pscp"
cat > "$td/bin/timeout" <<'SH'
#!/bin/sh
shift
exec "$@"
SH
chmod +x "$td/bin/"*
export PATH="$td/bin:$PATH" ZFS_NAME_DENYLIST="$td/names" PUBLISH_LAB_HOSTS=synthetic-lab
for PROOF_CASE in healthy old moves lab-fail; do
 export PROOF_CASE
 rm -f "$td/pushed" "$td/lab-failed"
 printf '%s\n' "$PROOF_NEW" > "$td/dev-main"
 if [ "$PROOF_CASE" = old ]; then PROOF_REV=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; else PROOF_REV=$PROOF_NEW; fi
 export PROOF_REV
 if [ "$PROOF_CASE" = lab-fail ]; then args=(); else args=(--no-lab); fi
 set +e
 bash "$td/publisher.sh" "$PROOF_REV" "${args[@]}" > "$td/log" 2>&1
 rc=$?
 set -e
 pushed=no; [ ! -e "$td/pushed" ] || pushed=yes
 labfailed=no; [ ! -e "$td/lab-failed" ] || labfailed=yes
 printf '%s: rc=%s pushed=%s candidate=%s current-dev-main=%s lab-failed=%s\n' "$PROOF_CASE" "$rc" "$pushed" "$PROOF_REV" "$(cat "$td/dev-main")" "$labfailed"
 if [ "$rc" -ne 0 ] || [ "$pushed" != yes ]; then cat "$td/log"; exit 1; fi
 if [ "$PROOF_CASE" = lab-fail ]; then [ "$labfailed" = yes ]; fi
done
printf 'REPRODUCED: stale candidate, main movement, and lab failure do not stop success. All git/SSH/copy/push operations were stubbed.\n'
```

