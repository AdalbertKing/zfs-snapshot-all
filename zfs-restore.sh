#!/bin/bash
set -uo pipefail
# ------------------------------------------------------------------------------
# zfs-restore.sh -- the restore surface of zfs-snapshot-all. Split out of
# zfs-backup.sh on 2026-08-17 (owner decision): restore is the one operation
# whose active side writes onto production data -- the inverse of every other
# verb in this tree -- so it lives in its own program. zfs-backup.sh never
# destroys client data; when it grows again, it grows HERE.
#
# What is here: the read-only planner (`--plan`), the safe side-restore into
# <pool>/restore/, and the destructive engine, restore_replace_pair, reached
# through the public verb (`restore_run_scope` -> `restore_one`) since the
# Owner settled the grammar on 2026-08-30 -- relationship name, `--target`,
# `--at`, a second address for another machine, `--onto`, `--from-copy` when
# the relationship records are gone -- behind a grant on the endangered
# machine (`deploy.sh --allow-restore=<label> [--replace]`). The four grammar
# decisions: docs/discussions/OWNER-RESTORE-*.md. Until 2026-09-03 an older
# single-dataset wrapper, restore_replace_internal, sat here with no caller
# and this header still called the engine "NO public door"; test/deadcode
# refuses the first and this paragraph replaces the second.
#
# zfs-backup.sh forwards `restore` here, so both spellings work.
# ------------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Shared with zfs-backup.sh: die/warn, the server conf, and the installed-config
# field reader. Sourced, not copied -- see lib-backup-common.sh's header.
LIBCOMMON="$SCRIPT_DIR/lib-backup-common.sh"
# The transport. snapsend.sh is the push engine, and a restore is that engine
# driven in the other direction -- so it arrives with bookmarks, resume tokens,
# compression, the bandwidth cap and the PVE-reserved-snapshot refusal already
# proven, and the frozen file is not touched. Overridable so a suite can point
# it at a recorder instead of a transfer.
RESTORE_ENGINE="${RESTORE_ENGINE:-$SCRIPT_DIR/snapsend.sh}"

# THE CONNECTION IS HANDED IN, not rebuilt here.
#
# A restore under push opens ssh to the machine being written to, and the key,
# the known_hosts file and the port for that relationship are things zfs-backup.sh
# already resolves (load_client_and_connection). Deriving them a second time in
# this file would be two sources of truth about which key reaches which host --
# and the failure mode of getting that wrong is a recovery aimed at the wrong
# machine.
#
# So the caller exports RESTORE_SSH_OPTS as a plain string and this splits it.
# Deliberately word-split: these are ssh flags, none of which can contain a
# space in this project (paths are under /etc and /home, both space-free by the
# installer's own rules), and an array cannot cross an `exec` boundary.
#
# Empty is legitimate: a LOCAL restore opens no connection at all.
SSH_OPTS=()

# Datasets whose target was rolled back during this run. Declared here, at file
# scope, because restore_report_backup_cost reads its length under `set -u` and
# an array that only exists when a rollback happened would make the ordinary
# no-rollback run die on the closing report.
RESTORE_ROLLED_BACK=()
RESTORE_LANDED=()
# Set when the whole-relation scope was expanded to one entry per dataset, so
# the engine does not also recurse over what the scope already lists.
# DELIBERATELY NEVER ASSIGNED, and declared here so that is visible rather than
# looking like an omission. The collector does not record the peer-side label --
# the peer chose it at join time and kept it -- so the grant check asks about
# "whatever relationship this key opened". zfs-pair-gate derives that from the
# KEY in its own forced command, which is a stronger guarantee than a string
# comparison could be. See restore_grant_parse's header.
RESTORE_LABEL=""
RESTORE_SCOPE_EXPANDED=0
# Where each dataset in scope is WRITTEN. Equals the recorded source unless a
# destination relation was named -- see restore_scope_dest.
RESTORE_SCOPE_DEST=()
# The rebase pairs behind `--onto`: element i says that everything at or under
# RESTORE_ONTO_FROM[i] lands at the same relative position under
# RESTORE_ONTO_TO[i]. Empty means the recovery keeps the source paths, which is
# every form that does not say --onto.
RESTORE_ONTO_FROM=()
RESTORE_ONTO_TO=()
# The relationship whose COPY is being read. Equal to RESTORE_RELATION_LABEL
# unless the recovery is aimed at another machine, in which case that one is the
# destination and this one is where the data came from.
RESTORE_SOURCE_LABEL=""
# The datasets the target machine granted, as its gate reported them. Empty when
# it reported none -- and an empty scope now REFUSES a remote replace (it is not
# known whether the target is the scope root); see restore_one, step 4b.
RESTORE_GRANT_SCOPE=""
# The relationship this run is recovering, when the address named one. Used to
# pause its scheduled jobs for the duration.
RESTORE_RELATION_LABEL=""
# Whether the engine command built for the current dataset carries -r. The
# verification after it must measure exactly what was sent, no more.
RESTORE_ENGINE_RECURSED=0
if [ -n "${RESTORE_SSH_OPTS:-}" ]; then
    # shellcheck disable=SC2206
    SSH_OPTS=(${RESTORE_SSH_OPTS})
fi

# The rest of this file speaks in `echo`; the restore executor was written
# against lib-zfs-snap.sh's `log <level> <message>`, which this script does not
# source. Found on the lab, not in the suites -- every harness defined its own
# log() stub, so the absence was invisible to all of them. That is the whole
# argument for testing a transfer on real hosts.
#
# STDERR on purpose: restore_grant_parse and restore_point_unique have their
# value read through $( ), and a diagnostic printed on stdout would BECOME the
# value -- silently, and in the direction that looks like success.
# grep_q: grep -q that reads ALL of its input (U149, 2026-11-05). Under pipefail
# `writer | grep -q` is 141 when grep leaves at the first match and the writer
# is still writing (SIGPIPE) -- a found match reported as a failure. -c reads
# to the end; its status is grep -q's (0 match, 1 none, 2 error).
grep_q() { grep -c "$@" >/dev/null; }
log() {   # <level> <message...>
    local lvl="${1:-0}"; shift
    [ "${VERBOSE:-1}" -ge "$lvl" ] && printf '%s
' "$*" >&2
    return 0
}
[ -r "$LIBCOMMON" ] || { echo "cannot read $LIBCOMMON -- the checkout is incomplete" >&2; exit 1; }
# shellcheck disable=SC1090
source "$LIBCOMMON"
# A raw recovery's key (restore_rekey_local), shared with deploy.sh --deny-restore.
[ -r "$SCRIPT_DIR/lib-rekey.sh" ] || { echo "cannot read $SCRIPT_DIR/lib-rekey.sh -- the checkout is incomplete" >&2; exit 1; }
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-rekey.sh"

# `die` FROM INSIDE A COMMAND SUBSTITUTION HAS TO END THE PROGRAM.
#
# Found here, 2026-08-27: `restore lab1 --plan` on a real collector printed
# THREE consecutive FATALs -- no config, then "'lab1' is not a relation label in
# ''", then "no cron config known" -- and exited 0, because every one of them
# was raised inside a `$( )`. This file carried its own pid-aware `die` for a
# week ("the same change to zfs-backup.sh's ~9000 lines is not something a lab
# evening can prove safe"); since 2026-09-03 the mechanism is
# lib-backup-common.sh's, shared by both programs, and this call arms it. The
# reasoning, the measurement and the sourced-harness caveat are written there.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    die_arm_fatal
fi

# ------------------------------------------------------------------------------
# A RELATIONSHIP NAME MUST IDENTIFY ONE RELATIONSHIP
# ------------------------------------------------------------------------------
# Reviewer rule 2 (2026-08-26): the only identifier is the exact `CLIENT_NAME` in
# exactly one record under $CLIENTS_DIR, and the record's FILE NAME must agree
# with it. If two records claim the same name, or a record and its filename
# disagree, the resolver REFUSES before anything is planned.
#
# Why this is a separate check rather than a second resolver: restore_resolve_token
# below already resolves an address, and it resolves it against `pair_label` in
# the INSTALLED CONFIG -- which zfs-backup.sh writes from the very same
# CLIENT_NAME (`pair_label   = $name`, four emit sites). So the two agree on the
# STRING and differ on which file is the authority. Writing a second parser that
# read the records directly would give this program two ways to interpret the
# same argument, which is the failure the typed-result requirement exists to
# prevent -- and it would lose what the config-side resolver knows and the rule
# does not mention: a ZFS dataset name may legally contain a colon, so
# `.../pool/data:archive` is a real address that a naive `${tok%%:*}` split
# destroys (found on #132, and still guarded below).
#
# What was genuinely missing is the INTEGRITY half, and only that is added here:
# the config can only be as trustworthy as the records it was generated from, and
# nothing checked that the records still identify one relationship each.
#
# NOT SOURCED, deliberately. zfs-backup.sh sources these records as root by
# design, but this function's whole job is to decide whether they can be trusted;
# executing them to find out would be the wrong order. Two fields are read as
# text, and a name that is not a plain identifier is refused, not interpreted.
restore_relations_sane() {
    [ -d "$CLIENTS_DIR" ] || return 0        # no records here: nothing to contradict
    local f base name
    for f in "$CLIENTS_DIR"/*.conf; do
        # remove-client renames a tombstone to `<name>.conf.removed-<stamp>`, so
        # the glob already excludes them. An empty directory leaves the pattern
        # unexpanded, which `-e` catches.
        [ -e "$f" ] || continue
        base="${f##*/}"; base="${base%.conf}"
        # LAST wins: these records are append-only. zfs-backup.sh re-states a
        # field instead of rewriting the file, so the first CLIENT_NAME line is
        # the relationship as it was at creation, not as it is.
        # A FILE THIS PROCESS CANNOT OPEN IS NOT A FILE WITH A FIELD MISSING.
        #
        # The read below is `2>/dev/null`, so it produces nothing whether the
        # field is absent or the open was refused -- and the refusal that follows
        # then blames the record's CONTENT for a permission problem. Measured on
        # pve9, 2026-08-31: the client records are 0600 root:root, the delegated
        # account ran a recovery, and it was told the record "carries no
        # CLIENT_NAME" for a field sitting in the file. An operator reading that
        # goes looking for something that is already there, on the one verb where
        # time spent on the wrong cause is time a machine stays down.
        #
        # Same distinction this file already makes about the far side -- "I could
        # not reach it" and "there is nothing there" differ by an entire
        # destroyed dataset -- applied to its own side of the wire.
        if [ ! -r "$f" ]; then
            local mode="" who=""
            mode="$(stat -c '%A %U:%G' "$f" 2>/dev/null)" || mode=""
            who="$(id -un 2>/dev/null)" || who=""
            die "restore: relationship record $f cannot be READ by this account${who:+ ($who)}${mode:+ -- it is $mode}. That is a permission problem, not a malformed record: the file may be perfectly well formed and this process simply cannot open it. Run the recovery as an account that can read the relationship records. Nothing was read and nothing was changed."
        fi
        name="$(sed -n 's/^CLIENT_NAME=//p' "$f" 2>/dev/null | tail -1)"
        [ -n "$name" ] || die "restore: relationship record $f carries no CLIENT_NAME -- refusing to plan against a record that cannot say what it is."
        case "$name" in
            *[!A-Za-z0-9._-]*)
                die "restore: relationship record $f has CLIENT_NAME='$name', which is not a plain identifier. Refusing rather than interpreting it." ;;
        esac
        # This one comparison is the whole guarantee. The reviewer asked for two
        # refusals -- a name/filename mismatch AND two records claiming one name
        # -- but the second cannot happen once the first holds: two files in one
        # directory cannot share a filename, so agreeing with the filename IS
        # uniqueness. A loop looking for duplicates would be unreachable code
        # wearing the costume of a safety check.
        [ "$name" = "$base" ] || die "restore: relationship record $f says CLIENT_NAME='$name' but is filed as '$base'. One of the two is wrong, and either answer would resolve a different relationship from the one the operator named. Fix the record or the filename before restoring."
    done
    return 0
}

# ------------------------------------------------------------------------------
# Phase 7 slice 1 -- `restore --plan`. READ-ONLY. Touches nothing but `zfs list`.
#
# The plan's own justification for shipping this alone: "dziś nikt nie wie, co by
# się odtworzyło" -- today nobody knows what would be restored. So this answers
# exactly that and stops: which dataset, which snapshots exist for it, when they
# were REALLY taken, and where a restore would land.
#
# "Really" is the load-bearing word. The timestamp shown is ZFS's own `creation`
# property, never the one embedded in the snapshot NAME. Those two can disagree --
# a renamed snapshot, a manually created one following the automated naming
# convention, a clock that was wrong when the name was built -- and a restore plan
# that reads the name is telling the operator a story rather than a fact. Where
# they disagree by more than a couple of minutes this says so out loud, because
# that disagreement is itself something the operator needs to know before choosing
# a recovery point.
#
# Backup locations are derived from the INSTALLED CONFIG, which is runtime truth
# here as everywhere else in this tool:
#   * local push  `[dataset:S]` + `dst = T`  -> the copy of S lives at T/S
#     (snapsend recreates the source path under the target, as slice 2's live
#     proof showed: hdd/backuptest/p5src -> hdd/backuptest/p5store/hdd/backuptest/p5src)
#   * remote pull `[dataset:L]` + `src = acct@host:R` -> L already IS the local copy
#
# No restore verb, no namespace creation, no ZFS write of any kind: those are
# slices 2 and 3 of Phase 7 and they are deliberately not started here.
restore_name_timestamp() {   # <snapshot name> -> epoch, or nothing
    # The convention every generated prefix uses: ..._YYYY-MM-DD_HH-MM-SS
    local n="$1" stamp
    stamp=$(printf '%s' "$n" | sed -n -E 's/.*_([0-9]{4}-[0-9]{2}-[0-9]{2})_([0-9]{2})-([0-9]{2})-([0-9]{2}).*/\1 \2:\3:\4/p')
    [ -n "$stamp" ] || return 0
    date -d "$stamp" +%s 2>/dev/null || true
}

# Phase 7 slice 2 -- the SAFE restore. Writes to ZFS, and every guard below exists
# because of that.
#
# Failed-attempt semantics, agreed with the reviewer before this was written
# (peer-context R-005/C-007). No state machine, no marker, no lifecycle: the run
# owns exactly what it created.
#
#   1. the collision refusal runs FIRST, before anything is created, so a
#      pre-existing landing dataset is never touched and never adopted;
#   2. therefore a landing dataset present at the end of a failed attempt was
#      created by THIS run -- and this run destroys it, so a retry starts clean
#      instead of being stranded behind the refusal in (1);
#   3. cleanup destroys only what this run created. A dataset that existed before
#      the attempt is never a cleanup candidate, whatever the failure was;
#   4. if cleanup itself fails the run does not claim success, and names the exact
#      dataset the operator has to deal with.
#
# Acceptance is BOTH conditions, never one: the send/receive pipeline must succeed
# with its failure propagated, AND the restored snapshot's guid must equal the
# source's. A matching guid after a failed pipeline is not a restore, and a clean
# exit code with a different guid is not the data that was asked for.
# THE LANDING HALF OF A SAFE RESTORE, taken as arguments instead of derived.
#
# Split out on 2026-08-31 so that a second ADDRESS can reach the same engine.
# `--from-copy` names a copy location and a landing path directly, for the case
# the relationship records are gone -- the point of a backup is that it
# survives the loss of the thing that describes it. What must NOT be duplicated
# for that is any of the below: the collision refusal, the guid verification,
# the unique staging, the promotion by rename. A second copy of a proven
# destructive-adjacent path is how the two come to differ in the one respect
# that matters.
restore_safe_land() {   # <copy> <snapshot> <landing> <what the source WAS> <yes>
    local copy="$1" snap="$2" landing="$3" src="$4" yes="$5"

    # (1) COLLISION FIRST. Nothing has been created at this point, so a refusal
    # here leaves the system exactly as it was found.
    if zfs list -H -o name "$landing" >/dev/null 2>&1; then
        die "restore: '$landing' already exists. Refusing -- this command never overwrites and never picks a different name for you, because a restore that quietly lands somewhere adjacent is a restore nobody looks at again. Inspect it, then remove or rename it and re-run."
    fi

    echo
    echo "Safe restore (into the restore namespace -- production is NOT touched):"
    echo "  Copy:       ${copy}@${snap}"
    # B02 #74e (lab pve10 2026-12-02): restore from disk passes the copy as the source too;
    # "original path" then named the replica. Printed only when it is a different path.
    [ "$src" = "$copy" ] || echo "  Source:     $src   (original path -- NOT the target)"
    echo "  Lands in:   $landing"
    echo
    if [ "$yes" -ne 1 ]; then
        local ans
        read -rp "Restore? [y/N] " ans
        case "$ans" in t|T|tak|TAK|y|Y|yes|YES) ;; *) die "not confirmed -- nothing was created" ;; esac
    fi

    local src_guid; src_guid="$(zfs get -H -o value guid "${copy}@${snap}" 2>/dev/null)"
    [ -n "$src_guid" ] && [ "$src_guid" != "-" ] \
        || die "restore: could not read the guid of '${copy}@${snap}' -- refusing to start a restore whose result could not be verified"

    # REV-20260812-114 F1. The previous shape inferred ownership from time: the
    # collision check ran first, therefore anything present later was ours. That
    # is a TOCTOU, and the consequence was destructive -- if another actor created
    # the landing path between the check and the receive, the failure path would
    # have run `zfs destroy -r` on a dataset this run never made. Temporal
    # ordering is not an ownership proof.
    #
    # Ownership is now a FACT, not an inference. The receive lands in a staging
    # dataset whose name is unique to this attempt; nothing else can plausibly own
    # that name, so destroying it is always provably safe. Only after the guid is
    # verified is it promoted to the predictable public path with `zfs rename`,
    # which fails if the destination exists -- so a concurrent collision fails
    # closed through ZFS's own atomicity rather than through a check we performed
    # earlier and hoped was still true.
    #
    # The early collision check above is kept, but it is now only an ergonomic
    # short-circuit: it saves transferring gigabytes into a doomed attempt. It
    # proves nothing and nothing depends on it.
    local ns_root="${landing%%/*}/restore"
    local staging="${ns_root}/restore-staging-$$-$(date +%s)-${RANDOM}"
    local failure=""

    # Ancestors are created and then DELIBERATELY NOT removed. The previous cut
    # destroyed the scaffolding it had built, to keep a retry clean -- but with
    # staging a retry is clean anyway, and ancestor removal is precisely the case
    # where ownership cannot be proven. An empty dataset inside the restore
    # namespace is harmless and strands nothing; destroying one somebody else just
    # created is not. The safer choice now costs nothing, so it wins.
    zfs create -p "${landing%/*}" || die "restore: could not create the restore namespace '${landing%/*}' -- nothing was received, nothing was left behind"
    # AND THE STAGING NAMESPACE, which is a DIFFERENT path from the landing's
    # parent and was getting created by accident.
    #
    # Found on the lab, 2026-08-31: `--from-copy ... --onto hdd/odzysk0` failed
    # with `cannot open 'hdd/restore': dataset does not exist`. The line above
    # creates the LANDING's parent, and for a relationship-addressed restore the
    # landing sits INSIDE <pool>/restore/... -- so <pool>/restore came along as an
    # ancestor and nobody noticed it was never asked for. A landing anywhere else
    # has no such luck, and the failure lands after the preview and the
    # confirmation, at the receive.
    #
    # The suites could not see it: they stub the landing half, which is the right
    # boundary for what they test and the wrong one for a hidden coupling between
    # two paths that only looked like one.
    zfs create -p "$ns_root" || die "restore: could not create the staging namespace '$ns_root' -- nothing was received, nothing was left behind"

    if zfs list -H -o name "$staging" >/dev/null 2>&1; then
        die "restore: staging dataset '$staging' already exists, which should be impossible for a name unique to this attempt. Refusing rather than reusing it."
    fi

    # --with-history (owner 2026-10-15, point 4): not the point alone but every
    # snapshot of the copy UP TO it -- the oldest one full, then one -I increment
    # to the point. Without it, a recovered collector copy starts its history
    # (and its retention) from zero.
    local _hist_first="" _hist_n=1
    if [ "${RESTORE_WITH_HISTORY:-0}" -eq 1 ]; then
        local _hrows _pc
        _hrows="$(zfs list -H -p -t snapshot -o name,creation -s creation -d 1 "$copy" 2>/dev/null)"
        _pc="$(printf '%s\n' "$_hrows" | awk -F'\t' -v p="${copy}@${snap}" '$1 == p { print $2; exit }')"
        _hist_first="$(printf '%s\n' "$_hrows" | awk -F'\t' -v c="$_pc" '$2 ~ /^[0-9]+$/ && ($2+0) <= (c+0) { sub(/.*@/, "", $1); print $1; exit }')"
        _hist_n="$(printf '%s\n' "$_hrows" | awk -F'\t' -v c="$_pc" '$2 ~ /^[0-9]+$/ && ($2+0) <= (c+0)' | grep -c .)"
        [ -n "$_hist_first" ] || failure="could not list the history of '$copy' up to $snap"
    fi
    if [ -n "$failure" ]; then :
    elif [ -n "$_hist_first" ] && [ "$_hist_first" != "$snap" ]; then
        if ! zfs send "${copy}@${_hist_first}" | zfs recv -u "$staging"; then
            failure="the send/receive pipeline failed (the oldest snapshot, $_hist_first)"
        elif ! zfs send -I "${copy}@${_hist_first}" "${copy}@${snap}" | zfs recv -u "$staging"; then
            failure="the send/receive pipeline failed (the history from $_hist_first to $snap)"
        fi
    elif ! zfs send "${copy}@${snap}" | zfs recv -u "$staging"; then
        failure="the send/receive pipeline failed"
    fi

    if [ -z "$failure" ]; then
        local got_guid; got_guid="$(zfs get -H -o value guid "${staging}@${snap}" 2>/dev/null)"
        if [ -z "$got_guid" ] || [ "$got_guid" = "-" ]; then
            failure="the received snapshot has no readable guid"
        elif [ "$got_guid" != "$src_guid" ]; then
            failure="guid mismatch -- source $src_guid, received $got_guid; this is NOT the data that was asked for"
        fi
    fi

    # Promotion. `zfs rename` refuses an existing destination, so a landing path
    # that appeared while this attempt was running loses the race safely: we fail,
    # and the competing dataset is never touched, adopted, renamed around or
    # destroyed.
    if [ -z "$failure" ]; then
        if ! zfs rename "$staging" "$landing" 2>/dev/null; then
            failure="'$landing' appeared while this restore was running -- promotion refused. The other dataset was left exactly as it is"
        fi
    fi

    if [ -n "$failure" ]; then
        warn "restore FAILED: $failure"
        # The ONLY cleanup candidate is this attempt's own staging dataset. The
        # landing path is never a candidate, because after the race above we can
        # no longer prove we created it -- and that is the whole point of F1.
        case "$staging" in
            "$ns_root"/restore-staging-*) ;;
            *) die "restore: internal guard -- refusing to clean up '$staging', which is not this attempt's staging path under '$ns_root'." ;;
        esac
        if zfs list -H -o name "$staging" >/dev/null 2>&1; then
            if zfs destroy -r "$staging" 2>/dev/null; then
                die "restore failed ($failure). This attempt's staging dataset was removed; nothing else was touched, and re-running is clean."
            fi
            die "restore failed ($failure) AND this attempt's staging dataset could not be removed. '$staging' is still there and is NOT a valid restore -- remove it manually. Nothing at '$landing' was touched."
        fi
        die "restore failed ($failure). Nothing was left behind."
    fi

    echo
    echo "Restore OK."
    echo "  Created:    $landing"
    echo "  Snapshot:   ${landing}@${snap}"
    if [ "${RESTORE_WITH_HISTORY:-0}" -eq 1 ]; then
        echo "  History:    $_hist_n snapshot(s) of the copy, from ${_hist_first:-$snap} to $snap (--with-history)"
    else
        echo "  History:    the point only (no earlier snapshots; --with-history carries them too)"
    fi
    echo "  GUID:       $src_guid (matches the source -- verified, not assumed)"
    echo "  Overwrote:  nothing -- the target was free. To overwrite an existing one: --from-copy ... --overwrite or restore <relation>."
}

cmd_restore_safe() {   # <dataset> <snapshot> <config> <yes>
    local want_ds="$1" snap="$2" config="$3" yes="$4"
    [ -n "$want_ds" ] || die "restore: --snapshot needs --dataset=<source or copy> so there is no doubt which relationship is being restored"

    read_server_conf
    [ -n "$config" ] || config="${CRON_CONFIG:-}"
    [ -n "$config" ] || die "restore: no cron config known -- pass --config=FILE"
    [ -r "$config" ] || die "restore: cannot read $config"

    # Same derivation as the planner, deliberately: one idea of where copies live.
    local ds d s src="" copy=""
    for ds in $(sed -n -E 's/^\[dataset:(.+)\]$/\1/p' "$config" | tr ',' '\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$'); do
        d="$(installed_dataset_field "$config" "$ds" dst)"
        s="$(installed_dataset_field "$config" "$ds" src)"
        if [ -n "$d" ]; then
            if [ "$ds" = "$want_ds" ] || [ "${d}/${ds}" = "$want_ds" ]; then src="$ds"; copy="${d}/${ds}"; break; fi
        elif [ -n "$s" ]; then
            if [ "$ds" = "$want_ds" ] || [ "$s" = "$want_ds" ]; then src="${s#*:}"; copy="$ds"; break; fi
        fi
    done
    [ -n "$copy" ] || die "restore: '$want_ds' is not a source or a copy in $config -- run 'restore --plan' to see what is restorable"

    zfs list -H -o name -t snapshot -d 1 "$copy" 2>/dev/null | grep_q -Fx -- "${copy}@${snap}" \
        || die "restore: '${copy}@${snap}' does not exist. Run 'restore --plan --dataset=$want_ds' for the recovery points that actually exist."

    local landing; landing="$(restore_landing_path "$copy" "$src")"

    restore_safe_land "$copy" "$snap" "$landing" "$src" "$yes"
}

# ---------------------------------------------------------------------------
# `--from-copy`: recovering when the relationship records are GONE
#
# Every other address in this verb goes through a relationship name, and
# relationship names live in files on the collector. Lose those files and you
# have copies you cannot name -- which defeats the point of a backup, since a
# backup exists precisely to survive the loss of the thing that describes it.
# The second case is copies left behind by a machine that has been
# decommissioned: the relationship is gone on purpose, the data is not.
#
# A FLAG, NOT A SHAPE. It is tempting to accept a path in the first positional
# and infer that it is not a label. `hdd` is an equally good pool name and
# relationship name, and this project has already paid once for disambiguating
# by shape: `label:dataset` split a legal ZFS dataset name and is being retired
# for it. The flag says which is meant and cannot be misread.
#
# THIS FORM NEVER DESTROYS, and that is the whole safety argument in one line:
# destruction requires a grant, a grant requires a relationship, and a raw copy
# location has none -- there is nobody to publish consent, and no schedule to
# stand down either. The only remaining justification for destroying here would
# be "the operator is at the keyboard", which is exactly the argument that
# dismantles a consent model. Overwriting something means naming a relationship
# and going the ordinary way.
#
# So it lands in free space through restore_safe_land -- the same collision
# refusal, unique staging, guid verification and promotion-by-rename that the
# relationship-addressed safe restore has used since it was proven live on
# 2026-08-15. A new ADDRESS for a proven engine, not a second engine.
# The pairs of one --from-copy run (A-R7, A-R7b). Reads the caller's from/to/snaps/overwrite/yes.
# Each pair runs in a subshell and reports ITS OWN result: the subshell used to inherit the
# run's rc and `exit "$rc"`, so after the first failed pair every later one -- successful
# too -- was reported FAILED (audit stage 4, 2026-12-04). Returns 1 if any pair failed.
restore_fc_pairs() {
    local rc=0 _prc _r i
    local -a _pres=()
    for (( i=0; i<${#from[@]}; i++ )); do
      _prc=0
      (
        _r=0   # A-R7b: this pair's own result -- never the run's rc inherited from earlier pairs
        if [ "$overwrite" -eq 1 ]; then
            # NOTE THE ORDER. The engine's first argument is what gets
            # OVERWRITTEN and its second is what the data comes FROM -- the
            # opposite way round from this command's own reading, where
            # --from-copy is the source. Named rather than trusted to memory,
            # because getting it backwards here destroys the replica instead of
            # restoring from it.
            # The point chosen above (--snapshot, --at, or the newest) goes WITH the
            # pair: without it restore_replace_pair re-planned over every snapshot
            # and took the newest -- `--at 06:30` restored to 09:01, previewed a
            # 0 B loss and reported success (lab, pve9b usb9 replica, 2026-10-15).
            restore_replace_pair "${to[$i]}" "${from[$i]}" "$yes" \
                "replica -> copy (two datasets given directly)" "${snaps[$i]}" || _r=1
        else
            restore_safe_land "${from[$i]}" "${snaps[$i]}" "${to[$i]}" "${from[$i]}" 1 || _r=1
        fi
        exit "$_r"
      ) || _prc=$?
      if [ "$_prc" -eq 0 ]; then _pres+=("OK       ${from[$i]} -> ${to[$i]}")
      else rc=1; _pres+=("FAILED   ${from[$i]} -> ${to[$i]} (rc $_prc; the reason is above)"); fi
    done
    if [ "${#from[@]}" -gt 1 ]; then
        log 0 "restore --from-copy: per pair:"
        for (( i=0; i<${#_pres[@]}; i++ )); do log 0 "restore:   ${_pres[$i]}"; done
    fi
    return "$rc"
}

cmd_restore_from_copy() {   # <copy list> <onto list> <snapshot> <at epoch> <yes> <overwrite 0|1> <config>
    local copies="$1" ontos="$2" snapshot="$3" at_epoch="$4" yes="$5"
    # TWO ACTIONS, ONE ROUTE. Everything between here and the last loop --
    # splitting the lists, expanding children, resolving every pair before any of
    # them is touched -- is the same question whether the destination is free or
    # occupied. Only the collision rule and the final call differ, so this is a
    # mode rather than a second verb. A second verb would be a second copy of the
    # resolution, and the two would drift on the day one of them is fixed.
    local overwrite="${6:-0}" config="${7:-}"

    # --onto is MANDATORY here, unlike the relationship form. There, omitting the
    # destination means "back where it came from" and the record knows where that
    # was. A raw copy location carries no such record, so there is nothing to
    # fall back to and a default would be invented rather than recalled.
    [ -n "$ontos" ] || die "restore --from-copy: --onto is required. With a relationship, leaving the destination out means 'back where it came from' because the record says where that was; a copy location on its own carries no such record, so there is nothing to default to. Say: restore --from-copy <copy>[,<copy>...] --onto <dataset>[,<dataset>...]"

    local -a from=() to=()
    local item
    while IFS= read -r item; do
        [ -n "$item" ] || die "restore --from-copy: the copy list has an empty entry -- a stray comma. Position is what pairs it with a destination, so a hole would shift every pair after it."
        case "$item" in
            *@*|*:*) die "restore --from-copy: '$item' looks like a transport address (account@host:dataset). That is not part of the public restore surface (R-025): --from-copy names a copy on THIS pool. Nothing was read." ;;
        esac
        from+=("$item")
    done < <(printf '%s\n' "$copies" | tr ',' '\n')
    while IFS= read -r item; do
        [ -n "$item" ] || die "restore --from-copy: --onto has an empty entry -- a stray comma."
        case "$item" in
            *@*|*:*) die "restore --from-copy: destination '$item' looks like a transport address. A recovery onto ANOTHER machine goes through a relationship, which is what holds the key and can ask for a grant. Nothing was read." ;;
        esac
        to+=("$item")
    done < <(printf '%s\n' "$ontos" | tr ',' '\n')

    [ "${#from[@]}" -eq "${#to[@]}" ] \
        || die "restore --from-copy: ${#from[@]} copy location(s) and ${#to[@]} destination(s). They are read as PAIRS, in order, so the two lists have to be the same length."

    # ---- CHILDREN COME ALONG ------------------------------------------------
    #
    # Measured on the lab, 2026-08-31, on this function the hour it shipped:
    # `--from-copy <parent> --onto hdd/x` created ONE dataset and printed
    # "Odtworzenie OK" while the two disks under it were silently absent. A
    # success reported over an incomplete recovery is the worst thing this verb
    # can do, and it is the failure the relationship form already learned to
    # avoid on 2026-08-27 -- this address was written beside that lesson instead
    # of on top of it.
    #
    # ONE ENTRY PER DATASET, not one recursive stream. Same choice the
    # relationship form made, for the same measured reason: a recursive send
    # resolves the parent and can leave a child sitting behind the recovery point
    # untouched, with the engine exiting 0 over it. One entry per dataset makes
    # each its own question -- its own recovery point, its own collision check,
    # its own line in the preview.
    # xp: where each entry came from, in the operator's own numbering -- "3" for the third
    # pair given, "1+" for a child that position 1 brought along (lab 2026-12-06: a parent and
    # its child given as positions 1 and 2 were reported as "positions 3 and 4", indexes of
    # the expanded list nobody typed).
    local -a xf=() xt=() xp=() kids=()
    local k rel
    for (( i=0; i<${#from[@]}; i++ )); do
        xf+=("${from[$i]}"); xt+=("${to[$i]}"); xp+=("$((i + 1))")
        kids=()
        while IFS= read -r k; do
            [ -n "$k" ] || continue
            [ "$k" = "${from[$i]}" ] && continue
            kids+=("$k")
        done < <(zfs list -H -o name -r "${from[$i]}" 2>/dev/null)
        for k in ${kids[@]+"${kids[@]}"}; do
            rel="${k#"${from[$i]}"}"
            xf+=("$k"); xt+=("${to[$i]}${rel}"); xp+=("$((i + 1))+")
        done
    done
    from=("${xf[@]}"); to=("${xt[@]}")

    _fc_pos() { case "$1" in *+) printf 'under position %s (a child it brings along)' "${1%+}" ;; *) printf 'position %s' "$1" ;; esac; }
    local i j
    for (( i=0; i<${#to[@]}; i++ )); do
        for (( j=0; j<i; j++ )); do
            [ "${to[$i]}" != "${to[$j]}" ] \
                || die "restore --from-copy: --onto names '${to[$i]}' twice ($(_fc_pos "${xp[$j]}"), and $(_fc_pos "${xp[$i]}")). Two recoveries cannot land on one dataset."
            [ "${from[$i]}" != "${from[$j]}" ] \
                || die "restore --from-copy: '${from[$i]}' is given twice as a source ($(_fc_pos "${xp[$j]}"), and $(_fc_pos "${xp[$i]}")).$(case "${xp[$j]}${xp[$i]}" in *+*) printf ' A parent brings its children along: drop the child from the list.' ;; esac)"
        done
    done

    [ -z "$snapshot" ] || [ "${#from[@]}" -eq 1 ] \
        || die "restore --from-copy: --snapshot names ONE recovery point and this list has ${#from[@]} copies. Equal snapshot NAMES across datasets are not one atomic event, so a shared name would claim something untrue. Use --at, which resolves per dataset and says so, or restore them one at a time."

    # ---- EVERYTHING RESOLVES BEFORE ANYTHING LANDS -------------------------
    # Same discipline as the relation-level pre-flight: a run that is right about
    # three of a VM's disks and refuses on the fourth halfway through has left the
    # operator worse off than one that refused at the start.
    local -a snaps=() bad=()
    local c t rows row pick
    for (( i=0; i<${#from[@]}; i++ )); do
        c="${from[$i]}"; t="${to[$i]}"
        if ! zfs list -H -o name "$c" >/dev/null 2>&1; then
            bad+=("$c: there is no such dataset on this host"); snaps+=(""); continue
        fi
        if [ "$overwrite" -eq 1 ]; then
            # The destination MUST be there. Recovering a 10 TB collector copy by
            # landing a second one beside it needs 10 TB of free space and moves
            # every byte; the copy is already there and shares history with the
            # replica, so the honest operation is an increment or a rollback onto
            # it. That is the whole reason this mode exists, and a free
            # destination means the operator meant the other one.
            if ! zfs list -H -o name "$t" >/dev/null 2>&1; then
                bad+=("$t: --overwrite is for a destination that EXISTS and is to be written onto; this one is not there. Drop --overwrite and it will be created."); snaps+=(""); continue
            fi
        elif zfs list -H -o name "$t" >/dev/null 2>&1; then
            bad+=("$t: the destination already exists, and this form never overwrites -- inspect it, then remove or rename it, choose another --onto, or say --overwrite if you mean to write onto it"); snaps+=(""); continue
        fi
        rows="$(zfs list -H -p -t snapshot -o name,creation,guid -s creation -d 1 "$c" 2>/dev/null)"
        if [ -z "$rows" ]; then
            bad+=("$c: has no snapshot to restore from"); snaps+=(""); continue
        fi
        if [ -n "$snapshot" ]; then
            if printf '%s\n' "$rows" | cut -f1 | grep_q -Fx -- "${c}@${snapshot}"; then
                snaps+=("$snapshot")
            else
                bad+=("${c}@${snapshot}: no such snapshot on that copy"); snaps+=("")
            fi
        elif [ -n "$at_epoch" ]; then
            # By ZFS `creation`, never by the name -- the name is a story the
            # dataset tells about itself, and the two are measured to disagree.
            if row="$(restore_at_pick "$at_epoch" "$rows")"; then
                pick="$(printf '%s' "$row" | cut -f1)"
                snaps+=("${pick#*@}")
            else
                case "$?" in
                    2) bad+=("$c: two snapshots share the newest creation time at or before --at, so the recovery point is a tie and the NAME is not a tie-breaker") ;;
                    *) bad+=("$c: nothing on it was captured at or before --at") ;;
                esac
                snaps+=("")
            fi
        else
            # THE SAME PICKER AS --at, with the ceiling raised, and NOT `tail -1`.
            # Taking the last row resolves by LIST ORDER, which is precisely the
            # hole REV-20260814-121 closed on the other default: `creation` is
            # the axis, and a shared maximum must REFUSE and name the tied
            # candidates rather than let whichever row `zfs list` printed last
            # decide what gets created. Reintroducing it here was caught by a
            # stub that returns its rows unsorted -- which is why it returns them
            # unsorted.
            if row="$(restore_at_pick 99999999999 "$rows")"; then
                pick="$(printf '%s' "$row" | cut -f1)"
                snaps+=("${pick#*@}")
            else
                case "$?" in
                    2) bad+=("$c: two snapshots share the newest creation time, so the newest recovery point is a tie -- the NAME is not a tie-breaker. Name one with --snapshot.") ;;
                    *) bad+=("$c: no usable snapshot -- none of its rows carried a readable creation time") ;;
                esac
                snaps+=("")
            fi
        fi
    done

    # A-R6 (audit 2026-12-04): --overwrite rolls back and receives into each destination,
    # and restore_live_guard -- the running system, a busy file system, a running guest's
    # disk -- was asked only on the relationship-addressed path (restore_one). Asked here
    # for every pair, before the question and before anything is touched. The destination
    # of this form is usually a collector COPY of a guest disk whose guest lives on another
    # host: "no such guest here" is then the normal case, not a reason to refuse
    # (RESTORE_GUARD_COPY_DEST); a guest running here, or one a cluster node owns (a pvesr
    # replica target), is still refused.
    if [ "$overwrite" -eq 1 ]; then
        local _lgi _lgr
        for (( _lgi=0; _lgi<${#to[@]}; _lgi++ )); do
            _lgr=0
            RESTORE_GUARD_COPY_DEST=1 restore_live_guard "${to[$_lgi]}" replace || _lgr=$?
            [ "$_lgr" -eq 0 ] || bad+=("${to[$_lgi]}: ${RESTORE_ONE_VERDICT:-refused by the live-dataset guard}")
        done
    fi

    if [ "${#bad[@]}" -gt 0 ]; then
        log 0 "restore --from-copy: REFUSED before anything was created -- ${#bad[@]} of ${#from[@]} pair(s) cannot be restored:"
        for (( i=0; i<${#bad[@]}; i++ )); do log 0 "restore:   UNFIT    ${bad[$i]}"; done
        log 0 "restore: nothing was created. This list is complete, not the first entry."
        return 2
    fi

    # ---- WHO OWNS THE DESTINATION -----------------------------------------
    #
    # The SOURCE has no relationship -- that is the whole point of this address,
    # and a replica on a disk in a drawer is not in anybody's records. The
    # DESTINATION usually does: it is a collector copy, and the pull writes to
    # it. Two things follow and neither is optional.
    #
    # THE SCHEDULE HAS TO STAND DOWN. Restoring a copy while the pull is writing
    # to the same dataset is two writers on one target, and the pull would then
    # extend a lineage this run is in the middle of rewinding. The pause is
    # keyed by relationship label, and the label is discoverable from the
    # destination even though the source has none.
    #
    # AND AN ATOMIC RELATIONSHIP IS STILL ATOMIC. Recovering one dataset of a
    # subtree that was captured as one point in time silently turns a
    # point-in-time recovery into a per-dataset one. The relationship-addressed
    # engine refuses that from the config; handing it two paths must not be a way
    # around the refusal, so it is asked here, from the side that knows.
    if [ "$overwrite" -eq 1 ]; then
        local _cfg="$config"
        [ -n "$_cfg" ] || _cfg="${CRON_CONFIG:-}"
        local -a _labels=()
        local _sec _cp _knd _cns _lbl _t _seen _l
        for (( i=0; i<${#to[@]}; i++ )); do
            _t="${to[$i]}"
            [ -n "$_cfg" ] && [ -r "$_cfg" ] || continue
            while IFS="$(printf '\t')" read -r _sec _cp _knd _cns; do
                # THE SECTION OR ANYTHING UNDER IT. A recursive relationship
                # names its ROOT in the config -- `.../hdd/labsrc` -- while the
                # datasets actually restored are its children. Measured on the
                # lab, 2026-08-31, minutes after this block shipped: recovering
                # `.../labsrc/vm-900-disk-0` reported "no installed relationship
                # claims these destinations" and took no pause, while the pull
                # that writes to it was live the whole time. Exact equality
                # answers a narrower question than the one being asked.
                case "$_t" in
                    "$_cp"|"$_cp"/*) ;;
                    *) continue ;;
                esac
                [ "$_cns" != atomic ] || die "restore --overwrite: '$_t' belongs to an ATOMIC relationship in $_cfg -- a subtree captured as ONE point in time. Recovering one dataset of it turns that into a per-dataset recovery, which is the confusion the whole atomic setting exists to prevent. Handing two paths in is not a way around that refusal. Nothing was changed."
                # WHICH COLUMN IS THE CONFIG SECTION depends on the direction,
                # and that asymmetry is restore_relations' own: for a remote PULL
                # it prints the source first and the copy second, for a local
                # push the other way round. The `[dataset:...]` section is the
                # copy for a pull and the source for a push -- so ask for both
                # rather than picking one and being right half the time.
                #
                # Measured on the lab, 2026-08-31: taking the first column always
                # meant looking up a section named `zfsbackup-pve9@host:ds`,
                # which no config has. The lookup came back empty, no label was
                # collected, and the run announced that no relationship claimed
                # the destination -- with the pull writing to it. The subtree fix
                # one commit earlier was correct and made no difference, because
                # this line threw the answer away afterwards.
                _lbl="$(installed_dataset_field "$_cfg" "$_cp" pair_label 2>/dev/null)"
                [ -n "$_lbl" ] || _lbl="$(installed_dataset_field "$_cfg" "$_sec" pair_label 2>/dev/null)"
                [ -n "$_lbl" ] || continue
                _seen=0
                for _l in ${_labels[@]+"${_labels[@]}"}; do [ "$_l" = "$_lbl" ] && _seen=1; done
                [ "$_seen" -eq 1 ] || _labels+=("$_lbl")
            done <<< "$(restore_relations "$_cfg")"
        done
        if [ "${#_labels[@]}" -gt 1 ]; then
            die "restore --overwrite: the destinations belong to ${#_labels[@]} different relationships (${_labels[*]}). Each has its own schedule to stand down, and standing down the wrong one leaves a pull writing into a dataset this run is rewinding. Name them one relationship at a time. Nothing was changed."
        fi
        if [ "${#_labels[@]}" -eq 1 ]; then
            RESTORE_RELATION_LABEL="${_labels[0]}"
            restore_pause_take "$RESTORE_RELATION_LABEL" \
                || die "restore --overwrite: '${_labels[0]}' owns these datasets and its schedule could not be stood down (above). NOTHING was attempted."
        else
            log 0 "restore --overwrite: no installed relationship claims these destinations, so there is no schedule to stand down. If something else writes to them, stop it first -- this run cannot know about it."
        fi
    fi

    echo
    echo "Restore from a COPY (no relation record) -- nothing has been changed yet."
    if [ "$overwrite" -eq 1 ]; then
        echo "  --overwrite: the targets BELOW ALREADY EXIST and will be overwritten. Each of them"
        echo "  gets its own preview of what is lost and its own question, before anything is gone."
    else
        echo "  Without --overwrite nothing is overwritten: every target must be free, otherwise it is refused."
    fi
    for (( i=0; i<${#from[@]}; i++ )); do
        printf '  %s@%s  ->  %s\n' "${from[$i]}" "${snaps[$i]}" "${to[$i]}"
    done
    echo
    if [ "$yes" -ne 1 ]; then
        local ans
        read -rp "Restore? [y/N] " ans
        case "$ans" in t|T|tak|TAK|y|Y|yes|YES) ;; *) die "not confirmed -- nothing was created" ;; esac
    fi

    # THE MEDIUM'S KEY (owner 2026-10-15: "wpisz klucz lub wskaż plik"). Measured on
    # pve9b: the media gate imports an encrypted replica but does not load its key,
    # so the transfer died on "dataset key must be loaded". Before anything runs.
    local _ki _kroot
    RESTORE_KEYS_LOADED=()
    for (( _ki=0; _ki<${#from[@]}; _ki++ )); do
        if ! restore_copy_key_ready "${from[$_ki]}"; then
            for _kroot in ${RESTORE_KEYS_LOADED[@]+"${RESTORE_KEYS_LOADED[@]}"}; do zfs unload-key "$_kroot" 2>/dev/null || :; done
            die "restore --from-copy: the key of '${from[$_ki]}' is not loaded and could not be (no key file on this host, and none given or the one given did not work) -- nothing was changed. Give it with --key-file=PATH, or answer the question with the key or a key file."
        fi
    done

    # The landing half is the SAME engine the relationship-addressed safe restore
    # uses. The confirmation is passed as already taken: the one question above
    # covers the whole list, which is the point of taking a list at all.
    # A-R7 (audit 2026-12-04): the helpers below end with `die` (exit), so the first pair
    # that failed ended the whole run -- the next pairs were never tried, no per-pair
    # report, and the keys this run loaded stayed loaded. Owner's rule (GRANT-AND-MODES
    # 140-143): continue and report. Each pair runs in a subshell, like restore_one_isolated.
    local rc=0
    restore_fc_pairs || rc=1
    # Only the keys THIS run loaded go back; one an operator loaded stays.
    for _kroot in ${RESTORE_KEYS_LOADED[@]+"${RESTORE_KEYS_LOADED[@]}"}; do
        zfs unload-key "$_kroot" 2>/dev/null && log 1 "restore: key of $_kroot unloaded again (this run loaded it)"
    done
    return "$rc"
}

# restore_copy_key_ready <copy dataset> -> 0 the data can be read (not encrypted,
# or its key is loaded now), 1 no key. In order: the key file this host keeps for
# the medium (prepare-media writes it; the dataset's keylocation names it -- what
# the replica run loads), then --key-file, then a question that takes the key
# itself or a path to a file holding it.
RESTORE_KEYS_LOADED=()
restore_copy_key_ready() {
    local ds="$1" ks root loc kf ans
    ks="$(zfs get -H -o value keystatus "$ds" 2>/dev/null)"
    case "$ks" in available|-|"") return 0 ;; esac
    root="$(zfs get -H -o value encryptionroot "$ds" 2>/dev/null)"
    [ -n "$root" ] && [ "$root" != - ] || return 1
    loc="$(zfs get -H -o value keylocation "$root" 2>/dev/null)"
    case "$loc" in
        file://*) kf="${loc#file://}"
                  if [ -r "$kf" ] && zfs load-key "$root" 2>/dev/null; then
                      log 0 "restore: key of $root loaded from $kf (the medium's key file on this host)"
                      RESTORE_KEYS_LOADED+=("$root"); return 0
                  fi ;;
    esac
    if [ -n "${RESTORE_KEY_FILE:-}" ]; then
        [ -r "$RESTORE_KEY_FILE" ] || { log 0 "restore: --key-file '$RESTORE_KEY_FILE' cannot be read"; return 1; }
        kf="$RESTORE_KEY_FILE"; case "$kf" in /*) ;; *) kf="$PWD/$kf" ;; esac   # file:// wants an absolute path
        zfs load-key -L "file://$kf" "$root" || { log 0 "restore: the key in '$RESTORE_KEY_FILE' did not open $root"; return 1; }
        log 0 "restore: key of $root loaded from --key-file"
        RESTORE_KEYS_LOADED+=("$root"); return 0
    fi
    # -s: a typed key is a secret and is not echoed.
    read -rsp "The medium's key ($root) is not loaded. Type the key or give the path of a key file: " ans || ans=""
    echo >&2
    [ -n "$ans" ] || return 1
    # #32 (lab pve10 2026-11-30): a key file path with a typo went to ZFS as the key itself and
    # came back "Hex key too short (expected 64)". A hex or raw key has no '/', so such an
    # answer is a path that does not exist: say that, and try nothing.
    case "$ans" in
        */*) if [ ! -f "$ans" ] && [ "$(zfs get -H -o value keyformat "$root" 2>/dev/null)" != passphrase ]; then
                 # Not echoed: a typed secret with a '/' would land in the log.
                 log 0 "restore: the answer looks like a key-file path, and there is no such file on this host -- nothing was tried"
                 return 1
             fi ;;
        *)   if [ ! -f "$ans" ] && [ "$(zfs get -H -o value keyformat "$root" 2>/dev/null)" = hex ]; then
                 [[ "$ans" =~ ^[0-9a-fA-F]{64}$ ]] \
                     || { log 0 "restore: a hex key is 64 hex digits, and there is no key file of that name here -- nothing was tried"; return 1; }
             fi ;;
    esac
    if [ -f "$ans" ]; then
        case "$ans" in /*) ;; *) ans="$PWD/$ans" ;; esac   # file:// wants an absolute path
        zfs load-key -L "file://$ans" "$root" || { log 0 "restore: the key file given did not open $root"; return 1; }
    else
        printf '%s\n' "$ans" | zfs load-key -L prompt "$root" || { log 0 "restore: the key typed did not open $root"; return 1; }
    fi
    log 0 "restore: key of $root loaded"
    RESTORE_KEYS_LOADED+=("$root")
    return 0
}

restore_landing_path() {   # <copy dataset> <original source> -> landing path
    # Derived, predictable, and deliberately NOT the original path: a safe restore
    # must never be able to overwrite production by default. It lands beside the
    # copy, under a fixed `restore` namespace, carrying the source path so an
    # operator can see at a glance what it is.
    # The FULL source path is kept, pool included. Stripping the pool collapsed
    # rpool/data and tank/data onto one landing path -- two different recoveries
    # racing for the same destination, and the second one refused for a reason
    # that would look like a bug. Caught by reading the derivation's output, not
    # by a test, which is why the suite now pins it.
    local copy="$1" src="$2"
    printf '%s/restore/%s\n' "${copy%%/*}" "$src"
}

# Phase 7 -- the DEFAULT recovery strategy, computed and shown, never executed here.
#
# The Owner's default recovery intent (OWNER-RECOVERY-DEFAULT-POLICY-2026-08-12) is
# "restore the LATEST valid backup recovery point back into the ORIGINAL source
# path", and the operator is explicitly not supposed to choose ZFS transport
# mechanics. Something therefore has to decide between incremental and full, and
# that decision has to be visible BEFORE anything destructive exists to run it --
# which is what this does. Read-only: `zfs list` only, no writes, no verb.
#
# The base is proven by GUID, never by name: policy step 2 says so, and the
# measured reason is the same one that governs consistency -- one snapsend run
# names every dataset from a single clock read, so equal names across datasets
# prove nothing about identity.
# Prints the strategy, and publishes it as facts for a caller that has to ACT on
# it rather than show it. The destructive verb reads these instead of re-deriving
# the same answer, so the preview an operator confirms and the decision the code
# takes cannot drift apart -- they are the same computation, run once.
RESTORE_STRATEGY=""      # remote | full-absent | full-live | increment | rollback | discard-live | unproven
RESTORE_BASE_GUID=""     # the GUID-proven common base, empty when there is none
RESTORE_TARGET_SNAP=""   # the recovery point: the backup's latest snapshot, bare name
RESTORE_TARGET_GUID=""
RESTORE_BLOCKERS=""      # source snapshots newer than the base, full names, one per line
RESTORE_BLOCK_BOOKMARKS="" # source BOOKMARKS newer than the base, full names, one per line
RESTORE_COPY_BASE_SNAP="" # the base snapshot on the COPY (full name), the increment's `from`
RESTORE_SRC_BASE_SNAP=""  # the base snapshot on the SOURCE (full name), the rollback target
RESTORE_SRC_BASE_TXG=""   # its createtxg -- the ONE order `zfs rollback` itself uses
RESTORE_SET_STATE=unproven # ok once the complete newer-than-base set is proven
restore_plan_strategy() {   # <copy dataset> <original source> <copy snapshot rows> [point label]
    local copy="$1" srcpath="$2" snaps="$3"
    # $4 exists because the heading below used to state a POLICY, and under --at
    # that policy is not the one in force. A preview that classifies the right
    # snapshot under a caption naming a different rule is still telling the
    # operator something untrue.
    local point_label="${4:-default policy: NEWEST -> original path}"
    RESTORE_STRATEGY=""; RESTORE_BASE_GUID=""; RESTORE_TARGET_SNAP=""
    RESTORE_TARGET_GUID=""; RESTORE_BLOCKERS=""; RESTORE_BLOCK_BOOKMARKS=""
    RESTORE_COPY_BASE_SNAP=""; RESTORE_SRC_BASE_SNAP=""; RESTORE_SRC_BASE_TXG=""
    RESTORE_SET_STATE=unproven

    # A pull relationship's original source lives on another host. Determining its
    # strategy needs that host, which is an SSH read this read-only slice does not
    # take. Say so rather than implying the local answer applies.
    case "$srcpath" in
        *:*) echo "  Strategy:   (source '$srcpath' is REMOTE -- working out the strategy needs a query to that host; this slice does not do that)"
             RESTORE_STRATEGY=remote
             return 0 ;;
    esac

    # REV-121: the DEFAULT recovery point is the newest capture time, and "newest"
    # has to be a fact rather than a list position.
    #
    # `creation` stays the axis on purpose. It is the operator-meaningful thing --
    # when this data was captured -- and the owner's policy is written in those
    # terms. `createtxg` is not a substitute: on a backup copy every snapshot
    # arrived by receive, so local transaction order is ARRIVAL order, and silently
    # switching to it would change the policy from "latest capture" to "last
    # delivered" without anyone deciding that.
    #
    # What changes is what happens when the axis does not decide. `creation` has
    # one-second resolution and this project has now measured duplicates on real
    # hosts, so `tail -1` over that ordering answers "which equal row did ZFS print
    # last", which is not an administrator's intent. When the maximum is shared,
    # the verb refuses and names the candidates instead of picking one -- the same
    # fail-closed direction the rest of this path takes: where the program cannot
    # derive the intent, it must not invent one.
    local maxc tied ntied latest latest_guid
    maxc="$(printf '%s\n' "$snaps" | awk -F'\t' 'NF>=3 && $2 ~ /^[0-9]+$/ {if(($2+0)>(m+0)) m=$2} END{print m+0}')"
    tied="$(printf '%s\n' "$snaps" | awk -F'\t' -v m="$maxc" 'NF>=3 && $2 ~ /^[0-9]+$/ && ($2+0)==(m+0){print $1"\t"$3}')"
    ntied="$(printf '%s\n' "$tied" | grep -c .)"
    if [ "$ntied" -ne 1 ]; then
        RESTORE_STRATEGY=ambiguous
        echo "  Target point: AMBIGUOUS -- not choosing."
        if [ "$ntied" -eq 0 ]; then
            echo "    No snapshot of the copy '$copy' has a readable creation time, so there is"
            echo "    nothing to pick the newest point from."
        else
            echo "    $ntied snapshots of the copy share the same creation time (creation=$maxc):"
            printf '%s\n' "$tied" | while IFS="$(printf '\t')" read -r tn tg; do
                [ -n "$tn" ] && echo "      ${tn#*@}  guid=$tg"
            done
            echo "    'creation' has a resolution of one second, so which of them is the"
            echo "    NEWEST follows from nothing but the accidental order of the list. A choice"
            echo "    guessed here would set the point the source is rolled back to, so it"
            echo "    is not guessed. Settle it on the copy side or name the point explicitly."
        fi
        return 0
    fi
    latest="${tied%%	*}"
    latest_guid="${tied##*	}"
    RESTORE_TARGET_SNAP="${latest#*@}"; RESTORE_TARGET_GUID="$latest_guid"
    echo "  Target point ($point_label):"
    echo "    ${latest#*@}  guid=$latest_guid"

    if ! zfs list -H -o name "$srcpath" >/dev/null 2>&1; then
        RESTORE_STRATEGY=full-absent
        echo "  Strategy:   FULL -- source '$srcpath' does not exist, so there is nothing to destroy"
        echo "              and nothing to increment from. The restore creates it from scratch."
        return 0
    fi

    # The common base is the NEWEST backup snapshot whose guid also exists on the
    # source. Everything on the source newer than it is what blocks an incremental
    # receive -- and is exactly what the destructive step would have to remove.
    local srcguids base_snap="" base_guid="" sguid
    srcguids="$(zfs list -H -p -t snapshot -o guid -d 1 "$srcpath" 2>/dev/null)"
    local sname screat sg
    while IFS=$'\t' read -r sname screat sg; do
        [ -n "$sg" ] || continue
        printf '%s\n' "$srcguids" | grep_q -xF -- "$sg" && { base_snap="$sname"; base_guid="$sg"; }
    done <<< "$snaps"

    if [ -z "$base_guid" ]; then
        RESTORE_STRATEGY=full-live
        echo "  Strategy:   FULL onto an EXISTING source -- no snapshot of the copy has a guid"
        echo "              present on '$srcpath'. There is NO common base, so an increment is"
        echo "              impossible, and a full restore would replace the live source. This is"
        echo "              a destructive operation (relation form of restore, replace mode)."
        return 0
    fi

    RESTORE_BASE_GUID="$base_guid"
    # The destructive step must ACT on this base, not re-derive it. Publish both
    # sides as facts: the COPY's base snapshot is the increment's `from`; the
    # SOURCE's base snapshot (found by the SAME guid, never by name) is the
    # rollback target. Resolving them here rather than in the executor is what
    # keeps the loss set the operator confirmed and the command the code runs the
    # one same computation.
    RESTORE_COPY_BASE_SNAP="$base_snap"
    # REV-120 F2: the base is resolved by guid, and its `createtxg` comes back with
    # it. Everything downstream -- the loss set, the pre-destruction revalidation and
    # the final acceptance test -- is anchored on that number rather than on position
    # in a list sorted by `creation`. Two snapshots of one dataset cannot share a
    # createtxg (ZFS refuses to make two in one transaction group), while `creation`
    # is a wall-clock second that the project has repeatedly measured as duplicated.
    # It is also the exact order `zfs rollback` uses internally to decide what it
    # destroys, so the set this code approves and the set ZFS acts on are computed
    # from the same fact.
    #
    # Exactly one row may carry the base guid. Zero means the base vanished between
    # two reads; more than one is impossible on a healthy pool -- either way the
    # answer is "unproven", never "pick the first".
    local srcbase
    srcbase="$(zfs list -H -p -t snapshot -o name,guid,createtxg -d 1 "$srcpath" 2>/dev/null \
               | awk -F'\t' -v g="$base_guid" '($2 "")==(g "") {print $1"\t"$3}')"  # text: 64-bit GUIDs (REV-20261128-B01 F1)
    if [ "$(printf '%s\n' "$srcbase" | grep -c .)" -eq 1 ]; then
        RESTORE_SRC_BASE_SNAP="${srcbase%%	*}"
        RESTORE_SRC_BASE_TXG="${srcbase##*	}"
    fi
    echo "  Common base (proven by GUID, not by name):"
    echo "    ${base_snap#*@}  guid=$base_guid"

    # What stands in the way, named precisely. Two different kinds of source-side
    # state can be destroyed by a recovery, and the preview has to know both before
    # it picks a verdict:
    #
    #   1. snapshots newer than the common base -- a set, named individually below;
    #   2. writes made after the source's newest snapshot, which live in no snapshot
    #      at all and are therefore invisible to (1).
    #
    # This is computed BEFORE deciding the strategy, and the live lab is why. An
    # earlier cut checked base==latest first and reported "nothing to do" for a
    # source carrying two snapshots NEWER than the backup's latest point. That was
    # wrong: the requested end state is the source AT that point, and a source that
    # has moved past it is not in that state. No data needs transferring, but the
    # source still has to be rolled back -- which is destructive, and calling it
    # "nothing to do" would have hidden exactly the destruction the operator must
    # approve.
    # REV-120 F1/F2: the set is derived by createtxg comparison, and it covers
    # BOOKMARKS as well as snapshots.
    #
    # Two defects lived in the previous derivation, and both are the same mistake
    # made about different objects:
    #
    #   * it walked a list sorted by `creation` and took everything positioned after
    #     the base. Equal creation seconds are real here, so a genuinely newer
    #     snapshot could sort BEFORE the base and never enter the loss set -- while
    #     `zfs rollback -r`, which compares createtxg, would destroy it anyway.
    #   * it never looked at bookmarks at all. `zfs rollback -r` destroys newer
    #     bookmarks too: its check and its destroy pass both iterate snapshots AND
    #     bookmarks. Measured on pve0 (zfs-2.1.9): rolling back to @s1 with #bm1/#bm2/
    #     #bm3 present left only #bm1, the one whose createtxg equals the base's.
    #     A bookmark holds no bytes, so its loss never showed up in the byte total --
    #     but it is the anchor for a future incremental send, and destroying one under
    #     an approval that never mentioned it is exactly the widening REV-119's
    #     confirmation boundary exists to forbid.
    #
    # A listing that fails leaves the set UNPROVEN rather than empty. "I could not
    # read it" and "there is nothing there" are the same value in a shell variable
    # and opposite facts to an operator about to destroy data.
    local blockers="" bookmarks="" setstate=ok snaprows bmrows
    if [ -n "$RESTORE_SRC_BASE_TXG" ]; then
        snaprows="$(zfs list -H -p -t snapshot -o name,createtxg -d 1 "$srcpath" 2>/dev/null)" || setstate=unproven
        bmrows="$(zfs list -H -p -t bookmark -o name,createtxg -d 1 "$srcpath" 2>/dev/null)"  || setstate=unproven
        blockers="$(printf '%s\n' "$snaprows" | awk -F'\t' -v t="$RESTORE_SRC_BASE_TXG" 'NF>=2 && ($2+0)>(t+0){print $1}')"
        bookmarks="$(printf '%s\n' "$bmrows"  | awk -F'\t' -v t="$RESTORE_SRC_BASE_TXG" 'NF>=2 && ($2+0)>(t+0){print $1}')"
    else
        setstate=unproven
    fi
    RESTORE_BLOCKERS="$blockers"
    RESTORE_BLOCK_BOOKMARKS="$bookmarks"
    RESTORE_SET_STATE="$setstate"

    # Kind (2): live, unsnapshotted state. `written` is ZFS's own accounting of the
    # space written to the dataset since its most recent snapshot, so this is a
    # native ZFS fact and not a second state authority invented here. A source can
    # sit exactly on the common base, carry no newer snapshot whatsoever, and still
    # hold writes that a destructive recovery would discard; the snapshot set above
    # cannot see them.
    #
    # Measured limitation, pve1 / zfs-2.1.9: `written` reflects the last COMMITTED
    # txg. 4 MiB written to a lab dataset still read written=0 -- through a
    # sync(1) -- until the txg landed (that pool commits roughly once a minute, not
    # the 5s default). Forcing a commit to close the window was rejected: `zpool
    # sync` is a pool-wide write and this verb advertises itself as read-only.
    #
    # REV-118 F1 residual draws the consequence I had stopped one step short of:
    # if written=0 can be stale, then written=0 PROVES NOTHING about the current
    # state, and a no-op verdict resting on it is a guess wearing a fact's clothes.
    # So there are only two honest classes here -- proven dirty, and unproven --
    # and both an accounted-zero and a failed read fall in the second. The verb
    # therefore has no no-op answer at all: it can say "nothing is accounted", never
    # "nothing is there". Closing the gap needs a fact this read cannot supply
    # (the pool's open-txg dirty accounting via kstat would, at the cost of a
    # Linux/OpenZFS-specific assumption); until one is chosen, conservative is the
    # only defensible direction.
    local live_written live_state
    live_written="$(zfs get -Hp -o value written "$srcpath" 2>/dev/null)"
    case "$live_written" in
        ''|*[!0-9]*) live_state=unreadable  ;;
        0)           live_state=unaccounted ;;
        *)           live_state=dirty       ;;
    esac

    if [ "$base_guid" = "$latest_guid" ]; then
        if [ -z "$blockers" ] && [ "$live_state" = dirty ]; then
            RESTORE_STRATEGY=discard-live
            echo "  Strategy:   DISCARD LIVE CHANGES, no transfer -- the source stands on the requested"
            echo "              point and has no newer snapshots, but data was written after it."
            echo "              Going back to the requested state means losing that data. Nothing is transferred."
        elif [ -z "$blockers" ]; then
            RESTORE_STRATEGY=unproven
            echo "  Strategy:   SOURCE STATE UNPROVEN, treated as potentially DESTRUCTIVE"
            echo "              -- the source stands on the requested point and has no newer snapshots, but"
            echo "              the current live state cannot be proven here (detail below)."
            echo "              'Nothing to do' would be an answer on faith, so there is none."
        else
            RESTORE_STRATEGY=rollback
            echo "  Strategy:   ROLLBACK ONLY, no transfer -- the source ALREADY HAS the newest point of the copy,"
            echo "              but has moved past it. To return to the requested state, the snapshots"
            echo "              of the source below must go. Nothing is transferred."
        fi
    else
        RESTORE_STRATEGY=increment
        echo "  Strategy:   INCREMENT from the common base to the newest point."
    fi

    if [ -n "$blockers" ]; then
        echo "  BLOCKING / TO BE REMOVED (source snapshots NEWER than the common base):"
        printf '%s\n' "$blockers" | sed 's/.*@/    /'
    fi
    if [ -n "$bookmarks" ]; then
        echo "  BLOCKING / TO BE REMOVED (source BOOKMARKS NEWER than the common base):"
        printf '%s\n' "$bookmarks" | sed 's/.*#/    /'
        echo "  A bookmark takes no space, so it does not show in the bytes -- but it is NEWER than"
        echo "  the target point, so the restore must remove it (while it exists, ZFS refuses"
        echo "  to roll the source back). A bookmark is the anchor of a future incremental"
        echo "  send, so losing it is as irreversible as losing a snapshot."
    fi
    if [ -n "$blockers" ] || [ -n "$bookmarks" ]; then
        echo "  This is a DESTRUCTIVE operation for the source objects above and needs explicit"
        echo "  confirmation. The relation form runs it: restore <relation> [--at=...]."
    fi
    if [ "$setstate" != ok ]; then
        echo "  LOSS SET UNPROVEN: could not establish the full list of source snapshots and"
        echo "  bookmarks newer than the common base. The list above may be INCOMPLETE;"
        echo "  a destructive operation on this state is not acceptable."
    fi

    case "$live_state" in
        dirty)
            echo "  LIVE CHANGES AFTER THE SOURCE'S LAST SNAPSHOT: ZFS accounts written=$live_written B"
            echo "  written on '$srcpath' after its newest snapshot. This data is in NO"
            echo "  snapshot, so it cannot be recovered afterwards -- the destructive restore"
            echo "  DISCARDS it. This state alone makes the operation destructive, even"
            echo "  if no snapshot blocked." ;;
        unreadable)
            echo "  LIVE STATE UNPROVEN: reading the 'written' property of '$srcpath' gave"
            echo "  no number. I do NOT claim nothing blocks -- treat the operation as destructive"
            echo "  until the live state is confirmed." ;;
        unaccounted)
            echo "  LIVE STATE UNPROVEN: ZFS accounts no changes written after the"
            echo "  source's last snapshot (written=0)."
            echo "  This is NOT proof of the current state: 'written' shows the last COMMITTED"
            echo "  txg. Measured (pve1, zfs-2.1.9): 4 MiB written and pushed through"
            echo "  sync(1) still showed written=0 until the txg committed -- on that pool about a"
            echo "  minute later. A write from a moment ago is therefore invisible to this read."
            echo "  Before a destructive operation, confirm the source is idle." ;;
    esac
}

# Every backup relationship the installed CONFIG describes, one per line:
#
#   <original source> <TAB> <copy location> <TAB> <kind> <TAB> <consistency>
#
# One authority, because there are now two callers. `--plan` builds its table from
# this and the destructive path resolves a single dataset through it; a second copy of the
# derivation would be a second idea of where a backup lives, and the destructive
# verb is the last place that should disagree with the preview.
# THE MACHINE OF A TRANSPORT ADDRESS, by the engines' own rule (REV-20261017-153).
# The supported forms are `[user@]host:dataset` -- the user is OPTIONAL (gen-cron
# src/dst, snapsend's dst, delsnaps/snapget parse_remote: remote when there is a
# ':' and nothing before it looks like a path) -- and snapsend's sync dst, a bare
# `user@host` with no path. The first version of the local/remote branches below
# tested `*@*:*` only, so `src = pve9:hdd/home` read as LOCAL and a beside-restore
# was given a collector path. One classifier, used everywhere a copy, a source or
# a destination is told local from remote.
#
# restore_addr_machine <address> -> prints `[user@]host`, rc 0 when remote; rc 1 local.
# restore_addr_host <address>    -> prints the HOST only (the account dropped, so
#                                   `pve9` and `root@pve9` are one machine); rc 1 local.
restore_addr_machine() {
    local a="$1" m="${1%%:*}"
    if [[ "$a" == *:* && -n "$m" && "$m" != */* ]]; then printf '%s' "$m"; return 0; fi
    if [[ "$a" == *@* && "$a" != *:* && "$a" != */* ]]; then printf '%s' "$a"; return 0; fi
    return 1
}
restore_addr_host() {
    local m; m="$(restore_addr_machine "$1")" || return 1
    printf '%s' "${m#*@}"
}

restore_relations() {   # <config>
    local config="$1" ds d s rec
    for ds in $(sed -n -E 's/^\[dataset:(.+)\]$/\1/p' "$config" | tr ',' '\n' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$'); do
        d="$(installed_dataset_field "$config" "$ds" dst)"
        s="$(installed_dataset_field "$config" "$ds" src)"
        # Consistency comes from the installed CONFIG and from nothing else. The
        # recovery contract forbids inferring it from snapshot names, prefixes,
        # hierarchy shape or close creation times, and the reason is measured: on
        # pve2 two datasets in different subtrees share the name
        # automated_hourly_2026-08-11_23-37-01 while their creation times differ by
        # a second. They were never one atomic event. A planner that read names
        # would have announced a recovery point that never existed.
        rec="$(installed_dataset_field "$config" "$ds" recursive)"
        rec="$(printf '%s' "$rec" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
        [ "$rec" = atomic ] && rec=atomic || rec=independent
        if [ -n "$d" ]; then
            # dst = [user@]host:base -- this host SENDS; the copy is over there.
            # dst = user@host (snapsend's sync form) -- the copy keeps the SAME
            # path on that host.
            if restore_addr_machine "$d" >/dev/null; then
                if [[ "$d" == *:* ]]; then
                    printf '%s\t%s\t%s\t%s\n' "$ds" "${d}/${ds}" "remote push -> $d" "$rec"
                else
                    printf '%s\t%s\t%s\t%s\n' "$ds" "${d}:${ds}" "remote push -> $d" "$rec"
                fi
            else
                printf '%s\t%s\t%s\t%s\n' "$ds" "${d}/${ds}" "local push -> $d" "$rec"
            fi
        elif [ -n "$s" ]; then
            printf '%s\t%s\t%s\t%s\n' "$s" "$ds" "remote pull <- $s" "$rec"
        fi
    done
}

# The technical snapshots this path takes are removed on EVERY exit, including
# every refusal. Destroying them is provably safe in the sense REV-114 settled for
# the staging dataset: they carry a name unique to this run, and this run created
# them seconds earlier -- so ownership is a fact here rather than an inference
# from ordering. A failure to remove one is reported and never silently swallowed;
# a leftover snapshot on a production source is somebody's confusing evening.
# The write fence (REV-119, second round).
#
# The commit-boundary snapshot proves nothing ARRIVED up to the moment it was
# taken. It says nothing about the window between that check and the destructive
# step, and a write landing there would be destroyed under an approval that never
# covered it. Closing that window needs the source to be incapable of accepting
# writes, not merely observed not to have taken any.
#
# `readonly=on` is the ZFS mechanism for exactly that: the dataset rejects writes
# while it is set, for filesystems and ZVOLs alike, and it does NOT block the
# snapshot, rollback or receive this path needs -- those are not userland writes.
#
# It is a property change on a production dataset, so it is captured and restored
# precisely: a value that was inherited goes back to inherited, not to a local
# copy that happens to have the same value today.
# REV-119 F1.2: capture is SEPARATE from mutation, and comes first. The previous
# shape read the old state and changed the property inside one function, so a
# verification that came back unreadable left the caller holding a failure and no
# idea what to put back -- and a production source stuck read-only. Nothing may
# touch the property until the caller is holding what it takes to undo it.
# ---------------------------------------------------------------------------
# THE PUBLIC ADDRESS RESOLVER (owner grammar of 2026-08-13, R-025 constraints).
#
#   restore pve2                  whole relation
#   restore pve2:rpool/data       one dataset of that relation
#   restore hdd/backups/...       a managed copy/source path, verbatim
#
# The rule that disarms the dangerous ambiguity: A NAME THAT DOES NOT RESOLVE
# IS AN ERROR, NEVER A GUESS. No fallback from unknown relation to hostname, no
# DNS, no ssh probe -- the failure mode of guessing is a destructive recovery
# aimed at the wrong machine. R-025 sharpened three edges, all enforced here:
#   1. user@HOST:DATASET is refused outright -- transport and account mechanics
#      do not belong on the public surface;
#   2. a bare word is ONLY a relation label (pair_label in the installed
#      CONFIG). It is never treated as a hostname;
#   3. a POOL/PATH must be a source or copy the installed CONFIG already knows.
#      An arbitrary local dataset is never adopted as backup provenance.
#
# Output: one "src<TAB>copy" line per selected dataset. Every refusal is die,
# with the reason and the safe next step named.
# The installed CONFIG, found the way the rest of the tooling names it.
#
# read_server_conf can only learn CRON_CONFIG from server.conf, and server.conf
# is vestigial -- measured absent on every live host -- so on a real machine the
# public spelling died with "no readable installed config" the first time it was
# driven (pve9, 2026-08-23) while /etc/zfs-snapshot-all/jobs.pve9.conf sat right
# there. Falling back to that path is NOT guessing in the R-025 sense: it is a
# deterministic LOCAL file naming convention every other part of this tooling
# writes and reads, not a network address inferred from a name. If the file is
# not there either, the refusal still says exactly what to pass.
# THE CONFIG BELONGS TO AN ACCOUNT, NOT ONLY TO A HOST.
#
# This returned `jobs.<host>.conf` and nothing else, which is root's historical
# name. Since the fleet moved to delegated accounts (2026-08-01) the installed
# file is `jobs.<host>.<account>.conf` -- zfs-backup.sh's default_cron_config
# has said so since LAB6-F2, and this was a second, older implementation of the
# same rule that never learned it.
#
# Measured on the lab, 2026-08-27: `restore lab1 --plan` on pve9 refused with
# "tried [...] /etc/zfs-snapshot-all/jobs.pve9.conf" while
# /etc/zfs-snapshot-all/jobs.pve9.zfsbackup.conf sat in the same directory. The
# public restore surface was unusable on every host in this estate.
#
# Candidates, most specific first, one per line. The accounts come from OUR OWN
# records -- the peer manifests and client records this host wrote -- never from
# /home or passwd: an account exists for reasons unrelated to this project, and
# treating one as ours because it has a home directory is a local fact standing
# in for a decision (the reasoning cron_known_accounts already carries).
restore_config_candidates() {
    local h; h=$(hostname -s 2>/dev/null || hostname)
    local f u
    {
        printf '%s
' "/etc/zfs-snapshot-all/jobs.${h}.conf"
        for f in /etc/zfs-snapshot-all/peers/*.conf; do
            [ -r "$f" ] || continue
            u=$(record_get "$f" PEER_SAVED_LOCAL_USER)
            [ -n "$u" ] && [ "$u" != root ] && printf '%s
' "/etc/zfs-snapshot-all/jobs.${h}.${u}.conf"
        done
        for f in "$CLIENTS_DIR"/*.conf; do
            [ -r "$f" ] || continue
            u=$(record_get "$f" LOCAL_USER)
            [ -n "$u" ] && [ "$u" != root ] && printf '%s
' "/etc/zfs-snapshot-all/jobs.${h}.${u}.conf"
        done
    } 2>/dev/null | awk 'NF && !seen[$0]++'
}

restore_resolve_token() {   # <config> <token>
    local config="$1" tok="$2"
    case "$tok" in
        *@*)
            die "restore: '$tok' looks like user@host:dataset -- transport addressing is not part of the public restore surface (R-025). Address the backup by its relation: 'restore <label>' or 'restore <label> --target <dataset>'; labels come from 'restore --plan'." ;;
    esac
    # ZFS dataset names legally contain ':' (pc_is_dataset accepts it). The
    # `label:dataset` reading split such a name at the first colon (#132), which
    # is why the owner retired it (2026-08-30: accepted for one release, then
    # removed). D3 (audit 2026-12-04) removes it: a token with a colon is a
    # managed location VERBATIM, or it is refused naming the flag form.
    local label="" want=""
    case "$tok" in
        *:*)
            if restore_resolve_try "$config" "" "$tok" >/dev/null; then
                restore_resolve_try "$config" "" "$tok"
                return 0
            fi
            die "restore: '$tok' -- 'label:dataset' is a retired spelling (owner decision 2026-08-30) and is no longer read. Give the relationship on its own and the dataset with a flag: restore ${tok%%:*} --target ${tok#*:}" ;;
        */*) want="$tok" ;;
        *)   label="$tok" ;;
    esac
    restore_resolve_try "$config" "$label" "$want" && return 0
    restore_resolve_fail "$config" "$label" "$want"
}

# The matching core, shared by both readings. Prints "src<TAB>copy" per hit;
# returns 1 (silently) when nothing matches -- the CALLER owns the refusal
# wording, because which reading failed decides what the operator is told.
# $4 is the NAMESPACE, and it is what `--source`/`--target` buy over the loose
# positional form. Empty (every existing caller) keeps the old behaviour: a token
# may match either side, which is right when the operator did not say which side
# they meant. `copy` matches only the collector-side location, `orig` only the
# name on the machine being restored. Saying which side you mean is the whole
# point of naming the flag, so the flags must not fall back to "either".
restore_resolve_try() {   # <config> <label> <want> [namespace: ""|copy|orig]
    local config="$1" label="$2" want="$3" ns="${4:-}"
    local ds l s d hit=1
    for ds in $(sed -n -E 's/^\[dataset:(.+)\]$/\1/p' "$config"); do
        s="$(installed_dataset_field "$config" "$ds" src)"
        d="$(installed_dataset_field "$config" "$ds" dst)"
        l="$(installed_dataset_field "$config" "$ds" pair_label)"
        local src_id copy_loc
        if [ -n "$d" ]; then src_id="$ds"; copy_loc="${d}/${ds}"
        elif [ -n "$s" ]; then src_id="$s"; copy_loc="$ds"
        else continue; fi
        # src may carry acct@host: transport. It is stripped for MATCHING the
        # user's token (nobody addresses a backup by its transport), but the
        # value PRINTED is the recorded one -- that is what the plan filter and
        # cmd_restore_safe compare against: internal plumbing handed to internal
        # calls, never an address accepted from the user. The first cut printed
        # the stripped form and the very first end-to-end run of `restore pve2`
        # matched nothing -- the resolver and the plan disagreed about identity
        # spelling. One spelling, the recorded one, everywhere.
        local src_plain="${src_id#*@}"; src_plain="${src_plain#*:}"
        if [ -n "$label" ] && [ "$l" != "$label" ]; then continue; fi
        if [ -n "$want" ]; then
            # A DESCENDANT OF A RECURSIVE RELATIONSHIP IS A MEMBER OF IT.
            #
            # The config records one section per relationship, and a recursive
            # one covers a whole subtree under a single recorded name. Matching
            # only the recorded string meant `--target` could name the parent
            # and nothing else -- so on this estate, where a relationship is a
            # VM's disks under one parent, the flag that exists to scope a
            # recovery to some of them could not name any of them.
            #
            # Measured on the lab, 2026-08-27:
            #   restore lab1 --target hdd/labsrc/vm-900-disk-0
            #   FATAL: 'hdd/labsrc/vm-900-disk-0' is not a dataset of relation
            #          'lab1'
            # ...pointing at `restore --plan`, which lists the parent only, so
            # the advice named a list that could not contain the answer. And the
            # case it locked out is the ordinary one: one disk of a VM is
            # damaged, the other has hours of good writes on it, and restoring
            # the whole relation rolls both back.
            #
            # A DERIVATION, not a guess (R-025's line). Both sides of a
            # recursive relationship carry the same subtree shape, so the
            # child's copy location is the recorded copy plus the same relative
            # path -- arithmetic on two recorded facts, no probing, no
            # inference. Fenced to sections whose own `recursive` field says the
            # subtree is covered: for a non-recursive one the child genuinely is
            # not a member, and it still matches only what it records.
            local _rel="" _matched=0
            case "$ns" in
                copy) [ "$copy_loc" = "$want" ] && _matched=1 ;;
                orig) { [ "$src_plain" = "$want" ] || [ "$src_id" = "$want" ]; } && _matched=1 ;;
                *)    { [ "$src_plain" = "$want" ] || [ "$src_id" = "$want" ] || [ "$copy_loc" = "$want" ] || [ "$ds" = "$want" ]; } && _matched=1 ;;
            esac
            if [ "$_matched" -eq 0 ]; then
                local _recur; _recur="$(installed_dataset_field "$config" "$ds" recursive)"
                case "$_recur" in
                    yes|flat|1|true)
                        case "$ns" in
                            copy) [ "${want#"$copy_loc"/}"  != "$want" ] && _rel="${want#"$copy_loc"/}" ;;
                            orig) [ "${want#"$src_plain"/}" != "$want" ] && _rel="${want#"$src_plain"/}" ;;
                            *)    if   [ "${want#"$src_plain"/}" != "$want" ]; then _rel="${want#"$src_plain"/}"
                                  elif [ "${want#"$copy_loc"/}"  != "$want" ]; then _rel="${want#"$copy_loc"/}"
                                  fi ;;
                        esac ;;
                esac
                [ -n "$_rel" ] || continue
                # The copy has to be there. A descendant that was never captured
                # is a typo, or a dataset created after the last backup, and both
                # deserve "this relation does not cover it" rather than a plan
                # that reaches the transfer before finding there is nothing to
                # send. Asked only when the copy is LOCAL: a remote one would put
                # an ssh round trip inside a resolver that has to stay a pure
                # function of the config, and the per-dataset step already
                # refuses on a copy with no snapshot.
                case "$copy_loc" in
                    *@*|*:*) : ;;
                    *) zfs list -H -o name "${copy_loc}/${_rel}" >/dev/null 2>&1 || continue ;;
                esac
                src_id="${src_id}/${_rel}"
                copy_loc="${copy_loc}/${_rel}"
            fi
        fi
        printf '%s\t%s\n' "$src_id" "$copy_loc"
        hit=0
    done
    return "$hit"
}

restore_resolve_fail() {   # <config> <label> <want> -> always dies
    local config="$1" label="$2" want="$3"
    if [ -n "$label" ] && [ -n "$want" ]; then
        die "restore: relation '$label' does not cover dataset '$want' in $config. 'restore --plan' lists what it does cover. A name that does not resolve is an error, never a guess."
    elif [ -n "$label" ]; then
        die "restore: '$label' is not a relation label in $config (no [dataset:] section carries pair_label = $label). It is NOT treated as a hostname, deliberately -- guessing is how a recovery aims at the wrong machine. 'restore --plan' lists the labels."
    else
        die "restore: '$want' is neither a source nor a managed copy location in $config. An arbitrary dataset is never adopted as backup provenance (R-025). 'restore --plan' lists the managed locations."
    fi
}

# ------------------------------------------------------------------------------
# WHICH DATASETS OF THE RELATIONSHIP
# ------------------------------------------------------------------------------
# Owner decision, 2026-08-26 (docs/project/OWNER-RESTORE-SCOPE-2026-08-26.md):
#
#     restore RELATION                       the whole relationship
#     restore RELATION --target a,b,c        those datasets, named on this host
#     restore RELATION --source x,y,z        those datasets, named on the collector
#
# A VM with four virtual disks is four datasets and is ONE object to whoever is
# recovering it: four commands would mean four previews, four destructive
# confirmations, and a window in which the machine is half restored.
#
# THE COMMA IS SAFE BY MEASUREMENT, not by convention. ZFS refuses it in a
# dataset name outright (pve9, 2026-08-26):
#
#     cannot create 'hdd/przecinek,test': invalid character ',' in name
#
# so a comma can never occur inside a member and splitting on it cannot destroy a
# legal name. That is precisely the property `:` lacks -- a colon IS legal inside
# a dataset name, which is what made `pve2:rpool/data` ambiguous.
#
# THE NAMESPACES ARE NOT MIXED WITHIN A LIST. Each list is resolved in its own,
# so the mistake this removes -- two of a VM's disks named on the collector and
# two on the host, in one list, with a plan that still looks complete -- cannot
# be written. Naming BOTH lists is allowed and is something else entirely: the
# operator stating explicitly what the two sides already are, checked pair by
# pair against the record.
#
# And the whole list resolves BEFORE anything is shown, let alone done. A plan
# that is right about three disks and silent about the fourth is not a plan.
RESTORE_SCOPE_NS=""        # copy | orig | "" when the whole relationship is meant
declare -a RESTORE_SCOPE_SRC=() RESTORE_SCOPE_COPY=()

# Which installed config a restore reads. Extracted because the scope path below
# needs the same answer as the address path, and two copies of "try --config,
# then $CRON_CONFIG, then the default" would be two ways to read a different file
# from the one the preview described.
restore_pick_config() {   # <explicit --config or ""> <what for> -> prints the path
    # TWO statements. `local want="$1" c="$want"` leaves c EMPTY -- bash expands
    # every word on the line before the builtin assigns any of them. Written
    # about in this project on 2026-08-20 (pool_health's cache key), again this
    # morning (quiesce_parse_mode rejecting the bare `auto`), and again here.
    # It always fails in the safe-looking direction, which is why it survives
    # reading and only dies to a positive control.
    local want="$1" what="$2" c
    c="$want"
    [ -n "$c" ] || c="${CRON_CONFIG:-}"
    if [ -z "$c" ]; then
        local -a found=()
        local cand
        while IFS= read -r cand; do
            [ -r "$cand" ] && found+=("$cand")
        done < <(restore_config_candidates)
        # More than one is a QUESTION, not a default. Two accounts on one host
        # each carry their own relationships, and picking for the operator would
        # aim a recovery using the other one's records. Refuse and name them.
        if [ "${#found[@]}" -gt 1 ]; then
            die "restore: this host has more than one installed config and nothing in this command says which:
$(printf '    %s
' "${found[@]}")
Each belongs to a different account and carries different relationships, so choosing for you could aim a recovery by the wrong records. Name it: --config=<path>. Nothing was read and nothing was changed."
        fi
        [ "${#found[@]}" -eq 1 ] && c="${found[0]}"
    fi
    [ -n "$c" ] && [ -r "$c" ] || die "restore: no readable installed config to resolve $what against -- tried \$CRON_CONFIG and these, none readable:
$(restore_config_candidates | sed 's/^/    /')
Pass --config=FILE."
    printf '%s' "$c"
}

restore_scope_resolve() {   # <config> <label> <namespace> <comma list>
    local config="$1" label="$2" ns="$3" list="$4"
    RESTORE_SCOPE_SRC=(); RESTORE_SCOPE_COPY=(); RESTORE_SCOPE_NS="$ns"
    [ -n "$list" ] || return 0

    local rest="$list" member hits n src copy i more=1
    local -a seen_in=()
    # Split on commas WITHOUT `read -a`/IFS games: a member is everything up to
    # the next comma, and the loop ends when there is no comma left. Nothing here
    # can be tripped by whitespace, because a ZFS name cannot contain any.
    while [ "$more" -eq 1 ]; do
        case "$rest" in
            *,*) member="${rest%%,*}"; rest="${rest#*,}" ;;
            *)   member="$rest"; more=0 ;;
        esac
        # An empty member means a stray, leading or TRAILING comma. Skipping one
        # silently would turn `a,,b` into a two-dataset plan the operator did not
        # write, and `a,b,` into one they might have meant to extend.
        #
        # REV-20260827-122 F2: this refusal was UNREACHABLE for the trailing case,
        # and the comment above it already said the case had to be refused. The
        # loop ran `while [ -n "$rest" ]`, so `a,` resolved `a`, emptied `rest`,
        # and left before it could ever build the empty final member. The guard
        # named the hole; the loop shape decided it could not be reached. Now the
        # loop runs until the LAST member has been handled -- `more` is cleared
        # when the tail carries no further comma -- so every member the operator
        # wrote is examined, including the empty one their trailing comma wrote.
        [ -n "$member" ] || die "restore: the dataset list contains an empty entry ('$list') -- a stray or doubled comma. Every member must name a dataset; refusing rather than restoring a list that is not the one written."

        # Duplicate INPUT, before resolution: two identical names are either a
        # typo or a copy-paste, and neither is a reason to plan the same
        # destructive operation twice.
        for (( i=0; i<${#seen_in[@]}; i++ )); do
            [ "${seen_in[$i]}" = "$member" ] && die "restore: '$member' appears twice in the dataset list. Refusing rather than planning the same recovery twice."
        done
        seen_in+=("$member")

        hits="$(restore_resolve_try "$config" "$label" "$member" "$ns")" || \
            restore_scope_fail "$config" "$label" "$member" "$ns"
        n="$(printf '%s\n' "$hits" | grep -c .)"
        [ "$n" -eq 1 ] || die "restore: '$member' matches $n datasets of relation '$label' in $config, and a recovery needs exactly one. Refusing rather than choosing; 'restore --plan' lists them."

        IFS="$(printf '\t')" read -r src copy <<< "$hits"
        # Two DIFFERENT inputs that land on the same dataset -- possible because a
        # member may be named on either side and the mapping is not injective in
        # every config. Caught here rather than at execution, where the second
        # one would arrive after the first had already rewritten the target.
        for (( i=0; i<${#RESTORE_SCOPE_SRC[@]}; i++ )); do
            if [ "${RESTORE_SCOPE_SRC[$i]}" = "$src" ]; then
                die "restore: '$member' resolves to the same dataset as an earlier entry in the list ($src). Refusing: the second one would arrive after the first had already rewritten it."
            fi
        done
        RESTORE_SCOPE_SRC+=("$src"); RESTORE_SCOPE_COPY+=("$copy")
    done
    return 0
}

# BOTH sides named. Each list is resolved in its OWN namespace -- so the
# namespaces are still not mixed WITHIN a list -- and then the two results are
# compared position by position. Equal length, and pair i of one must be pair i
# of the other.
#
# Positional, not set-wise, and that is deliberate: if the operator writes the
# disks in a different order on the two sides they have said something they did
# not mean, and quietly sorting it out for them would hide exactly the mistake
# this form exists to let them state precisely.
restore_scope_pair() {   # <config> <label> <source list> <target list>
    local config="$1" label="$2" slist="$3" tlist="$4"
    local -a p_src=() p_copy=()
    local i n

    restore_scope_resolve "$config" "$label" copy "$slist"
    p_src=(${RESTORE_SCOPE_SRC[@]+"${RESTORE_SCOPE_SRC[@]}"})
    p_copy=(${RESTORE_SCOPE_COPY[@]+"${RESTORE_SCOPE_COPY[@]}"})

    restore_scope_resolve "$config" "$label" orig "$tlist"

    n="${#p_src[@]}"
    [ "$n" -eq "${#RESTORE_SCOPE_SRC[@]}" ] || die "restore: --source names $n dataset(s) and --target names ${#RESTORE_SCOPE_SRC[@]}. When both sides are given they are read as PAIRS, in order, so the two lists have to be the same length. Refusing rather than deciding which of them is the real scope."

    for (( i=0; i<n; i++ )); do
        if [ "${p_src[$i]}" != "${RESTORE_SCOPE_SRC[$i]}" ]; then
            die "restore: pair $((i + 1)) does not match the recorded relationship. --source position $((i + 1)) belongs to '${p_src[$i]}', but --target position $((i + 1)) names '${RESTORE_SCOPE_SRC[$i]}'. Stating both sides says explicitly what they already ARE; it does not remap one onto the other. Either fix the order, or give one side and let the record supply the other."
        fi
    done
    # Identical by the loop above, so either array is the answer; keep the one the
    # single-sided path also leaves behind, so everything downstream reads one shape.
    return 0
}

# The refusal wording depends on WHICH namespace was asked for -- an operator who
# wrote --target and gets told "not a managed copy location" is being answered a
# question they did not ask.
restore_scope_fail() {   # <config> <label> <member> <namespace>
    local config="$1" label="$2" member="$3" ns="$4"
    case "$ns" in
        copy) die "restore: '$member' is not a copy location of relation '$label' in $config. --source names the dataset AS IT EXISTS ON THE COLLECTOR; if you meant the name on the machine being restored, that is --target. 'restore --plan' lists both." ;;
        orig) die "restore: '$member' is not a dataset of relation '$label' in $config. --target names the dataset AS IT EXISTS ON THE MACHINE BEING RESTORED; if you meant where the copy lives, that is --source. 'restore --plan' lists both." ;;
        *)    restore_resolve_fail "$config" "$label" "$member" ;;
    esac
}

# ------------------------------------------------------------------------------
# A RECOVERY POINT IN WALL-CLOCK TIME
# ------------------------------------------------------------------------------
# The operator thinks "the state at noon yesterday", not in snapshot names. So
# `--at` takes a time and each dataset gets the snapshot with the greatest ZFS
# `creation` AT OR BEFORE it.
#
# THREE RULES, and each of them is a refusal to tell a comforting story:
#
#   1. `creation`, NEVER the name. A snapshot called `automated_daily_2026-08-10_...`
#      can have been created at some other time entirely -- renamed, made by hand
#      following the convention, or taken while the clock was wrong. The planner
#      already shouts when the two disagree by more than two minutes; selecting on
#      the name would quietly pick the story over the fact.
#   2. PER-DATASET FRONTIER, not a point in time. Every dataset resolves its own
#      answer, and under a comma list -- four disks of one VM -- that is exactly
#      the case where somebody will assume otherwise. The output says so in a
#      heading, not in a footnote.
#   3. A TIE IS FAIL-CLOSED. Two snapshots sharing the greatest `creation` at or
#      before the time is genuinely ambiguous, and the snapshot NAME is not a
#      tie-breaker -- picking the lexically later one would be rule 1 smuggled
#      back in through the ordering.
#
# Reads the same `name<TAB>creation<TAB>guid` listing the planner already fetches,
# so there is no second query and no second idea of what the snapshots are.
restore_at_pick() {   # <epoch> <listing> -> prints the chosen row; 1 = none, 2 = tie
    local want="$1" listing="$2"
    local sname screat sguid best="" bestc="" ties=0
    while IFS=$'\t' read -r sname screat sguid; do
        [ -n "$sname" ] || continue
        case "$screat" in ''|*[!0-9]*) continue ;; esac
        [ "$screat" -le "$want" ] || continue
        if [ -z "$bestc" ] || [ "$screat" -gt "$bestc" ]; then
            bestc="$screat"; best="$sname	$screat	$sguid"; ties=1
        elif [ "$screat" -eq "$bestc" ]; then
            ties=$((ties + 1))
        fi
    done <<< "$listing"
    [ -n "$best" ] || return 1
    [ "$ties" -eq 1 ] || return 2
    printf '%s\n' "$best"
    return 0
}

# `date -d` is what turns the operator's words into an epoch, and it is
# deliberately the ONLY thing that does: inventing a second date grammar here
# would mean two answers to "what does 'yesterday 12:00' mean".
restore_at_epoch() {   # <what the operator wrote> -> prints epoch, or dies
    local raw="$1" e
    e="$(date -d "$raw" +%s 2>/dev/null)" || e=""
    case "$e" in
        ''|*[!0-9]*) die "restore: --at '$raw' is not a time this system can read. date(1) parses it, so anything it takes works -- '2026-08-10 12:00', 'yesterday 12:00', '2 hours ago'. Refusing rather than guessing which moment was meant." ;;
    esac
    printf '%s' "$e"
}

restore_fence_capture() {   # <dataset> -> prints "<value> <source>"
    local ds="$1" val srcp
    val="$(zfs get -H -o value readonly "$ds" 2>/dev/null)"
    srcp="$(zfs get -H -o source readonly "$ds" 2>/dev/null)"
    case "$val" in on|off) ;; *) return 1 ;; esac
    [ -n "$srcp" ] || return 1
    printf '%s %s' "$val" "$srcp"
}

restore_fence_raise() {   # <dataset>; the caller must already hold the captured state
    local ds="$1"
    zfs set readonly=on "$ds" 2>/dev/null || return 1
    # Verify rather than trust the exit code: the point of a fence is that it is
    # UP, and `set` reporting success is not the same statement.
    [ "$(zfs get -H -o value readonly "$ds" 2>/dev/null)" = on ] || return 1
}

# REV-119 F1.3: value equality is not state restoration. A property that arrived
# with a received stream has provenance `received`, and putting the same VALUE
# back with `zfs set` converts it into a local override -- the value looks right
# and the state is not. `zfs inherit -S` is the one that reverts to the received
# value, so provenance decides the mechanism, not convenience.
restore_fence_lower() {   # <dataset> <previous value> <previous source>
    local ds="$1" val="$2" srcp="$3" rc=0 now nowsrc
    case "$srcp" in
        local)    zfs set readonly="$val" "$ds"   2>/dev/null || rc=1 ;;
        received) zfs inherit -S readonly "$ds"   2>/dev/null || rc=1 ;;
        *)        zfs inherit readonly "$ds"      2>/dev/null || rc=1 ;;
    esac

    # Read back. A `zfs` call that reports success and leaves the fence up is
    # exactly the case this whole helper exists to catch.
    if [ "$rc" -eq 0 ]; then
        now="$(zfs get -H -o value readonly "$ds" 2>/dev/null)"
        nowsrc="$(zfs get -H -o source readonly "$ds" 2>/dev/null)"
        [ "$now" = "$val" ] || rc=1
        # Provenance is checked in the one direction that is both meaningful and
        # not dependent on parent names: something that was NOT a local override
        # must not have become one.
        if [ "$rc" -eq 0 ] && [ "$srcp" != local ] && [ "$nowsrc" = local ]; then rc=1; fi
    fi

    [ "$rc" -eq 0 ] || {
        echo "WARNING: could not restore the 'readonly' property on '$ds' -- the dataset may still be readonly=on. State before: value '$val', source '$srcp'. Restore it manually:" >&2
        case "$srcp" in
            local)    echo "  zfs set readonly=$val $ds" >&2 ;;
            received) echo "  zfs inherit -S readonly $ds" >&2 ;;
            *)        echo "  zfs inherit readonly $ds" >&2 ;;
        esac
        return 1
    }
    return 0
}

# REV-119 F1.4: this REPORTS its outcome. The previous version warned on failure
# and returned success anyway, so callers went on to tell the operator that the
# source was exactly as they had left it -- while a run-owned snapshot was still
# sitting on it. A cleanup that cannot be trusted to say it failed is worse than
# no cleanup, because it launders a leftover into a clean bill of health.
restore_drop_tech_snapshots() {   # <source dataset> <snapshot names...>
    local src="$1"; shift
    local s rc=0
    for s in "$@"; do
        [ -n "$s" ] || continue
        zfs list -H -o name -t snapshot "${src}@${s}" >/dev/null 2>&1 || continue
        zfs destroy "${src}@${s}" >/dev/null 2>&1 || {
            echo "WARNING: could not remove the technical snapshot '${src}@${s}' -- remove it manually: zfs destroy ${src}@${s}" >&2
            rc=1
        }
    done
    return "$rc"
}

# One exit point for every refusal after the technical snapshots exist, so that
# "nothing was destroyed" and "the source is exactly as you left it" are two
# separate claims and the second is only made when it is true.
#
# REV-119 F1.2 residual: there are TWO independent things that can be left behind,
# and the first version of this helper only knew about one. A failed `readonly`
# restoration was swallowed with `|| true` at the call site, and then this function
# -- seeing that the snapshots had gone -- told the operator the source was exactly
# as they had left it, while it sat there read-only. That is the same laundering
# defect F1.4 fixed for snapshots, committed again one layer up.
#
# So the exact-state claim now requires BOTH facts, and the caller has to state
# what happened to the fence rather than being allowed to forget.
restore_die_after_cleanup() {   # <source> <fence: ok|dirty> <message> <snapshot names...>
    local src="$1" fence="$2" msg="$3"; shift 3
    local snaps=ok
    restore_drop_tech_snapshots "$src" "$@" || snaps=dirty

    if [ "$fence" = ok ] && [ "$snaps" = ok ]; then
        die "$msg Source '$src' is exactly in its state from before this command."
    fi

    local left=""
    [ "$fence" = dirty ] && left="the 'readonly' property (details and the repair command above)"
    [ "$snaps" = dirty ] && left="${left:+$left and }the technical snapshots of this run (listed above)"
    die "$msg WARNING: '$src' is NOT in its state from before the command -- left to repair manually: $left."
}
# ------------------------------------------------------------------------------
# restore_one -- ONE dataset, from the copy back onto the machine it came from
# What the TARGET already has. Under push the machine being written to is on the
# far side, so the classification create/rewind/replace cannot be made from the
# copy alone -- restore_plan_strategy says exactly that and returns `remote`.
#
# One ssh, two reads, and nothing written: does the dataset exist, and what is
# the GUID of its newest snapshot. That is the whole question, because it is the
# same question snapsend will answer for itself a moment later when it looks for
# a common base -- this asks it early only so the right MODE can be named in the
# grant check before anything is sent.
#
# Prints "absent", or the head GUID. Empty output means the host could not be
# asked, which the caller must treat as unclassifiable rather than as absent --
# "I could not reach it" and "there is nothing there" differ by an entire
# destroyed dataset.
# THREE ANSWERS, NOT TWO, AND SILENCE IS NOT ONE OF THEM.
#
# This used to print `absent`, or a GUID, or NOTHING for a dataset that exists
# and holds no snapshots. Nothing is also what an unreachable host prints, so
# the caller -- whose own comment says "'I could not reach it' and 'there is
# nothing there' differ by an entire destroyed dataset" -- collapsed the two.
#
# Measured on the lab, 2026-08-27. A dataset was recreated empty at the target
# path, which is a real disaster shape: something rebuilt the guest and the copy
# is now the only history there is. The restore refused with "the host did not
# answer". The host had answered, immediately and correctly. The right reading
# is a target with no common base -- `replace`, a mode the grant governs and can
# refuse for a stated reason, rather than a transport error that sends the
# operator to go and look at the network.
#
#   absent             the dataset is not there
#   bare               it is there and holds no snapshots -- no common base
#   <guid>             its newest snapshot
#   (empty, non-zero)  the question could not be asked
restore_remote_state() {   # <account@host:dataset> -> "absent" | "bare" | <guid> | nothing
    local spec="$1" peer="${1%%:*}" ds="${1#*:}"
    [ -n "$peer" ] && [ -n "$ds" ] && [ "$peer" != "$spec" ] || return 1
    ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$peer" \
        "zfs list -H -o name '$ds' >/dev/null 2>&1 || { echo absent; exit 0; }; \
         g=\$(zfs list -H -p -t snapshot -o guid -s creation -d 1 '$ds' 2>/dev/null | tail -1); \
         [ -n \"\$g\" ] && echo \"\$g\" || echo bare" 2>/dev/null
}
# WHICH DATASETS OF THE SUBTREE DIFFER FROM THE RECOVERY POINT?
#
# This asked a narrower question -- "does it hold a snapshot NEWER than the
# point" -- and that question has a false negative that costs the entire
# recovery. Measured on the lab, 2026-08-27, on the most ordinary disaster
# there is: files deleted from a live filesystem, no snapshot taken since.
#
#   hdd/labsrc: newest snapshot = the recovery point
#               written@<point> = 73728
#
# No snapshot was newer, so nothing was ahead, so no rollback ran; the engine
# then had a zero-length increment to send and exited 0; and the run reported
# "all 1 dataset(s) in scope recovered" over a filesystem that still had the
# damage in it and the deleted files still missing. Success, reported, having
# changed nothing.
#
# `written@<point>` answers the question that actually matters, and answers both
# halves of it at once: it is non-zero when snapshots exist after the point AND
# when the live filesystem has diverged from it -- which is the same thing from
# the restore's side, because both are state that has to go before the dataset
# is at that point again. `zfs rollback` removes either.
#
# It also answers a third case honestly: "-" means the dataset does not have
# that snapshot at all, so there is no point to roll back TO. Those are skipped
# here and caught by the verification after the run instead, where the right
# answer is "this dataset was not recovered", not "roll it back to something it
# does not have".
#
# Prints the datasets that differ, one per line. Empty means none does. A failed
# read prints nothing AND returns non-zero, so the caller can tell "nothing to
# do" from "I could not ask" -- they differ by an entire skipped rollback.
# DOES THE TARGET STILL CARRY THE RECOVERY POINT?
#
# This is the question that decides rewind-versus-replace, and it is not the
# question the classifier used to ask.
#
# It asked whether the target's HEAD snapshot is one the copy also has. That is
# false for every machine which kept running after its last good backup -- which
# is to say, for the ordinary disaster. Measured on the lab, 2026-08-31: the
# copy held `...10-40-05` guid 12279236860074163308, the source held THE SAME
# GUID plus one snapshot on top, and the run classified `replace` and demanded
# the destructive grant. A rollback of one snapshot would have reached the
# recovery point exactly, with no transfer at all.
#
# The cost of getting it wrong is not cosmetic. `replace` destroys the dataset
# and re-sends it whole -- hours and the full size on the wire for what a
# rollback does in seconds -- and it needs the one grant an operator is told to
# think twice about. An escalation from rewind to replace in the COMMON case
# makes the safe grant useless, which is a good way to teach people to hand out
# the dangerous one by default.
#
# So the question is asked directly: does this dataset carry the guid of the
# recovery point? If it does, a rollback reaches it, whatever else has grown on
# top. What is on top is the existing `_ahead` probe's business.
#
# THREE ANSWERS, NOT TWO, and the third is why this is a function rather than a
# test inline: 0 the guid is there, 1 it is not, 2 the question could not be
# asked. Collapsing 2 into 1 would read an unreachable host as "no common base"
# and escalate to destroying the dataset -- the same shape as F14, and as the
# `_arc` bug in the caller below it, both in this file.
restore_remote_has_guid() {   # <account@host> <dataset> <guid> -> 0 yes | 1 no | 2 unanswered
    local peer="$1" ds="$2" want="$3"
    [ -n "$peer" ] && [ -n "$ds" ] && [ -n "$want" ] || return 2
    # REV-20261204-B69: only zfs's own "dataset does not exist" is NODS; any other failure of
    # either read, or a snapshot line that is not a GUID, is ERR -- never "no".
    local out
    out="$(ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$peer" "
        e=\$(LC_ALL=C zfs list -H -o name '$ds' 2>&1 >/dev/null) || {
            case \"\$e\" in *'dataset does not exist'*) echo NODS ;; *) echo ERR ;; esac; exit 0; }
        l=\$(zfs list -H -p -t snapshot -o guid -d 1 '$ds' 2>/dev/null) || { echo ERR; exit 0; }
        if printf '%s\n' \"\$l\" | grep -q '[^0-9]'; then echo ERR; exit 0; fi
        if printf '%s\n' \"\$l\" | grep -qxF -- '$want'; then echo YES; else echo NO; fi
        exit 0" 2>/dev/null)" || return 2
    case "$out" in
        YES)  return 0 ;;
        NO|NODS) return 1 ;;
        *)    return 2 ;;
    esac
}

# AN OLDER COMMON BASE ON A REMOTE TARGET (A-R2, audit 2026-12-04).
#
# The target no longer holds the recovery point. That alone used to classify as
# `full-live` -- destroy the dataset, send it whole, under the `replace` grant --
# while the LOCAL path looks for ANY common base. Owner decision 2026-08-12
# (OWNER-RECOVERY-DEFAULT-POLICY): the base is found by GUID, the target goes back
# to it, the copy sends the increment from there; a full replace only when there is
# no base at all.
#
# <account@host> <dataset> <copy rows up to the point: name TAB creation TAB guid>
# -> stdout: the TARGET's snapshot name (after '@') carrying the newest copy guid
#    at or before the point; 0 found | 1 none | 2 unanswered.
# One read of the target; the match is made here. A guid the target carries twice
# is not a base anyone can roll back to by name -- the next older one is tried.
restore_remote_base() {
    local peer="$1" ds="$2" rows="$3"
    [ -n "$peer" ] && [ -n "$ds" ] || return 2
    # REV-20261204-B69: a failed read is not "no base". Only zfs's own "dataset does not
    # exist" is NODS (rc 1); a failed dataset or snapshot read is ERR, and a LIST line that is
    # not "<ds>@<name><TAB><guid>" is malformed -- both rc 2, so the caller refuses instead of
    # taking the full-live (destroy and resend) road.
    local out
    out="$(ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$peer" "
        e=\$(LC_ALL=C zfs list -H -o name '$ds' 2>&1 >/dev/null) || {
            case \"\$e\" in *'dataset does not exist'*) echo NODS ;; *) echo ERR ;; esac; exit 0; }
        l=\$(zfs list -H -p -t snapshot -o name,guid -d 1 '$ds' 2>/dev/null) || { echo ERR; exit 0; }
        echo LIST
        [ -n \"\$l\" ] && printf '%s\n' \"\$l\"
        exit 0" 2>/dev/null)" || return 2
    case "$out" in
        NODS) return 1 ;;
        LIST|LIST$'\n'*) ;;
        *) return 2 ;;
    esac
    printf '%s\n' "$out" | awk -F'\t' -v d="$ds" 'NR > 1 && !(NF == 2 && index($1, d "@") == 1 && length($1) > length(d) + 1 && $2 ~ /^[0-9]+$/) { bad = 1 } END { exit bad }' \
        || return 2
    local _name
    _name="$(printf '%s\n' "$out" | awk -F'\t' '
        NR == FNR { if (NF >= 2) { n[$2 ""]++; s[$2 ""] = $1 }; next }
        { g[++k] = $3 "" }
        END { for (i = k; i >= 1; i--) if (g[i] != "" && n[g[i]] == 1) { print s[g[i]]; exit } }
    ' - <(printf '%s\n' "$rows"))"   # text: 64-bit GUIDs (REV-20261128-B01 F1)
    [ -n "$_name" ] || return 1
    printf '%s\n' "${_name#*@}"
}

# DOES THE TARGET DIFFER FROM THE RECOVERY POINT? -- WRITES **OR** SNAPSHOTS.
#
# This asked `written@<point>` and nothing else, and the header it replaces
# recorded why: the older question was "is the target AHEAD", which missed the
# commonest disaster of all -- files deleted from a live filesystem with no
# snapshot taken since. Nothing was newer, so nothing was ahead, so no rollback
# ran and the run reported success over the damage.
#
# That trade was real and the fix was right. What nobody noticed is that it swapped
# one blind spot for another: `written` counts BYTES, and a dataset can carry
# snapshots newer than the point with zero bytes between them. An idle dataset
# under an hourly schedule is exactly that, which is to say most of an estate at
# most times.
#
# Measured on the lab, 2026-08-31, during a `--at` run to a historical point:
# hdd/labsrc/vm-900-disk-1 sat idle with two hourly snapshots on top of the
# recovery point and `written@point` = 0. It classified as `increment`, no
# rollback ran, the engine sent nothing, and only the final verification caught
# that the target had never gone back in time at all. A `--at` recovery of an
# idle dataset silently did nothing.
#
# So the question is the UNION, because both are reasons a rollback is needed:
# bytes written since the point, OR any snapshot newer than it. Asked in that
# order -- the cheap property first, the listing only when it says zero.
#
# "Newer" is createtxg, the order `zfs rollback` itself uses, never the creation
# SECOND (lab 2026-12-06, 1.0.44): a snapshot taken in the same second as the
# point, with nothing written between, compared equal, no rollback ran, and only
# the final verification found it "sitting on top" -- NOT recovered on a source
# that the plan had called restorable.
restore_remote_ahead() {   # <account@host> <target root> <recovery point name> [depth: "" = subtree, "-d 0" = itself]
    local peer="$1" root="$2" point="$3" depth="${4-}"
    ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$peer" "
        for d in \$(zfs list -H -o name $depth -r '$root' 2>/dev/null); do
            w=\$(zfs get -Hp -o value 'written@$point' \"\$d\" 2>/dev/null)
            case \"\$w\" in
                ''|-) continue ;;
                0)    ;;
                *)    echo \"\$d\"; continue ;;
            esac
            c=\$(zfs get -Hp -o value createtxg \"\$d@$point\" 2>/dev/null)
            case \"\$c\" in ''|-) continue ;; esac
            n=\$(zfs list -H -p -t snapshot -o createtxg -s createtxg -d 1 \"\$d\" 2>/dev/null |
                 awk -v c=\"\$c\" '\$1 > c {print; exit}')
            [ -n \"\$n\" ] && echo \"\$d\"
        done
        exit 0" 2>/dev/null
}

# Which snapshots does the target hold that are NEWER than the recovery point?
#
# The narrow question, kept apart from restore_remote_ahead's broad one on
# purpose. "Differs from the point" decides whether to roll back -- live writes
# count there, because they have to go. "Holds snapshots after the point"
# decides something else entirely: whether the COPY is about to be ahead of the
# source, which is what jams the next backup.
#
# Measured on the lab, 2026-08-27: a rollback that discarded only live writes
# destroyed no snapshot, left the relationship perfectly in sync -- and the run
# still closed by announcing that the next backup would refuse. It did not; it
# succeeded. A false alarm delivered in the middle of a recovery is not a small
# thing: the true version of that warning is the one telling an operator their
# only copy of a period is about to be destroyed, and it is worth exactly as
# much as its false positives leave it worth.
#
# Prints "<dataset>@<snapshot>" per line, oldest first. Empty means none.
# A-R1 (audit 2026-12-04; owner 2026-12-04 "Zostawiamy"): the datasets under a
# restore target that have no counterpart on the copy -- the ones a rewind leaves
# alone. One name per line; an unanswered listing names nothing (the rewind
# itself re-checks each dataset).
# A-R1b (audit stage 4, 2026-12-04): a failed `zfs list` on the copy is NOT "the copy does not
# have it". Only ZFS's own "dataset does not exist" is an absence; any other failure is
# "could not tell" (as in A-L8, delsnaps.sh absent_for_relation).
restore_copy_has() {   # <dataset on the copy> -> 0 there | 1 does not exist | 2 could not tell
    local out
    out="$(LC_ALL=C zfs list -H -o name "$1" 2>&1)" && return 0
    case "$out" in *"dataset does not exist"*) return 1 ;; esac
    return 2
}
restore_absent_children() {   # <copy> <target: account@host:dataset or dataset> -> names; rc 2 = could not tell
    local copy="$1" src="$2" root list ds _h
    case "$src" in
        *:*) root="${src#*:}"
             list="$(ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "${src%%:*}" "zfs list -H -o name -r '$root'" 2>/dev/null)" || return 2 ;;
        *)   root="$src"
             list="$(zfs list -H -o name -r "$root" 2>/dev/null)" || return 2 ;;
    esac
    while IFS= read -r ds; do
        [ -n "$ds" ] && [ "$ds" != "$root" ] || continue
        restore_copy_has "${copy}${ds#"$root"}"; _h=$?
        case "$_h" in
            1) printf '%s\n' "$ds" ;;
            2) return 2 ;;
        esac
    done <<<"$list"
    return 0
}

# WHAT A REMOTE REWIND TO <base> DOES, MEMBER BY MEMBER (REV-20261204-B69 + B77).
#
# Asked before anything is rolled back, and the same answer feeds the --check verdict and the
# run. Per dataset of the target subtree (or the root alone, depth "-d 0"):
#   SKIP  not in the copy (A-R1: not part of this recovery), or it has no <base> -- left alone,
#         and nothing of it is in the loss set;
#   ROLL  it has <base> AND that snapshot is the copy's <base> by GUID. B69: the root's base
#         name was used for every child, so a child whose <base> was another snapshot would
#         have been rolled back -- its newer state destroyed -- before any transfer checked it.
#         A different GUID, or a copy without <base> for that member, refuses the whole run;
#   LOSS  every snapshot AND bookmark of a ROLL member with a createtxg above its <base> --
#         exactly what `zfs rollback -r` destroys. B77: the creation time (whole seconds) missed
#         a snapshot made in the same second as the base, and bookmarks were not listed at all.
# Any read that fails, a reply cut short (no END) or a line out of shape: rc 2, could not tell.
#
# <account@host> <target root> <copy> <base> [depth]
# -> stdout: "SKIP<TAB>ds<TAB>why" / "ROLL<TAB>ds" / "LOSS<TAB>name" / on rc 1 "REFUSE<TAB>why"
#    rc 0 the plan | 1 refused (identity) | 2 could not tell
restore_remote_rewind_plan() {
    local peer="$1" root="$2" copy="$3" base="$4" depth="${5-}"
    [ -n "$peer" ] && [ -n "$root" ] && [ -n "$copy" ] && [ -n "$base" ] || return 2
    local out
    out="$(ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$peer" "
        dl=\$(zfs list -H -o name $depth -r '$root' 2>/dev/null) || exit 3
        printf '%s\n' \"\$dl\" | while IFS= read -r d; do
            [ -n \"\$d\" ] || continue
            printf 'D\t%s\n' \"\$d\"
            z=\$(LC_ALL=C zfs list -H -p -o guid,createtxg \"\$d@$base\" 2>&1) || {
                case \"\$z\" in *'does not exist'*) printf 'NOBASE\t%s\n' \"\$d\"; continue ;; esac
                exit 3; }
            printf 'B\t%s\t%s\n' \"\$d\" \"\$z\"
            s=\$(zfs list -H -p -t snapshot,bookmark -o name,createtxg -d 1 \"\$d\" 2>/dev/null) || exit 3
            [ -n \"\$s\" ] && printf '%s\n' \"\$s\" | sed 's/^/S\t/'
        done || exit 3
        echo END
        exit 0" 2>/dev/null)" || return 2
    case "$out" in *$'\n'END|END) ;; *) return 2 ;; esac
    local line tag a b c d="" cur="" txg="" cds cg h
    while IFS= read -r line; do
        tag="${line%%$'\t'*}"; line="${line#*$'\t'}"
        case "$tag" in
            END) continue ;;
            D)
                d="$line"; cur=""; txg=""
                [ "$d" = "$root" ] || [ "${d#"$root"/}" != "$d" ] || return 2
                # The root's copy is $copy itself; each child is asked (A-R1).
                h=0; [ "$d" = "$root" ] || { restore_copy_has "${copy}${d#"$root"}"; h=$?; }
                case "$h" in
                    0) cur="$d" ;;
                    1) printf 'SKIP\t%s\tnot in the copy\n' "$d" ;;
                    *) return 2 ;;
                esac ;;
            NOBASE)
                [ "$line" = "$d" ] || return 2
                [ -n "$cur" ] && printf 'SKIP\t%s\tno %s\n' "$d" "$base"
                cur="" ;;
            B)
                a="${line%%$'\t'*}"; line="${line#*$'\t'}"
                b="${line%%$'\t'*}"; c="${line#*$'\t'}"
                [ "$a" = "$d" ] || return 2
                case "$b" in ''|*[!0-9]*) return 2 ;; esac
                case "$c" in ''|*[!0-9]*) return 2 ;; esac
                [ -n "$cur" ] || continue
                cds="${copy}${d#"$root"}@$base"
                cg="$(LC_ALL=C zfs get -H -p -o value guid "$cds" 2>&1)" || {
                    case "$cg" in
                        *"does not exist"*)
                            printf 'REFUSE\t%s\n' "'$d@$base' is on the target but the copy has no $cds -- its identity cannot be proved, so it is not rolled back"
                            return 1 ;;
                    esac
                    return 2; }
                case "$cg" in ''|*[!0-9]*) return 2 ;; esac
                if [ "$cg" != "$b" ]; then
                    printf 'REFUSE\t%s\n' "'$d@$base' on the target is not the copy's $base (guid $b, the copy has $cg) -- rolling it back by name would destroy state the copy does not hold"
                    return 1
                fi
                printf 'ROLL\t%s\n' "$d"
                txg="$c" ;;
            S)
                a="${line%%$'\t'*}"; c="${line#*$'\t'}"
                [ -n "$d" ] || return 2
                case "$a" in "$d@"?*|"$d#"?*) ;; *) return 2 ;; esac
                case "$c" in ''|*[!0-9]*) return 2 ;; esac
                [ -n "$cur" ] && [ -n "$txg" ] && [ "$c" -gt "$txg" ] && printf 'LOSS\t%s\n' "$a" ;;
            *) return 2 ;;
        esac
    done <<< "$out"
    return 0
}

# IS THE TARGET AT THE RECOVERY POINT? -- ASKED AS IDENTITY, PER DATASET.
#
# This used to ask `written@<point>`: how many bytes the dataset has written
# since that snapshot, with anything non-zero meaning "not at the point".
#
# That is the right question BEFORE a restore -- restore_remote_ahead still asks
# it -- and the wrong one AFTER, because `zfs rollback` ITSELF writes. Not a
# race and not a leftover from the run: a rewind rewrites the dataset's metadata
# into blocks born after the snapshot's txg, and `written@` counts exactly
# those. After a SUCCESSFUL rewind the number can never be zero.
#
# MEASURED 2026-08-31 on two lab pools, step by step. The residue is a
# CONSTANT -- one metadata block, one write per copy, rounded to the pool's
# sector size:
#
#     pool                    sector   redundant_metadata=all   =none
#     pve9 hdd (512B disks)      512                     1024     512
#     pve1 hdd (ashift=12)      4096                     8192    4096
#
# It does not move with the shape of the recovery: one file or five hundred,
# 4 MB or 64 MB, `rollback` or `rollback -r` -- and it appears even on a
# rollback where nothing had changed since the snapshot, where `referenced`
# comes back to the snapshot's value exactly. A fresh `recv` leaves zero, which
# is why only the rewind path ever tripped it.
#
# So that is how two datasets that landed exactly on the point were reported
# CHANGED AND UNFINISHED over a successful recovery: pve1's pool has 4 KB
# sectors and keeps two copies of metadata, and written@point read 8192.
#
# ONE GUID PER DATASET, NOT ONE FOR THE SUBTREE. REV-20260831-129: the first
# version took a single expected guid and applied it to every dataset the
# recursive enumeration found. A snapshot's guid belongs to that dataset's
# snapshot, so a perfectly valid child was reported as "the right name, a
# different snapshot" -- turning every successful recursive restore into a
# report that it needs a human. Comparing a child's identity with its parent's
# is a category error, not a strict check.
#
# So the caller sends a TABLE: one line per dataset, `<relative path>\t<guid>`,
# taken from the COPY side where the recovery point's identities actually live.
# The remote looks each dataset up by its own position under the root. A dataset
# with no entry was not part of this recovery and is not this check's business.
#
# What the verb promises is that each restored dataset's lineage ENDS at its own
# recovery point, so that is what is asked: the snapshot is there, it is THE one
# by guid, and nothing sits on top. Facts about identity, none of which a
# successful restore can disturb.
restore_remote_off_point() {   # <account@host> <target root> <recovery point> [depth] [map: rel<TAB>guid per line]
    local peer="$1" root="$2" point="$3" depth="${4-}" map="${5-}"
    ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$peer" "
        MAP='$map'
        for d in \$(zfs list -H -o name $depth -r '$root' 2>/dev/null); do
            rel=\"\${d#$root}\"
            want=''
            if [ -n \"\$MAP\" ]; then
                want=\$(printf '%s\n' \"\$MAP\" | awk -F'\t' -v r=\"\$rel\" '\$1==r{print \$2; exit}')
                # Not in the table: this dataset was not part of the recovery,
                # so its state is not this check's business.
                [ -n \"\$want\" ] || continue
            fi
            g=\$(zfs get -Hp -o value guid \"\$d@$point\" 2>/dev/null)
            case \"\$g\" in
                ''|-) echo \"\$d does not have that snapshot\"; continue ;;
            esac
            if [ -n \"\$want\" ] && [ \"\$g\" != \"\$want\" ]; then
                echo \"\$d has a snapshot NAMED $point but a DIFFERENT one -- guid \$g, expected \$want\"
                continue
            fi
            n=\$(zfs list -H -p -t snapshot -o name -s createtxg -d 1 \"\$d\" 2>/dev/null | tail -1)
            if [ -z \"\$n\" ]; then
                echo \"\$d could not be read\"
            elif [ \"\$n\" != \"\$d@$point\" ]; then
                echo \"\$d has \${n##*@} sitting on top of $point\"
            fi
        done
        exit 0" 2>/dev/null
}


# ------------------------------------------------------------------------------
#
# This is the step that writes. Everything above it decides whether it may, and
# everything below it is snapsend.sh doing what it already does.
#
# The order is the design, and it is not arrangeable: nothing is asked of the
# far side until the near side has proved it knows exactly what it would send.
#
#   1. the recovery point, resolved from the COPY's snapshots
#   2. the point is unambiguous under the ENGINE's own matching rule
#   3. the mode, CLASSIFIED from the data (never an operator choice)
#   4. the grant, read from the target, requiring that exact mode
#   5. the command, with flags DERIVED from the classification
#   6. the engine
#
# Steps 1-3 are local and free. Step 4 is the only question asked of another
# machine, and it is asked once the answer can be acted on -- asking first would
# mean holding a permission while still deciding what to do with it.
#
# THE MODE MAPPING, from the planner's strategy to the three the grant names:
#
#   full-absent                          -> create    nothing there to lose
#   increment | rollback | discard-live   -> rewind    a GUID-proven base exists
#   unproven, LOCAL target with a base    -> rewind    rolled back to that base (2026-10-15)
#   local rewind strategies, base NOT pinned to one source snapshot -> refuse
#   full-live | full-bare | unproven      -> replace   no valid base; full overwrite
#   ambiguous | remote | anything else    -> refuse
#
# `rollback` and `discard-live` remove divergent state, which is destructive in
# the ordinary sense -- but they are `rewind` here because a proven common base
# is what makes them a rewind rather than an overwrite, and that distinction is
# the one owner decision 4 draws. The planner's `unproven` is NOT "no base": the
# base IS GUID-proven and the source sits on it with nothing newer -- what is
# unproven is the live state (written=0 proves nothing, see REV-118). For a
# LOCAL target that is a rollback to the base; elsewhere it stays `replace`.
# "No base at all" is `full-live`, and stays `replace`.

# IS THIS DATASET THE ROOT OF THE DELEGATED SCOPE? A root is a scope dataset
# whose PARENT is not in the scope (RESTORE_GRANT_SCOPE, from the target's gate).
# The gate reports every delegated dataset, children included, and each grant is
# `zfs allow -u` without -l -- it reaches the descendants -- so a child whose
# parent is in the scope comes back under the parent's delegation when it is
# recreated. Only the root takes the delegation with it (2026-10-15, pve9).
restore_scope_is_root() {   # <dataset> -> 0 when it is a root of the scope
    local ds="$1" _g _p _in=0
    for _g in ${RESTORE_GRANT_SCOPE:-}; do [ "$_g" = "$ds" ] && _in=1; done
    [ "$_in" -eq 1 ] || return 1
    case "$ds" in
        */*) for _p in ${RESTORE_GRANT_SCOPE:-}; do [ "$_p" = "${ds%/*}" ] && return 1; done ;;
    esac
    return 0
}

# THE REPAIR, measured step by step on the lab (2026-10-15, pve9b): a recreated
# root has neither the relationship's delegation nor the restore's, and both
# come back only from root on that machine. --allow-restore re-applies its
# delegation on an unchanged grant since the same day (before, it answered
# "nothing changed" and left the root without it).
restore_scope_root_repair() {   # <host> <root dataset>
    log 0 "restore: the repair, as root ON ${1#*@}, then re-run this restore unchanged:"
    log 0 "restore:     zfs destroy -r $2     (only if it is still there and nothing on it is needed)"
    log 0 "restore:     zfs create -o canmount=noauto $2"
    log 0 "restore:     deploy.sh --commit-scope=<label>                 (the relationship's own delegation)"
    log 0 "restore:     deploy.sh --allow-restore=<label> --replace     (the restore's delegation)"
    log 0 "restore: the restore then lands on the empty root with recv -F (no destroy) and recreates the children under it."
    # Measured: --commit-scope on the bare root records the scope as that root
    # alone ("3 already gone"); the children work under its inherited delegation,
    # but the records say otherwise until the scope is committed again.
    log 0 "restore: and once it has succeeded, on ${1#*@} once more:  deploy.sh --commit-scope=<label>   -- so the scope records the children again."
}

# restore_guid_map <copy root> <point> -> "<relative path><TAB><guid>" per dataset of the copy
# subtree that has <point>; the relative path is the dataset's position UNDER the copy root
# ("" for the root), so the far side can match it to its position under the target root.
#
# A FUNCTION, and tested as one, since 2026-10-15: the same awk lived inline in restore_one
# with a literal line break inside its printf string (left by an edit on 2026-08-31,
# REV-129). awk rejected the whole program ("runaway string constant", printed three
# times in the owner's GUI run on pve10), the map came out EMPTY, and
# restore_remote_off_point with an empty map checks only the snapshot NAME -- the guid
# check REV-129 added had silently not run since the day it was written (P8).
restore_guid_map() {
    local copy="$1" point="$2"
    zfs list -H -p -t snapshot -o name,guid -r "$copy" 2>/dev/null \
        | awk -F'\t' -v c="$copy" -v pt="@${point}" '
            index($1, c) == 1 {
                n = $1
                if (substr(n, length(n) - length(pt) + 1) != pt) next
                ds = substr(n, 1, length(n) - length(pt))
                rel = substr(ds, length(c) + 1)
                # AT A NAME BOUNDARY. `index()==1` also matches a dataset that merely
                # STARTS with the copy name -- hdd/copyOTHER under hdd/copy -- which
                # would enter the table under a nonsense relative path.
                if (rel != "" && substr(rel, 1, 1) != "/") next
                printf "%s\t%s\n", rel, $2
            }'
}

# THE PRE-FLIGHT VERDICT of one dataset (restore_one, RESTORE_PREFLIGHT_ONLY=1): what --check and
# the refusal list print. Its own function since A-R2e (audit stage 5), so a test drives this
# code itself rather than a copy of its text; restore_one calls it unchanged.
restore_preflight_verdict() {   # <target: account@host:dataset or dataset> <copy> <mode> <point>
    local src="$1" copy="$2" mode="$3" point="$4"
    RESTORE_ONE_VERDICT="restorable by '$mode' from $point"
    # A-R1 (owner 2026-12-04, "Zostawiamy"): a dataset under the target
    # that the copy does not have is LEFT ALONE by the rewind -- named
    # here, so the question before the overwrite shows it.
    local _absent="" _arc=0 _ask=0
    case "$src" in
        *:*) [ "${RESTORE_STRATEGY:-}" = rollback ] && [ "${RESTORE_SCOPE_EXPANDED:-0}" -ne 1 ] && _ask=1 ;;
        *)   [ -n "${RESTORE_LOCAL_ROLLBACK_TO:-}" ] && _ask=1 ;;
    esac
    if [ "$_ask" -eq 1 ]; then
        _absent="$(restore_absent_children "$copy" "$src")"; _arc=$?
        if [ "$_arc" -ne 0 ]; then
            RESTORE_ONE_VERDICT="could not tell which datasets under '$src' the copy has"
            log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Refusing: a dataset the copy may have is not one to leave alone unnamed."
            return 1
        fi
    fi
    # A-R2b (audit stage 4): an OLDER common base is named here, with what the
    # rollback destroys on the target -- before, only the run's own log said it.
    case "$src" in
        *:*) if [ "${RESTORE_STRATEGY:-}" = rollback ] && [ -n "${RESTORE_ROLLBACK_TO:-}" ]; then
                 local _gone _gdepth="" _gplan _gprc
                 [ "${RESTORE_SCOPE_EXPANDED:-0}" -eq 1 ] && _gdepth="-d 0"
                 # B69/B77: the plan the run will follow -- members proved by GUID, the loss set
                 # by createtxg with bookmarks, only members that are really rolled back.
                 _gplan="$(restore_remote_rewind_plan "${src%%:*}" "${src#*:}" "$copy" "$RESTORE_ROLLBACK_TO" "$_gdepth")"; _gprc=$?
                 if [ "$_gprc" -eq 1 ]; then
                     RESTORE_ONE_VERDICT="$(printf '%s\n' "$_gplan" | awk -F'\t' '$1 == "REFUSE" { print $2; exit }')"
                     log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Refusing."
                     return 1
                 elif [ "$_gprc" -ne 0 ]; then
                     # A-R2d (audit stage 5): a failed read is "could not tell", never "no snapshot".
                     RESTORE_ONE_VERDICT="could not tell what the rollback to $RESTORE_ROLLBACK_TO destroys on the target"
                     log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Refusing: a rollback whose losses cannot be named is not one to ask about."
                     return 1
                 fi
                 _gone="$(printf '%s\n' "$_gplan" | awk -F'\t' '$1 == "LOSS" { print $2 }')"
                 [ "$RESTORE_ROLLBACK_TO" != "$point" ] \
                     && RESTORE_ONE_VERDICT="$RESTORE_ONE_VERDICT -- the target no longer has $point: rolled back to the common base $RESTORE_ROLLBACK_TO, then the increment"
                 RESTORE_ONE_VERDICT="$RESTORE_ONE_VERDICT -- destroyed on the target: $( [ -n "$_gone" ] && printf '%s' "$_gone" | paste -sd' ' - || printf 'no snapshot (only writes since %s)' "$RESTORE_ROLLBACK_TO")"
             fi ;;
    esac
    [ -n "$_absent" ] && RESTORE_ONE_VERDICT="$RESTORE_ONE_VERDICT -- left alone, not in the copy: $(printf '%s' "$_absent" | paste -sd' ' -)"
    return 0
}

restore_one() {   # <copy dataset> <original source, account@host:dataset or local>
    local copy="$1" src="$2"
    RESTORE_ONE_VERDICT=""
    # HAS THIS RUN ALREADY TOUCHED THE TARGET? Everything above section 6a
    # reads; everything from there down can destroy. A failure after the first
    # mutation is NOT the same event as a refusal before it -- the dataset is no
    # longer as it was found, and it is the only outcome that needs a human.
    # Carried in the exit status (2, against 1 for "nothing was changed") rather
    # than in a message, because the status is what the runner and a cron job
    # read.
    # NOT `local`, and that is the whole point: restore_one is run inside an
    # isolation subshell (restore_one_isolated) whose EXIT trap has to be able to
    # read this AFTER the function has left -- including when it left through a
    # `die` deep in a helper, where the function's locals no longer exist.
    RESTORE_ONE_CHANGED=0

    # ---- 1. the recovery point --------------------------------------------
    # Rows, not names: restore_plan_strategy needs creation and guid, and --at
    # resolves by creation because that is when the data was captured. A name
    # can disagree with it -- measured on this estate, where two hosts in
    # different timezones write different names for the same instant.
    local rows snaps point
    rows=$(zfs list -H -p -t snapshot -o name,creation,guid -s creation -d 1 "$copy" 2>/dev/null)
    if [ -z "$rows" ]; then
        RESTORE_ONE_VERDICT="the copy '$copy' has no snapshot to restore from"
        log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Nothing was changed."
        return 1
    fi
    snaps=$(printf '%s\n' "$rows" | awk -F'\t' '{print $1}' | awk -F'@' '{print $2}')

    if [ -n "${RESTORE_AT_EPOCH:-}" ]; then
        # Per dataset, nearest at-or-before -- for a FLAT relation each dataset
        # has its own frontier, so "the state at 12:00" is not one instant across
        # the subtree. A tie refuses rather than picking by list order.
        local _row
        _row="$(restore_at_pick "$RESTORE_AT_EPOCH" "$rows")"; local _prc=$?
        case "$_prc" in
            0) point="$(printf '%s' "$_row" | awk -F'\t' '{print $1}' | awk -F'@' '{print $2}')" ;;
            2) RESTORE_ONE_VERDICT="two snapshots share the newest creation time at or before --at, so the recovery point is a tie"
               log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Refusing rather than resolving it by list order."
               return 1 ;;
            *) RESTORE_ONE_VERDICT="nothing on '$copy' was captured at or before --at"
               log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Nothing was changed."
               return 1 ;;
        esac
    else
        point="${RESTORE_POINT_NAME:-}"
        if [ -z "$point" ]; then
            # R9 (audit 2026-12-04): the newest point by the same picker as --at, with the
            # ceiling raised -- `tail -1` resolved a shared newest creation by list order.
            local _nrow
            _nrow="$(restore_at_pick 99999999999 "$rows")"; local _nrc=$?
            case "$_nrc" in
                0) point="$(printf '%s' "$_nrow" | awk -F'\t' '{print $1}' | awk -F'@' '{print $2}')" ;;
                2) RESTORE_ONE_VERDICT="two snapshots share the newest creation time on '$copy', so the newest recovery point is a tie -- the NAME is not a tie-breaker"
                   log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Name one with --snapshot. Nothing was changed."
                   return 1 ;;
                *) RESTORE_ONE_VERDICT="no snapshot of '$copy' has a readable creation time"
                   log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Nothing was changed."
                   return 1 ;;
            esac
        fi
    fi

    # ---- 2. unambiguous under the engine's rule ----------------------------
    if ! restore_point_unique "$point" "$snaps"; then
        RESTORE_ONE_VERDICT="the recovery point '$point' is not unambiguous on '$copy'"
        return 1
    fi

    # ---- 3. the mode, classified ------------------------------------------
    # The strategy is computed HERE rather than handed in, so the runner needs
    # to know nothing about it and one dataset's classification cannot leak into
    # the next. The listing is filtered to the chosen point: a strategy derived
    # from snapshots NEWER than the recovery point would answer a different
    # question than the one being asked.
    local mode
    case "$src" in
        *:*)
            # REMOTE target: ask it. restore_plan_strategy answers `remote` here
            # by design -- it is the read-only planner and does not open ssh.
            local _st
            _st="$(restore_remote_state "$src")"
            if [ -z "$_st" ]; then
                RESTORE_ONE_VERDICT="could not read the state of '$src' -- the host did not answer"
                log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Refusing: 'I could not reach it' and 'there is nothing there' differ by an entire destroyed dataset."
                return 1
            fi
            if [ "$_st" = absent ]; then
                RESTORE_STRATEGY=full-absent
            elif [ "$_st" = bare ]; then
                # THERE, AND EMPTY -- and that is not the same overwrite as
                # "there, with a history that does not match".
                #
                # Both are `replace` to the grant: both put an older copy over
                # what a machine holds now, and that is the decision the owner
                # gates. They differ in what the ENGINE has to do, and the
                # difference decides whether the recovery is possible at all.
                #
                # A dataset with no snapshots takes a full stream through
                # `zfs recv -F` directly: no destroy, no re-create, and the only
                # permission needed is `receive`. Measured on the lab
                # 2026-08-28, sending into a freshly paired machine's empty
                # scope root -- "All datasets processed successfully".
                #
                # A dataset WITH a mismatched history cannot: recv refuses a
                # full stream onto existing snapshots, so that one really does
                # need -f, which destroys and recreates.
                #
                # Keeping them apart is what makes the ordinary disaster
                # recoverable. The fresh-machine case -- pair it, recover onto
                # it -- lands on an empty dataset every time, and -f could never
                # have done it: destroying the scope root destroys the
                # delegation, and recreating it needs permission on the parent
                # that a delegated account does not have (F23, same lab, same
                # afternoon, learned by doing it).
                RESTORE_STRATEGY=full-bare
            else
                # A common base exists when the target's head GUID is one this
                # copy also carries at or before the recovery point. That is the
                # same proof snapsend will require; asking early only names the
                # mode for the grant.
                # THE QUESTION IS WHETHER THE TARGET STILL HAS THE RECOVERY
                # POINT, not whether its HEAD is a snapshot the copy also has.
                #
                # The head test was wrong in the ordinary direction. A machine
                # that kept running after its last good backup always has a head
                # the copy never saw, so the commonest disaster of all
                # classified `full-live` -- destroy the dataset and re-send it
                # whole, under the one grant an operator is told to think twice
                # about -- when rolling back a snapshot or two reaches the point
                # exactly, with nothing on the wire.
                #
                # Measured on the lab, 2026-08-31: copy and source shared guid
                # 12279236860074163308 under the very snapshot being restored
                # to, one damage snapshot sat on top, and the run demanded
                # `replace`. A grant the common case cannot use is a grant
                # people learn to skip, which is how the dangerous one becomes
                # the default.
                local _pguid _hasrc
                _pguid="$(printf '%s\n' "$rows" | awk -F'\t' -v p="${copy}@${point}" '$1 == p {print $3; exit}')"
                restore_remote_has_guid "${src%%:*}" "${src#*:}" "$_pguid"; _hasrc=$?
                if [ "$_hasrc" -eq 2 ]; then
                    # Never read as "no". An unanswered question taken for
                    # absence escalates straight to destroying the dataset.
                    RESTORE_ONE_VERDICT="could not ask '$src' whether it still holds the recovery point $point"
                    log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Refusing: reading an unanswered question as 'no common base' is how a rewind becomes a full replace."
                    return 1
                fi
                if [ "$_hasrc" -ne 0 ]; then
                    # A-R2: no recovery point there -- an OLDER common base, by
                    # guid, before any talk of replacing the dataset whole.
                    local _bcut _base _brc
                    _bcut="$(printf '%s\n' "$rows" | awk -F'\t' -v p="${copy}@${point}" '{ print } $1 == p { exit }')"
                    _base="$(restore_remote_base "${src%%:*}" "${src#*:}" "$_bcut")"; _brc=$?
                    if [ "$_brc" -eq 2 ]; then
                        RESTORE_ONE_VERDICT="could not ask '$src' for a common base with the copy"
                        log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Refusing: an unanswered question read as 'no base' is how a rewind becomes a full replace."
                        return 1
                    elif [ "$_brc" -eq 0 ]; then
                        RESTORE_STRATEGY=rollback
                        RESTORE_ROLLBACK_TO="$_base"
                        log 1 "restore: $src no longer has $point; common base with the copy (by guid): $_base -- rolled back to it, then the increment up to $point"
                    else
                        RESTORE_STRATEGY=full-live
                    fi
                else
                    # The target still holds the recovery point, so a rollback
                    # can reach it. What has grown ON TOP of it decides the rest:
                    #
                    #   at or before the point -> an increment carries it forward
                    #   AFTER the point        -> going back, which no send can
                    #                             do. The target has to be rolled
                    #                             back, and that DESTROYS the
                    #                             snapshots between.
                    #
                    # Getting this wrong is not a failed transfer, it is a
                    # transfer that cannot exist: `zfs send -I A..B` with B older
                    # than A. Measured on the lab, where restoring to 15:51 while
                    # the target sat at 16:51 classified as `increment` and would
                    # have asked the engine for a stream backwards in time.
                    # THE WHOLE SUBTREE, not the root. A root sitting at the
                    # recovery point says nothing about its children, and the
                    # lab proved it: after one restore the root was at the point
                    # and both children were still ahead, so a root-only check
                    # said `increment`, skipped the rollback, and called the run
                    # a success over untouched damage.
                    #
                    # And "differs from", not "is ahead of". The narrower
                    # question missed the commonest disaster of all -- files
                    # deleted from a live filesystem with no snapshot taken
                    # since -- because nothing was newer, so nothing was ahead,
                    # so no rollback ran and the run reported success over the
                    # damage. See restore_remote_ahead's own header.
                    local _ahead
                    # Same depth rule as the verification below: when every
                    # dataset is its own scope entry, this one answers for
                    # itself. A parent would otherwise be rolled back because a
                    # child differs, and that child is about to be handled on
                    # its own line.
                    local _adepth=""
                    if [ "${RESTORE_SCOPE_EXPANDED:-0}" -eq 1 ]; then _adepth="-d 0"; fi
                    # THE EXIT STATUS, NOT ONLY THE STRING.
                    #
                    # restore_remote_ahead's own header promises the caller can
                    # tell "nothing differs" from "I could not ask" -- empty and
                    # zero versus empty and non-zero. The caller then tested
                    # `[ -n "$_ahead" ]` and threw the status away, so an ssh
                    # that never answered read as a target that needs nothing:
                    # no rollback, an empty increment, and a clean report over
                    # untouched damage.
                    #
                    # The same shape as F14 two hours earlier, in the same file:
                    # a function that carefully distinguishes two cases, and a
                    # caller that collapses them again. Writing the distinction
                    # into the probe is half the work; the half that decides
                    # anything is reading it.
                    local _arc
                    _ahead="$(restore_remote_ahead "${src%%:*}" "${src#*:}" "$point" "$_adepth")"; _arc=$?
                    if [ "$_arc" -ne 0 ]; then
                        RESTORE_ONE_VERDICT="could not ask '$src' whether it differs from $point"
                        log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Refusing: an unanswered question is not a clean target, and treating it as one is how a restore reports success over damage it never looked at."
                        return 1
                    fi
                    if [ -n "$_ahead" ]; then
                        RESTORE_STRATEGY=rollback
                        RESTORE_ROLLBACK_TO="$point"
                        log 1 "restore: differs from $point on the target: $(printf '%s' "$_ahead" | tr '\n' ' ')"
                    else
                        RESTORE_STRATEGY=increment
                    fi
                fi
            fi ;;
        *)
            if [ -z "${RESTORE_STRATEGY_PINNED:-}" ]; then
                local _cut
                _cut="$(printf '%s\n' "$rows" | awk -F'\t' -v p="${copy}@${point}" '
                    { print } $1 == p { exit }')"
                restore_plan_strategy "$copy" "$src" "$_cut" "$point" >/dev/null 2>&1 || :
            fi ;;
    esac
    # A LOCAL target goes backwards too (2026-10-15, lab pve9b). Section 6a below
    # rolled back a REMOTE target only; for a local one the planner said "SAM
    # ROLLBACK", nothing rolled back, the engine was handed a point the source
    # already held, skipped it ("already exists in target") and exited 0 -- and the
    # run reported "recovered" over a source that still had the newer snapshot and
    # the writes. The rollback target is the planner's GUID-proven base on the
    # source; with a base, `unproven` (nothing newer, nothing accounted) is the
    # same rollback, not a destroy-and-resend.
    RESTORE_LOCAL_ROLLBACK_TO=""
    case "$src" in
        *:*) ;;
        *)  case "${RESTORE_STRATEGY:-}" in
                rollback|discard-live|unproven|increment)
                    [ -n "${RESTORE_SRC_BASE_SNAP:-}" ] && RESTORE_LOCAL_ROLLBACK_TO="${RESTORE_SRC_BASE_SNAP#*@}"
                    # No base the planner could pin to ONE source snapshot (a duplicate
                    # guid, or the source changing between its reads): there is no point
                    # to roll back to, and the old fallbacks -- `unproven` -> -f, an
                    # increment onto an unrolled source -- are a destroy or a refusal
                    # nobody chose. Refused here instead. A pinned strategy (tests) is
                    # left to its own path.
                    if [ -z "$RESTORE_LOCAL_ROLLBACK_TO" ] && [ -z "${RESTORE_STRATEGY_PINNED:-}" ]; then
                        RESTORE_ONE_VERDICT="the common base with the copy could not be pinned to one snapshot on '$src'"
                        log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Refusing: there is no point to roll back to. Nothing was changed."
                        return 1
                    fi ;;
            esac ;;
    esac
    case "${RESTORE_STRATEGY:-}" in
        full-absent)                        mode=create ;;
        increment|rollback|discard-live)    mode=rewind ;;
        unproven)                           if [ -n "$RESTORE_LOCAL_ROLLBACK_TO" ]; then mode=rewind; else mode=replace; fi ;;
        full-live|full-bare)                mode=replace ;;
        ambiguous)
            RESTORE_ONE_VERDICT="the recovery point on '$copy' is ambiguous, so no mode can be classified"
            log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Refusing: guessing would destroy state under a decision nobody took."
            return 1 ;;
        *)
            RESTORE_ONE_VERDICT="no strategy was established for '$src' (got '${RESTORE_STRATEGY:-<none>}')"
            log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Refusing to act on an undetermined state."
            return 1 ;;
    esac

    # ---- 4. the grant ------------------------------------------------------
    # The one question asked of the far side. A LOCAL target needs none: the
    # machine at risk is this one, and whoever is running this already has root
    # on it -- which is the whole argument the pull form would have rested on.
    local host="${src%%:*}"
    case "$src" in
        *:*)
            local answer
            answer="$(restore_grant_ask "$host")" || answer=""
            if ! restore_grant_require "${RESTORE_LABEL:-}" "$answer" "$mode" "$host"; then
                RESTORE_ONE_VERDICT="'$host' does not grant '$mode' for this relationship"
                return 1
            fi ;;
        *)  log 1 "restore: $src is on this machine, so no grant is asked for -- the host at risk is the one running this." ;;
    esac

    # ---- 4b. replace needs the target UNMOUNTED, and only replace does -----
    #
    # `replace` is the mode with no common base, so the engine runs a full send
    # with -f: destroy the target and recreate it. Destroying a MOUNTED dataset
    # unmounts it first, and on Linux a delegated account cannot unmount even
    # with full `zfs allow` -- so on the delegated fleet this mode could be
    # granted, classified and refused by physics, several seconds in.
    #
    # Measured on the lab, 2026-08-27. The grant said replace, the mode
    # classified as replace, and the engine came back with:
    #
    #     cannot create 'hdd/labsrc/vm-900-disk-1': dataset already exists
    #     Hint: [...] -f requires root on 192.168.28.9.
    #
    # That hint is true and it is a dead end: nobody can "run it as root on
    # 192.168.28.9" -- the collector reaches that machine through a forced
    # command as the relationship account, by design. What is actually needed is
    # ONE unmount, by root, on the machine being recovered. The same restore then
    # goes through as the delegated account, which is how the second attempt
    # succeeded.
    #
    # Asked BEFORE the engine, not diagnosed after it: a destructive mode that
    # cannot complete should change nothing at all, and the operator should get
    # the one command that unblocks it rather than a hint pointing nowhere.
    # Only on `replace`: the other modes do not destroy the dataset, and paying
    # an ssh round trip on every ordinary recovery to answer a question only
    # this one asks would be a cost for nothing.
    # ---- 4a. a scope ROOT that is GONE cannot be created by the account -----
    # 2026-10-15, lab (L2c, k2-ab): with hdd/data destroyed on the source, the
    # run sent four creates and got four "cannot create 'hdd/data': permission
    # denied" -- the children fail too, they need the root as their parent. The
    # account has no `create` on the root's parent by design, so this cannot
    # succeed from this side; refused here, with the repair, before any engine.
    if [ "$mode" = create ]; then
        case "$src" in
            *:*)
                if restore_scope_is_root "${src#*:}"; then
                    RESTORE_ONE_VERDICT="'${src#*:}' is the ROOT of the delegated scope and it does not exist on '$host' -- the delegated account cannot create it (no permission on its parent, by design)"
                    log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Nothing was changed."
                    restore_scope_root_repair "$host" "${src#*:}"
                    return 1
                fi ;;
        esac
    fi

    if [ "$mode" = replace ]; then
        case "$src" in
            *:*)
                # REPLACING THE ROOT OF A DELEGATED SCOPE DESTROYS THE
                # DELEGATION ITSELF, and the account cannot put it back.
                #
                # `replace` runs the engine with -f, which destroys the target
                # dataset and recreates it. A `zfs allow` lives ON a dataset:
                # destroy it and the grant goes with it. Recreating it then
                # needs `create` on the PARENT -- which a delegated account
                # deliberately does not have, because that permission is the
                # whole scope boundary.
                #
                # Measured on the lab, 2026-08-28, and it is not a near miss.
                # A cross-host recovery aimed at a freshly paired machine
                # destroyed hdd/labsrc there, failed to recreate it, and left
                # the relationship unable to receive anything: no dataset, no
                # delegation, and no permission to make either. Repairing it
                # took root on the target and a re-grant.
                #
                # So it is refused BEFORE the engine, from the grant's own
                # answer -- the scope it names is exactly the set of roots this
                # applies to. A child of a granted dataset is fine: its parent
                # survives the destroy and carries the delegation.
                local _tgt_ds="${src#*:}" _ms
                # Only when -f is actually going to run. `full-bare` reaches
                # the same dataset through recv -F and destroys nothing, so
                # refusing it here would block the one shape this whole verb
                # exists for: a fresh machine, paired, with an empty dataset
                # waiting.
                local _g
                if [ "${RESTORE_STRATEGY:-}" != full-bare ]; then
                # AN UNKNOWN SCOPE REFUSES (2026-10-15). It used to make this check
                # inert -- "the safe way to be wrong" -- while the gate, from its
                # side, reported an unparseable scope as EMPTY because "an empty
                # scope makes the collector refuse". Each side counted on the
                # other; together they destroyed the scope root on pve9 (a
                # four-dataset scope the gate could not parse, a replace from the
                # mirror, permission denied on the re-create). Not knowing whether
                # this is the root is a reason not to destroy it.
                if [ -z "${RESTORE_GRANT_SCOPE:-}" ]; then
                    RESTORE_ONE_VERDICT="'$host' did not report the scope of its grant, so this run cannot tell whether '$_tgt_ds' is the ROOT of the delegated scope -- and 'replace' would destroy the delegation with it"
                    log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Nothing was changed."
                    log 0 "restore: update the package on '$host' (its gate reports the scope), or recover the CHILDREN, whose parent survives:  restore <from> <onto>:${_tgt_ds}/<child>"
                    return 1
                fi
                if restore_scope_is_root "$_tgt_ds"; then
                    RESTORE_ONE_VERDICT="'$_tgt_ds' is the ROOT of the delegated scope, and 'replace' would destroy the delegation with it"
                    log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Nothing was changed."
                    log 0 "restore: replace destroys the dataset and recreates it, but a 'zfs allow' lives ON the dataset -- destroying it takes the grant away, and recreating it needs permission on the PARENT, which a delegated account does not have and should not."
                    log 0 "restore: two ways round it, and both are decisions somebody takes on '$host':"
                    log 0 "restore:   recover the CHILDREN instead -- their parent survives and carries the delegation:  restore ${RESTORE_RELATION_LABEL:-<relation>} --target=${_tgt_ds}/<child>[,...]"
                    restore_scope_root_repair "$host" "$_tgt_ds"
                    return 1
                fi
                fi
                _ms="$(ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$host" \
                       "zfs list -H -o mounted,type '$_tgt_ds'" 2>/dev/null)"
                case "$_ms" in
                    "")  log 1 "restore: could not read whether '$_tgt_ds' is mounted on '$host' -- going ahead; the engine will say if it cannot proceed." ;;
                    yes*filesystem)
                        RESTORE_ONE_VERDICT="'$_tgt_ds' is MOUNTED on '$host', and 'replace' destroys and recreates it"
                        log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Nothing was changed."
                        log 0 "restore: destroying a mounted dataset unmounts it first, and on Linux a delegated account cannot unmount -- with or without 'zfs allow'. This is not something this side can work around."
                        log 0 "restore: one command, as root ON $host, and then re-run this restore unchanged:"
                        log 0 "restore:     zfs unmount '$_tgt_ds'"
                        log 0 "restore: nothing else needs root: the transfer itself runs as the relationship account."
                        return 1 ;;
                esac ;;
        esac
    fi

    # ---- 5. the command ----------------------------------------------------
    if ! restore_engine_argv "$copy" "$src" "$point" "$mode"; then
        RESTORE_ONE_VERDICT="could not build the engine command for mode '$mode'"
        return 1
    fi

    # ---- THE LINE WHERE READING ENDS ---------------------------------------
    #
    # Everything above is measurement and refusal: the recovery point, the
    # strategy, the grant, the scope-root and mounted-target checks, the engine
    # command. Nothing above has changed anything. Everything below can.
    #
    # So this is where a pre-flight stops. It is the SAME function, not a second
    # copy of those decisions -- a copy would be a separate list of refusals,
    # and two lists of refusals is how a pre-flight comes to pass a dataset the
    # real run then refuses. See restore_run_scope for why the whole scope is
    # asked before any of it is touched.
    # LIVE DATASETS (restore_live_guard): the running system and a running guest's disk are
    # refused here, with the other refusals -- the pre-flight and the real pass alike.
    local _lg
    restore_live_guard "$src" "$mode"; _lg=$?
    if [ "$_lg" -ne 0 ]; then
        [ "$_lg" -eq 3 ] && RESTORE_ONE_VERDICT="$RESTORE_ONE_VERDICT -- from $point"
        log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Nothing was changed."
        return 1
    fi
    if [ "${RESTORE_PREFLIGHT_ONLY:-0}" = 1 ]; then
        restore_preflight_verdict "$src" "$copy" "$mode" "$point"
        return $?
    fi

    # ---- 6a. going backwards, if that is what was asked --------------------
    # A recovery point OLDER than what the target holds cannot be reached by
    # sending: the snapshots in between have to go. This is the destructive half
    # of a restore, it is why `rewind` is a mode the grant names, and it happens
    # only after that grant has been read and required.
    #
    # -r on the rollback, and -R on nothing: `zfs rollback -r` destroys the
    # snapshots and bookmarks NEWER than the one named, on that dataset. Each
    # dataset of a subtree needs its own, because rollback is not recursive over
    # children -- so the loop is remote and explicit rather than implied.
    if [ "${RESTORE_STRATEGY:-}" = rollback ] && [ -n "${RESTORE_ROLLBACK_TO:-}" ]; then
        local _peer="${src%%:*}" _tgt="${src#*:}" _ds _list _failed=0
        if [ "$RESTORE_ROLLBACK_TO" = "$point" ]; then
            log 0 "restore: $src -- the target differs from $point (snapshots after it, writes since it, or both); rolling it back to reach that point. Whatever came after is destroyed."
        else
            log 0 "restore: $src -- the target no longer has $point; rolling it back to $RESTORE_ROLLBACK_TO (the common base with the copy) to send the increment to $point from there. Whatever came after $RESTORE_ROLLBACK_TO on the target is destroyed."
        fi

        # TWO ssh calls, and no remote command substitution in either.
        #
        # The first version put `$(zfs list ...)` inside the remote command. It
        # expanded HERE, on the collector, where that dataset does not exist --
        # so the loop was empty, nothing was rolled back, and the run reported
        # success. What made it look like it had worked was the engine's own
        # `recv -F` rolling back the one dataset it received into.
        #
        # Measured on the lab: the parent came back to the recovery point and
        # both children kept the damage, while the report said all recovered.
        # A quoting mistake that silently narrows a destructive operation to a
        # third of its scope is exactly the kind this project keeps paying for,
        # so the substitution is gone rather than escaped more carefully.
        local _rdepth=""
        if [ "${RESTORE_SCOPE_EXPANDED:-0}" -eq 1 ]; then _rdepth="-d 0"; fi
        # B69/B77: member by member, before anything is rolled back -- which members carry
        # the copy's $RESTORE_ROLLBACK_TO (by GUID), which are left alone, what goes.
        local _plan _prc _l
        _plan="$(restore_remote_rewind_plan "$_peer" "$_tgt" "$copy" "$RESTORE_ROLLBACK_TO" "$_rdepth")"; _prc=$?
        if [ "$_prc" -eq 1 ]; then
            RESTORE_ONE_VERDICT="$(printf '%s\n' "$_plan" | awk -F'\t' '$1 == "REFUSE" { print $2; exit }')"
        elif [ "$_prc" -ne 0 ]; then
            RESTORE_ONE_VERDICT="could not tell, dataset by dataset, what rolling '$_tgt' back to $RESTORE_ROLLBACK_TO does on '$_peer'"
        fi
        _list="$(printf '%s\n' "$_plan" | awk -F'\t' '$1 == "ROLL" { print $2 }')"
        if [ "$_prc" -eq 0 ] && [ -z "$_list" ]; then
            _prc=1; RESTORE_ONE_VERDICT="no dataset of '$_tgt' on '$_peer' carries the copy's $RESTORE_ROLLBACK_TO"
        fi
        if [ "$_prc" -ne 0 ]; then
            log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Nothing was changed."
            return $((RESTORE_ONE_CHANGED + 1))
        fi
        while IFS= read -r _l; do log 0 "restore:   $_l, left alone"; done < <(printf '%s\n' "$_plan" | awk -F'\t' '$1 == "SKIP" { print $2 " -- " $3 }')
        while IFS= read -r _l; do log 1 "restore:   destroyed by the rollback: $_l"; done < <(printf '%s\n' "$_plan" | awk -F'\t' '$1 == "LOSS" { print $2 }')
        # The loop is restore_remote_rewind (below, A-R1: a run test drives it with stubs).
        restore_remote_rewind "$src" "$_peer" "$_tgt" "$copy" "$_list" || return $((RESTORE_ONE_CHANGED + 1))
        # ONLY WHEN SNAPSHOTS ACTUALLY GO. A rollback that discards live
        # writes destroys nothing the copy has, so the relationship stays in
        # sync and the next backup runs -- measured on the lab, where the run
        # announced a jam and the very next pull said "All datasets processed
        # successfully". Asked before the rollback, because afterwards the
        # answer is gone.
        #
        # Recorded so the run can close by saying what this costs the BACKUP.
        # Rolling the source back to $point leaves the copy holding snapshots
        # the source no longer has, and the next pull of this relationship
        # refuses on exactly that -- correctly, because -F would destroy them.
        # A recovery that silently leaves the machine's protection jammed is
        # half an operation; the operator finds out at the next backup, or at
        # the next monitor alarm, or not at all.
        # ASK THE COPY, NOT THE SOURCE. The claim this feeds is about what the
        # COLLECTOR holds -- "the copy now holds snapshots the source no longer
        # has" -- and `$_newer` answers a different question: what the SOURCE was
        # about to lose. Those coincide only when the copy is level with the
        # source's head.
        #
        # Measured on the lab, 2026-08-31: the source carried a snapshot the copy
        # had never received (it did not match the pull's prefix). Rolling it
        # away cost the backup nothing, but the run announced a jam, named a
        # snapshot that exists on no collector, and offered `zfs rollback -r` ON
        # THE COPY as a way out. The very next pull then said "All datasets
        # processed successfully". An operator who believed the message would
        # have destroyed backup history to fix a problem they did not have.
        #
        # The guard this replaces already carried that exact lesson in words --
        # it had been measured once before -- and still asked the source.
        # Writing the distinction into a comment is not writing it into the
        # predicate.
        local _cnewer _cnewer_n
        _cnewer="$(printf '%s\n' "$rows" | awk -F'\t' -v p="${copy}@${point}" 'seen{print $1} $1==p{seen=1}')"
        _cnewer_n="$(printf '%s' "$_cnewer" | grep -c .)"
        [ -n "$_cnewer" ] && RESTORE_ROLLED_BACK+=("$copy -- ${_cnewer_n} snapshot(s) the source will no longer have: $(printf '%s' "$_cnewer" | tr '\n' ' ')")
    fi

    # ---- 6a (local). The same backwards step on THIS machine ---------------
    # Same rules as the remote loop above: every dataset of the subtree by name
    # (rollback is not recursive over children), a child that never had the base
    # is left alone, one that has it and refuses stops the run. No grant: the host
    # at risk is the one running this (see section 4).
    if [ -n "${RESTORE_LOCAL_ROLLBACK_TO:-}" ] && [ "${RESTORE_DRY_RUN:-0}" -ne 1 ]; then
        local _lds _llist _lfailed=0 _ldepth="" _lerr
        # The SAME depth the engine sends and the result check measures: the subtree
        # only when the engine recurses (-r), else this dataset alone. And below, a
        # dataset with no counterpart on the copy is not rolled back -- it is not
        # part of this recovery (text-checker 2026-10-15: `-r` with no depth would
        # have rolled back a source child the plan never named).
        [ "${RESTORE_ENGINE_RECURSED:-0}" -eq 1 ] || _ldepth="-d 0"
        log 0 "restore: $src -- rolling it back to $RESTORE_LOCAL_ROLLBACK_TO (the common base with the copy) to reach $point. Whatever came after it on the source is destroyed."
        _llist="$(zfs list -H -o name $_ldepth -r "$src" 2>/dev/null)"
        if [ -z "$_llist" ]; then
            RESTORE_ONE_VERDICT="could not list '$src' to roll it back"
            log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Nothing was changed."
            return $((RESTORE_ONE_CHANGED + 1))
        fi
        # The unmount and the rollback loop are restore_local_rewind (below, A-R8: a run
        # test drives it with stubs).
        restore_local_rewind "$src" "$copy" "$_llist" || return $((RESTORE_ONE_CHANGED + 1))
        # What it costs the BACKUP, said now: the copy keeps its snapshots newer
        # than the point, and the next run of a local relationship discards them
        # there (the copy follows its source -- P-0, snapsend `recv -F`, logged).
        local _lcnewer
        _lcnewer="$(printf '%s\n' "$rows" | awk -F'\t' -v p="${copy}@${point}" 'seen{print $1} $1==p{seen=1}' | sed 's/.*@//' | tr '\n' ' ')"
        [ -n "${_lcnewer// /}" ] && log 0 "restore: $copy still holds snapshot(s) newer than $point: ${_lcnewer% } -- the next run of this relationship discards them on the copy (it follows its source). Keep them first if they are needed: zfs send <copy>@<snapshot> | zfs recv <elsewhere> -- not a clone, which pins the snapshot so the next run cannot discard it and fails."
    fi

    # ---- 6. the engine -----------------------------------------------------
    log 0 "restore: $src <- $copy@$point  [$mode]"
    # The engine warns that a dataset with children is being sent without -r.
    # True, and not a problem here: those children are separate entries in this
    # run, each with its own classification and its own line in the report. Said
    # before the warning appears, so the operator is not left deciding whether a
    # recovery just skipped half the machine.
    if [ "${RESTORE_SCOPE_EXPANDED:-0}" -eq 1 ] && [ "${RESTORE_ENGINE_RECURSED:-0}" -eq 0 ]; then
        log 1 "restore:   (children of $copy, if any, are their own entries in this run -- the engine's 'neither -r nor -R' warning below is expected)"
    fi
    log 1 "restore:   ${RESTORE_ENGINE:-snapsend.sh} ${RESTORE_ENGINE_ARGV[*]}"
    if [ "${RESTORE_DRY_RUN:-0}" -eq 1 ]; then
        RESTORE_ONE_VERDICT="dry run -- the command above was NOT executed"
        restore_local_remount   # A-R8: nothing unmounted for the run stays unmounted
        return $((RESTORE_ONE_CHANGED + 1))
    fi
    # From here the engine may destroy: whatever happens next, this dataset
    # can no longer be reported as untouched.
    RESTORE_ONE_CHANGED=1
    local _erc=0
    bash "${RESTORE_ENGINE:?the engine path is not set}" "${RESTORE_ENGINE_ARGV[@]}" || _erc=$?
    restore_local_remount
    if [ "$_erc" -eq 0 ]; then
        # "THE ENGINE EXITED 0" AND "THE MACHINE HOLDS THE DATA AGAIN" ARE NOT
        # THE SAME SENTENCE, and the lab has produced a run where the first was
        # true and the second was false: a zero-length increment sent to a
        # dataset whose live filesystem still had the damage in it. Every
        # protection in this file sat upstream of that -- the grant was read,
        # the mode was classified, the point was proved unambiguous -- and none
        # of them is a measurement of the result.
        #
        # So the result is measured. Every dataset of the subtree must be AT the
        # recovery point -- by identity (the point with the copy's guid, nothing
        # newer on it), not by written@, which a rollback never leaves at 0.
        # Anything else is named, and the dataset is reported NOT recovered.
        #
        # A LOCAL target is measured below the remote one, by identity (2026-10-15).
        case "$src" in
            *:*)
                local _off
                # MEASURED OVER EXACTLY WHAT WAS SENT. When the scope lists
                # every dataset separately, the parent's entry is the parent and
                # nothing else -- verifying its whole subtree judged it on
                # children that are their own entries, still queued, and made
                # the verdict depend on loop order. Measured on the lab: the
                # parent reported NOT DONE while both its children were
                # recovered two lines further down.
                local _vdepth=""
                [ "${RESTORE_ENGINE_RECURSED:-0}" -eq 1 ] || _vdepth="-d 0"
                local _orc
                # The recovery point's guid, from the copy's own listing. Named
                # rather than left out: without it the check would accept a
                # snapshot that merely shares the NAME, which is the one mistake
                # this file refuses everywhere else.
                # ONE EXPECTED IDENTITY PER DATASET, taken from the copy side
                # where the recovery point's guids actually live, and keyed by
                # each dataset's position UNDER THE COPY ROOT so the far side can
                # match it to its own position under the target root.
                # REV-20260831-129: a single guid applied to a whole subtree
                # reported every valid child as a different snapshot.
                local _vmap
                _vmap="$(restore_guid_map "$copy" "$point")"
                _off="$(restore_remote_off_point "${src%%:*}" "${src#*:}" "$point" "$_vdepth" "$_vmap")"; _orc=$?
                if [ "$_orc" -ne 0 ]; then
                    # Same rule on the way out. "I could not check" is not
                    # "it is fine", and this is the last chance to say so.
                    RESTORE_ONE_VERDICT="the engine reported success and the result could NOT be verified -- '$src' did not answer"
                    log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Reporting it as not done: the transfer may well have worked, and nobody here has seen that it did."
                    return $((RESTORE_ONE_CHANGED + 1))
                fi
                if [ -n "$_off" ]; then
                    RESTORE_ONE_VERDICT="the engine reported success but the target is NOT at $point"
                    log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}:"
                    printf '%s\n' "$_off" | while IFS= read -r _l; do
                        [ -n "$_l" ] && log 0 "restore:   $_l"
                    done
                    log 0 "restore: reporting this as NOT recovered. A run that changed nothing must not be indistinguishable from one that worked."
                    return $((RESTORE_ONE_CHANGED + 1))
                fi ;;
            *)
                # LOCAL: measured too (2026-10-15 -- a local rewind reported
                # "recovered" with nothing done). By IDENTITY, not written@: a
                # successful rollback always leaves written@<point> != 0 (one
                # metadata block per copy, measured 2026-08-31). Per dataset: the
                # point is there with the copy's guid, nothing newer stands on it,
                # and `referenced` is back at the snapshot's -- the last one catches
                # live writes a skipped rollback would have left behind.
                local _loff="" _lvd="" _lds _lrel _lexp _lg _lnew _lrd _lrs _llist2
                [ "${RESTORE_ENGINE_RECURSED:-0}" -eq 1 ] || _lvd="-d 0"
                # "Could not check" is not "fine": an unreadable source list, or a
                # copy-side point that exists but whose guid cannot be read, is OFF.
                _llist2="$(zfs list -H -o name $_lvd -r "$src" 2>/dev/null)"
                [ -n "$_llist2" ] || _loff="${src}: could not list it to verify the result"$'\n'
                while IFS= read -r _lds; do
                    [ -n "$_lds" ] || continue
                    _lrel="${_lds#"$src"}"
                    # Not part of this recovery only when the copy has no such point there.
                    zfs list -H -o name "${copy}${_lrel}@${point}" >/dev/null 2>&1 || continue
                    _lexp="$(zfs get -H -p -o value guid "${copy}${_lrel}@${point}" 2>/dev/null)"
                    if [ -z "$_lexp" ]; then
                        _loff="${_loff}${_lds}: the copy's guid of ${point} could not be read"$'\n'
                        continue
                    fi
                    _lg="$(zfs get -H -p -o value guid "${_lds}@${point}" 2>/dev/null)"
                    _lnew="$(zfs list -H -t snapshot -o name -s createtxg -d 1 "$_lds" 2>/dev/null | tail -1)"
                    _lrd="$(zfs get -H -p -o value referenced "$_lds" 2>/dev/null)"
                    _lrs="$(zfs get -H -p -o value referenced "${_lds}@${point}" 2>/dev/null)"
                    if [ "$_lg" != "$_lexp" ]; then
                        _loff="${_loff}${_lds}: no ${point} with the copy's guid ${_lexp}"$'\n'
                    elif [ "$_lnew" != "${_lds}@${point}" ]; then
                        _loff="${_loff}${_lds}: a newer snapshot still stands on ${point}: ${_lnew#*@}"$'\n'
                    elif [ -z "$_lrd" ] || [ "$_lrd" != "$_lrs" ]; then
                        _loff="${_loff}${_lds}: live data differs from ${point} (referenced ${_lrd:-?} vs ${_lrs:-?})"$'\n'
                    fi
                done <<< "$_llist2"
                if [ -n "$_loff" ]; then
                    RESTORE_ONE_VERDICT="the engine reported success but the source is NOT at $point"
                    log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}:"
                    printf '%s' "$_loff" | while IFS= read -r _l; do
                        [ -n "$_l" ] && log 0 "restore:   $_l"
                    done
                    log 0 "restore: reporting this as NOT recovered. A run that changed nothing must not be indistinguishable from one that worked."
                    return $((RESTORE_ONE_CHANGED + 1))
                fi ;;
        esac
        RESTORE_ONE_VERDICT="$mode from $point"
        return 0
    fi
    # The engine's own diagnosis has already gone to stderr; do not paraphrase
    # it. What is added here is WHICH dataset it belonged to, because the caller
    # is looping and the operator is reading one report at the end.
    # A `create` THAT FAILED DESTROYED NOTHING, IF NOTHING IS THERE.
    #
    # RESTORE_ONE_CHANGED is set unconditionally before the engine, which is the
    # right default: from that line on the engine MAY destroy. For mode `create`
    # it may not -- the destination did not exist, so there was nothing to
    # destroy -- and reporting the dataset as "CHANGED AND UNFINISHED ... they
    # need a person" sends somebody to inspect a machine where nothing happened.
    #
    # Measured on the lab, 2026-08-31: a `--onto` aimed outside the destination's
    # grant failed on `create`, was reported CHANGED, and the summary said
    # "(0 recovered, 0 untouched)" -- claiming nothing was untouched while the
    # dataset plainly was. `rpool/proba` did not exist on that host before or
    # after, checked by hand.
    #
    # So it is DEMOTED only on proof: the target says the dataset is absent. A
    # partial receive that left something behind keeps the loud verdict, and so
    # does a host that did not answer -- "I could not ask" has never been "it is
    # fine" anywhere else in this file and is not going to start here.
    if [ "$RESTORE_ONE_CHANGED" -eq 1 ] && [ "$mode" = create ]; then
        case "$src" in
            *:*) [ "$(restore_remote_state "$src")" = absent ] && RESTORE_ONE_CHANGED=0 ;;
            *)   zfs list -H -o name "$src" >/dev/null 2>&1 || RESTORE_ONE_CHANGED=0 ;;
        esac
    fi
    RESTORE_ONE_VERDICT="the engine failed on '$mode' from $point (its own message is above)"
    return $((RESTORE_ONE_CHANGED + 1))
}

# ------------------------------------------------------------------------------
# THE WHOLE-RELATION RUN -- continue past a failure, and report per dataset
# What the recovery cost the BACKUP, said out loud at the end of the run.
#
# Measured on the lab, 2026-08-27: a restore rolled the source back an hour, the
# recovery was correct and complete, and the NEXT hourly pull of that same
# relationship refused -- because the copy still held the snapshot of the period
# that had just been rolled away, and continuing would have destroyed it. That
# refusal is right. What was wrong is that nothing said it was coming: the
# restore reported a clean run and left the machine's protection jammed until
# somebody read a cron log.
#
# So the run closes by naming it. Not a warning about a risk -- a statement of a
# state that now exists, with the two ways out and what each one costs.
restore_report_backup_cost() {
    [ "${#RESTORE_ROLLED_BACK[@]}" -gt 0 ] || return 0
    local d
    log 0 "restore: ---- what this costs the backup ----"
    log 0 "restore: the source was rolled back past snapshots it had, so the copy on this collector now holds snapshots the source no longer has:"
    for d in "${RESTORE_ROLLED_BACK[@]}"; do
        log 0 "restore:   $d"
    done
    # 2026-10-15 (lab, k2-ab): this used to say the next backup WILL REFUSE. That
    # stopped being true on 2026-10-08 (P-0): a backup copy follows its source,
    # and the next pull DISCARDED both snapshots with "follows its source --
    # discarding 2 snapshot(s)", rc=0. What is left to say is the deadline.
    log 0 "restore: the next backup of this relationship DISCARDS them -- the copy follows its source (logged as 'follows its source -- discarding'), and whatever replicates from this copy follows it in turn. After that the period the source rolled away exists nowhere."
    log 0 "restore: to KEEP that period, act before the next scheduled run (this relationship's pause ended with this run):"
    log 0 "restore:   zfs-backup.sh pause-client ${RESTORE_RELATION_LABEL:-<relation>}   then copy what you need aside -- zfs send <copy>@<snapshot> | zfs recv <elsewhere> -- and resume-client. Not a clone: a clone pins the snapshot, the next run cannot discard it and fails."
    log 0 "restore: to let it go, do nothing -- the next run clears it without root and without re-sending anything."

}

# A RECOVERED FILESYSTEM THAT IS NOT MOUNTED IS NOT YET USABLE, AND THE RUN
# USED TO END WITHOUT MENTIONING IT.
#
# Measured on the lab, 2026-08-27, restoring a dataset the disaster had removed
# entirely. It came back with the right mountpoint and the right properties, the
# run reported "all 1 dataset(s) in scope recovered" -- and /hdd/labsrc/
# vm-900-disk-1 did not exist, because the dataset was not mounted.
#
# The cause is not a bug to fix silently: `canmount=noauto` travels in the
# stream from the copy, and the collector sets it deliberately so that twenty
# machines' filesystems do not mount themselves over each other on one host.
# The right value on the copy is the wrong value on the machine being recovered,
# and the stream cannot know which side it is landing on.
#
# So this REPORTS rather than mounts. A recovery is not the moment to mount
# something automatically: the operator may want to look before the guest does,
# the mountpoint may be occupied, and `canmount=noauto` may be exactly what that
# dataset is supposed to carry. What they must not have to discover for
# themselves is that the data is there and invisible.
#
# ZVOLs are skipped -- they have no mountpoint and nothing to say.
# A RAW RECOVERY ONTO THIS MACHINE comes back locked, its own encryption root
# (lib-rekey.sh). Here the key is on this host and this run is root, so it gets the key
# again at once -- the same thing deploy.sh --deny-restore does for a recovery onto
# another machine. Owner, 2026-10-23: remote or local, the admin does the same: nothing.
restore_rekey_local() {
    [ "${#RESTORE_LANDED[@]}" -gt 0 ] || return 0
    [ "$(id -u)" -eq 0 ] || return 0
    local d _rl_local=() _rl_line
    for d in "${RESTORE_LANDED[@]}"; do
        case "$d" in *:*) ;; *) _rl_local+=("$d") ;; esac
    done
    [ "${#_rl_local[@]}" -gt 0 ] || return 0
    rekey_raw_recovered "$(rekey_host_keys)" "${_rl_local[@]}" | while IFS= read -r _rl_line; do
        log 0 "restore: key: ${_rl_line#* }"
    done
    return 0
}

restore_report_mount_state() {
    [ "${#RESTORE_LANDED[@]}" -gt 0 ] || return 0
    local d peer ds line name typ cm mnt said=0 any_peer="" seen=" "
    # ONCE PER DATASET (P9, owner 2026-10-15): RESTORE_LANDED holds the root and each
    # child on its own, and every entry is listed with -r, so children came out twice.
    for d in "${RESTORE_LANDED[@]}"; do
        case "$d" in
            *:*) peer="${d%%:*}"; ds="${d#*:}" ;;
            *)   peer="";        ds="$d" ;;
        esac
        local out
        if [ -n "$peer" ]; then
            out="$(ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$peer" "zfs list -H -o name,type,canmount,mounted -r '$ds'" 2>/dev/null)"
        else
            out="$(zfs list -H -o name,type,canmount,mounted -r "$ds" 2>/dev/null)"
        fi
        # An unreadable answer is not "everything is mounted". Say which it was.
        if [ -z "$out" ]; then
            log 0 "restore: could not read the mount state of '$d' after recovering it -- the data landed, but whether it is reachable is unverified."
            said=1
            continue
        fi
        while IFS=$'\t' read -r name typ cm mnt; do
            [ "$typ" = filesystem ] || continue
            [ "$mnt" = no ] || continue
            case "$seen" in *" ${peer}:${name} "*) continue ;; esac
            seen="$seen${peer}:${name} "
            [ -n "$peer" ] && any_peer="$peer"
            if [ "$said" -eq 0 ]; then
                log 0 "restore: ---- recovered, and not mounted ----"
                said=1
            fi
            log 0 "restore:   $name (canmount=$cm) -- the data is there and the mountpoint is empty until it is mounted."
        done <<< "$out"
    done
    [ "$said" -eq 1 ] || return 0
    log 0 "restore: canmount=noauto travels in the stream from the copy, where it is correct -- a collector must not mount twenty machines' filesystems over each other. On the machine being recovered it is usually not what you want."
    log 0 "restore: mount one now with:  zfs mount <dataset>    and to have it come back at boot:  zfs set canmount=on <dataset>"
    log 0 "restore: not done for you on purpose: a recovery is not the moment to mount something without being asked."
    # P10 (owner 2026-10-15): the machine recovered ONTO remounts, as root, what was
    # mounted when it issued the grant -- when the grant is taken back. The delegated
    # account cannot mount (measured on pve9b: "Insufficient privileges").
    [ -z "$any_peer" ] || log 0 "restore: on ${any_peer#*@}, what was mounted before the grant is mounted again, and what came back raw gets its key again, when the grant is taken back:  deploy.sh --deny-restore=<the name this collector has there, usually $(hostname -s 2>/dev/null || hostname)>"
}

# THE SCHEDULE KEEPS RUNNING WHILE A RECOVERY IS IN PROGRESS.
#
# Owner question, 2026-08-27: should the collector's cron not be paused while
# the machine it backs up is being restored? It should, and the measurement
# behind that is not hypothetical -- it happened during this lab. The
# source-side prune fired at :21, applied its GFS retention to a source that a
# restore had just rolled back, and destroyed
# automated_hourly_2026-08-27_18-15-00 -- the recovery point itself. The
# relationship was left with no common snapshot at all.
#
# Three jobs run from this collector against this relationship: the pull, the
# prune of the copy, and the prune of the SOURCE over ssh. Every one of them can
# collide with a recovery, and the two prunes are the ones that destroy things.
#
# WHICH PAUSE. Not the hard one. `disable-client` makes the PEER refuse this
# relationship's data-plane commands -- and a push restore reaches that peer
# through exactly those commands, so a hard disable would block the recovery it
# was meant to protect. The logical pause is the right instrument: it stops the
# jobs on this side, and leaves the channel this run needs open.
#
# A PRECONDITION, NOT A COURTESY. Owner decision, 2026-08-27: "kazdy restore
# musi zostac poprzedzony pauza. Grant i pausa. [...] dopiero wtedy maszyna jest
# gotowa do przyjmowania backupow z kolektora."
#
# Two things make a machine ready to be written to, and they answer different
# questions. The GRANT is the target's consent: that machine agreed to receive
# this. The PAUSE is the schedule standing down: nothing else is going to touch
# either side while the recovery runs. A restore with one and not the other is
# either unauthorised or racing.
#
# So a pause that cannot be taken REFUSES the run. The first version of this
# warned and continued, on the reasoning that refusing a recovery over an
# orchestration switch would be the worse mistake. The owner decided otherwise,
# and the lab is the argument: the schedule destroyed a recovery point during a
# recovery, and "we warned you" is not a state anybody can act on at 3am.
#
# WHAT IT COVERS. Since 2026-08-27, all four: snapget.sh, snapsend.sh,
# check-snap-age.sh and -- new, and the reason this changed -- delsnaps.sh, the
# only engine that destroys. What the marker cannot do by itself is reach a
# crontab that was generated before delsnaps had -L, so the coverage is
# MEASURED on the installed crontab rather than assumed; see
# restore_pause_coverage.
#
# Only what we took is given back. A relationship a human paused before this run
# stays paused after it -- their decision is not this run's to undo.
RESTORE_PAUSED_BY_US=""

# Overridable for the same reason snapsend.sh, snapget.sh and delsnaps.sh make
# it overridable -- one spelling of where the marker lives, and a harness that
# wants to test the paused path can create a REAL pause instead of being handed
# a way around the check.
RELATIONSHIPS_DIR="${RELATIONSHIPS_DIR:-/var/lib/zfs-snapshot-all/relationships}"

restore_pause_take() {   # <relation label>
    local label="$1"
    [ -n "$label" ] || return 0
    [ -x "$SCRIPT_DIR/zfs-backup.sh" ] || { log 1 "restore: no zfs-backup.sh beside this script, so the relationship cannot be paused for the run"; return 0; }
    if [ -f "$RELATIONSHIPS_DIR/$label/paused" ]; then
        log 0 "restore: '$label' is ALREADY paused -- leaving it that way, and not resuming it at the end. Somebody paused it deliberately."
        # Coverage is a property of the PAUSE, not of who took it. Reported here
        # too, or a recovery that ran under somebody else's pause would be the
        # one that never heard the crontab was not gated.
        restore_pause_coverage "$label"
        return 0
    fi
    if bash "$SCRIPT_DIR/zfs-backup.sh" pause-client "$label" --reason="restore in progress" >/dev/null 2>&1; then
        RESTORE_PAUSED_BY_US="$label"
        log 0 "restore: paused '$label' for the duration of this run -- the scheduled pull, the prune and the monitor will all skip."
        restore_pause_coverage "$label"
        return 0
    fi
    log 0 "restore: could NOT pause '$label', so this recovery does not start. A restore needs BOTH: the target's grant, and this relationship's schedule stood down -- otherwise the pull, the prune and the monitor keep running against data that is being rewritten underneath them."
    log 0 "restore: pausing writes $RELATIONSHIPS_DIR/$label/paused and needs root on THIS collector. Take it yourself and re-run:"
    log 0 "restore:     zfs-backup.sh pause-client $label --reason='restore'"
    log 0 "restore: a pause you took stays yours -- this run will not lift it at the end."
    return 1
}

# IS THE PAUSE ACTUALLY COVERING THE PRUNE, on this host, right now?
#
# The marker is only as good as the jobs that read it. delsnaps.sh gained -L on
# 2026-08-27 and gen-cron emits it -- but a crontab generated before that still
# carries prune lines with no -L, and those keep destroying snapshots through
# any pause. That is not a hypothetical: it is the state this estate was in when
# the prune destroyed a recovery point mid-campaign.
#
# So it is measured rather than assumed, on the installed crontab, and reported
# as a count of lines that cannot be gated at all. Attribution is deliberately
# not attempted: a delsnaps line WITHOUT -L belongs to no relationship as far as
# the pause is concerned, which is exactly what makes it dangerous, and guessing
# which one it was meant for would be the same class of mistake as the guessing
# this file refuses everywhere else.
#
# Advisory: it reports and does not refuse. The pause IS in effect for
# everything that reads it, the grant has been checked, and stopping a recovery
# over a stale crontab would strand the operator with no way forward but the one
# this message already gives them.
restore_pause_coverage() {   # <relation label>
    local label="$1" u n=0 total=0 line
    for u in root "${SUDO_USER:-}" zfsbackup "zfsbackup-$label"; do
        [ -n "$u" ] || continue
        while IFS= read -r line; do
            # Not relationship prunes (owner's restore on pve9, 2026-10-19: "2 of 28 ...
            # carry NO -L" were replica usb1's lines): a commented line runs nothing (the
            # replica's '#on-insert' template), and a replica job (zfs-media-gate.sh attach)
            # prunes only its own medium, never a relationship's recovery points.
            case "$line" in '#'*|*zfs-media-gate.sh*) continue ;; esac
            case "$line" in
                *delsnaps.sh*)
                    total=$((total + 1))
                    case "$line" in *" -L "*) ;; *) n=$((n + 1)) ;; esac ;;
            esac
        done < <(crontab -l -u "$u" 2>/dev/null)
    done
    [ "$total" -gt 0 ] || return 0
    if [ "$n" -eq 0 ]; then
        log 1 "restore: all $total prune line(s) in the installed crontab carry -L, so the pause reaches them."
        return 0
    fi
    log 0 "restore: WARNING -- $n of $total prune line(s) in this host's crontab carry NO -L, so the pause does NOT stop them. They can destroy snapshots on either side while this recovery runs."
    log 0 "restore: that is a crontab generated before delsnaps.sh had -L (2026-08-27). Regenerate it: zfs-backup.sh gen-cron --install (or re-run activate-client for the relationships involved)."
    log 0 "restore: until then, the only complete stop is to hold the whole crontab off for the recovery -- which also stops jobs that are not ours, so it is a decision, not a default."
    return 0
}

restore_pause_release() {
    [ -n "$RESTORE_PAUSED_BY_US" ] || return 0
    local label="$RESTORE_PAUSED_BY_US"
    RESTORE_PAUSED_BY_US=""
    if bash "$SCRIPT_DIR/zfs-backup.sh" resume-client "$label" >/dev/null 2>&1; then
        log 0 "restore: resumed '$label' -- the schedule takes over again."
    else
        log 0 "restore: WARNING -- '$label' was paused for this run and could NOT be resumed. Its backups are STOPPED until you run: zfs-backup.sh resume-client $label"
    fi
}

# Also on the way out of an interrupted run: a relationship left paused by a
# crash is a backup that silently stops, which is the failure this project has
# spent the most time making impossible elsewhere.
#
# Same fence as the die override above -- a harness that sources this file would
# otherwise install an EXIT trap into ITS shell, and the explicit release in
# restore_run_scope already covers every ordinary path.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    trap 'restore_pause_release; [ -z "${RESTORE_GRANT_SEEN:-}" ] || rm -f "$RESTORE_GRANT_SEEN"' EXIT
fi

# WHERE DOES A DESTINATION RELATION LIVE?
#
# `restore A B` recovers relation A's copy onto relation B's machine. B supplies
# one thing here and it is the only thing: the transport -- account@host. Its
# dataset paths are NOT consulted, because the owner's grammar says the bare
# form keeps the SOURCE paths, and the pair form names the destination path
# explicitly. Reading B's paths and mapping onto them would be a third opinion
# about where the data goes, which is one more than there should be.
#
# Taken from B's first recorded section, which is where every other reader in
# this file gets a relationship's transport. A relation that records nothing has
# no machine to name, and that is a refusal rather than a default.
restore_dest_peer() {   # <config> <destination label> -> account@host; 1 unknown, 3 a LOCAL relation
    local config="$1" label="$2" rows first
    rows="$(restore_resolve_try "$config" "$label" "" orig)" || return 1
    first="$(printf '%s\n' "$rows" | head -1 | cut -f1)"
    # Any supported remote spelling names the machine -- `host:ds` as much as
    # `user@host:ds` (REV-20261017-153: the host-only form fell through to the
    # LOCAL answer below and a beside-restore landed on the collector's path).
    if restore_addr_machine "$first"; then return 0; fi
    case "$first" in
        # A LOCAL relation's sources are paths on this host. The host DOES record
        # it, so "not one this host records" is false -- and that is what the
        # window's "obok" said for every local relation (lab, 2026-10-17). The
        # caller decides what a local destination may mean.
        ?*) return 3 ;;
        *) return 1 ;;
    esac
}

# THE DESTINATION FOR EVERY DATASET IN SCOPE.
#
# Fills RESTORE_SCOPE_DEST[] alongside RESTORE_SCOPE_SRC[]. With no destination
# it is the recorded source, element for element -- which is what every restore
# before 2026-08-28 did, so that path is unchanged rather than reimplemented.
#
# The two forms, and both come straight from the owner's grammar of 2026-08-13:
#
#   restore A    B        every dataset of A onto B, KEEPING THE SOURCE PATHS
#   restore A:ds B:ds2    that dataset (and its subtree) onto B, under ds2
#
# The subtree case is why this is a relative-path rule rather than a rename: an
# `A:ds` that covers children expands to all of them (see the expansion in
# cmd_restore), and each child has to land under ds2 at the same relative
# position. Arithmetic on two named paths -- no probing, no inference.
# THE LONGEST PREFIX COMMON TO A SET OF DATASET PATHS, AT NAME BOUNDARIES.
#
# `rpool/data/vm-101` and `rpool/data/vm-1010` share `rpool/data`, NOT
# `rpool/data/vm-101`. A character-wise prefix would rebase the second one under
# a path built out of half of the first one's name -- which is a legal ZFS name,
# so nothing downstream would object.
#
# Returns 1 with no output when the paths share nothing: that is a relationship
# for which "rebased here" has no single meaning, and the caller refuses.
restore_common_root() {   # <path>...
    local base="$1"; shift
    local p
    for p in "$@"; do
        while [ -n "$base" ] && [ "$p" != "$base" ] && [ "${p#"$base"/}" = "$p" ]; do
            case "$base" in
                */*) base="${base%/*}" ;;
                *)   base="" ;;
            esac
        done
        [ -n "$base" ] || return 1
    done
    printf '%s' "$base"
}

# BUILD THE `--onto` REBASE PAIRS.
#
# Two shapes, and both end as the same list of (from, to) pairs so that
# restore_scope_dest has one rule rather than two:
#
#   selection given   pairs positionally with the selection, same length
#   no selection      ONE destination, and the whole relationship is rebased
#                     there from the common root of its recorded sources
#
# Positional rather than set-wise, per the owner's decision of 2026-08-26 applied
# unchanged: writing the disks in a different order on the two sides says
# something the operator did not mean, and sorting it out for them hides exactly
# the mistake this form exists to let them state precisely.
restore_onto_plan() {   # <selection given: 0|1> <onto list> <from root>...
    # WHETHER A SELECTION WAS GIVEN IS PART OF THE GRAMMAR, not something to be
    # inferred from how many roots arrived. REV-20260831-128: the two public
    # forms have different contracts --
    #
    #   with --source/--target : --onto is a positional list of the SAME length
    #   with no selection      : ONE --onto path rebases the whole relationship
    #
    # -- and both call sites handed over an array of roots in exactly the same
    # shape, so the helper could not tell them apart. `--target a,b --onto x`
    # then took the whole-relation branch: it derived a common root and built
    # destinations the operator never stated as pairs. On a destructive
    # cross-host restore, turning an invalid pairing request into a different
    # valid mapping is a targeting error, not a convenience.
    local selected="$1" list="$2"; shift 2
    RESTORE_ONTO_FROM=(); RESTORE_ONTO_TO=()
    local -a to=()
    local item
    # `printf '%s'` and not '%s\n': without a trailing newline the LAST field has
    # no line terminator, `read` returns non-zero on it, and the loop body never
    # runs for it. Measured: a single-item --onto list resolved to ZERO items,
    # and the refusal then complained the two lists were different lengths --
    # a message describing a symptom two steps downstream of the cause.
    while IFS= read -r item; do
        [ -n "$item" ] || die "restore: --onto has an empty entry -- a stray comma. Every position has to name a dataset, because position is what pairs it with the one it replaces."
        to+=("$item")
    done < <(printf '%s\n' "$list" | tr ',' '\n')

    local n_to="${#to[@]}" n_from="$#"
    if [ "$n_from" -eq 0 ]; then
        die "restore: --onto needs something to rebase, and nothing resolved."
    fi

    local -a from=()
    if [ "$selected" -eq 1 ]; then
        # An explicit selection: lengths must match, including the case where
        # one destination was given for several selected datasets. That is the
        # mistake this refusal exists for -- an operator who left a path out.
        [ "$n_to" -eq "$n_from" ]             || die "restore: --target/--source names $n_from dataset(s) and --onto names $n_to. When the datasets are selected explicitly the two lists are read as PAIRS, in order, so they have to be the same length. One --onto path rebases a WHOLE relationship, and that form is the one with no selection at all -- naming both is a different request, and guessing which you meant would aim a destructive recovery somewhere you did not write down."
        from=("$@")
    elif [ "$n_to" -eq 1 ] && [ "$n_from" -gt 1 ]; then
        # THE WHOLE RELATIONSHIP, REBASED. A VM with four disks is four recorded
        # sections, so "read the root, never infer it" would have refused the
        # exact disaster this form exists for. The base is derived -- and
        # therefore printed, see restore_report_rebase: an inference the operator
        # confirms is not a guess, an inference nobody sees is.
        local base
        base="$(restore_common_root "$@")" || \
            die "restore: --onto with one path means 'rebase the whole relationship here', and this relationship's recorded sources share no common root -- $*. There is no single position to rebase them from, so name each side explicitly with --target and a matching --onto list."
        from=("$base")
    else
        [ "$n_to" -eq "$n_from" ] || \
            die "restore: --onto names $n_to dataset(s) and the selection names $n_from. They are read as PAIRS, in order, so the two lists have to be the same length. Refusing rather than recovering fewer datasets than were named."
        from=("$@")
    fi

    local i j
    for (( i=0; i<${#to[@]}; i++ )); do
        for (( j=0; j<i; j++ )); do
            [ "${to[$i]}" != "${to[$j]}" ] || \
                die "restore: --onto names '${to[$i]}' twice (positions $((j + 1)) and $((i + 1))). Two datasets cannot land on one, and deciding which of them wins is not this command's call."
        done
        RESTORE_ONTO_FROM+=("${from[$i]}")
        RESTORE_ONTO_TO+=("${to[$i]}")
    done
    return 0
}

restore_scope_dest() {   # <config> <source address> <destination address or "">
    local config="$1" from="$2" onto="$3"
    RESTORE_SCOPE_DEST=()
    local i n="${#RESTORE_SCOPE_SRC[@]}"

    if [ -z "$onto" ]; then
        for (( i=0; i<n; i++ )); do RESTORE_SCOPE_DEST+=("${RESTORE_SCOPE_SRC[$i]}"); done
        return 0
    fi

    # HANDED IN BY THE FILE THAT OWNS THE ENDPOINTS, exactly like the ssh
    # options beside it. zfs-backup.sh resolved the destination's client record
    # to open the connection; the account@host it used is the same one the
    # transfer must be addressed to, so taking a second answer from the config
    # here would be two opinions about which machine this recovery is aimed at.
    #
    # It also means a destination only has to be PAIRED, not activated. An
    # activated twin owns its own (empty) copy sections, so after
    # move-to-client it would own two sets -- the real copy it took over and
    # the empty one it was born with, both pulling the same source into
    # different places. Found by walking the lab setup on paper before running
    # it.
    #
    # The config lookup stays as the fallback for a destination that IS in the
    # config but whose record the dispatch could not read.
    local peer="${RESTORE_DEST_PEER:-}"
    if [ -z "$peer" ]; then
        local _dp_rc=0
        peer="$(restore_dest_peer "$config" "${onto%%:*}")" || _dp_rc=$?
        if [ "$_dp_rc" -eq 3 ] && [ "${onto%%:*}" = "${from%%:*}" ]; then
            # THE LOCAL RELATION, BESIDE ITSELF: `restore L L --onto <path>`, the
            # form the window composes for "obok". Source, copy and destination
            # are all on this host, so the destination is a local path and
            # nothing is reached over ssh -- restore_one treats a path without a
            # host as local and asks no grant for it. Only the relation's OWN
            # label is accepted: a local destination for another relation's copy
            # is a cross-relation recovery nobody decided.
            peer=""
        elif [ "$_dp_rc" -eq 3 ]; then
            die "restore: the destination relationship '${onto%%:*}' is LOCAL to this host and '${from%%:*}' is a different relationship. A local relation is a destination only for its own copies: restore ${onto%%:*} ${onto%%:*} --onto <dataset>. Another relationship's copy goes onto this pool with: restore --from-copy <copy> --onto <dataset>. Nothing was changed."
        elif [ "$_dp_rc" -ne 0 ]; then
            die "restore: the destination relationship '${onto%%:*}' is not one this host records, so there is no machine to recover onto. Pair it first -- a destination is a relationship this collector already holds a key for, not a hostname, and it is NOT read as one: guessing is how a recovery lands on the wrong machine."
        fi
    fi

    # THE REBASE PAIRS. `--onto` fills them (restore_onto_plan); the retired
    # `A:ds B:ds2` spelling produces the single-pair case, which is why that
    # form needs no separate arithmetic here and can be deleted without touching
    # this loop.
    local -a of=() ot=()
    if [ "${#RESTORE_ONTO_FROM[@]}" -gt 0 ]; then
        # NORMALISED THE SAME WAY AS srcpath BELOW, and that is the whole point
        # of doing it here rather than at the call site: the two are compared, so
        # they have to be stripped by the same hand.
        #
        # A relationship's datasets carry a transport prefix -- `account@host:ds`
        # -- while the loop below compares the bare path. Measured on the lab,
        # 2026-08-31: `--onto` refused every dataset with "is not under any of
        # the paths --onto rebases", printing the SAME string on both sides of
        # the sentence, because one had been stripped and the other had not.
        # The unit cases never saw it: they use bare paths, which is what a
        # fixture reaches for and not what a relationship holds.
        local _f
        for _f in "${RESTORE_ONTO_FROM[@]}"; do
            _f="${_f#*@}"; _f="${_f#*:}"
            of+=("$_f")
        done
        ot=("${RESTORE_ONTO_TO[@]}")
    else
        local from_root="" onto_root=""
        case "$from" in *:*) from_root="${from#*:}" ;; esac
        case "$onto" in *:*) onto_root="${onto#*:}" ;; esac
        if [ -n "$onto_root" ]; then of=("$from_root"); ot=("$onto_root"); fi
    fi

    local srcpath rel j hit best best_i
    for (( i=0; i<n; i++ )); do
        srcpath="${RESTORE_SCOPE_SRC[$i]}"
        srcpath="${srcpath#*@}"; srcpath="${srcpath#*:}"
        if [ "${#of[@]}" -eq 0 ]; then
            RESTORE_SCOPE_DEST+=("${peer:+${peer}:}${srcpath}")
            continue
        fi
        # LONGEST MATCH, not first match. A selection may legally name both a
        # dataset and one of its children -- each with its own destination --
        # and first-match would send the child to the parent's new home while
        # the entry that named it explicitly sat unused.
        hit=0; best=""; best_i=-1
        for (( j=0; j<${#of[@]}; j++ )); do
            if [ "$srcpath" = "${of[$j]}" ] || [ "${srcpath#"${of[$j]}"/}" != "$srcpath" ]; then
                if [ "${#of[$j]}" -gt "${#best}" ] || [ "$best_i" -lt 0 ]; then
                    best="${of[$j]}"; best_i="$j"; hit=1
                fi
            fi
        done
        [ "$hit" -eq 1 ] || die "restore: '${RESTORE_SCOPE_SRC[$i]}' is not under any of the paths --onto rebases (${of[*]}), so there is no position to give it. Refusing rather than inventing one."
        rel=""
        [ "$srcpath" = "$best" ] || rel="${srcpath#"$best"}"
        RESTORE_SCOPE_DEST+=("${peer:+${peer}:}${ot[$best_i]}${rel}")
    done
    return 0
}

# A CROSS-HOST RECOVERY IS HALF AN OPERATION, AND THE OTHER HALF IS SILENT.
#
# The data is on the new machine. The copy it came from is still recorded
# against the OLD relationship, so the schedule still backs up the old machine
# and everything looks healthy -- while the machine that now holds the data is
# backed up by nobody. Nothing discovers that until somebody goes looking.
#
# Owner decision, 2026-08-28: this is answered with a sentence, not by composing
# the hand-over into this verb. Recovery and hand-over are different failure
# domains, and the tool reports rather than deciding for the admin. So the run
# closes by saying exactly what is now true and naming the next step.
#
# Said on EVERY cross-host run, including the ones that failed: a partial
# recovery leaves the same split, and the operator needs to know which machine
# holds what before they decide anything.
restore_report_handover() {
    local n="${#RESTORE_SCOPE_DEST[@]}" i moved=0 dh sh
    # THE MACHINE, not the path. `--onto` on the SAME machine (a restore beside
    # the original, <pool>/restore/...) changes only the path; there is nothing
    # to hand over. Comparing whole addresses called that "a DIFFERENT machine"
    # and advised `move-to-client k2-ab k2-ab` (measured on pve9, 2026-10-15).
    # A LOCAL path has no machine part at all, and `%%:*` of it is the whole
    # path -- so the same sentence came back for a local relation restored
    # beside itself (pve9b, 2026-10-17). Only an account@host prefix counts.
    for (( i=0; i<n; i++ )); do
        dh=""; sh=""
        # By HOST, through the same classifier: a missing account does not erase
        # the machine (`pve9:` and `root@pve9:` are one host), and a local path
        # has none (REV-20261017-153).
        dh="$(restore_addr_host "${RESTORE_SCOPE_DEST[$i]}")" || dh=""
        sh="$(restore_addr_host "${RESTORE_SCOPE_SRC[$i]}")"  || sh=""
        [ "$dh" = "$sh" ] || moved=1
    done
    [ "$moved" -eq 1 ] || return 0
    log 0 "restore: ---- this recovery went to a DIFFERENT machine ----"

    # WHAT ACTUALLY LANDED DECIDES THE FIRST SENTENCE.
    #
    # This block is deliberately printed on every cross-host run, failed ones
    # included: a partial recovery leaves the same split, and the operator needs
    # to know which machine holds what before deciding anything. That is right.
    #
    # What was wrong is that it OPENED with "the data is there" regardless.
    # Measured on the lab, 2026-08-31: a run that recovered nothing -- the engine
    # refused a `create` outside the destination's grant -- announced that the
    # data was on the other machine and named the command to hand the backup
    # over to it. Following that would have pointed the schedule at a machine
    # holding nothing.
    #
    # RESTORE_LANDED is the fact: the runner appends to it only for a dataset it
    # verified. So the sentence follows the fact instead of the intention.
    if [ "${#RESTORE_LANDED[@]}" -eq 0 ]; then
        log 0 "restore: NOTHING landed on that machine -- see the per-dataset result above. There is nothing to hand the backup over to, and '${RESTORE_SOURCE_LABEL:-the source relationship}' still holds and still backs up what it always did."
        log 0 "restore: fix what the report names and run the recovery again. Only then does the hand-over below become the next step."
    else
        log 0 "restore: the data is there. The copy it came from is still recorded against '${RESTORE_SOURCE_LABEL:-the source relationship}', so the schedule still backs up the OLD machine and the one you just recovered onto is backed up by nobody."
        log 0 "restore: nothing here changed that, on purpose -- switching the backup over is its own step, with its own proof that this machine really holds the copy:"
    fi
    log 0 "restore:     zfs-backup.sh move-to-client ${RESTORE_SOURCE_LABEL:-<from>} ${RESTORE_RELATION_LABEL:-<onto>}"

    # AND NOT "stays paused". The pause is released by the caller on the next
    # line but one, so this claim was falsified by the run's own output every
    # time it was printed -- measured on the same lab run, where "stays paused"
    # sat directly above "resumed 'src8'". A report that contradicts the line
    # under it teaches the operator to skim the whole block.
    log 0 "restore: until then both relationships are as they were. '${RESTORE_RELATION_LABEL:-the destination}' was paused for this run only and its schedule is running again."
}

# ------------------------------------------------------------------------------
#
# Owner decision 7 (OWNER-RESTORE-GRANT-AND-MODES-2026-08-26). The implementer
# recommended stopping at the first failure; the owner overruled, and the
# reasoning is what makes continuing safe rather than merely convenient:
#
#   a recovery is not a deployment. Stopping at the first failure leaves the
#   operator with a half-restored machine AND no information about the rest, at
#   the moment they most need the complete picture. Continuing produces the same
#   partial state plus the map.
#
# Two obligations follow, and they are not decoration:
#
#   * the report is a PER-DATASET VERDICT, never a count. "7/10" tells an
#     operator nothing they can act on at 3am; the three names do;
#   * the exit status distinguishes "everything" from "not everything". Nine of
#     ten is not ten, and on a machine being recovered the exit status is the
#     part a wrapper reads.
#
# TWO CODES, not three. 0 means every dataset in scope was recovered; 1 means it
# was not. The planner already uses exactly that contract for an incomplete
# `--at`, and a third code separating "some" from "none" would be a contract the
# owner did not ask for -- the distinction that matters operationally is in the
# report, where it can name datasets instead of counting them.
#
# An EMPTY scope is a refusal, not a clean run. "Nothing matched" exiting 0 is
# how a mistyped scope becomes a recovery someone believes happened.
# ONE DATASET, IN A PROCESS OF ITS OWN.
#
# REV-20260831-127 F1. The relation controller classifies restore_one's exit
# status, which it can only do if restore_one RETURNS. `die` in this tree is
# `exit 1`, and the single-dataset step reaches a lot of shared code -- config
# reads, relationship resolution, strategy, the technical snapshot -- any of
# which may grow a refusal that exits. One `exit` there and policy B silently
# stops being "continue and give back what can be given back" and becomes "stop
# here", with no summary at all: the datasets after it are never attempted and
# the operator is left with a half-restored machine and no map of the rest.
#
# Measured on the tree of 2026-08-31, restore_one and every helper it calls are
# return-based, so this is not a live incident. That is a fact about today's
# code, not a guarantee: the next `die` added anywhere under this call graph
# would reintroduce the defect silently, and the suite could not see it -- the
# stub returns, and a stub with a different control-flow contract than the
# function it stands for is exactly how this class of defect survives a green
# suite.
#
# So the boundary is STRUCTURAL. restore_one runs in a subshell; whatever leaves
# it -- return, exit, or a die deep in a helper -- leaves through the EXIT trap,
# which hands the verdict and the mutation flag back through a file. The parent
# always gets a status.
#
# What the trap carries out, and why each one:
#   verdict  -- the runner prints it per dataset; without it a died dataset
#               would be reported with "no reason recorded" while the reason
#               went to stderr and scrolled past.
#   changed  -- RESTORE_ONE_CHANGED, so a die AFTER the first mutation is still
#               classified 2 (changed and unfinished) rather than demoted to an
#               untouched failure. This is the one that decides whether an
#               operator is told a machine needs a person tonight.
#   rolled   -- restore_one appends to RESTORE_ROLLED_BACK, and a subshell's
#               appends die with it.
# THE BASE IS DERIVED, SO IT IS SHOWN.
#
# `--onto <one path>` over a whole relationship rebases from the longest prefix
# common to the relationship's recorded roots. That is an inference: a VM with
# four disks is four recorded sections, so "read the root, never infer it" would
# have refused the exact disaster the form exists for -- a replacement machine
# whose pool is not called rpool.
#
# An inference the operator confirms is not a guess; an inference nobody sees is.
# So it prints once, above the per-dataset lines, naming both sides.
restore_report_rebase() {
    [ "${#RESTORE_ONTO_FROM[@]}" -gt 0 ] || return 0
    local i
    log 0 "restore: ---- rebasing onto different paths ----"
    for (( i=0; i<${#RESTORE_ONTO_FROM[@]}; i++ )); do
        log 0 "restore:   ${RESTORE_ONTO_FROM[$i]}  ->  ${RESTORE_ONTO_TO[$i]}"
    done
    log 0 "restore: every dataset below lands at its position relative to the left-hand path."
}

restore_one_isolated() {   # <copy dataset> <destination> -> 0 | 1 untouched | 2 changed
    local state
    [ -n "${RESTORE_GRANT_SEEN:-}" ] || RESTORE_GRANT_SEEN="$(mktemp 2>/dev/null)" || RESTORE_GRANT_SEEN=""
    state="$(mktemp)" || {
        RESTORE_ONE_VERDICT="could not create the temporary file this run needs to isolate the dataset step"
        return 1
    }
    (
        RESTORE_ONE_VERDICT=""
        RESTORE_ONE_CHANGED=0
        # EMPTIED, because the trap below carries the whole array out and the
        # parent appends what it gets. A subshell inherits the parent's copy, so
        # without this each dataset hands back everything the ones before it
        # added -- and the list grows N(N+1)/2 instead of N. Measured on the lab
        # 2026-08-31: a three-dataset rewind printed the first dataset's entry
        # three times in "what this costs the backup", which is a report an
        # operator has to read carefully to act on.
        RESTORE_ROLLED_BACK=()
        trap 'printf "%s\n%s\n" "${RESTORE_ONE_CHANGED:-0}" "${RESTORE_ONE_VERDICT:-the dataset step ended without saying why}" > "$state"; printf "%s\n" ${RESTORE_ROLLED_BACK[@]+"${RESTORE_ROLLED_BACK[@]}"} >> "$state"' EXIT
        restore_one "$1" "$2"
    )
    local rc=$?
    local changed="" verdict="" line n=0
    while IFS= read -r line; do
        n=$((n + 1))
        case "$n" in
            1) changed="$line" ;;
            2) verdict="$line" ;;
            *) [ -z "$line" ] || RESTORE_ROLLED_BACK+=("$line") ;;
        esac
    done < "$state"
    rm -f "$state"
    RESTORE_ONE_VERDICT="$verdict"
    # A die is exit 1 and carries no idea of what it had already done. The flag
    # does, so the promotion happens here rather than being lost with the
    # process.
    if [ "$rc" -ne 0 ] && [ "${changed:-0}" = 1 ]; then return 2; fi
    return "$rc"
}

# ---- LIVE DATASETS: the running system and the disks of running guests -------------
# Owner, 2026-10-26, pve2: restoring the relation 'pve2' to a point in time took BOTH of its
# datasets -- the urbackup container AND rpool/ROOT/pve-1, the root of the host running the
# restore. `zfs rollback` works on a mounted file system, so the running system had its
# files replaced underneath it (I/O errors, old crontab and config back in force).
#
#   1. a dataset MOUNTED AT / is never rolled back in place. It is restored as a NEW boot
#      environment beside it (--as-boot-env): received into <pool>/ROOT/<name>-restore-<ts>,
#      not mounted, and the switch and the reboot stay the operator's;
#   2. the disk of a RUNNING guest (vm-N-disk-*, subvol-N-disk-*) is refused until the
#      guest is stopped -- what a restore puts there would be overwritten by the guest, or
#      would pull the floor from under it.
# Read-only checks, run in the pre-flight before anything is touched.
RESTORE_AS_BOOT_ENV="${RESTORE_AS_BOOT_ENV:-0}"
RESTORE_IN_PLACE_LIVE_ROOT="${RESTORE_IN_PLACE_LIVE_ROOT:-0}"
# REV-20261204-B51: is a process of guest <id> running on THIS host? The process list,
# not qm/pct: kvm -id N for a VM, lxc-start -F -n N for a container (the same patterns as
# the remote branch of restore_live_guard). rc 1 of pgrep = none; anything else refuses.
restore_guest_proc_idle() {   # <qm|pct> <id> -> 0 none running | 1 refused (RESTORE_ONE_VERDICT)
    local kind="$1" id="$2" pat prc=0
    case "$kind" in qm) pat="kvm -id $id( |\$)" ;; *) pat="lxc-start -F -n $id( |\$)" ;; esac
    if ! command -v pgrep >/dev/null 2>&1; then
        RESTORE_ONE_VERDICT="cannot check whether guest $id is running here: pgrep is not available -- refused rather than assumed stopped"
        return 1
    fi
    pgrep -f "$pat" >/dev/null 2>&1 || prc=$?
    case "$prc" in
        1) return 0 ;;
        0) RESTORE_ONE_VERDICT="guest $id is RUNNING on this host (its process is there) -- stop it first, then run this again" ;;
        *) RESTORE_ONE_VERDICT="could not check whether guest $id is running here (pgrep rc=$prc) -- refused rather than guessed" ;;
    esac
    return 1
}

restore_live_guard() {   # <destination> [mode] -> 0 fine | 1 refused (RESTORE_ONE_VERDICT) | 3 the mounted root
    local d="$1" mode="${2:-}" ds host="" q mp mo base id kind st pids
    case "$d" in *:*) host="${d%%:*}"; ds="${d#*:}" ;; *) ds="$d" ;; esac
    if [ -n "$host" ]; then
        q="$(ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$host" "zfs get -H -o value mountpoint,mounted '$ds'" 2>/dev/null)"
    else
        q="$(zfs get -H -o value mountpoint,mounted -- "$ds" 2>/dev/null)"
    fi
    mp="$(printf '%s\n' "$q" | sed -n 1p)"; mo="$(printf '%s\n' "$q" | sed -n 2p)"
    if [ "$mp" = / ] && [ "$mo" = yes ]; then
        # --in-place-live-root (owner 2026-10-26, CLI only): the operator takes the running
        # system back in place, knowingly -- confirmed by the host's name in restore_run_scope.
        if [ "${RESTORE_IN_PLACE_LIVE_ROOT:-0}" = 1 ] && [ -z "$host" ]; then return 0; fi
        RESTORE_ONE_VERDICT="the RUNNING SYSTEM of ${host:-this host} (mounted at /) -- never rolled back in place; restore it as a new boot environment: the same command with --source=$ds --as-boot-env"
        return 3
    fi
    # A REMOTE file system mounted for an in-place restore (owner 2026-10-26: collector pve2,
    # restore onto pve1): the delegated account cannot unmount it on Linux, and a write on it
    # after the rollback makes the engine refuse -- CHANGED AND UNFINISHED. Refused before
    # anything is touched, with the one root command (the same answer 'replace' gives).
    if [ -n "$host" ] && [ "$mo" = yes ] && [ -n "$mp" ] && [ "$mp" != - ] && [ "$mp" != none ] && [ "$mp" != legacy ] \
       && case "$mode" in rewind|replace) true ;; *) false ;; esac; then
        RESTORE_ONE_VERDICT="'$ds' is MOUNTED on ${host#*@} -- the relationship's account cannot unmount it. As root on ${host#*@}: zfs unmount $ds  (stop what uses it first), run this again, then: zfs mount $ds"
        return 1
    fi
    # BUSY (owner 2026-10-26): a file system that a process holds open cannot be unmounted
    # for the run, and a write on it makes the engine refuse after the rollback -- CHANGED
    # AND UNFINISHED. Who holds it is read (fuser -m) and the run refuses BEFORE anything is
    # touched. This host only: a delegated account on a remote one cannot see that.
    #
    # FAIL CLOSED (REV-20261027-176): no fuser, or a probe that did not answer cleanly, is NOT
    # "idle". Measured on pve9 (psmisc 23.x): idle = rc 1 with nothing on stdout or stderr;
    # busy = rc 0, the PIDs on stdout, "<mountpoint>:<access letters>" on stderr; an error
    # (missing path, no permission) = rc 1 with a message on stderr. Only the first passes.
    if [ -z "$host" ] && [ "$mo" = yes ] && [ -n "$mp" ] && [ "$mp" != - ] && [ "$mp" != none ] && [ "$mp" != legacy ] \
       && case "$mode" in rewind|replace) true ;; *) false ;; esac; then
        if ! command -v fuser >/dev/null 2>&1; then
            RESTORE_ONE_VERDICT="cannot verify that '$ds' (mounted at $mp) is idle: fuser is not installed (apt install psmisc) -- refused rather than assumed idle"
            return 1
        fi
        local _fo _fe _frc=0
        _fe="$(mktemp)" || { RESTORE_ONE_VERDICT="cannot verify that '$ds' is idle: mktemp failed"; return 1; }
        _fo="$(fuser -m "$mp" 2>"$_fe")" || _frc=$?
        pids="$(printf '%s\n' "$_fo" | tr -s ' \t' '\n' | grep -E '^[0-9]+$' | sort -u)"
        if [ "$_frc" -eq 0 ] && [ -n "$pids" ]; then
            rm -f "$_fe"
            RESTORE_ONE_VERDICT="'$ds' (mounted at $mp) is IN USE -- $(for q in $pids; do printf '%s(%s) ' "$(ps -o comm= -p "$q" 2>/dev/null || echo '?')" "$q"; done)-- stop them, then run this again"
            return 1
        fi
        if [ "$_frc" -ne 1 ] || [ -n "$(printf '%s' "$_fo" | tr -d ' \t\n')" ] || [ -s "$_fe" ]; then
            RESTORE_ONE_VERDICT="cannot verify that '$ds' (mounted at $mp) is idle: fuser -m rc=$_frc$( [ -s "$_fe" ] && printf ' (%s)' "$(head -c 200 "$_fe" | tr '\n' ' ')") -- refused rather than assumed idle"
            rm -f "$_fe"
            return 1
        fi
        rm -f "$_fe"
    fi
    base="${ds##*/}"
    case "$base" in
        vm-*-disk-*)     id="${base#vm-}"; id="${id%%-*}"; kind=qm ;;
        subvol-*-disk-*) id="${base#subvol-}"; id="${id%%-*}"; kind=pct ;;
        *) return 0 ;;
    esac
    case "$id" in ''|*[!0-9]*) return 0 ;; esac
    if [ -n "$host" ]; then
        # qm/pct are root-only and not in the delegated account's PATH (measured pve1 from
        # pve2, 2026-10-26); the process list is readable by everyone and matched qm/pct
        # exactly there: kvm -id N for a VM, lxc-start -F -n N for a container.
        local _pat _prc
        case "$kind" in qm) _pat="kvm -id $id( |\$)" ;; *) _pat="lxc-start -F -n $id( |\$)" ;; esac
        ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$host" "pgrep -f '$_pat' >/dev/null" 2>/dev/null; _prc=$?
        case "$_prc" in
            0) st="status: running" ;;
            1) st="status: stopped" ;;
            *) RESTORE_ONE_VERDICT="could not check whether guest $id is running on '${host#*@}' (pgrep rc=$_prc) -- refused rather than guessed"
               return 1 ;;
        esac
    else
        # FAIL CLOSED (REV-20261028-180): a zvol has no mountpoint, so this probe is the only
        # guard between rewind/replace and a running guest's disk. Unknown is not stopped:
        # no qm/pct, a failing call or an answer other than the two below refuse. Measured on
        # pve10 (2026-10-28): "status: stopped"/"status: running" rc 0; a guest that does not
        # exist rc 2 "Configuration file 'nodes/<node>/qemu-server/<id>.conf' does not exist"
        # (lxc/ for pct). That one refuses too (REV-20261028-180, round 2): a config missing
        # HERE is not proof that nothing uses the disk -- in a cluster it is exactly what the
        # node holding a pvesr REPLICA answers, and a rollback there fights replication. The
        # verdict says where the guest is, when the cluster file system shows it.
        local _qrc=0 _n _where=""
        if ! command -v "$kind" >/dev/null 2>&1; then
            # A-R6: a host without qm/pct runs no guest, so a copy destination there is idle.
            # REV-20261204-B51: but a command missing from PATH is not that proof. Only a
            # host with no Proxmox VE at all (no /etc/pve, no qm/pct/pveversion on disk) AND
            # no process of guest $id passes; anything else is a failed inventory.
            if [ "${RESTORE_GUARD_COPY_DEST:-0}" = 1 ]; then
                local _mk
                for _mk in ${RESTORE_PVE_MARKERS:-/etc/pve /usr/sbin/qm /usr/sbin/pct /usr/bin/pveversion}; do
                    if [ -e "$_mk" ]; then
                        RESTORE_ONE_VERDICT="cannot check whether guest $id is running: '$kind' is not in PATH, but this is a Proxmox VE host ($_mk exists) -- run this as root with a normal PATH; refused rather than assumed stopped"
                        return 1
                    fi
                done
                restore_guest_proc_idle "$kind" "$id" || return 1
                return 0
            fi
            RESTORE_ONE_VERDICT="cannot check whether guest $id is running: '$kind' is not available here -- run this as root on the Proxmox host that owns the guest; refused rather than assumed stopped"
            return 1
        fi
        st="$("$kind" status "$id" 2>&1)" || _qrc=$?
        if [ "$_qrc" -ne 0 ]; then
            case "$st" in
                "Configuration file '"*"/$id.conf' does not exist"*)
                    for _n in "${RESTORE_PVE_NODES_DIR:-/etc/pve/nodes}"/*/; do
                        if [ -f "$_n/qemu-server/$id.conf" ] || [ -f "$_n/lxc/$id.conf" ]; then
                            _n="${_n%/}"; _where="${_n##*/}"
                        fi
                    done
                    # A-R6: a copy of a guest disk from ANOTHER host (no node of this
                    # cluster owns guest $id) is a backup, not a guest's disk.
                    # REV-20261204-B51: "no node owns it" only counts when the cluster file
                    # system was read: this node's own directory (named in qm's answer) must be
                    # there -- pmxcfs unmounted or unreadable shows no node at all. And no
                    # process of guest $id may run here.
                    if [ -z "$_where" ] && [ "${RESTORE_GUARD_COPY_DEST:-0}" = 1 ]; then
                        local _me="${st#*nodes/}"; _me="${_me%%/*}"
                        if [ -z "$_me" ] || [ "$_me" = "$st" ] || [ ! -d "${RESTORE_PVE_NODES_DIR:-/etc/pve/nodes}/$_me" ]; then
                            RESTORE_ONE_VERDICT="cannot tell whether guest $id is defined in this cluster: the node directory ${RESTORE_PVE_NODES_DIR:-/etc/pve/nodes}/${_me:-?} cannot be read (pmxcfs?) -- refused rather than assumed unused"
                            return 1
                        fi
                        restore_guest_proc_idle "$kind" "$id" || return 1
                        return 0
                    fi
                    if [ -n "$_where" ]; then
                        RESTORE_ONE_VERDICT="guest $id runs on node $_where, not here -- '$ds' here is its replication target (pvesr); restore it on $_where. Refused."
                    else
                        RESTORE_ONE_VERDICT="guest $id is not defined on this host ('$kind status $id': rc=$_qrc) -- that does not prove nothing uses '$ds'. If the guest was destroyed, restore the disk under a name that is not a guest disk (not vm-N-disk-M / subvol-N-disk-M), or recreate the guest and stop it; refused rather than assumed unused"
                    fi
                    return 1 ;;
            esac
            RESTORE_ONE_VERDICT="cannot check whether guest $id is running: '$kind status $id' failed (rc=$_qrc${st:+: ${st%%$'\n'*}}) -- check it as root ($kind status $id), stop the guest, then run this again; refused rather than assumed stopped"
            return 1
        fi
        st="${st%%$'\n'*}"; st="${st%"${st##*[![:space:]]}"}"
    fi
    case "$st" in
        "status: running")
            RESTORE_ONE_VERDICT="guest $id is RUNNING on ${host:-this host} -- stop it first ($kind stop $id), then run this again"
            return 1 ;;
        "status: stopped") ;;
        *)
            RESTORE_ONE_VERDICT="cannot check whether guest $id is running: '$kind status $id' answered '${st:-nothing}' -- stop the guest ($kind stop $id), then run this again; refused rather than assumed stopped"
            return 1 ;;
    esac
    return 0
}

# --as-boot-env: the system dataset received BESIDE the running one. Nothing existing is
# touched; the new dataset is not mounted (canmount=noauto). Local only -- the switch of a
# boot environment is done as root on the machine that boots it.
restore_boot_env() {   # <copy dataset> <point snapshot> <system dataset>
    local copy="$1" point="$2" ds="$3" new
    case "$ds" in *:*) log 0 "restore: --as-boot-env works on THIS host only -- run it as root on '${ds%%:*}'. Nothing was changed."; return 1 ;; esac
    new="${ds}-restore-$(date '+%Y%m%d-%H%M')"
    log 0 "restore: $ds is the running system -- receiving $copy@$point as a NEW boot environment: $new"
    if ! zfs send "$copy@$point" | zfs recv -u -o canmount=noauto -o mountpoint=/ "$new"; then
        log 0 "restore: the receive into $new failed -- the running system was not touched."
        return 1
    fi
    log 0 "restore: $new is ready (not mounted). The running system $ds is untouched."
    log 0 "restore: to boot it -- as root on this host, at a time you choose:"
    log 0 "restore:   proxmox-boot-tool status        (which boot loader this host uses)"
    log 0 "restore:   GRUB (no proxmox-boot-tool):     zpool set bootfs=$new ${ds%%/*}"
    log 0 "restore:   systemd-boot/proxmox-boot-tool:  in /etc/kernel/cmdline root=ZFS=$new, then: proxmox-boot-tool refresh"
    log 0 "restore:   reboot -- and $ds stays beside it as the way back."
    return 0
}

# restore_remote_rewind <src> <peer> <target dataset> <copy> <list of the target's datasets>
# -- restore_one's remote rewind (A-R1, audit 2026-12-04: lifted out of restore_one unchanged
# so a test RUNS it). Each dataset of the list is rolled back to $RESTORE_ROLLBACK_TO on the
# peer; one with no counterpart on the copy is left alone. Sets RESTORE_ONE_CHANGED; returns 1
# with RESTORE_ONE_VERDICT set when a dataset refused or could not be judged.
restore_remote_rewind() {
    local src="$1" _peer="$2" _tgt="$3" copy="$4" _list="$5" _ds _failed=0
    # Every dataset of the subtree, by name, one command. `zfs rollback` is
    # not recursive over children -- -r there means "destroy the snapshots
    # newer than this one", not "descend" -- so each needs its own.
    while IFS= read -r _ds; do
        [ -n "$_ds" ] || continue
        # A-R1 (audit 2026-12-04): a child of the target with no counterpart
        # on the copy is not part of this recovery -- left alone, as the
        # local rewind below already does. It used to be rolled back too
        # whenever it carried a snapshot of the same name, under
        # --source/--target the whole subtree.
        local _ch; restore_copy_has "${copy}${_ds#"$_tgt"}"; _ch=$?
        if [ "$_ch" -eq 1 ]; then
            log 0 "restore:   $_ds has no counterpart on the copy -- not part of this recovery, left alone"
            continue
        elif [ "$_ch" -ne 0 ]; then
            log 0 "restore:   $_ds -- could not read whether the copy has ${copy}${_ds#"$_tgt"} -- NOT rolled back"
            _failed=1
            continue
        fi
        if ! ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$_peer" \
             "zfs rollback -r '${_ds}@${RESTORE_ROLLBACK_TO}'" 2>/dev/null; then
            # A dataset that never had this snapshot is not a failure: a
            # child added after the recovery point legitimately has no such
            # point to return to. One that HAS it and refuses is.
            if ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$_peer" \
               "zfs list -H -o name '${_ds}@${RESTORE_ROLLBACK_TO}'" >/dev/null 2>&1; then
                log 0 "restore:   $_ds -- rollback to $RESTORE_ROLLBACK_TO REFUSED"
                _failed=1
            else
                log 1 "restore:   $_ds has no $RESTORE_ROLLBACK_TO -- nothing to roll back to, left alone"
            fi
        else
            log 1 "restore:   $_ds rolled back to $RESTORE_ROLLBACK_TO"
            RESTORE_ONE_CHANGED=1
        fi
    done <<< "$_list"
    if [ "$_failed" -eq 1 ]; then
        RESTORE_ONE_VERDICT="the target could not be rolled back to $point (the datasets are named above)"
        log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Nothing further was attempted."
        return 1
    fi
    return 0
}

# restore_local_rewind <src> <copy> <list of the source's datasets> -- restore_one's local
# rewind (A-R8, audit 2026-12-04: lifted out of restore_one unchanged so a test RUNS it). The
# mounted file systems of the list are unmounted (RESTORE_LOCAL_UNMOUNTED), each dataset with
# a counterpart on the copy is rolled back to $RESTORE_LOCAL_ROLLBACK_TO. On a refusal: the
# verdict, the file systems mounted again, return 1. On success they stay unmounted for the
# engine; restore_one mounts them after it.
restore_local_rewind() {
    local src="$1" copy="$2" _llist="$3" _lds _lfailed=0 _lerr
    # UNMOUNTED FOR THE RUN (owner 2026-10-26, pve2, urbackup): a mounted file system
    # takes writes the moment it is rolled back (200 KB here, with the container
    # stopped), and the engine then refuses the rewind -- "differs from the common
    # snapshot ... resolve it by hand" -- with the dataset already rolled back. Every
    # mounted file system of the recovery is unmounted before the rollback and
    # mounted again after the engine (restore_local_remount).
    RESTORE_LOCAL_UNMOUNTED=()
    while IFS= read -r _lds; do
        [ -n "$_lds" ] || continue
        case "$(zfs get -H -o value mounted,type -- "$_lds" 2>/dev/null | paste -sd' ' -)" in
            "yes filesystem")
                if zfs unmount -- "$_lds" 2>/dev/null; then RESTORE_LOCAL_UNMOUNTED+=("$_lds")
                else log 0 "restore:   $_lds could not be unmounted (busy?) -- it stays mounted, and a write on it can make the engine refuse"; fi ;;
        esac
    done <<<"$_llist"
    while IFS= read -r _lds; do
        [ -n "$_lds" ] || continue
        local _lch; restore_copy_has "${copy}${_lds#"$src"}"; _lch=$?
        if [ "$_lch" -eq 1 ]; then
            log 0 "restore:   $_lds has no counterpart on the copy -- not part of this recovery, left alone"
            continue
        elif [ "$_lch" -ne 0 ]; then
            log 0 "restore:   $_lds -- could not read whether the copy has ${copy}${_lds#"$src"} -- NOT rolled back"
            _lfailed=1
            continue
        fi
        if _lerr="$(zfs rollback -r "${_lds}@${RESTORE_LOCAL_ROLLBACK_TO}" 2>&1)"; then
            log 1 "restore:   $_lds rolled back to $RESTORE_LOCAL_ROLLBACK_TO"
            RESTORE_ONE_CHANGED=1
        elif zfs list -H -o name "${_lds}@${RESTORE_LOCAL_ROLLBACK_TO}" >/dev/null 2>&1; then
            log 0 "restore:   $_lds -- rollback to $RESTORE_LOCAL_ROLLBACK_TO REFUSED: $_lerr"
            _lfailed=1
        else
            log 1 "restore:   $_lds has no $RESTORE_LOCAL_ROLLBACK_TO -- nothing to roll back to, left alone"
        fi
    done <<< "$_llist"
    if [ "$_lfailed" -eq 1 ]; then
        RESTORE_ONE_VERDICT="the source could not be rolled back to $RESTORE_LOCAL_ROLLBACK_TO (the datasets are named above)"
        log 0 "restore: $src -- ${RESTORE_ONE_VERDICT}. Nothing further was attempted."
        # A-R8 (audit 2026-12-04): the file systems unmounted above went back up only
        # after the engine; a refused rollback returned here and left them unmounted.
        restore_local_remount
        return 1
    fi
    return 0
}

# What restore_one unmounted for a local rollback goes back up after the engine, whatever
# the engine said -- a recovery must not leave a container's disk unmounted behind it.
RESTORE_LOCAL_UNMOUNTED=()
restore_local_remount() {
    local d
    for d in ${RESTORE_LOCAL_UNMOUNTED[@]+"${RESTORE_LOCAL_UNMOUNTED[@]}"}; do
        zfs mount -- "$d" 2>/dev/null || log 0 "restore:   $d could not be mounted again -- mount it: zfs mount $d"
    done
    RESTORE_LOCAL_UNMOUNTED=()
}

restore_run_scope() {   # uses RESTORE_SCOPE_COPY[] / RESTORE_SCOPE_SRC[]
    local n="${#RESTORE_SCOPE_SRC[@]}" i rc ok_n=0 bad_n=0 changed_n=0
    local -a verdict=()
    # NOT local: restore_one appends to it. Reset here so a second call in one
    # process cannot inherit the first call's list.
    RESTORE_ROLLED_BACK=()
    RESTORE_LANDED=()
    if [ "$n" -eq 0 ]; then
        log 0 "restore: the scope resolved to no datasets at all. That is not a completed recovery -- refusing rather than reporting a clean run over nothing."
        return 1
    fi

    # restore_one is the per-dataset step, and it is the NEXT slice. Refusing
    # here rather than noting the gap in a comment: a function that calls an
    # undefined one fails at the moment it is first used, which for a recovery
    # verb is the worst moment there is. Structural, so it cannot be forgotten
    # -- and it disappears on its own the day the step exists.
    if ! declare -F restore_one >/dev/null 2>&1; then
        log 0 "restore: the per-dataset step is not built yet, so this cannot recover anything. Nothing was changed. (restore_one, the next slice.)"
        return 1
    fi

    # A PUSH RELATIONSHIP'S COPY IS ON THE OTHER MACHINE. `dst = acct@host:base`
    # in this host's config means this host SENDS, and the copy lives there --
    # nothing here can list it, so restore_one answered "the copy has no
    # snapshot to restore from", which is false (lab, 2026-10-17: the copy sat on
    # pve10 with 30 snapshots). Refused before the pause, with the way that does
    # work: on the host that holds the copy, from the copy location.
    for (( i=0; i<n; i++ )); do
        # Every supported remote spelling of the copy (REV-20261017-153).
        case "$(restore_addr_machine "${RESTORE_SCOPE_COPY[$i]}" >/dev/null && echo remote)" in
            remote)
                log 0 "restore: '${RESTORE_SCOPE_SRC[$i]}' is backed up by PUSH -- its copy is ${RESTORE_SCOPE_COPY[$i]}, on the other machine, and this host cannot read it. A relationship-addressed restore needs the copy here. On ${RESTORE_SCOPE_COPY[$i]%%:*}'s host: zfs-backup.sh restore --from-copy ${RESTORE_SCOPE_COPY[$i]#*:} --onto <dataset> (lands on THAT pool). Nothing was changed."
                return 1 ;;
        esac
    done

    # LAST OF THE PRECONDITIONS, AND AFTER THE STRUCTURAL ONES ON PURPOSE.
    #
    # This is the one runner every writing shape of the verb goes through, so no
    # path can forget it; --plan never reaches this function. But it is taken
    # after the two checks above, not before: pausing a live relationship and
    # then releasing it again for a run that was going to refuse anyway is real
    # churn on a real host, and a pause that appears and vanishes in the same
    # second is the kind of thing an operator later cannot explain.
    #
    # Owner decision, 2026-08-27: grant AND pause. A restore does not start
    # unless this relationship's schedule is standing down.
    if ! restore_pause_take "${RESTORE_RELATION_LABEL:-}"; then
        log 0 "restore: NOTHING was attempted -- the relationship's schedule could not be stood down (above)."
        return 1
    fi

    # ---- D: THE WHOLE SCOPE, BEFORE ANYTHING IS TOUCHED --------------------
    #
    # Owner decision, 2026-08-30. The primitive takes ONE dataset; a relationship
    # routinely covers several, and a loop that starts destroying and discovers
    # on the third that the fifth was never restorable has already made the
    # machine worse for a run that could not have finished.
    #
    # RESTORE_PREFLIGHT_ONLY runs restore_one down to the line where reading
    # ends and returns there -- the SAME classification, grant read and refusals
    # the real pass will use, not a second copy of them.
    #
    # AFTER the pause, and that ordering was argued the other way first. The
    # pre-flight writes nothing, so standing a live schedule down for a run that
    # will refuse anyway looked like pure churn. But the owner's decision of
    # 2026-08-27 is that a restore does not start unless the relationship's
    # schedule is standing down, and a pre-flight IS the restore starting -- it
    # asks the target host for its state and reads its grant. An implementer's
    # convenience argument does not outrank that, so the churn is accepted and
    # named rather than traded away quietly.
    #
    # And EVERY bad dataset is named, not the first. An operator who has to fix
    # them one round trip at a time stops trusting the tool.
    local -a unfit=() fitlist=() bootenv=()
    local _pf_rc _pf_i
    for (( _pf_i=0; _pf_i<n; _pf_i++ )); do
        RESTORE_ONE_VERDICT=""
        RESTORE_PREFLIGHT_ONLY=1 restore_one_isolated "${RESTORE_SCOPE_COPY[$_pf_i]}" "${RESTORE_SCOPE_DEST[$_pf_i]:-${RESTORE_SCOPE_SRC[$_pf_i]}}"; _pf_rc=$?
        if [ "$_pf_rc" -eq 0 ]; then
            fitlist+=("${RESTORE_SCOPE_DEST[$_pf_i]:-${RESTORE_SCOPE_SRC[$_pf_i]}}|${RESTORE_ONE_VERDICT:-}")
        elif [ "${RESTORE_AS_BOOT_ENV:-0}" = 1 ] && case "${RESTORE_ONE_VERDICT:-}" in "the RUNNING SYSTEM of"*) true ;; *) false ;; esac; then
            # the mounted root, asked for as a boot environment (restore_live_guard, restore_one)
            bootenv+=("${RESTORE_SCOPE_COPY[$_pf_i]}|${RESTORE_ONE_VERDICT##* from }|${RESTORE_SCOPE_DEST[$_pf_i]:-${RESTORE_SCOPE_SRC[$_pf_i]}}")
        else
            unfit+=("${RESTORE_SCOPE_DEST[$_pf_i]:-${RESTORE_SCOPE_SRC[$_pf_i]}}   ${RESTORE_ONE_VERDICT:-no reason recorded}")
        fi
    done
    if [ "${#unfit[@]}" -gt 0 ]; then
        log 0 "restore: REFUSED before anything was touched -- ${#unfit[@]} of $n dataset(s) in scope cannot be restored:"
        for (( _pf_i=0; _pf_i<${#unfit[@]}; _pf_i++ )); do
            log 0 "restore:   UNFIT    ${unfit[$_pf_i]}"
        done
        log 0 "restore: nothing was changed. This list is complete, not the first entry -- fix all of it and run again."
        # THE SCHEDULE GOES BACK ON. The pause is taken above now, so every exit
        # from here owes a release -- a relationship left paused is a backup that
        # silently stops, which is the failure this project has spent the most
        # effort making impossible.
        restore_pause_release
        return 2
    fi

    # --check (A-R1b, A-R2b; audit stage 4): the pre-flight and nothing else. Every refusal above
    # has run, every dataset's verdict -- mode, an older common base, what the rollback destroys,
    # what is left alone -- is printed, and the run stops before anything changes. The GUI's
    # "are you sure" window reads this, so it names what the run will do in the engine's own words.
    if [ "${RESTORE_CHECK_ONLY:-0}" = 1 ]; then
        local _cl
        log 0 "restore: --check: all ${#fitlist[@]} dataset(s) in scope can be restored; nothing was changed:"
        for _cl in ${fitlist[@]+"${fitlist[@]}"}; do log 0 "restore:   FIT      ${_cl%%|*}   ${_cl#*|}"; done
        restore_pause_release
        return 0
    fi

    # --in-place-live-root: the running system restored where it stands (owner 2026-10-26,
    # CLI only). Typed confirmation (the host's name, even with --yes), a FULL copy of the
    # system as it is now beside it -- `zfs rollback -r` destroys every snapshot newer than
    # the point, so a snapshot alone would not survive -- and the cluster warning.
    if [ "${RESTORE_IN_PLACE_LIVE_ROOT:-0}" = 1 ]; then
        local _lr _lrlist="" _host _typed _keep _ts
        _host="$(hostname -s 2>/dev/null || hostname)"
        for (( _pf_i=0; _pf_i<n; _pf_i++ )); do
            _lr="${RESTORE_SCOPE_DEST[$_pf_i]:-${RESTORE_SCOPE_SRC[$_pf_i]}}"
            case "$_lr" in *:*) continue ;; esac
            [ "$(zfs get -H -o value mountpoint,mounted -- "$_lr" 2>/dev/null | paste -sd' ' -)" = "/ yes" ] && _lrlist="$_lrlist $_lr"
        done
        if [ -n "$_lrlist" ]; then
            log 0 "restore: --in-place-live-root: the RUNNING SYSTEM of $_host ($_lrlist ) is rolled back IN PLACE. Every running program keeps its old files until a reboot; reboot right after."
            if [ -d /etc/pve/nodes ]; then
                log 0 "restore: this host is a Proxmox node: the cluster's configuration database (/var/lib/pve-cluster/config.db) is on this system and goes back too. In a cluster, stop it for the run (systemctl stop pve-cluster) or the node may disagree with the others until it rejoins."
            fi
            _typed=""
            read -rp "Type the host name ($_host) to roll its running system back in place: " _typed </dev/tty || _typed=""
            if [ "$_typed" != "$_host" ]; then
                log 0 "restore: not confirmed -- nothing was changed."
                restore_pause_release
                return 1
            fi
            _ts="$(date '+%Y%m%d-%H%M')"
            for _lr in $_lrlist; do
                _keep="${_lr}-before-restore-${_ts}"
                log 0 "restore: keeping the system as it is now: $_lr -> $_keep (a full copy, not mounted -- the way back)"
                if ! { zfs snapshot "$_lr@zb-before-restore-$_ts" \
                        && zfs send "$_lr@zb-before-restore-$_ts" | zfs recv -u -o canmount=noauto -o mountpoint=/ "$_keep"; }; then
                    zfs destroy "$_lr@zb-before-restore-$_ts" 2>/dev/null || :
                    log 0 "restore: the copy of today's system failed -- nothing was rolled back."
                    restore_pause_release
                    return 1
                fi
                zfs destroy "$_lr@zb-before-restore-$_ts" 2>/dev/null || :
            done
            RESTORE_LIVE_ROOT_DONE="$_lrlist"
        fi
    fi

    # --as-boot-env takes the running system ALONE: mixed with ordinary datasets the run would
    # be half a boot environment and half an overwrite, under one answer.
    if [ "${RESTORE_AS_BOOT_ENV:-0}" = 1 ]; then
        if [ "${#bootenv[@]}" -eq 0 ] || [ "${#fitlist[@]}" -gt 0 ]; then
            log 0 "restore: --as-boot-env is for the running system alone -- name only it (--source=<pool>/ROOT/<name>). Nothing was changed."
            restore_pause_release
            return 2
        fi
        local _be _bc=0 _c _p _d
        for _be in "${bootenv[@]}"; do
            IFS='|' read -r _c _p _d <<<"$_be"
            restore_boot_env "$_c" "$_p" "$_d" || _bc=1
        done
        restore_pause_release
        return "$_bc"
    fi

    # OVERWRITING ASKS FIRST (owner 2026-10-15: "nadpisanie zawsze z potwierdzeniem,
    # i w GUI, i we wsadzie, chyba że parametr forsujący"). The grant of a remote
    # target says the machine ALLOWS it; it is not the operator saying "yes, now",
    # and a local target has no grant at all -- measured on pve9b, a local rewind
    # and a full replace ran without a single question. Asked once, for the whole
    # run, after the pre-flight knows each dataset's mode and before the first
    # mutation. `create` (nothing there) overwrites nothing and does not ask.
    # --yes answers in advance; no answer (EOF, a script without --yes) is a no.
    local -a _ow=(); local _l _ans=""
    for _l in ${fitlist[@]+"${fitlist[@]}"}; do
        case "${_l#*|}" in *"by 'rewind'"*|*"by 'replace'"*) _ow+=("$_l") ;; esac
    done
    # A-R1b (audit stage 4): the list -- base, what goes, what is left alone -- goes to the
    # run's log WITH --yes too. The GUI always passes --yes, so before this the names were
    # printed nowhere a GUI run could see them.
    if [ "${#_ow[@]}" -gt 0 ]; then
        log 0 "restore: this run OVERWRITES ${#_ow[@]} dataset(s) -- whatever is newer than the point there is destroyed (the full loss set: the same command with --plan):"
        for _l in "${_ow[@]}"; do log 0 "restore:   ${_l%%|*}   ${_l#*|}"; done
    fi
    if [ "${#_ow[@]}" -gt 0 ] && [ "${yes:-0}" -ne 1 ]; then
        read -rp "Overwrite? [y/N] " _ans || _ans=""
        case "$_ans" in
            t|T|tak|TAK|y|Y|yes|YES) ;;
            *)  log 0 "restore: not confirmed -- nothing was changed. (--yes confirms in advance.)"
                restore_pause_release
                return 1 ;;
        esac
    fi

    # Printed after the pre-flight passed and before the first dataset runs: a
    # refused run rebases nothing, and saying so would describe work that is not
    # going to happen.
    restore_report_rebase

    for (( i=0; i<n; i++ )); do
        RESTORE_ONE_VERDICT=""
        # The failure of one dataset must not end the run: that is the whole of
        # decision 7. `|| :` is deliberate and is the only place in this
        # function where a non-zero status is not propagated immediately.
        restore_one_isolated "${RESTORE_SCOPE_COPY[$i]}" "${RESTORE_SCOPE_DEST[$i]:-${RESTORE_SCOPE_SRC[$i]}}"; rc=$?
        case "$rc" in
            0)  ok_n=$((ok_n + 1))
                RESTORE_LANDED+=("${RESTORE_SCOPE_DEST[$i]:-${RESTORE_SCOPE_SRC[$i]}}")
                verdict+=("OK       ${RESTORE_SCOPE_DEST[$i]:-${RESTORE_SCOPE_SRC[$i]}}   ${RESTORE_ONE_VERDICT:-recovered}") ;;
            # THREE OUTCOMES, NOT TWO. `NOT DONE` used to cover both a dataset
            # the run refused before touching it and one whose rollback had
            # already destroyed snapshots when the transfer broke. Those are not
            # degrees of one thing: the first machine is as it was found, the
            # second is not, and only the second needs a human tonight. The
            # rollback loop produces exactly that state -- it rolls each dataset
            # of the subtree in turn, so a refusal on the third leaves the first
            # two already rolled back.
            2)  changed_n=$((changed_n + 1))
                verdict+=("CHANGED  ${RESTORE_SCOPE_DEST[$i]:-${RESTORE_SCOPE_SRC[$i]}}   ${RESTORE_ONE_VERDICT:-no reason recorded}") ;;
            *)  bad_n=$((bad_n + 1))
                verdict+=("NOT DONE ${RESTORE_SCOPE_DEST[$i]:-${RESTORE_SCOPE_SRC[$i]}}   ${RESTORE_ONE_VERDICT:-no reason recorded}") ;;
        esac
    done

    # Printed on EVERY path, including the one where nothing worked. A run that
    # recovered nothing still owes the operator the map of what it tried.
    log 0 "restore: per-dataset result"
    for (( i=0; i<${#verdict[@]}; i++ )); do
        log 0 "restore:   ${verdict[$i]}"
    done

    restore_rekey_local
    restore_report_mount_state
    restore_report_handover
    restore_report_backup_cost

    restore_pause_release

    if [ -n "${RESTORE_LIVE_ROOT_DONE:-}" ]; then
        log 0 "restore: the running system ($RESTORE_LIVE_ROOT_DONE ) was restored IN PLACE -- REBOOT NOW: running programs still hold the old files."
        log 0 "restore: the system as it was before is kept beside it as <name>-before-restore-<time> (zfs list -r -o name ${RESTORE_LIVE_ROOT_DONE%%/*}); boot it as a boot environment to go back."
    fi

    # THE ONE THAT NEEDS A HUMAN WINS. A dataset left half-destroyed outranks an
    # ordinary failure in the exit status, because burying it in a count is the
    # only summary of this run worth nothing.
    if [ "$changed_n" -gt 0 ]; then
        log 0 "restore: $changed_n dataset(s) are CHANGED AND UNFINISHED -- they are NOT as they were found and NOT recovered. They are named above and they need a person. ($ok_n recovered, $bad_n untouched.)"
        return 2
    fi
    if [ "$bad_n" -eq 0 ]; then
        log 0 "restore: all $ok_n dataset(s) in scope recovered."
        return 0
    fi
    if [ "$ok_n" -eq 0 ]; then
        log 0 "restore: NOTHING was recovered -- all $bad_n dataset(s) are named above with the reason. None of them was changed."
        return 1
    fi
    log 0 "restore: PARTIAL -- $ok_n recovered, $bad_n did not and were left untouched. The machine is in a mixed state and the datasets that did NOT recover are named above. Exit status is non-zero for exactly that reason: nine of ten is not ten."
    return 1
}


# ------------------------------------------------------------------------------
# DRIVING THE ENGINE -- what a restore actually runs, and the guard in front of it
# ------------------------------------------------------------------------------
#
# The transport is `snapsend.sh`, at the owner's direction: restore under push is
# the push engine run in the other direction, so it arrives with bookmarks,
# resume tokens, compression, the bandwidth cap and the PVE-reserved-snapshot
# refusal already proven. No new transfer code, and the frozen engine is not
# touched.
#
# THE KNOB WAS ALREADY THERE, and it is worth recording how close this came to a
# needless change to a frozen file. `-e` is documented as "use existing latest
# snapshot", which reads like "the newest, and you get no say". The
# implementation filters the candidate list by `-m` FIRST and takes the newest of
# what survives (snapsend.sh, the `if [ -n "$MESSAGE" ]` block inside the
# USE_EXISTING_SNAPSHOT branch). So a FULL snapshot name passed as `-m` leaves
# exactly one candidate, and that one is sent. Measured before relying on it.
#
# WHICH MAKES THE MATCH RULE PART OF THIS CONTRACT. The engine selects with
# `grep "^$MESSAGE"` -- a REGEX, anchored only at the front. Every name this
# project generates is regex-inert, but a passive relationship adopts names from
# a foreign system, and a `.` in one of those matches any character. Measured:
# against `snap.2026`, `snapX2026` and `snap.2026b`, the pattern `^snap.2026`
# matches all three.
#
# So the layer that CHOOSES the recovery point must prove the choice is
# unambiguous before handing it over, using the engine's own rule rather than an
# approximation of it. A restore that silently sent a different snapshot than the
# one the operator picked is the failure this guard exists for, and it would look
# like success.
restore_point_unique() {   # <exact snapshot name> <candidate names, one per line> -> 0 = unambiguous
    local want="$1" candidates="$2" hits
    [ -n "$want" ] || { log 0 "restore: no recovery point was chosen -- refusing to let the engine pick one"; return 1; }

    # The engine's own selector, verbatim. Not `grep -F`, not `=`: this must
    # answer the question "what will snapsend do", and snapsend uses a regex.
    hits="$(printf '%s\n' "$candidates" | grep -c "^$want" 2>/dev/null)" || hits=0
    case "$hits" in
        1)  return 0 ;;
        0)  log 0 "restore: the chosen recovery point '$want' matches no snapshot on the copy. Nothing was changed."
            return 1 ;;
    esac
    log 0 "restore: '$want' matches $hits snapshots on the copy, not one. The engine selects with a regular expression anchored at the front (grep \"^\$MESSAGE\"), so a name carrying '.' or another metacharacter can cover its neighbours -- and sending a different snapshot than the one chosen would look exactly like success. Refusing. The matches are:"
    printf '%s\n' "$candidates" | grep "^$want" 2>/dev/null | while IFS= read -r _m; do
        log 0 "restore:   $_m"
    done
    return 1
}

# The mode is a CLASSIFICATION, never an operator choice (owner decision 4,
# OWNER-RESTORE-GRANT-AND-MODES-2026-08-26): the data says which of the three
# this is, the grant says whether it is permitted, and only then does the engine
# get flags. Deriving the flags HERE, from the same classification the grant was
# checked against, is what stops there being two truths about one run -- the
# planner's and the command line's.
#
#   create   target absent            -> ordinary send; snapsend creates it
#   rewind   common base, GUID-proven -> ordinary incremental; snapsend finds it
#   replace  no valid base            -> -f, which destroys the target and sends full
#
# `-e` and `-m <exact name>` are on every form: a restore never creates a
# snapshot on the copy, and never lets the engine choose the point.
restore_engine_argv() {   # <copy dataset> <account@host:dataset> <exact snapshot> <mode>
    local copy="$1" target="$2" point="$3" mode="$4"
    [ -n "$copy" ]   || { log 0 "restore: no copy dataset to send from"; return 1; }
    [ -n "$target" ] || { log 0 "restore: no target to send to"; return 1; }
    [ -n "$point" ]  || { log 0 "restore: no recovery point"; return 1; }

    RESTORE_ENGINE_ARGV=()
    case "$mode" in
        create|rewind) ;;
        replace)
            # -f ONLY for the sub-case that needs it. `full-bare` is an empty
            # dataset: recv -F fills it, and -f would destroy the very dataset
            # the delegation hangs on. See the classification above.
            [ "${RESTORE_STRATEGY:-}" = full-bare ] || RESTORE_ENGINE_ARGV+=(-f)
            ;;
        *) log 0 "restore: '$mode' is not a restore mode -- refusing to build a command for an undefined one"; return 1 ;;
    esac
    # -t: the target is an EXACT dataset, not a base to append the copy's name
    # under. Without it the engine writes hdd/data/hdd/backups/<peer>/hdd/data --
    # measured on the lab before the flag existed.
    # RECURSION. A relationship that covers a subtree must restore the subtree:
    # sending only the parent leaves every child exactly as the disaster left it,
    # while reporting success -- measured on the lab, where the two disks of the
    # VM kept their damage and the run said "all datasets recovered".
    #
    # -r, not -R: one atomic recursive stream lands the whole subtree under the
    # exact target, which is what -t means. -R expands into independent datasets
    # each needing its own name, which is the mapping -t switches off, so the
    # engines refuse that pair.
    #
    # For a restore the atomic form is the stronger guarantee, not a weaker one:
    # the operator asked for the state at a point, and -r gives exactly that
    # across the subtree rather than per dataset.
    #
    # ...unless the SCOPE already lists every descendant, in which case each of
    # them is its own entry with its own classification and its own report, and
    # -r here would send the subtree a second time under a parent that is
    # already at the point. One dataset, one stream. See the expansion in
    # cmd_restore's whole-relation branch for why the scope grew.
    RESTORE_ENGINE_RECURSED=0
    if [ "${RESTORE_SCOPE_EXPANDED:-0}" -ne 1 ] \
       && zfs list -H -o name -d 1 "$copy" 2>/dev/null | grep_q -v "^${copy}$"; then
        RESTORE_ENGINE_ARGV+=(-r)
        RESTORE_ENGINE_RECURSED=1
    fi
    RESTORE_ENGINE_ARGV+=(-t -e -m "$point" )
    # RAW (variant campaign, pve10 2026-10-22): a copy received raw (W17, --raw) has no key
    # on this host, and a plain send of it dies "dataset key must be loaded" -- after the
    # target levels were already created, leaving them CHANGED AND UNFINISHED. Such a copy
    # goes back raw: the source owns the key. A copy whose key IS loaded (a medium opened
    # by restore_copy_key_ready) is sent as before.
    if [ "$(zfs get -H -o value keystatus "$copy" 2>/dev/null)" = unavailable ]; then
        RESTORE_ENGINE_ARGV+=(-w)
    fi
    # The relationship's own key, in the engine's flag spelling. Word-split
    # deliberately: these are flags and paths, none of which carry a space in
    # this project. Empty for a local restore, which opens no connection.
    if [ -n "${RESTORE_ENGINE_SSH:-}" ]; then
        # shellcheck disable=SC2206
        RESTORE_ENGINE_ARGV+=(${RESTORE_ENGINE_SSH})
    fi
    RESTORE_ENGINE_ARGV+=("$copy" "$target")
    return 0
}

# Ask the target what it permits. ONE question, over the relationship's own ssh
# path, answered by zfs-pair-gate -- which derives the relationship from the KEY,
# so this cannot ask about a relationship it does not hold a key for.
#
# Fails CLOSED and silently here: an unreachable host, a refused command, a
# timeout and a host that answered nothing all produce the same empty string,
# and restore_grant_parse then refuses. The diagnosis belongs to the caller,
# which knows which dataset it was for; a message printed here would arrive
# without that context and be repeated per dataset.
# `restore <relation> --grant` (U14, owner 2026-10-19): the GUI's restore window asks
# THIS before its first step, so a missing grant is said up front, in words, instead
# of by the run after every window has been walked. Read-only -- the same single
# PAIR-CONTROL question the run asks, answered the same way. KEY=VALUE lines on
# stdout; rc 0 = something is granted (or the source is this host), 1 = the target
# answered without a usable grant, 2 = it did not answer.
restore_grant_report() {   # <source address of the relation's first dataset>
    local src="$1" host answer modes
    case "$src" in
        *:*) host="${src%%:*}" ;;
        *)   printf 'GRANT=local\n'; return 0 ;;
    esac
    printf 'HOST=%s\n' "${host#*@}"
    answer="$(restore_grant_ask "$host")" || answer=""
    if [ -z "$answer" ]; then
        printf 'GRANT=unreachable\n'
        return 2
    fi
    printf 'LABEL=%s\n' "$(printf '%s\n' "$answer" | sed -n 's/^PAIR_LABEL=//p' | head -1)"
    if modes="$(restore_grant_parse "" "$answer" 2>/dev/null)" && [ -n "$modes" ]; then
        printf 'GRANT=%s\n' "$modes"
        return 0
    fi
    printf 'GRANT=none\n'
    return 1
}

restore_grant_ask() {   # <account@host> -> the gate's answer, or nothing
    local peer="$1"
    [ -n "$peer" ] || return 1
    ssh -n ${SSH_OPTS[@]+"${SSH_OPTS[@]}"} "$peer" "PAIR-CONTROL status" 2>/dev/null
}


# Phase 7 -- the destructive execution step itself, INTERNAL ONLY.
#
# Everything before this has proven the strategy, measured and confirmed the loss
# set, raised the write fence and shown the commit boundary held. This is the one
# place that actually destroys and rebuilds source state. It runs with the fence
# already UP, which is safe and verified live (pve0, zfs-2.1.9): neither
# `zfs rollback` nor incremental `zfs recv` is a userland write, so readonly=on
# does not block them -- it only blocks the ordinary writers the fence exists to
# keep out.
#
# The primitive for every reachable strategy is: destroy exactly the approved
# objects, then a NON-recursive rollback to the base.
#
#   rollback / discard-live / unproven -- the recovery point ALREADY exists on the
#       source (base guid == target guid), so landing the source back on it IS the
#       whole operation. The approved blockers and this run's own technical
#       snapshots are destroyed by name, the approved bookmarks likewise, and the
#       rollback then discards the live writes. Cleanup afterwards is a no-op.
#
#   increment -- the same sequence lands the source exactly on the common base;
#       one incremental receive base..target then rebuilds it to the recovery
#       point. The source is at the base and fenced, so a plain `recv` applies
#       cleanly (verified live).
#
# It used to be one `zfs rollback -r`, which was atomic and convenient and wrong:
# `-r` decides for itself what is newer than the base, so it could consume an
# object that appeared after the operator approved the set (REV-120, both rounds).
# Naming the objects gives that up for a property worth more than atomicity --
# execution cannot widen the approved set, by construction rather than by timing.
#
# Acceptance is by GUID, never by exit code (C-006/C-007): the snapshot carrying
# RESTORE_TARGET_GUID must exist on the source afterwards and nothing may be newer
# than it, or the run FAILED however cleanly the commands returned. A partial
# incremental leaves the source rolled back to the base but short of the target --
# that is real destruction without completion, and the caller says so rather than
# claiming a clean source.
#
# REV-120 F2: the acceptance test resolves the target by IDENTITY and then checks
# the required final state around it. It used to read `-s creation | tail -1` and
# call that the head, which is a guess whenever two snapshots share a creation
# second -- the boundary condition this project keeps measuring in the wild. A
# correct restore could be reported as a partial failure, or an incorrect one
# accepted, depending on which of two equal-valued rows `zfs list` happened to
# print last. Nothing here infers order from `creation` any more.
#
# Three outcomes, so the caller can be exact about what the operator is holding:
#   0 -- verified success.
#   1 -- failed with NOTHING destroyed: every precondition and the exact-set
#        measurement come first, and the one call that removes the approved
#        snapshots removes all of them or none. The caller may make the
#        unchanged-source claim.
#   2 -- failed AFTER destruction began. Since REV-120 round 2 this includes a
#        late unapproved object making the non-recursive rollback refuse: the
#        approved objects are gone, the late one is untouched, and the source is
#        NOT as it was found. Also a broken incremental or a failed final check.
# A diagnosis is printed to stderr. The caller owns the fence and the
# technical-snapshot cleanup.
# ------------------------------------------------------------------------------
# THE GRANT CHECK -- the collector reading the target's permission to overwrite it
# ------------------------------------------------------------------------------
#
# Owner decision, 2026-08-26/27: the COLLECTOR starts a restore and writes onto
# the machine being recovered. So the machine at risk is not the one running the
# command, and the only thing standing between "restore me when I ask" and
# "overwrite me whenever you like" is a fact that machine published itself:
# a restore grant (deploy.sh --allow-restore, see test/restoregrant).
#
# WHAT MAKES THIS PARSER SECURITY CODE RATHER THAN STRING HANDLING: its input
# arrives from ANOTHER MACHINE, over ssh, and the decision it produces is
# "may I destroy that machine's data". Every ambiguity therefore resolves to NO.
# The shapes that must not be readable as a yes:
#
#   * two RESTORE_GRANT_MODES lines -- a peer that answers twice has not
#     answered once, and taking either would be picking on the peer's behalf;
#   * an answer whose PAIR_LABEL is not the relationship we asked about -- the
#     gate derives the label from the KEY, so a mismatch means the answer is
#     about something else and cannot authorise this;
#   * `present` with no modes, modes with no `present`, or a modes value
#     carrying anything but lowercase letters and single spaces;
#   * no answer at all, an empty answer, an ssh banner with nothing in it.
#
# The ONLY yes is: exactly one PAIR_LABEL matching, exactly one
# RESTORE_GRANT=present, exactly one well-formed RESTORE_GRANT_MODES.
restore_grant_parse() {   # <label we asked about> <the peer's answer> -> modes, or nothing (rc 1)
    local want_label="$1" answer="$2" labels modes present

    [ -n "$answer" ] || return 1

    # Exactly one of each key. `grep -c` on an anchored pattern, so a line the
    # peer indented or appended text to does not count -- the gate emits these
    # at column zero and nothing else may look like them.
    labels=$(printf '%s\n' "$answer" | grep -c '^PAIR_LABEL=')
    [ "$labels" -eq 1 ] || return 1
    # An EMPTY want_label means "whatever the key bound". Measured on the lab:
    # the collector does not record the peer-side label anywhere -- the peer
    # chose it at join time and kept it -- so demanding a match was a check that
    # could never pass in production.
    #
    # The property it protected survives by a stronger mechanism than a string
    # comparison: zfs-pair-gate derives the label from the KEY in its forced
    # command, never from anything the caller says. An answer therefore concerns
    # the relationship whose key opened the connection, and this side chose that
    # key from the relationship record. A peer cannot answer about a different
    # relationship even if it wanted to. When the caller DOES know the label it
    # is still required to match -- then the comparison is free.
    if [ -n "$want_label" ]; then
        [ "$(printf '%s
' "$answer" | sed -n 's/^PAIR_LABEL=//p')" = "$want_label" ] || return 1
    fi

    present=$(printf '%s\n' "$answer" | grep -c '^RESTORE_GRANT=present$')
    [ "$present" -eq 1 ] || return 1

    [ "$(printf '%s\n' "$answer" | grep -c '^RESTORE_GRANT_MODES=')" -eq 1 ] || return 1
    modes=$(printf '%s\n' "$answer" | sed -n 's/^RESTORE_GRANT_MODES=//p')

    # Whitelist. This value decides whether data gets destroyed; it came off a
    # wire; and it is about to be compared against a mode name. Anything that is
    # not lowercase letters and single spaces is not something this project
    # writes, so it is not a grant.
    case "$modes" in
        ''|*[!a-z\ ]*|' '*|*' ') return 1 ;;
        *'  '*)                  return 1 ;;
    esac
    printf '%s' "$modes"
    return 0
}

# -> 0 when the peer's answer authorises <mode> for <label>; 1 otherwise, having
#    said exactly what is missing and where to fix it.
#
# The remedy is always a command to run ON THE TARGET, never here. That is the
# whole point: this side cannot grant itself anything, so the message must send
# the operator to the machine that can.
restore_grant_require() {   # <label> <peer answer> <needed mode> <target host, for the message>
    local label="$1" answer="$2" need="$3" host="${4:-the target host}" modes
    # THE LABEL IN THE MESSAGE COMES FROM THE ANSWER, because the caller does
    # not have one. restore_grant_parse accepts an empty label deliberately --
    # the collector never records the peer-side name, which the peer chose at
    # join time -- and every refusal below then interpolated that empty string
    # straight into the remedy it printed:
    #
    #     restore: '...' grants relationship '' only 'create rewind'
    #     restore:     deploy.sh --allow-restore= --replace
    #
    # Measured on the lab, 2026-08-27. The command is not merely unhelpful: an
    # empty --allow-restore= is the exact input that fell past the grant dispatch
    # in deploy.sh and started reinstalling the host (error log E1). The refusal
    # was telling the operator to run it.
    #
    # zfs-pair-gate puts PAIR_LABEL in its answer and derives it from the KEY in
    # its own forced command, so it is the authoritative name and it is already
    # here. Used only for DISPLAY -- the authorisation decision is unchanged and
    # still belongs to restore_grant_parse.
    local shown="$label"
    if [ -z "$shown" ]; then
        shown="$(printf '%s
' "$answer" | sed -n 's/^PAIR_LABEL=//p' | head -1)"
    fi
    local grant_cmd
    if [ -n "$shown" ]; then
        grant_cmd="deploy.sh --allow-restore=$shown"
    else
        # Still nothing. Then the message must not fabricate a command: name the
        # one step that produces the missing word.
        shown="<unknown -- that machine did not name it>"
        grant_cmd="deploy.sh --allow-restore=<the label that machine knows this relationship by; PAIR-CONTROL status there prints it>"
    fi
    case "$need" in
        create|rewind|replace) ;;
        *) log 0 "restore: '$need' is not a restore mode -- refusing rather than asking for something undefined"; return 1 ;;
    esac

    # The SCOPE travels with the answer since 2026-08-28. Kept in a global
    # rather than returned, because restore_grant_parse's contract is the mode
    # list and widening it would make every caller handle two values to use one.
    #
    # Read WITHOUT the whitelist the gate already applied: the gate is the side
    # that owns the file and it reports an unparseable scope as empty. Applying
    # a second opinion here would be two answers to one question.
    RESTORE_GRANT_SCOPE=$(printf '%s\n' "$answer" | sed -n 's/^RESTORE_GRANT_DATASETS=//p' | head -1)
    if ! modes="$(restore_grant_parse "$label" "$answer")"; then
        # Once per machine and mode in a run (lab 2026-12-06: a relationship of three datasets
        # printed the same four-line explanation three times). Each dataset step runs in its
        # own subshell, so the memory is a file the run owns (RESTORE_GRANT_SEEN).
        if [ -n "${RESTORE_GRANT_SEEN:-}" ] && grep -qxF "$host $need" "$RESTORE_GRANT_SEEN" 2>/dev/null; then
            log 0 "restore: '$host' -- no usable restore grant for '$shown' (as above). Nothing was changed."
            return 1
        fi
        [ -n "${RESTORE_GRANT_SEEN:-}" ] && printf '%s %s\n' "$host" "$need" >> "$RESTORE_GRANT_SEEN" 2>/dev/null
        log 0 "restore: '$host' did not publish a usable restore grant for relationship '$shown', so it has NOT agreed to be written to. Nothing was changed."
        log 0 "restore: if that machine really is the one to recover, grant it THERE, as root:"
        if [ "$need" = replace ]; then
            log 0 "restore:     $grant_cmd --replace"
            log 0 "restore: '--replace' is required here because this recovery would DESTROY data that machine holds now. Without it a grant only permits writing where there is free space."
        else
            log 0 "restore:     $grant_cmd"
        fi
        log 0 "restore: this side cannot grant itself anything -- that is what makes the grant worth having."
        return 1
    fi

    case " $modes " in
        *" $need "*) return 0 ;;
    esac

    log 0 "restore: '$host' grants relationship '$shown' only '$modes', and this recovery needs '$need'. Nothing was changed."
    if [ "$need" = replace ]; then
        log 0 "restore: 'replace' DESTROYS data that is on that machine now and puts an older copy in its place. It is never implied by a grant -- it is named in one, deliberately, when nothing is broken:"
        log 0 "restore:     $grant_cmd --replace     (run as root ON $host)"
    else
        log 0 "restore:     $grant_cmd     (run as root ON $host)"
    fi
    return 1
}

restore_execute() {   # <src> <copy> <this run's own technical snapshots, full names...>
    local src="$1" copy="$2"; shift 2
    local own="" s
    for s in "$@"; do [ -n "$s" ] && own="${own}${s}"$'\n'; done

    # Preconditions FIRST, all before the rollback, so a failure here is a clean 1.
    [ -n "$RESTORE_SRC_BASE_SNAP" ] && [ -n "$RESTORE_SRC_BASE_TXG" ] || {
        echo "restore-exec: no base snapshot on the source '$src' -- I do not know which point to roll back to. Nothing was changed." >&2
        return 1
    }
    [ "$RESTORE_SET_STATE" = ok ] || {
        echo "restore-exec: the set of objects newer than the base on '$src' was not proven, so I do not know what this rollback will destroy. Nothing was changed." >&2
        return 1
    }
    if [ "$RESTORE_STRATEGY" = increment ]; then
        [ -n "$RESTORE_COPY_BASE_SNAP" ] && [ -n "$RESTORE_TARGET_SNAP" ] || {
            echo "restore-exec: no name for the copy's base snapshot or the target point -- I cannot build the increment. Nothing was changed." >&2
            return 1
        }
    fi

    # REV-120 F1: the last thing before the destructive command is a re-measurement
    # of what it will actually destroy, compared for EXACT EQUALITY against what the
    # operator approved.
    #
    # The confirmation boundary above proves the source had not changed as of the
    # commit snapshot. This closes the only window left after it, and it is the
    # window where a bookmark can still appear: `readonly=on` fences userland
    # writes, and `zfs bookmark` is not one -- no more than `zfs snapshot` is. So
    # the fence cannot be the argument here; a measurement can.
    #
    # The approved set is the blockers and bookmarks the operator saw, plus this
    # run's own technical snapshots, which are newer than the base and which the
    # rollback therefore also takes. Anything else present, or anything approved
    # that has since disappeared, means the destructive set is no longer the
    # approved one -- refuse, before destroying anything, and let the operator
    # re-run against the state that actually exists.
    local approved observed exsnap exbm
    approved="$(printf '%s\n%s\n%s' "$RESTORE_BLOCKERS" "$RESTORE_BLOCK_BOOKMARKS" "$own" | grep -v '^$' | sort)"
    exsnap="$(zfs list -H -p -t snapshot -o name,createtxg -d 1 "$src" 2>/dev/null)" || {
        echo "restore-exec: could not read the snapshots of '$src' just before the destruction -- I cannot confirm the set to be destroyed is the approved one. Nothing was changed." >&2
        return 1
    }
    exbm="$(zfs list -H -p -t bookmark -o name,createtxg -d 1 "$src" 2>/dev/null)" || {
        echo "restore-exec: could not read the bookmarks of '$src' just before the destruction -- 'zfs rollback -r' deletes them too, so without this list I do not know the loss set. Nothing was changed." >&2
        return 1
    }
    observed="$(printf '%s\n%s\n' "$exsnap" "$exbm" \
                | awk -F'\t' -v t="$RESTORE_SRC_BASE_TXG" 'NF>=2 && ($2+0)>(t+0){print $1}' | sort)"
    if [ "$approved" != "$observed" ]; then
        echo "restore-exec: the set to be destroyed is NOT the approved one -- the state of source '$src' changed after the confirmation." >&2
        printf '%s\n' "$observed" | grep -v '^$' | grep -F -x -v -f <(printf '%s\n' "$approved") \
            | sed 's/^/    appeared (NOT approved, would have been destroyed): /' >&2
        printf '%s\n' "$approved" | grep -v '^$' | grep -F -x -v -f <(printf '%s\n' "$observed") \
            | sed 's/^/    gone (approved, no longer there): /' >&2
        echo "restore-exec: nothing was destroyed. Run again -- you will see the current set and decide on it." >&2
        return 1
    fi

    # ---- destruction, shaped so that it CANNOT reach an unapproved object -----
    #
    # REV-120 round 2. The measurement above narrows the window; it cannot close
    # it. `zfs rollback -r` decides for itself what is newer than the base, so a
    # bookmark created in the microseconds after the measurement was destroyed
    # unapproved -- and no amount of re-reading fixes that, because the read and
    # the destruction are still two separate moments. The shape of the commands
    # has to carry the property instead of the timing.
    #
    # Every destructive call below is therefore one of exactly two kinds:
    #
    #   * `zfs destroy` naming the approved objects EXPLICITLY. It can only ever
    #     touch what it names, whatever arrives meanwhile.
    #   * a NON-recursive `zfs rollback`, whose own semantics refuse when any
    #     newer snapshot or bookmark exists. ZFS itself is the guard, evaluated
    #     inside the command rather than before it.
    #
    # Measured on zfs-2.1.9 and zfs-2.2.2: the non-recursive refusal names the
    # offending objects, destroys nothing, and leaves live data in place.
    #
    # The snapshots go in ONE call -- `zfs destroy ds@a,b,c` removes them together,
    # so the bulk of the loss set keeps the atomicity the recursive rollback had,
    # and the most likely failure (a hold, a busy dataset) still happens before
    # anything is destroyed. Bookmarks cannot join it: measured, the comma form is
    # snapshot-only (`bookmark 'ds#b1,b2' does not exist`), so they go one by one.
    #
    # The price is honest and named in the response: destruction now begins before
    # the rollback, so a late arrival is a partial failure (2) rather than a clean
    # refusal (1). Approved objects are destroyed; unapproved ones cannot be. That
    # is the trade the previous shape had backwards.
    #
    # ZFS's own stderr is deliberately NOT suppressed on the execution primitives,
    # unlike the read/probe calls above. This is the one place where a failure is
    # both destructive and hard to diagnose, and "it failed" without ZFS's reason
    # ("dataset is busy", "more recent snapshots or bookmarks exist") sends the
    # operator debugging blind at the worst possible moment.
    local snapnames="" b
    while IFS= read -r b; do
        [ -n "$b" ] || continue
        snapnames="${snapnames:+$snapnames,}${b#*@}"
    done <<< "$(printf '%s\n%s' "$RESTORE_BLOCKERS" "$own" | grep -v '^$')"

    local destroyed=0
    if [ -n "$snapnames" ]; then
        if ! zfs destroy "${src}@${snapnames}"; then
            echo "restore-exec: could not remove the approved source snapshots ('${src}@${snapnames}'). This is a single call covering the whole set, so either all of them went or none -- ZFS reported an error, so none went. Nothing was destroyed." >&2
            return 1
        fi
        destroyed=1
    fi
    while IFS= read -r b; do
        [ -n "$b" ] || continue
        if ! zfs destroy "$b"; then
            echo "restore-exec: could not remove the approved bookmark '$b'. Bookmarks cannot be removed in one call (the comma syntax works only for snapshots), so part of the approved set may already be removed." >&2
            [ "$destroyed" -eq 1 ] && return 2
            return 1
        fi
        destroyed=1
    done <<< "$RESTORE_BLOCK_BOOKMARKS"

    # The recovery point is now the newest snapshot on the source, so a plain
    # rollback is legal -- and it is the guard: if anything newer than the base
    # appeared after the measurement above, ZFS refuses here and destroys nothing,
    # including the late object.
    if ! zfs rollback "$RESTORE_SRC_BASE_SNAP"; then
        if [ "$destroyed" -eq 1 ]; then
            echo "restore-exec: ZFS refused to roll the source back to '$RESTORE_SRC_BASE_SNAP' (reason above) -- there is something NEWER than the target point on the source that was not in the approved set. That object was NOT removed and will not be. The approved set has already been removed, however, so the source is NOT in its state from before the command." >&2
            return 2
        fi
        echo "restore-exec: rolling the source back to '$RESTORE_SRC_BASE_SNAP' failed (reason above). Nothing was destroyed." >&2
        return 1
    fi

    # Past this line the source HAS been rolled back -- any failure is a 2.
    # increment: the rollback landed the source on the common base; rebuild it up
    # to the recovery point with one incremental receive.
    if [ "$RESTORE_STRATEGY" = increment ]; then
        if ! zfs send -i "$RESTORE_COPY_BASE_SNAP" "${copy}@${RESTORE_TARGET_SNAP}" | zfs recv "$src"; then
            echo "restore-exec: incremental transfer '${RESTORE_COPY_BASE_SNAP} .. ${copy}@${RESTORE_TARGET_SNAP}' -> '$src' failed. The source was ROLLED BACK to the common base but NOT brought up to the target point." >&2
            return 2
        fi
    fi

    # Acceptance test (REV-120 F2). Two facts, both required, neither inferred from
    # ordering:
    #
    #   1. the snapshot carrying RESTORE_TARGET_GUID EXISTS on the source -- looked
    #      up by identity, and exactly one row may carry it;
    #   2. nothing on the source is newer than it -- no snapshot, no bookmark --
    #      measured by createtxg against that row's own createtxg.
    #
    # Together those are the required final state. The old check asked whether the
    # LAST row of a creation-sorted listing carried the target guid, which answers
    # neither question when two rows share a creation second: a correct restore
    # could be reported as a partial failure because the peer sorted last, and the
    # verdict would depend on ZFS's incidental tie ordering rather than on identity.
    #
    # Everything here runs after the rollback, so every failure is a 2 -- including
    # a read that fails. An unverifiable final state is not a success.
    local vsnap vbm tline tcount ttxg newer
    vsnap="$(zfs list -H -p -t snapshot -o name,guid,createtxg -d 1 "$src" 2>/dev/null)" || {
        echo "restore-exec: could not read the snapshots of '$src' after the operation -- the final state was NOT confirmed. The source has already been changed." >&2
        return 2
    }
    vbm="$(zfs list -H -p -t bookmark -o name,createtxg -d 1 "$src" 2>/dev/null)" || {
        echo "restore-exec: could not read the bookmarks of '$src' after the operation -- the final state was NOT confirmed. The source has already been changed." >&2
        return 2
    }
    tline="$(printf '%s\n' "$vsnap" | awk -F'\t' -v g="$RESTORE_TARGET_GUID" '$2==g{print $1"\t"$3}')"
    tcount="$(printf '%s\n' "$tline" | grep -c .)"
    if [ "$tcount" -ne 1 ]; then
        if [ "$tcount" -eq 0 ]; then
            echo "restore-exec: GUID verification failed -- there is NO snapshot with guid '$RESTORE_TARGET_GUID' on '$src' (target point '${RESTORE_TARGET_SNAP}'). The state of the source is NOT confirmed as the target point." >&2
        else
            echo "restore-exec: GUID verification failed -- guid '$RESTORE_TARGET_GUID' occurs $tcount times on '$src', so the identity of the target point is ambiguous. The state of the source is NOT confirmed." >&2
        fi
        return 2
    fi
    ttxg="${tline##*	}"
    newer="$( { printf '%s\n' "$vsnap" | awk -F'\t' 'NF>=3{print $1"\t"$3}'
                printf '%s\n' "$vbm"   | awk -F'\t' 'NF>=2{print $1"\t"$2}'; } \
              | awk -F'\t' -v t="$ttxg" 'NF>=2 && ($2+0)>(t+0){print $1}')"
    if [ -n "$newer" ]; then
        echo "restore-exec: final-state verification failed -- target point '$RESTORE_TARGET_SNAP' (guid $RESTORE_TARGET_GUID) is on '$src', but something is NEWER than it:" >&2
        printf '%s\n' "$newer" | sed 's/^/    /' >&2
        echo "restore-exec: the source does NOT stand on the requested point. It has already been changed." >&2
        return 2
    fi
    return 0
}

# Phase 7, the destructive recovery path -- resolves, gates, measures, confirms,
# fences, and now EXECUTES. INTERNAL ONLY.
#
# The owner's default recovery is "latest valid backup -> the original source
# path", which means destroying source state. This resolves the relationship,
# refuses everything it cannot prove it understands, prints the same preview
# `--plan` prints, measures and confirms the loss set, fences the source, checks
# the commit boundary held, and then -- via restore_execute -- performs the
# destructive step and verifies the result by GUID.
#
# NOT REACHABLE FROM THE CLI, on purpose (R-018/R-019/R-026). The owner is still
# deciding the public restore selector/destination grammar, so committing a flag
# now would freeze a surface that is not theirs yet -- and a public flag is much
# harder to withdraw than to add. The internal primitive and its tests are settled
# and can be built underneath it; the door on top gets hung when the owner has
# decided what shape it is. The suite calls this function directly.
#
# The confirmation is real now that the destruction it guards exists: it is shown
# the ZMIERZONY loss set (measured from a technical snapshot, per REV-119 F1) and
# then asked, unless --yes was given.
#
# REV-119 F1: the confirmation boundary MUST take a technical snapshot before it
# can state the loss set exactly -- see the block further down. Every technical
# snapshot is removed again on every exit path (the execution step destroys them
# by name, as part of the approved set), so a refusal still leaves the source
# byte-identical to how it was found and a success leaves nothing of this run
# behind.
# ------------------------------------------------------------------------------
# RELATION-LEVEL DESTRUCTIVE RESTORE -- the failure policy, D + B.
#
# A relationship can span several datasets. The execution primitive below takes
# ONE, and until now nothing said what a run over five of them does when the
# third fails. That question has exactly one wrong answer -- decide it at the
# moment it happens -- so it is decided here, and the owner chose the shape
# (2026-08-30):
#
#   D  PRE-FLIGHT THE WHOLE SCOPE FIRST. Every dataset is resolved, planned and
#      put through every refusal the single-dataset verb has, WITHOUT touching
#      anything. If any one of them cannot be restored, the run refuses before
#      the first mutation and names EVERY dataset that failed the check, not
#      just the first -- an operator fixing them one round-trip at a time is an
#      operator who stops trusting the tool.
#
#   B  THEN EXECUTE, AND CONTINUE PAST A FAILURE. Whatever can be recovered is
#      recovered, and the run reports what each dataset ended as.
#
# Why B and not "stop at the first failure": with D in front, the predictable
# reasons to fail -- no common base, an ambiguous recovery point, an atomic
# relation, a remote source -- are all gone before anything is touched. What is
# left is transport: a broken link, a full pool. Those hit one dataset, not the
# plan, and giving back four of five beats giving back two.
#
# THE THREE PER-DATASET OUTCOMES ARE KEPT DISTINCT, because they are not
# degrees of the same thing: `untouched` is a dataset the run never began,
# `restored` is one verified by GUID, and `changed` is one whose destruction
# started and whose transfer then broke. The last is the only state that needs
# a human, and burying it in a count would be the one summary worth nothing.
#
# NO PUBLIC GRAMMAR HERE. The CLI is still the owner's open decision
# (OWNER-RESTORE-CLI-GRAMMAR-2026-08-13.md); this is the internal policy the
# grammar will eventually call, exactly as the execution primitive below was
# built ahead of it.


# THE DESTRUCTIVE ENGINE, taking the two datasets instead of resolving them.
#
# Split out on 2026-08-31 so a SECOND address can reach it -- the same seam as
# cmd_restore_safe/restore_safe_land earlier the same day, and the fact that it
# lands in the same place twice is the argument that it is the right seam.
#
# Everything below here already worked on two plain paths: only the fifteen
# lines above turned one name into a pair by walking the config. Recovering a
# collector copy FROM a replica has no relation to walk -- there are two
# datasets and nothing else -- and it must not get a second engine for that.
# A second copy of a path that destroys data is how the two come to differ in
# the one respect that matters.
#
# `cons` is passed rather than looked up: the atomic refusal belongs to whoever
# knows which relation these datasets belong to, and for the replica address
# that is the DESTINATION side. See cmd_restore_overwrite.
restore_replace_pair() {   # <src: overwritten> <copy: restored from> <yes> [what to call the pairing] [point]
    local src="$1" copy="$2" yes="$3" kind="${4:-}" point="${5:-}"
    # The preview prints this. With a relation it is the relation's kind; with
    # two paths handed in there is no relation, and saying so is better than an
    # empty field where an operator expects one.
    [ -n "$kind" ] || kind="two datasets given directly (no relation record)"
    local snaps
    snaps=$(zfs list -H -p -t snapshot -o name,creation,guid -s creation -d 1 "$copy" 2>/dev/null) || snaps=""
    [ -n "$snaps" ] || die "restore (destructive restore): the copy '$copy' has no snapshot at all, so there is nothing to restore from"
    # A CHOSEN POINT bounds the listing the planner sees -- the same filter the
    # read-only `--plan --at` uses: creation <= the point's, so the planner's own
    # "newest" IS the point and every older base candidate stays.
    if [ -n "$point" ]; then
        local _pc
        _pc="$(printf '%s\n' "$snaps" | awk -F'\t' -v p="${copy}@${point}" '$1 == p { print $2; exit }')"
        [ -n "$_pc" ] || die "restore (destructive restore): point '$point' does not exist on the copy '$copy'. Nothing was changed."
        snaps="$(printf '%s\n' "$snaps" | awk -F'\t' -v c="$_pc" 'NF>=3 && $2 ~ /^[0-9]+$/ && ($2+0) <= (c+0)')"
        echo
        echo "  POINT:      $point (chosen on the copy; newer snapshots of the copy are neither the target nor the base)"
    fi

    echo
    echo "DESTRUCTIVE RESTORE -- preview. Nothing has been changed yet."
    echo "  Source:     $src   (TARGET of the restore: its state will be changed)"
    echo "  Copy:       $copy  (source of the data)"
    echo "  Relation:   $kind"
    restore_plan_strategy "$copy" "$src" "$snaps" ${point:+"point chosen (--at / --snapshot) -> this target"}
    echo

    case "$RESTORE_STRATEGY" in
        remote)
            die "restore (destructive restore): source '$src' is REMOTE, and the remote executor does not exist yet. What was missing here before -- WHO performs the destruction on the other side -- is now settled: the collector starts it, and the endangered machine publishes the consent (deploy.sh --allow-restore). The check of that consent is built and tested (restore_grant_require). The last piece is missing: the sending and the destruction itself on the other side. Nothing was changed." ;;
        full-absent|full-live)
            # Owner 2026-10-15: the way out is named, in two steps, not left to guess.
            die "restore (destructive restore): there is no common base proven by GUID, so the only way is a FULL replacement -- a different mechanism and a different risk than an increment; overwriting by increment does not pretend to be it. Nothing was changed.
The way in two steps:
  1. remove the target (after making sure nothing in it is needed):  zfs destroy -r $src
  2. restore it next to it, from the copy:  zfs-backup.sh restore --from-copy $copy --onto $src${point:+ --snapshot=$point}" ;;
        ambiguous)
            die "restore (destructive restore): the target point on the copy '$copy' is AMBIGUOUS (details above). This verb rolls the source back to one point, so guessing which would destroy state on a decision nobody made. Nothing was changed." ;;
        increment|rollback|discard-live|unproven) ;;
        *)  die "restore (destructive restore): no strategy was established for '$src' -- refusing to act on an undefined state" ;;
    esac

    # REV-120 F1: the loss set has to be COMPLETE before it can be shown, and its
    # completeness is a fact the planner either established or did not. Refuse here,
    # before the first mutation, rather than presenting a list that may be missing
    # the very object this run would destroy.
    [ -n "$RESTORE_SRC_BASE_SNAP" ] && [ -n "$RESTORE_SRC_BASE_TXG" ] \
        || die "restore (destructive restore): could not identify the base snapshot on '$src' unambiguously by guid $RESTORE_BASE_GUID. Without it I do not know which point to roll back to or what is newer than it. Nothing was changed."
    [ "$RESTORE_SET_STATE" = ok ] \
        || die "restore (destructive restore): could not establish the full set of snapshots and bookmarks of '$src' newer than the common base. 'zfs rollback -r' deletes both, so without this list the question for consent would be about a set nobody knows. Nothing was changed."

    local stamp="$$-$(date +%s)-${RANDOM}"
    local preview_snap="restore-preview-$stamp" commit_snap="restore-commit-$stamp"

    zfs snapshot "${src}@${preview_snap}" 2>/dev/null \
        || die "restore (destructive restore): could not create the technical snapshot '${src}@${preview_snap}'. Without it I cannot give the EXACT loss set, and a question for consent about an unmeasured set is not informed consent. Nothing was changed."

    # REV-119 F1.1: the snapshot SET, captured as identities. The previous version
    # decided what was new by position in a list sorted by wall-clock `creation`,
    # which is not a total order -- two snapshots made in the same second can come
    # back in either order, so an intruder could sort BEFORE the preview snapshot
    # and never appear in the "newer" set. That is not a display problem: an
    # intervening snapshot also shortens the interval the byte measurement covers,
    # so the run could come back green while measuring the wrong window.
    #
    # A set difference has no ordering in it at all, so there is nothing to get
    # wrong.
    #
    # REV-120 F1: the same capture covers BOOKMARKS. The fence does not keep them
    # out -- `zfs bookmark` is no more a userland write than `zfs snapshot` is --
    # and `zfs rollback -r` destroys the newer ones, so a bookmark arriving after
    # the approval is state that would be destroyed without ever having been shown.
    local snapset_before bmset_before
    snapset_before="$(zfs list -H -t snapshot -o name -d 1 "$src" 2>/dev/null | sort)"
    bmset_before="$(zfs list -H -t bookmark -o name -d 1 "$src" 2>/dev/null | sort)"

    local live_exact
    live_exact="$(zfs get -Hp -o value written "${src}@${preview_snap}" 2>/dev/null)"
    case "$live_exact" in ''|*[!0-9]*) live_exact="" ;; esac

    echo "  TO BE DESTROYED -- a MEASURED set, not an estimate:"
    local b used total=0
    if [ -n "$RESTORE_BLOCKERS" ]; then
        while IFS= read -r b; do
            [ -n "$b" ] || continue
            used="$(zfs get -Hp -o value used "$b" 2>/dev/null)"
            case "$used" in ''|*[!0-9]*) used=0 ;; esac
            printf '    snapshot  %-40s %s B\n' "${b#*@}" "$used"
            total=$((total + used))
        done <<< "$RESTORE_BLOCKERS"
    fi
    # REV-120 F1: bookmarks are part of the destructive set, so they are part of the
    # set the operator approves. They contribute 0 B by construction -- a bookmark is
    # a createtxg and a guid, nothing more -- so the byte total stays exact; what is
    # lost is the ability to send incrementally from that point ever again, which the
    # line says instead of pretending the loss is measured in bytes.
    if [ -n "$RESTORE_BLOCK_BOOKMARKS" ]; then
        while IFS= read -r b; do
            [ -n "$b" ] || continue
            printf '    bookmark  %-40s %s B\n' "${b#*#}" 0
        done <<< "$RESTORE_BLOCK_BOOKMARKS"
        echo "      (a bookmark takes no space, but it is newer than the target point, so"
        echo "       it will be removed -- you lose the anchor of a future incremental"
        echo "       send, irreversibly)"
    fi
    if [ -n "$live_exact" ]; then
        printf '    data written after the last snapshot of the source:   %s B\n' "$live_exact"
        total=$((total + live_exact))
        echo "      (frozen in '${preview_snap}' -- this is a MEASUREMENT, not a backup:"
        echo "       the restore destroys this snapshot too)"
    else
        # Refuse rather than show a set with a hole in it. An operator cannot give
        # informed consent to "everything above, plus an unknown amount".
        restore_die_after_cleanup "$src" ok \
            "restore (destructive restore): could not measure the data written after the last snapshot of '$src'. I will not show a loss set with a hole in the middle. Nothing was destroyed." \
            "$preview_snap"
    fi
    printf '    TOTAL: %s B\n' "$total"
    echo

    if [ "$yes" -ne 1 ]; then
        local ans
        read -rp "Destroy the above and restore '$src' from the copy? [y/N] " ans
        case "$ans" in
            t|T|tak|TAK|y|Y|yes|YES) ;;
            *) restore_die_after_cleanup "$src" ok \
                   "restore (destructive restore): not confirmed -- nothing was destroyed." \
                   "$preview_snap" ;;
        esac
    fi

    # ---- the commit boundary -----------------------------------------------
    #
    # An accurate preview at T1 does not stay true. A write or a snapshot can
    # arrive between the preview and the destructive step, and destroying it
    # would destroy state nobody approved -- the same TOCTOU shape REV-114 found
    # in the safe path, in a place where the consequence is worse.
    #
    # The fence goes up FIRST. Raising it after the check would leave the same
    # window open one step further along: the check would prove nothing arrived,
    # and a write could still land before the fence. With the fence up first, the
    # check below covers the only window that remains -- preview to fence -- and
    # nothing can be added after it.
    #
    # REV-119 F1.2: capture BEFORE mutating. Everything after this line has enough
    # saved state to put the property back, including the path where the fence
    # went up but could not be verified.
    local fence_state fence_val fence_src fence_after=ok
    fence_state="$(restore_fence_capture "$src")" || {
        restore_die_after_cleanup "$src" ok \
            "restore (destructive restore): could not read the 'readonly' property of '$src', so I cannot restore it later and will not start changing it. Nothing was destroyed." \
            "$preview_snap"
    }
    fence_val="${fence_state%% *}"; fence_src="${fence_state##* }"

    if ! restore_fence_raise "$src"; then
        # The set may have gone through and only the verification failed, so the
        # undo is attempted unconditionally rather than guessed at.
        fence_after=ok
        restore_fence_lower "$src" "$fence_val" "$fence_src" || fence_after=dirty
        restore_die_after_cleanup "$src" "$fence_after" \
            "restore (destructive restore): could not block writes on '$src' (readonly=on). Without that lock I cannot guarantee nobody writes anything between the check and the destruction. Nothing was destroyed." \
            "$preview_snap"
    fi

    zfs snapshot "${src}@${commit_snap}" 2>/dev/null || {
        fence_after=ok
        restore_fence_lower "$src" "$fence_val" "$fence_src" || fence_after=dirty
        restore_die_after_cleanup "$src" "$fence_after" \
            "restore (destructive restore): could not close the commit boundary on '$src'. Nothing was destroyed." \
            "$preview_snap"
    }

    local arrived unexpected unexpected_bm snapset_after bmset_after
    arrived="$(zfs get -Hp -o value written "${src}@${commit_snap}" 2>/dev/null)"
    snapset_after="$(zfs list -H -t snapshot -o name -d 1 "$src" 2>/dev/null | sort)"
    bmset_after="$(zfs list -H -t bookmark -o name -d 1 "$src" 2>/dev/null | sort)"
    unexpected="$(printf '%s\n' "$snapset_after" \
                  | grep -F -x -v -f <(printf '%s\n' "$snapset_before") \
                  | grep -v -x -F "${src}@${commit_snap}")"
    unexpected_bm="$(printf '%s\n' "$bmset_after" \
                     | grep -F -x -v -f <(printf '%s\n' "$bmset_before"))"

    case "$arrived" in ''|*[!0-9]*) arrived=ARRIVED ;; esac
    if [ "$arrived" != 0 ] || [ -n "$unexpected" ] || [ -n "$unexpected_bm" ]; then
        fence_after=ok
        restore_fence_lower "$src" "$fence_val" "$fence_src" || fence_after=dirty
        echo "  AFTER THE CONFIRMATION the state of the source CHANGED:" >&2
        [ "$arrived" != 0 ] && echo "    new data: ${arrived} B written after the preview" >&2
        [ -n "$unexpected" ] && printf '    new snapshot: %s\n' "${unexpected#*@}" >&2
        [ -n "$unexpected_bm" ] && printf '    new bookmark: %s\n' "${unexpected_bm#*#}" >&2
        restore_die_after_cleanup "$src" "$fence_after" \
            "restore (destructive restore): you approved a loss set that no longer describes the source. NOTHING was destroyed. Run again -- you will see the current set and decide on it." \
            "$preview_snap" "$commit_snap"
    fi

    # ---- execution ---------------------------------------------------------
    # The fence is UP and the commit boundary held. Perform the destructive step.
    # The fence comes down LAST, after execution, whichever way it went -- a
    # production dataset silently left readonly is a different outage from the one
    # this path was called to fix.
    # This run's own technical snapshots are handed over rather than re-derived: the
    # executor's exact-set check has to tell them apart from an intruder, and the
    # only authority on which ones are ours is the code that created them.
    restore_execute "$src" "$copy" "${src}@${preview_snap}" "${src}@${commit_snap}"; local erc=$?

    if [ "$erc" -eq 1 ]; then
        # Nothing was destroyed: every precondition and the exact-set measurement
        # come first, and the one call that removes the approved snapshots removes
        # all of them or none. This is an ordinary refusal, so once the fence is
        # down and this run's technical snapshots are gone, the source is exactly
        # as it was found -- and restore_die_after_cleanup makes that claim only when
        # both are true.
        fence_after=ok
        restore_fence_lower "$src" "$fence_val" "$fence_src" || fence_after=dirty
        restore_die_after_cleanup "$src" "$fence_after" \
            "restore (destructive restore): the execution step did not start (details above) -- NOTHING was destroyed." \
            "$preview_snap" "$commit_snap"
    fi

    if [ "$erc" -ne 0 ]; then
        # erc == 2: destruction has begun, so the source is NOT as it was found and
        # the exact-state claim is never made on this path. Bring the fence down and
        # clean this run's snapshots (a partial rollback may have left them), then
        # report honestly and stop.
        fence_after=ok
        restore_fence_lower "$src" "$fence_val" "$fence_src" || fence_after=dirty
        local snaps_left=ok
        restore_drop_tech_snapshots "$src" "$preview_snap" "$commit_snap" || snaps_left=dirty
        local extra=""
        [ "$fence_after" = dirty ] && extra=" In addition, the write lock (readonly) could not be removed from the source -- repair command above."
        [ "$snaps_left" = dirty ] && extra="${extra} The technical snapshots of this run remain (listed above)."
        die "restore (destructive restore): the EXECUTION step did not succeed (details above). Source '$src' was partly changed and is NOT in its state from before the command -- check its snapshots and current state before you retry.${extra}"
    fi

    # Success. The execution step already destroyed this run's technical snapshots
    # by name, so cleanup is normally a no-op -- but it still reports honestly if
    # anything survived, and the fence still has to come down.
    fence_after=ok
    restore_fence_lower "$src" "$fence_val" "$fence_src" || fence_after=dirty
    local snaps_left=ok
    restore_drop_tech_snapshots "$src" "$preview_snap" "$commit_snap" || snaps_left=dirty

    echo
    echo "RESTORE COMPLETE: '$src' was restored to point '${RESTORE_TARGET_SNAP}' (guid ${RESTORE_TARGET_GUID}). Confirmed by identity: the snapshot with that GUID is on the source and nothing on the source is newer than it."
    if [ "$fence_after" = ok ] && [ "$snaps_left" = ok ]; then
        echo "Write lock removed; no technical snapshots of this run remain."
        return 0
    fi
    # The restore succeeded; housekeeping did not fully. Keep the two facts apart --
    # a single sentence would send the operator to fix only half of it.
    [ "$fence_after" = dirty ] && echo "WARNING: the restore SUCCEEDED, but the write lock (readonly=on) could not be removed from source '$src' -- repair command above. This is a separate failure from the one you were repairing." >&2
    [ "$snaps_left" = dirty ] && echo "WARNING: the restore SUCCEEDED, but a technical snapshot of this run remains (listed above) -- remove it manually." >&2
    return 3
}

# restore_plan_json <config> <dataset filter> <address filter>
#
# `restore --plan --json`: the rows the text plan prints -- source, relation,
# copy, consistency and every snapshot of the copy (name, creation epoch, guid,
# oldest first) -- for the GUI's recovery-point list. Read-only, the same
# restore_relations rows and the same filters as the text plan; no strategy,
# which needs the source host and stays in the text plan and the run itself.
restore_plan_json() {
    local config="$1" dataset="$2" addr_filter="$3"
    local a b c d sname screat sguid first=1 sfirst snaps
    printf '{"config":"%s","datasets":[' "$(json_escape "$config")"
    while IFS=$'\t' read -r a b c d; do
        [ -n "$a" ] || continue
        if [ -n "$dataset" ]; then
            [ "$a" = "$dataset" ] || [ "$b" = "$dataset" ] || continue
        fi
        if [ -n "$addr_filter" ]; then
            printf '%s\n' "$addr_filter" | grep_q -xF -- "$a" || continue
        fi
        [ "$first" -eq 1 ] || printf ','
        first=0
        # copy_exists: a copy that is not there and a copy with no snapshots
        # are different answers -- the text plan says "BRAK -- ta kopia nie
        # istnieje" for the first -- and both would otherwise be an empty list.
        local exists=true
        snaps=$(zfs list -H -p -t snapshot -o name,creation,guid -s creation -d 1 "$b" 2>/dev/null) \
            || { snaps=""; exists=false; }
        printf '{"source":"%s","relation":"%s","copy":"%s","copy_exists":%s,"consistency":"%s","snapshots":[' \
            "$(json_escape "$a")" "$(json_escape "$c")" "$(json_escape "$b")" "$exists" \
            "$( [ "$d" = atomic ] && echo atomic || echo independent )"
        sfirst=1
        while IFS=$'\t' read -r sname screat sguid; do
            [ -n "$sname" ] || continue
            [ "$sfirst" -eq 1 ] || printf ','
            sfirst=0
            printf '{"name":"%s","creation":%s,"guid":"%s"}' \
                "$(json_escape "${sname#*@}")" "${screat:-0}" "$(json_escape "${sguid:-}")"
        done <<< "$snaps"
        printf ']}'
    done <<< "$(restore_relations "$config")"
    printf ']}\n'
}

cmd_restore() {
    # Before the options are even read: a host whose relationship records do not
    # identify one relationship each cannot answer "which relationship is X",
    # and every path below eventually asks that. Reviewer rule 2, 2026-08-26.
    restore_relations_sane
    local plan=0 json=0 dataset="" config="" snapshot="" yes=0 addr="" addr_filter="" dest_addr=""
    local scope_src="" scope_tgt="" scope_ns="" scope_list="" at_raw="" at_epoch="" onto_list="" from_copy="" overwrite=0 grant=0
    # A SHIFTING loop, not `for a in "$@"`, so an option may take its value as the
    # next word. Both recorded contracts spell it that way -- `--target
    # rpool/data/x` -- and an operator typing a recovery at three in the morning
    # should not have to remember which of the two spellings this program takes.
    # `need_val` refuses a flag whose value is missing or is itself the next
    # flag: `--target --plan` silently taking "--plan" as a dataset name is the
    # kind of thing that ends with a refusal nobody can explain.
    local a
    need_val() {   # <flag> <next word or "">
        case "${2:-}" in
            ""|-*) die "restore: $1 needs a value -- a dataset path, or several separated by commas" ;;
        esac
    }
    while [ "$#" -gt 0 ]; do
        a="$1"
        case "$a" in
            --plan)       plan=1 ;;
            --json)       json=1 ;;
            --grant)      grant=1 ;;
            --check)      RESTORE_CHECK_ONLY=1 ;;
            --dataset=*)  dataset="${a#*=}" ;;
            --dataset)    need_val --dataset "${2:-}"; dataset="$2"; shift ;;
            # Wall-clock, not a snapshot name (OWNER-RESTORE-CLI-GRAMMAR-2026-08-13).
            --at=*)       at_raw="${a#*=}" ;;
            --at)         need_val --at "${2:-}"; at_raw="$2"; shift ;;
            # Owner decision 2026-08-26: the datasets of a relationship are named
            # by an exact path, in ONE namespace, several of them separated by
            # commas -- a VM with four virtual disks is one recovery, not four.
            --source=*)   scope_src="${a#*=}" ;;
            --source)     need_val --source "${2:-}"; scope_src="$2"; shift ;;
            --target=*)   scope_tgt="${a#*=}" ;;
            --target)     need_val --target "${2:-}"; scope_tgt="$2"; shift ;;
            # WHERE IT LANDS on the destination machine -- a different axis from
            # --source/--target, which say in which namespace the operator is
            # NAMING the datasets. Owner decision 2026-08-30.
            # A copy location on THIS pool, for when the relationship records
            # are gone -- see cmd_restore_from_copy's header for why it is a flag
            # and not an inferred shape.
            # The destination EXISTS and is to be written onto. A separate word,
            # not a suffix on --onto: two flags differing by an ending are one
            # typo away from a destroyed dataset, and this one destroys.
            --overwrite)   overwrite=1 ;;
            # #183 (lab 2026-12-07): a repeated --from-copy/--onto ADDS to its list, in the
            # order given -- the same list the comma form builds. It used to keep only the
            # last one, and the plan showed one pair with no word about the others.
            --from-copy=*) from_copy="${from_copy:+$from_copy,}${a#*=}" ;;
            --from-copy)   need_val --from-copy "${2:-}"; from_copy="${from_copy:+$from_copy,}$2"; shift ;;
            --onto=*)     onto_list="${onto_list:+$onto_list,}${a#*=}" ;;
            --onto)       need_val --onto "${2:-}"; onto_list="${onto_list:+$onto_list,}$2"; shift ;;
            --snapshot=*) snapshot="${a#*=}" ;;
            --snapshot)   need_val --snapshot "${2:-}"; snapshot="$2"; shift ;;
            --config=*)   config="${a#*=}" ;;
            --config)     need_val --config "${2:-}"; config="$2"; shift ;;
            --yes|-y)     yes=1 ;;
            --key-file=*) RESTORE_KEY_FILE="${a#*=}" ;;
            --with-history) RESTORE_WITH_HISTORY=1 ;;
            --as-boot-env) RESTORE_AS_BOOT_ENV=1 ;;
            --in-place-live-root) RESTORE_IN_PLACE_LIVE_ROOT=1 ;;
            --*) die "restore: unknown option $a" ;;
            *)
                # Positional tokens: the public addresses. Resolved AFTER the
                # loop, when --config is known.
                #
                # ONE address is the relation (or one dataset of it) to recover,
                # back onto its own machine. TWO is the cross-host form the
                # owner's grammar of 2026-08-13 reserved and this opens:
                #
                #   restore A:ds B:ds   that dataset, onto relation B's machine
                #   restore A    B      every dataset of A onto B, SAME PATHS
                #
                # B is a RELATION LABEL, never a hostname -- which is what keeps
                # this consistent with R-025. The destination machine is reached
                # by a relationship this collector already holds a key for, has
                # already pinned, and can already ask for a grant. There is no
                # new class of address here, and no way to name a machine this
                # host has never been paired with.
                if [ -z "$addr" ]; then addr="$a"
                elif [ -z "$dest_addr" ]; then dest_addr="$a"
                else die "restore: got three addresses ('$addr', '$dest_addr' and '$a'). The form is: restore <from> [<onto>] -- one relation to read, at most one to write."
                fi ;;
        esac
        shift
    done
    # THREE forms, per the owner's decision: --source alone, --target alone, or
    # BOTH stated explicitly. A short-lived "mutually exclusive" rule was written
    # here on 2026-08-26 and withdrawn the same day -- it was the reviewer's
    # tightening of an approved UX, not the owner's decision, and it made the
    # explicit form impossible to write.
    #
    # What both-sides does NOT become is free remapping onto an arbitrary target:
    # the pairs are POSITIONAL and every pair must match the recorded mapping.
    # Saying both sides is the operator being explicit about what they already
    # are, not asking for them to be changed.
    # THE DESTINATION'S REFUSALS, all decided before anything is resolved.
    #
    # Each of these would otherwise produce a recovery aimed somewhere nobody
    # wrote down, which on this verb is the whole failure mode.
    # --onto says WHERE on the destination machine, so without a destination
    # there is nothing for it to mean. Refusing beats silently keeping the source
    # paths: the operator who typed it wanted the data somewhere else.
    # --json is the plan's recovery points for a program (the GUI's "z kiedy?"
    # list), not a second planner: same resolver, same filters, same listing.
    [ "$json" -eq 0 ] || [ "$plan" -eq 1 ] || die "restore: --json is the machine-readable form of --plan -- give both"
    if [ "$grant" -eq 1 ]; then
        { [ -n "$addr" ] && [ -z "$dest_addr" ] && [ "$plan" -eq 0 ] && [ -z "$from_copy" ] && [ -z "$onto_list" ]; } \
            || die "restore: --grant asks ONE relation's source what it permits, and nothing else: restore <relation> --grant [--config=<path>]"
    fi
    [ "$json" -eq 0 ] || [ -z "$at_raw" ] || die "restore: --plan --json lists every recovery point; --at picks one of them. Give one or the other."
    [ "$overwrite" -eq 0 ] || [ -n "$from_copy" ]         || die "restore: --overwrite says a destination that already exists may be written onto, and only --from-copy takes such a destination. A relationship-addressed recovery decides that from the target's grant instead."
    if [ -n "$onto_list" ] && [ -z "$dest_addr" ] && [ -z "$from_copy" ]; then
        die "restore: --onto names where the recovery lands on ANOTHER machine, and no destination relationship was given. Say: restore <from> <onto-relation> --onto <dataset>[,<dataset>...]"
    fi

    if [ -n "$dest_addr" ]; then
        case "$dest_addr" in
            *@*) die "restore: '$dest_addr' looks like user@host -- a destination is a RELATION this collector is already paired with, not a transport address (R-025). Pair the new machine first, then name it by its label." ;;
        esac
        [ "$plan" -eq 0 ] || die "restore: --plan and a destination. The planner reads; it has nothing to say about a machine it would not write to. Drop one."
        [ -z "$snapshot" ] || die "restore: --snapshot names one exact snapshot on one copy; with a destination the recovery point is still resolved on the SOURCE relation's copy, so say --at instead, or drop the destination."
        # THE COLON IS RETIRED (owner decision 2026-08-30: read for one release
        # with a warning, then removed). Removed by D3 (audit 2026-12-04): ':' is
        # legal inside a ZFS dataset name, and the reading split a legal copy
        # location `.../pool/data:archive` at the first colon (#132).
        case "$addr$dest_addr" in
            *:*) die "restore: 'label:dataset' is a retired spelling (owner decision 2026-08-30) and is no longer read. Say the datasets with flags: restore ${addr%%:*} ${dest_addr%%:*} --target <dataset>[,<dataset>...] [--onto <dataset>[,<dataset>...]]" ;;
        esac
    fi

    if [ -n "$at_raw" ] && [ -n "$snapshot" ]; then
        die "restore: --at and --snapshot both name a recovery point. --snapshot is one exact name for one dataset; --at is a time, resolved per dataset. Give one."
    fi
    [ -n "$at_raw" ] && at_epoch="$(restore_at_epoch "$at_raw")"

    # ---- THE COPY-LOCATION ADDRESS ----------------------------------------
    # Handled before the relationship paths and returning from here, because it
    # shares none of their machinery: no config, no relationship record, no
    # grant, no pause. It cannot: the whole point is that the records are gone.
    if [ -n "$from_copy" ]; then
        [ -z "$addr" ] && [ -z "$dest_addr" ]             || die "restore: --from-copy names a copy location directly, and '$addr${dest_addr:+ $dest_addr}' names a relationship. Give one. If the relationship still resolves, use it -- it knows where the data came from and can ask the far side for a grant; --from-copy is for when it does not."
        { [ -z "$scope_src" ] && [ -z "$scope_tgt" ]; }             || die "restore: --source/--target select datasets WITHIN a relationship, and --from-copy is the form that has no relationship. The copy locations are the list: restore --from-copy <copy>[,<copy>...] --onto <dataset>[,<dataset>...]"
        [ "${RESTORE_CHECK_ONLY:-0}" != 1 ] || die "restore: --check is the pre-flight of a restore of a relationship's datasets, and --from-copy does not run it. Without --yes this form previews every pair and asks before it creates anything: run it without --yes and answer no."
        [ "$plan" -eq 0 ]             || die "restore: --plan reads a relationship's records, and --from-copy is the form for when those are gone. This form previews every pair and asks before it creates anything, so run it without --yes to see the same thing and answer no."
        cmd_restore_from_copy "$from_copy" "$onto_list" "$snapshot" "$at_epoch" "$yes" "$overwrite" "$config"
        return $?
    fi

    local scope_any=0
    if   [ -n "$scope_src" ] && [ -n "$scope_tgt" ]; then scope_any=1
    elif [ -n "$scope_src" ]; then scope_any=1; scope_ns=copy; scope_list="$scope_src"
    elif [ -n "$scope_tgt" ]; then scope_any=1; scope_ns=orig; scope_list="$scope_tgt"
    fi

    if [ "$scope_any" -eq 1 ]; then
        [ -n "$addr" ] || die "restore: --source/--target select datasets WITHIN a relationship, so the relationship has to be named too: restore <relation> --target <dataset>[,<dataset>...]"
        # A bare address here IS the relationship label -- the parser refuses
        # every other spelling above. Recorded so the runner can pause it.
        # THE LABEL, not the address. `restore lab1:hdd/x` puts a dataset in
        # $addr, and a relationship label is letters, digits, dot, dash and
        # underscore -- so pause-client would refuse it, and since the pause
        # became a precondition on 2026-08-28 that refusal would take the
        # whole recovery with it. Introduced by the precondition and caught
        # while wiring the destination; the label form never reached the
        # lab, which ran whole relations.
        #
        # And when there is a DESTINATION, the machine at risk is that one --
        # it is the one being written to, so it is the one whose schedule has
        # to stand down.
        RESTORE_RELATION_LABEL="${dest_addr%%:*}"
        [ -n "$RESTORE_RELATION_LABEL" ] || RESTORE_RELATION_LABEL="${addr%%:*}"
        RESTORE_SOURCE_LABEL="${addr%%:*}"
        # The relationship name stands ALONE now. `label:dataset` said the same
        # thing a second way, and two ways to say one thing is how they come to
        # disagree.
        case "$addr" in
            *:*) die "restore: '$addr' already names a dataset, and --source/--target name datasets too. Give the relationship on its own: restore ${addr%%:*} --target <dataset>[,<dataset>...]" ;;
        esac
        read_server_conf
        config="$(restore_pick_config "$config" "'$addr'")"
        # THE WHOLE LIST, BEFORE ANYTHING IS SHOWN. A plan that is right about
        # three of a VM's disks and silent about the fourth is not a plan, and
        # this refuses without having touched anything.
        if [ -n "$scope_src" ] && [ -n "$scope_tgt" ]; then
            restore_scope_pair "$config" "$addr" "$scope_src" "$scope_tgt"
        else
            restore_scope_resolve "$config" "$addr" "$scope_ns" "$scope_list"
        fi
        [ "${#RESTORE_SCOPE_SRC[@]}" -gt 0 ] || die "restore: the dataset list resolved to nothing"
        if [ -n "$snapshot" ]; then
            [ "${#RESTORE_SCOPE_SRC[@]}" -eq 1 ] || die "restore: --snapshot names ONE recovery point and this list selects ${#RESTORE_SCOPE_SRC[@]} datasets. Equal snapshot names are not one atomic event (measured on pve2), so a shared name across several datasets would claim something untrue. Restore them one at a time, or use --at, which resolves per dataset and says so."
            dataset="${RESTORE_SCOPE_SRC[0]}"
        elif [ "$plan" -eq 1 ]; then
            addr_filter="$(printf '%s\n' "${RESTORE_SCOPE_SRC[@]}")"
        else
            # THE DOOR. Until now a resolved scope was forced into plan mode,
            # because nothing could act on it -- `plan=1` sat here with no
            # explanation because there was no alternative to explain.
            #
            # `--plan` is the read-only mode and stays exactly what it was. Its
            # ABSENCE now means do it: the operator named a relationship, named
            # the datasets, optionally named a time, and the machine at risk has
            # already published a grant saying this collector may write to it.
            # Asking again here would be the fourth time the same question is
            # put, and the first three were asked when nothing was on fire.
            # The selection IS the list of roots here: this path resolves exact
            # paths and expands nothing, so position i of --onto pairs with
            # position i of what the operator named.
            # 1: these roots ARE the operator's selection.
            [ -z "$onto_list" ] || restore_onto_plan 1 "$onto_list" "${RESTORE_SCOPE_SRC[@]}"
            restore_scope_dest "${_rc_cfg:-$config}" "$addr" "$dest_addr"
            RESTORE_AT_EPOCH="$at_epoch"
            restore_run_scope
            return $?
        fi
        addr=""
    fi

    if [ -n "$addr" ]; then
        read_server_conf
        local _rc_cfg; _rc_cfg="$(restore_pick_config "$config" "'$addr'")"
        local _rc_sel; _rc_sel=$(restore_resolve_token "$_rc_cfg" "$addr")
        local _rc_n; _rc_n=$(printf '%s
' "$_rc_sel" | grep -c .)
        if [ "$grant" -eq 1 ]; then
            restore_grant_report "$(printf '%s\n' "$_rc_sel" | head -1 | cut -f1)"
            return $?
        fi
        if [ -n "$snapshot" ]; then
            # A destructive-capable form needs exactly one dataset: restoring a
            # WHOLE relation to one snapshot name would revive the false idea
            # that equal names are one atomic event (measured otherwise on pve2).
            [ "$_rc_n" -eq 1 ] || die "restore: '$addr' selects $_rc_n datasets -- with --snapshot give one dataset (--target DATASET), not a whole relation"
            dataset=$(printf '%s' "$_rc_sel" | cut -f1)
        elif [ "$plan" -eq 1 ]; then
            if [ "$_rc_n" -eq 1 ]; then
                dataset=$(printf '%s' "$_rc_sel" | cut -f1)
            else
                addr_filter=$(printf '%s\n' "$_rc_sel" | cut -f1)
            fi
        else
            # THE WHOLE RELATION. Naming it alone means every dataset it covers
            # -- which is what an operator recovering a machine actually asks
            # for, and the form the owner's grammar puts first.
            #
            # It builds the same scope arrays a --source/--target list produces,
            # so there is one runner, one per-dataset step and one report for
            # every shape of this verb. The alternative -- a second loop for the
            # whole-relation case -- is how two paths come to disagree about
            # what a failure means.
            # THE LABEL, not the address. `restore lab1:hdd/x` puts a dataset in
            # $addr, and a relationship label is letters, digits, dot, dash and
            # underscore -- so pause-client would refuse it, and since the pause
            # became a precondition on 2026-08-28 that refusal would take the
            # whole recovery with it. Introduced by the precondition and caught
            # while wiring the destination; the label form never reached the
            # lab, which ran whole relations.
            #
            # And when there is a DESTINATION, the machine at risk is that one --
            # it is the one being written to, so it is the one whose schedule has
            # to stand down.
            RESTORE_RELATION_LABEL="${dest_addr%%:*}"
            [ -n "$RESTORE_RELATION_LABEL" ] || RESTORE_RELATION_LABEL="${addr%%:*}"
            RESTORE_SOURCE_LABEL="${addr%%:*}"
            RESTORE_SCOPE_SRC=(); RESTORE_SCOPE_COPY=()
            local _wr_s _wr_c
            while IFS="$(printf '\t')" read -r _wr_s _wr_c; do
                [ -n "$_wr_s" ] || continue
                RESTORE_SCOPE_SRC+=("$_wr_s"); RESTORE_SCOPE_COPY+=("$_wr_c")
                # EVERY DATASET OF THE SUBTREE, EACH ON ITS OWN.
                #
                # The recorded name covers a subtree, and this used to hand that
                # one name to the runner and rely on the engine's recursive
                # stream to carry the children. Measured on the lab, 2026-08-27,
                # that fails in a way nothing upstream can see: the rollback
                # brings the PARENT to the recovery point, which makes the
                # recursive incremental from that parent a zero-length stream,
                # and a child sitting BEHIND the point is never sent anything.
                # The engine exits 0 over it.
                #
                # The child got behind by a supported operation -- an earlier
                # `restore <relation> --target <one disk>`, which is the whole
                # reason --target exists. So the state is not exotic; it is what
                # using this tool produces.
                #
                # One dataset per entry makes each one its own question, which is
                # what every other decision in this file already is: classified
                # on its own state, granted on its own mode, reported on its own
                # line. A child behind the point is then simply an increment.
                #
                # Only when the copy is LOCAL. A remote copy would need an ssh
                # round trip here, and the collector case -- where the copies are
                # local by construction -- is the one this estate runs.
                case "$_wr_c" in
                    *@*|*:*) : ;;
                    *)  local _sub
                        while IFS= read -r _sub; do
                            [ -n "$_sub" ] || continue
                            [ "$_sub" = "$_wr_c" ] && continue
                            RESTORE_SCOPE_COPY+=("$_sub")
                            RESTORE_SCOPE_SRC+=("${_wr_s}${_sub#"$_wr_c"}")
                            RESTORE_SCOPE_EXPANDED=1
                        done < <(zfs list -H -o name -r "$_wr_c" 2>/dev/null) ;;
                esac
            done <<< "$_rc_sel"
            # THE RECORDED ROOTS, not the expanded scope. A child that exists on
            # the pool but under no section of its own must not be able to drag
            # the rebase base deeper than the relationship itself declares.
            if [ -n "$onto_list" ]; then
                local -a _wr_roots=()
                while IFS="$(printf '	')" read -r _wr_s _wr_c; do
                    [ -n "$_wr_s" ] || continue
                    _wr_roots+=("$_wr_s")
                done <<< "$_rc_sel"
                # 0: no selection was given -- these are the relationship's
                # recorded roots, and one --onto path may rebase all of them.
                restore_onto_plan 0 "$onto_list" "${_wr_roots[@]}"
            fi
            restore_scope_dest "${_rc_cfg:-$config}" "$addr" "$dest_addr"
            RESTORE_AT_EPOCH="$at_epoch"
            restore_run_scope
            return $?
        fi
        config="$_rc_cfg"
    fi

    # `--at` used to force plan mode, because a recovery point was something the
    # verb could describe and not reach. It reaches it now: the point is resolved
    # per dataset by creation, proved unambiguous under the engine's own matching
    # rule, and the target is rolled back to it when it sits further forward.
    #
    # The note this replaces said destructive recovery "has no public grammar
    # yet -- the owner is still deciding it". He decided: the collector starts,
    # the machine at risk publishes a grant naming the modes, and `--plan` is the
    # read-only half of the same verb rather than a different one.

    if [ "$plan" -ne 1 ]; then
        # A-R2c (audit stage 5): --check used to be ignored here, and the run went ahead.
        [ "${RESTORE_CHECK_ONLY:-0}" != 1 ] || die "restore: --check is the pre-flight of a restore of a relationship's datasets (restore RELATION [--target DATASET,...] --check); --snapshot restores into the restore namespace and does not run it. Use --plan to see what could be restored."
        [ -n "$snapshot" ] || die "restore: give --plan to see what could be restored, or --snapshot=NAME (with --dataset=) to restore one safely into the restore namespace. Recovery onto the original path is 'restore RELATION [--target DATASET,...] [--at=TIME] --yes' (COMMANDS, section 4)."
        cmd_restore_safe "$dataset" "$snapshot" "$config" "$yes"
        return
    fi

    read_server_conf
    # THE SAME RESOLVER AS EVERY OTHER PATH. This site had its own copy of the
    # old rule -- CRON_CONFIG, else jobs.<host>.conf -- so F11's fix reached
    # `restore <label>` and not this one, and this is the form the refusals send
    # operators to: "'restore --plan' lists the labels". On a delegated-account
    # host it answered "no cron config known" while the config sat in the same
    # directory under the account's name.
    #
    # The same defect at a second site, found by a dead-code sweep rather than
    # by the fix: after F11 nothing should still have been calling
    # restore_default_config, and something was. R3 -- grep every site that
    # should honour the rule, do not assume the one you edited was the only one.
    config="$(restore_pick_config "$config" "this plan")"

    # Collect (source, copy-location, kind) triples from the installed CONFIG.
    local -a src=() copy=() kind=() cons=()
    local a b c d
    while IFS=$'\t' read -r a b c d; do
        [ -n "$a" ] || continue
        src+=("$a"); copy+=("$b"); kind+=("$c"); cons+=("$d")
    done <<< "$(restore_relations "$config")"
    [ "${#src[@]}" -gt 0 ] && [ -n "${src[0]:-}" ] || die "restore --plan: $config describes no backup relationship, so there is nothing to restore from"

    if [ "$json" -eq 1 ]; then
        restore_plan_json "$config" "$dataset" "$addr_filter"
        return $?
    fi

    local at_missing=0 at_ambig=0 at_row_ok=""
    echo
    echo "Restore plan (READ-ONLY -- nothing was changed):"
    if [ -n "$at_epoch" ]; then
        echo
        echo "  PER-DATASET FRONTIER -- NOT an atomic state of the whole relation."
        echo "  Each dataset gets its OWN latest snapshot from"
        echo "  $(date -d "@$at_epoch" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$at_epoch") or earlier. The times below may differ"
        echo "  and that is NOT an error -- it is what was really written."
        echo "  The choice goes by the ZFS property 'creation', NEVER by the snapshot name."
    fi
    echo "  Config:     $config"
    [ -n "$dataset" ] && echo "  Filter:     $dataset"
    local i shown=0
    for i in "${!src[@]}"; do
        if [ -n "$dataset" ]; then
            [ "${src[$i]}" = "$dataset" ] || [ "${copy[$i]}" = "$dataset" ] || continue
        fi
        # A whole-relation address narrows the plan to the datasets the resolver
        # selected -- `restore pve2` must not print other relations' rows.
        if [ -n "$addr_filter" ]; then
            printf '%s\n' "$addr_filter" | grep_q -xF -- "${src[$i]}" || continue
        fi
        shown=$((shown + 1))
        echo
        echo "  Source:     ${src[$i]}"
        echo "  Relation:   ${kind[$i]}"
        echo "  Copy:       ${copy[$i]}"
        local snaps
        # `-d 1` is explicit on purpose (REV-20260812-113 F1). Measured on
        # zfs-2.1.9-pve1 the default already behaves identically -- it returns this
        # dataset's own snapshots, does NOT leak a child's, and works with the pool's
        # `listsnapshots=off` -- so nothing was broken. But that is one ZFS version,
        # the only one I can measure, and the finding is about depending on a default
        # at the planner's core lookup. Naming the depth costs nothing and removes the
        # version-dependence instead of re-measuring it on every upgrade.
        # guid rides the SAME list call rather than a `zfs get` per snapshot --
        # verified live on zfs-2.1.9: name,creation,guid returns three tab-separated
        # fields, rc=0. One process per dataset instead of one per recovery point.
        case "$(restore_addr_machine "${copy[$i]}" >/dev/null && echo remote)" in
            remote)
                echo "  Snapshots:  the copy lives on ANOTHER host (${copy[$i]%%:*}) -- a PUSH relation, this host does not read it."
                echo "              To restore from it: on that host, zfs-backup.sh restore --from-copy ${copy[$i]#*:} --onto <dataset>"
                continue ;;
        esac
        snaps=$(zfs list -H -p -t snapshot -o name,creation,guid -s creation -d 1 "${copy[$i]}" 2>/dev/null) || snaps=""
        if [ -z "$snaps" ]; then
            echo "  Snapshots:  NONE -- this copy does not exist or has no snapshots. There is nothing to restore from."
            continue
        fi
        if [ "${cons[$i]}" = atomic ]; then
            echo "  Coherence:  ATOMIC (restore point) -- from CONFIG 'recursive = atomic'."
            echo "              All selected members must come from the SAME point."
        else
            echo "  Coherence:  INDEPENDENT (frontier, NOT a point in time) -- each dataset has"
            echo "              its own newest snapshot; the times below may differ and that is not an error."
        fi
        at_row_ok=""
        if [ -n "$at_epoch" ]; then
            local at_row at_rc
            at_row="$(restore_at_pick "$at_epoch" "$snaps")"; at_rc=$?
            case "$at_rc" in
                0)
                    local an ac ag
                    IFS="$(printf '\t')" read -r an ac ag <<< "$at_row"
                    # NOT just the chosen row. The strategy uses this listing
                    # TWICE: once to pick the target (the newest in it) and once
                    # to walk it for the newest snapshot whose GUID also exists
                    # on the source -- the common base an incremental needs.
                    # Handing it a single row got the target right and destroyed
                    # every base candidate, so a dataset with a perfectly good
                    # older common base was classified "FULL on a live source --
                    # no common base" (found in review, 2026-08-26).
                    #
                    # Filtered to creation <= the chosen one: everything after
                    # the requested moment is excluded from being either target
                    # or base, and every legal older candidate stays. The maximum
                    # of what remains IS the chosen row -- a tie at that creation
                    # was already refused above -- so the strategy's own "pick the
                    # newest" lands on exactly the point --at chose.
                    at_row_ok="$(printf '%s
' "$snaps" | awk -F'	' -v c="$ac" 'NF>=3 && $2 ~ /^[0-9]+$/ && ($2+0) <= (c+0)')"
                    echo "  POINT --at:  REQUESTED $(date -d "@$at_epoch" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$at_epoch")"
                    printf '               CHOSEN %s\n' "${an#*@}"
                    printf '               creation=%s  guid=%s\n' "$(date -d "@$ac" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$ac")" "${ag:--}"
                    ;;
                1)
                    echo "  POINT --at:  NONE -- this dataset has no snapshot from $(date -d "@$at_epoch" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$at_epoch") or earlier."
                    echo "               This is an ERROR OF THIS DATASET. The others are still planned, and the final status of the run will be non-zero."
                    at_missing=$((at_missing + 1))
                    ;;
                2)
                    echo "  POINT --at:  AMBIGUOUS -- several snapshots share the same, latest creation time at that moment."
                    echo "               Refusing to choose: the snapshot name does NOT decide it (see --at above)."
                    echo "               Name a specific snapshot manually or give another moment."
                    at_ambig=$((at_ambig + 1))
                    ;;
            esac
        fi
        echo "  Snapshots (time from the ZFS property 'creation', not from the name):"
        local line sname screat sguid nts human flag
        while IFS=$'\t' read -r sname screat sguid; do
            [ -n "$sname" ] || continue
            human=$(date -d "@$screat" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "$screat")
            flag=""
            nts=$(restore_name_timestamp "${sname#*@}")
            if [ -n "$nts" ]; then
                local delta=$(( nts > screat ? nts - screat : screat - nts ))
                [ "$delta" -gt 120 ] && flag="   <-- WARNING: the name says $(date -d "@$nts" '+%Y-%m-%d %H:%M:%S' 2>/dev/null), ZFS says $human"
            fi
            printf '    %s  guid=%-22s %s%s\n' "$human" "${sguid:--}" "${sname#*@}" "$flag"
        done <<< "$snaps"
        # THE POINT --at CHOSE, not the newest one. Until this line existed the
        # same preview could print `WYBRANO WANTED` and then classify
        # CREATE/REWIND/REPLACE against the newest snapshot on the dataset --
        # including one from AFTER the requested moment. Two answers to one
        # question, in one screen, and the operator has no way to tell which of
        # them the confirmation is about.
        #
        # And when --at resolved NOTHING, the classifier does not run at all: a
        # strategy computed for the default latest would silently be the answer
        # to a question the operator did not ask.
        if [ -n "$at_epoch" ]; then
            if [ -n "$at_row_ok" ]; then
                restore_plan_strategy "${copy[$i]}" "${src[$i]}" "$at_row_ok"                     "chosen by --at, NOT the newest -> original path"
            else
                echo "  Strategy:   (SKIPPED -- --at did not point at a point for this dataset; nothing is classified)"
            fi
        else
            restore_plan_strategy "${copy[$i]}" "${src[$i]}" "$snaps"
        fi
    done
    if [ "$shown" -eq 0 ]; then
        echo
        echo "  Nothing matches the filter '$dataset' in this config."
    fi
    echo
    echo "This is a read-only plan only. No dataset, snapshot or cron entry was touched."
    # Owner decision 7 (OWNER-RESTORE-GRANT-AND-MODES-2026-08-26): a run that
    # could not answer for every dataset continues and REPORTS, but it does not
    # exit 0. Nine of ten is not ten, and the exit status is the only part of
    # this a cron job reads.
    if [ "$at_missing" -gt 0 ] || [ "$at_ambig" -gt 0 ]; then
        echo
        echo "SUMMARY --at: $at_missing dataset(s) without a snapshot from that moment, $at_ambig ambiguous."
        echo "The plan is INCOMPLETE. Non-zero status, so that it is not recorded as a clean run."
        return 1
    fi
    return 0
}

# ------------------------------------------------------------------------------
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    cmd_restore "$@"
fi
