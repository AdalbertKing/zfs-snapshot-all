# lib-zfs-snap.sh -- shared helpers for snapsend.sh and snapget.sh
# ------------------------------------------------------------------------------
# NOT executable on its own -- meant to be `source`d. Holds only the helpers
# that were byte-for-byte identical in both scripts (logging, stats, and the
# resumable-transfer bookkeeping); every direction-specific function (send vs.
# pull) deliberately stays in each script, because that is where snapsend.sh and
# snapget.sh genuinely differ.
#
# These functions reference a few globals (VERBOSE, STATS_LOG, LOCKDIR,
# SSH_OPTS, and $0's basename). None are read at source time -- they are only
# used when the function is CALLED, which always happens after the sourcing
# script has set them up. So source this right after the global-config block.
# ------------------------------------------------------------------------------

###############################################################################
# LOGGING
###############################################################################
# grep_q: grep -q that reads ALL of its input (U149, 2026-11-05). Under pipefail
# `writer | grep -q` is 141 when grep leaves at the first match and the writer
# is still writing (SIGPIPE) -- a found match reported as a failure. -c reads
# to the end; its status is grep -q's (0 match, 1 none, 2 error).
grep_q() { grep -c "$@" >/dev/null; }
log() {
    local LEVEL=$1
    shift
    [ "$VERBOSE" -ge "$LEVEL" ] && echo "$(date '+%Y-%m-%d %H:%M:%S') - $*" >&2
}

# Minimal JSON string escaping for values that come from config (dataset/
# target paths) rather than from a fixed set of literals we control.
json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "$s"
}

# One JSON object per processed dataset, appended to STATS_LOG as JSON-lines
# (one line = one record, no top-level array) so history can be queried with
# `jq` instead of parsed with regex. Best-effort: never lets a logging
# failure (e.g. unwritable path) break the actual backup.
emit_stats() {
    local dataset="$1" target="$2" status="$3" duration="$4" resumed="${5:-no}" bytes="${6:-}"
    local resumed_bool="false" bytes_field=""
    [ "$resumed" = "yes" ] && resumed_bool="true"
    # "bytes" joined 2026-11-25 (#4/#16): what this run's transfers carried, summed by
    # progress_done. The digest's "dopisane" used to read target snapshots CREATED in the
    # window, so a passive replica copying older snapshots for 43 minutes read 0B. Absent
    # when not measured (progress off, a skip) -- a reader falls back, never reads 0.
    case "$bytes" in ''|*[!0-9]*) ;; *) bytes_field=",\"bytes\":$bytes" ;; esac
    # The cron job that ran this (zfs-job.sh exports it): several tiers of one relation
    # land in the same target, so only the job name says whose bytes these are.
    [ -n "${ZFS_JOB_LABEL:-}" ] && bytes_field="$bytes_field,\"job\":\"$(json_escape "$ZFS_JOB_LABEL")\""
    {
        # "label" joined 2026-08-23: the RELATION identity (-L), so history can
        # be grouped per relationship by a future monitor/GUI instead of being
        # guessed from path prefixes. Additive field -- every existing consumer
        # keeps parsing.
        printf '{"time":"%s","script":"%s","label":"%s","dataset":"%s","target":"%s","status":"%s","duration_s":%s,"resumed":%s%s}\n' \
            "$(date -u +%FT%TZ)" "$(basename "$0")" \
            "$(json_escape "${PAIR_LABEL:-}")" \
            "$(json_escape "$dataset")" "$(json_escape "$target")" "$(json_escape "$status")" \
            "$duration" "$resumed_bool" "$bytes_field"
    } >> "$STATS_LOG" 2>/dev/null || true
}

###############################################################################
# LIVE TRANSFER PROGRESS
###############################################################################
#
# WHAT THIS IS FOR. Until now a transfer said nothing until it ended. On a 4 TB
# seed that is hours of silence, and the only honest answer to "how far along is
# it" was "wait and see". mbuffer prints a rate on a terminal, but a rate
# without a TOTAL cannot say how much is LEFT, and it is invisible from any
# other terminal than the one that started the run.
#
# WHERE THE NUMBERS COME FROM. `zfs send -v -P` -- ZFS itself, no new
# dependency. Measured 2026-08-23 on zfs-2.1.11:
#
#     full<TAB><snapshot><TAB>8448112     <- the total, in bytes, immediately
#     size<TAB>8448112
#     14:21:23<TAB>1842248<TAB><snapshot> <- one line per second, cumulative
#
# and in the PULL direction those same lines come back over ssh's stderr intact,
# which is what makes one mechanism work for both engines.
#
# WHY A WATCHER AND NOT A PIPE. The send's stderr is also where its ERRORS
# arrive, and the alerting path takes `tail -n 8` of that file when a job fails.
# Piping progress through it would put progress lines in the alert instead of
# the reason -- a mail that says "14:21:23 1842248" about a failed backup. So
# the stderr file keeps its job, a watcher reads it alongside, and
# progress_strip removes the progress lines before anything diagnoses from it.
# Nothing about failure reporting changes shape.
#
# Best-effort throughout: an unwritable progress dir, a killed watcher or a
# malformed line must never affect the transfer. This is a window, not a gate.

progress_dir() { printf '%s' "${ZFS_PROGRESS_DIR:-/var/lib/zfs-snapshot-all/progress}"; }

# ONE FILE PER JOB, keyed by job_state_key over the configured TARGET -- not by
# the dataset name, and NOT by the snapshot either.
#
# Two prior shapes of this key were wrong, both caught by discriminators rather
# than by reading. Replacing "/" and "@" with "_" was not injective (pool/a_b@s
# vs pool/a/b@s collided). Then keying on (target, dataset) looked right and
# was not: the engines pass the SNAPSHOT being moved, which changes every run,
# and on a resume the last send token is the receive token -- so one configured
# job produced a fresh file per snapshot, and a resume did not even share
# identity with the run it resumed. Measured, per the reviewer's discriminator:
# pool/a@s1, pool/a@s2 and a resume token gave three different hashes. The
# seven-day reaper was quietly papering over the resulting leak.
#
# The TARGET is the stable anchor: one dataset lands in exactly one place, two
# jobs never legitimately share a target, and it is known identically in a
# fresh run and in a resume. job_state_key folds in script (direction) and
# IDENTIFIER. Source and snapshot remain INSIDE the record, as data.
progress_path() {   # <target>
    printf '%s/%s.json' "$(progress_dir)" "$(job_state_key "$1" "")"
}

# Recognises a progress line WITHOUT consuming anything else. Kept as its own
# function so the stripper and the watcher can never disagree about what a
# progress line is.
# `zfs send -v -P` progress is "full<TAB>...", "incremental<TAB>...", "size<TAB>..." and
# "HH:MM:SS<TAB>...". The word alone is not enough: ZFS's own diagnostic
# "WARNING: could not send X@Y:" continues on the next line with "incremental source
# (X@Z) does not exist", and that line was stripped as progress -- the log kept
# "could not send ...:" with nothing after it (pve1, 2026-11-14, a pvesr target).
progress_is_line() {   # <line> -> 0 when it is progress output, not diagnostics
    local t=$'\t'
    case "$1" in
        [0-9][0-9]:[0-9][0-9]:[0-9][0-9]"$t"*) return 0 ;;
        "size$t"*|"full$t"*|"incremental$t"*) return 0 ;;
        *) return 1 ;;
    esac
}

# Removes progress lines from a stderr file, in place, leaving diagnostics
# alone. Called before the file is used to explain a failure.
progress_strip() {   # <errfile>
    local f="$1" tmp
    [ -s "$f" ] || return 0
    tmp="${f}.noprog.$$"
    : > "$tmp" 2>/dev/null || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        progress_is_line "$line" || printf '%s\n' "$line" >> "$tmp"
    done < "$f"
    mv -f "$tmp" "$f" 2>/dev/null || rm -f "$tmp" 2>/dev/null
    return 0
}

# Reads the growing stderr file and keeps ONE durable record per dataset up to
# date. Runs in the background; the caller kills it when the transfer ends.
# Prints its PID so the caller can.
# THE END-STATE UPGRADE. transfer's own progress_done fires at the pipeline
# boundary, which is BEFORE the landed-GUID verification in process_dataset.
# So "ok" there means "the pipeline exited 0" and nothing more -- an earlier
# ENGINE-FREEZE entry claimed the terminal state implied the GUID check, and
# this function is the correction of that overclaim, not its restatement.
# After validate_snapshot has actually compared GUIDs the record is upgraded:
# ok -> verified, or ok -> verify_failed. A consumer can now distinguish "the
# processes did not crash" from "the data is provably on the target", which is
# the one question this tool exists to answer.
progress_mark_verified() {   # <target> <verified|verify_failed>
    local pfile; pfile=$(progress_path "$1")
    [ -f "$pfile" ] || return 0
    local body; body=$(cat "$pfile" 2>/dev/null) || return 0
    case "$body" in *'"state":"ok"'*) ;; *) return 0 ;; esac
    body=${body/'"state":"ok"'/'"state":"'$2'"'}
    # 2>/dev/null BEFORE the output redirect: bash opens redirects left to
    # right, so with '> file 2>/dev/null' a failing open is reported to the
    # STILL-ORIGINAL stderr -- measured as one 'Permission denied' line per
    # dataset in a delegated account's cron.log while the guard returned 0.
    printf '%s' "$body" 2>/dev/null > "${pfile}.tmp" || return 0
    mv -f "${pfile}.tmp" "$pfile" 2>/dev/null
    return 0
}

# Finished records are kept for a while so an operator who looked away can still
# see how a transfer ended, then removed. Without this the directory grows one
# file per dataset per run forever -- the same slow leak the tombstone and
# alert-queue work has already had to clean up twice in this project.
#
# Only FINISHED records age out. A record still marked running is left alone
# whatever its age: deciding it is dead and deleting it would destroy the one
# piece of evidence that something died, and the reader already reports an
# unrefreshed record as suspect rather than as current.
progress_reap() {   # [max age in seconds, default 7 days]
    local max="${1:-604800}" dir f now mtime
    dir=$(progress_dir); [ -d "$dir" ] || return 0
    now=$(date +%s)
    for f in "$dir"/*.json; do
        [ -e "$f" ] || continue
        grep -q '"state":"running"' "$f" 2>/dev/null && continue
        mtime=$(stat -c %Y -- "$f" 2>/dev/null) || continue
        [ $(( now - mtime )) -gt "$max" ] && rm -f "$f" 2>/dev/null
    done
    return 0
}

# WHAT this transfer is, derived from the REAL send command rather than from a
# second copy of the decision logic that could drift from it:
#   zfs send -t <token>       -> resume       (base = the token)
#   zfs send ... -i <base>    -> incremental  (base = snapshot or bookmark)
#   zfs send ... -I <base>    -> incremental
#   otherwise                 -> full
# The GUID handshake is NOT duplicated here: validate_snapshot already compares
# source and target GUIDs after the transfer, and the terminal state of this
# record ("ok") is only ever written when that check passed -- so state=ok IS
# the GUID verification, recorded once, by the code that owns it.
progress_classify() {   # <send_cmd> -> sets PG_MODE and PG_BASE
    PG_MODE=full; PG_BASE=""
    set -- $1
    while [ $# -gt 0 ]; do
        case "$1" in
            -t) PG_MODE=resume;      PG_BASE="${2:-}"; return 0 ;;
            -i|-I) PG_MODE=incremental; PG_BASE="${2:-}"; return 0 ;;
        esac
        shift
    done
    return 0
}

progress_watch() {   # <errfile> <dataset> <target> <peer> <direction> <mode> <base> [wirefile] -> pid
    local errfile="$1" dataset="$2" target="${3:-}" peer="${4:-}" direction="${5:-}"
    local mode="${6:-full}" base="${7:-}" wirefile="${8:-}"
    local pfile; pfile=$(progress_path "$target")
    mkdir -p "$(progress_dir)" 2>/dev/null || return 0
    (
        # CLOSE THE INHERITED LOCK FD. This subshell outlives the engine run
        # by design (the caller kills it at progress_done), and a child
        # inherits every open descriptor -- including fd 200, the engine's
        # own flock. Held here, the single-instance lock outlived the run by
        # a few seconds and the very next invocation against the same
        # datasets refused with "Another instance ... is already running".
        # Found by the declared-passive closing campaign: the one-command
        # flow's verify probe fires seconds after its own seed, and every
        # first-ever enrolment died at verify while a manual retry -- run
        # after the watcher's sleep tick had cycled -- always passed. An
        # ordering heisenbug with a one-line cause.
        exec 200>&- 2>/dev/null || true
        local total=0 done_b=0 started prev_b=0 prev_t rate=0 eta=-1 now line
        started=$(date +%s); prev_t=$started
        local -A ssize=()
        local cur_snap cur_b base_b f1 f2 f3 f4
        while :; do
            # #31 (pve0 2026-11-25): `zfs send -I` carries many snapshots, and -v -P counts
            # each one from zero ("HH:MM:SS <bytes> <ds@snap>"), so done_bytes fell from
            # 54.2G to 13.7G within one run while total_bytes was the whole stream. The
            # header lists every stream with its size ("incremental <from> <ds@to> <size>",
            # "full <ds@snap> <size>"); a finished snapshot counts with that size (its last
            # tick can be short of it), the running one with its own count.
            ssize=(); cur_snap=""; cur_b=0; base_b=0
            [ -s "$errfile" ] && while IFS=$'\t' read -r f1 f2 f3 f4; do
                case "$f1" in
                    size)        total=$f2 ;;
                    incremental) ssize["$f3"]=$f4 ;;
                    full)        ssize["$f2"]=$f3 ;;
                    [0-9][0-9]:[0-9][0-9]:[0-9][0-9])
                        if [ -n "$cur_snap" ] && [ "$f3" != "$cur_snap" ]; then
                            case "${ssize["$cur_snap"]:-}" in
                                ''|*[!0-9]*) base_b=$(( base_b + cur_b )) ;;
                                *)           base_b=$(( base_b + ${ssize["$cur_snap"]} )) ;;
                            esac
                        fi
                        cur_snap=$f3
                        case "$f2" in ''|*[!0-9]*) ;; *) cur_b=$f2 ;; esac ;;
                esac
            done < "$errfile"
            done_b=$(( base_b + cur_b ))
            case "$total" in ''|*[!0-9]*) total=0 ;; esac
            # Bytes that actually crossed the link, read from mbuffer's own log
            # (-l). Distinct from done_bytes on purpose: done_bytes is what
            # zfs send pushed into the pipe, wire is what left the host -- with
            # compression the two differ by the compression ratio. -1 means
            # "not measurable here" (push runs its mbuffer on the REMOTE side),
            # never 0, so a missing measurement cannot read as an idle link.
            wire=-1
            if [ -n "$wirefile" ] && [ -s "$wirefile" ]; then
                # %.0f, not %d: mawk 1.3.x (pve0) clamps %d at 2147483647, so a replica
                # past 2 GiB reported wire_bytes 2147483647 for days (#28, 2026-11-25).
                wire=$(awk '/total/ { for(i=1;i<NF;i++) if ($(i+1)=="kiB" || $(i+1)=="MiB" || $(i+1)=="GiB" || $(i+1)=="TiB") {v=$i; u=$(i+1)} }
                    END { if (v=="") { print -1; exit }
                          m=1; if (u=="kiB") m=1024; else if (u=="MiB") m=1048576; else if (u=="GiB") m=1073741824; else if (u=="TiB") m=1099511627776
                          printf "%.0f", v*m }' "$wirefile" 2>/dev/null)
                case "$wire" in ''|*[!0-9-]*) wire=-1 ;; esac
            fi
            case "$done_b" in ''|*[!0-9]*) done_b=0 ;; esac
            now=$(date +%s)
            # L2 (lab pve10 2026-11-25): the rate was the byte delta between two 2-second ticks,
            # but `zfs send -v` lands its count in bursts 4-6 s apart -- a local 1.5 GB copy read
            # 0, 291M/s, 0, 0, 51M/s... and its final record 0. Average since the start instead;
            # 0 once the count has not moved for 60 s, so a stall still reads as one (a healthy
            # local copy was measured standing 25 s while ZFS flushed to disk -- 30 s would flap).
            [ "$done_b" -ne "$prev_b" ] && { prev_b=$done_b; prev_t=$now; }
            if [ "$now" -gt "$started" ] && [ $(( now - prev_t )) -lt 60 ]; then
                rate=$(( done_b / (now - started) ))
            else
                rate=0
            fi
            eta=-1
            [ "$rate" -gt 0 ] && [ "$total" -gt "$done_b" ] && eta=$(( (total - done_b) / rate ))
            # mkdir on every write, not once at start. During bring-up one run
            # produced no record at all and never reproduced in three attempts;
            # rather than claim a diagnosis, the whole class is removed -- a
            # directory that disappears now self-heals instead of silently
            # yielding nothing, which is the failure mode telemetry can least
            # afford.
            mkdir -p "$(progress_dir)" 2>/dev/null
            {
                printf '{"dataset":"%s"' "$(json_escape "$dataset")"
                printf ',"target":"%s"' "$(json_escape "$target")"
                printf ',"label":"%s"' "$(json_escape "${PAIR_LABEL:-}")"
                printf ',"mode":"%s","base":"%s"' "$(json_escape "$mode")" "$(json_escape "$base")"
                printf ',"job":"%s"' "$(job_state_key "$target" "$dataset")"
                printf ',"wire_bytes":%s' "$wire"
                printf ',"peer":"%s","direction":"%s"' "$(json_escape "$peer")" "$(json_escape "$direction")"
                printf ',"total_bytes":%s,"done_bytes":%s' "$total" "$done_b"
                printf ',"rate_bps":%s,"eta_seconds":%s' "$rate" "$eta"
                printf ',"started_epoch":%s,"updated_epoch":%s' "$started" "$now"
                printf ',"pid":%s,"state":"running"}\n' "$$"
            } > "${pfile}.tmp" 2>/dev/null && mv -f "${pfile}.tmp" "$pfile" 2>/dev/null
            sleep 2
        done
    ) >/dev/null 2>&1 &
    printf '%s' "$!"
}

# Stops the watcher and marks the record finished. The file is LEFT behind on
# purpose for a moment -- a reader that looked away must still be able to see
# how the transfer ended -- and removed on the next successful start for the
# same dataset.
progress_done() {   # <watcher pid> <dataset> <target> <status> [errfile]
    local pid="$1" dataset="$2" target="$3" status="$4" errfile="${5:-}"
    [ -n "$pid" ] && kill "$pid" 2>/dev/null
    # #4/#16: add this transfer's bytes to the run's total (emit_stats "bytes"). Read
    # from zfs send -v -P itself, not from the record: the watcher ticks every 2 s, so a
    # short transfer may never have been written there. The last progress line lags up
    # to a second; a finished stream is at least its announced size.
    if [ -n "$errfile" ] && [ -f "$errfile" ]; then
        local _pb
        _pb=$(awk -F'\t' -v ok="$status" '
            $1 == "size" { s = $2 }
            $1 ~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/ { d = $2 }
            END { b = d + 0; if (ok == "ok" && s + 0 > b) b = s + 0; printf "%.0f", b }' "$errfile" 2>/dev/null)
        case "$_pb" in ''|*[!0-9]*) ;; *) STATS_BYTES=$(( ${STATS_BYTES:-0} + _pb )) ;; esac
    fi
    local pfile; pfile=$(progress_path "$target")
    [ -f "$pfile" ] || return 0
    local body; body=$(cat "$pfile" 2>/dev/null) || return 0
    # Replace the running marker rather than appending beside it: two "state"
    # keys in one object is not a record, it is a coin toss for whichever
    # parser reads it. Caught by the first isolation run of this function.
    # The quotes must be ESCAPED, not quoted: inside ${var%pattern} bash applies
    # its own quote removal first, so ,"state":"running"} becomes the pattern
    # ,state:running} and never matches. The record then kept its running
    # marker forever and the guard below silently declined to write. Caught by
    # the end-of-stage battery, not by reading.
    #
    # And replace an end that is already FINISHED the same way (R5-8, owner
    # unfreeze 2026-10-06). A second transfer to the same target in one run --
    # a full seed followed by its catch-up, a resume after a failed attempt --
    # can finish before its watcher has written a fresh running record, so the
    # file still holds the previous transfer's finished one. The first version
    # only knew the running end, found none, and glued a second end on:
    #   {...,"state":"verified","finished_epoch":1790364665},"state":"verified",...}
    # Measured on pve10 2026-09-25: `progress --json` then broke on that file
    # and the GUI showed "bez odpowiedzi". Cut at the FIRST state key (%%), so a
    # record glued by an older build is healed by the next finish, not kept.
    case "$body" in
        *',"state":"running"}'|*',"finished_epoch":'*'}') body=${body%%,\"state\":*} ;;
        *) return 0 ;;
    esac
    case "$body" in *'"state":'*) return 0 ;; esac
    printf '%s' "$body" 2>/dev/null > "${pfile}.tmp" || return 0
    printf ',"state":"%s","finished_epoch":%s}\n' "$(json_escape "$status")" "$(date +%s)" 2>/dev/null >> "${pfile}.tmp"
    mv -f "${pfile}.tmp" "$pfile" 2>/dev/null
    return 0
}

# REV-20261111-B01 F1 (U182): a run killed as a whole (TERM to its process group) never
# returned to progress_done, so its records stayed "running", and 30 minutes later
# check-pool-capacity raised the orphan alarm that U182 was meant to remove. The engine's
# signal trap calls this. It closes ONLY the records this engine wrote: running AND
# "pid":<this engine's $$>. The watcher writes the pid as $$ of the engine shell, because
# $$ is not changed in a subshell. Another run's record and a finished record are left
# untouched.
progress_interrupt_own() {   # [watcher pid] -- stopped first, or it rewrites "running" 2 s later
    local dir f
    [ -n "${1:-}" ] && kill "$1" 2>/dev/null
    dir=$(progress_dir); [ -d "$dir" ] || return 0
    for f in "$dir"/*.json; do
        [ -e "$f" ] || continue
        grep -q '"state":"running"' "$f" 2>/dev/null || continue
        grep -q "\"pid\":$$," "$f" 2>/dev/null || continue
        sed -i "s/,\"state\":\"running\"}\$/,\"state\":\"interrupted\",\"finished_epoch\":$(date +%s)}/" "$f" 2>/dev/null || :
    done
    return 0
}


###############################################################################
# RESUMABLE TRANSFER SUPPORT
###############################################################################
# If a prior zfs recv into $tgt_dataset was interrupted mid-stream, ZFS leaves
# a resume token on the TARGET dataset (receive_resume_token property). These
# helpers detect that, resume via `zfs send -t <token>`, and give up (via
# `zfs receive -A`, which discards only the partial state, not the dataset's
# existing history) after MAX_RESUME_ATTEMPTS failed resume attempts.
#
# In snapget.sh the target is ALWAYS local (its remote_host refers to the
# SOURCE), so get_resume_token/abandon_resume are always called there with an
# empty remote_host/user -- the parameters are kept anyway for symmetry with
# snapsend.sh, where the target can be remote.
MAX_RESUME_ATTEMPTS=3

get_resume_token() {
    local tgt_dataset="$1"
    local remote_user="${2:-}"
    local remote_host="${3:-}"
    local token
    if [ -n "$remote_host" ]; then
        token=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" \
            "zfs get -H -o value receive_resume_token '$tgt_dataset' 2>/dev/null")
    else
        token=$(zfs get -H -o value receive_resume_token "$tgt_dataset" 2>/dev/null)
    fi
    if [ -n "$token" ] && [ "$token" != "-" ]; then
        echo "$token"
    fi
}

abandon_resume() {
    local tgt_dataset="$1"
    local remote_user="${2:-}"
    local remote_host="${3:-}"
    log 1 "Abandoning stuck resume state on $tgt_dataset (zfs receive -A)"
    if [ -n "$remote_host" ]; then
        ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" "zfs receive -A '$tgt_dataset'"
    else
        zfs receive -A "$tgt_dataset"
    fi
}

# Resume-attempt counter is kept under LOCKDIR (same override as the lock), so a
# non-root run (LOCKDIR=~/run) can actually write it -- on the old hardcoded
# /var/run the counter was unwritable for non-root, reads always saw 0, the
# MAX_RESUME_ATTEMPTS guard never tripped, and a stuck resume was retried every
# run forever. LOCKDIR is set before process_dataset runs.
# The identity of ONE per-dataset job's state.
#
# Both state files used to be named after the target dataset with '/' turned
# into '_', which is not injective: tank/a_b and tank/a/b both became tank_a_b,
# and underscores in dataset names are ordinary (hdd/backuptest_targets collides
# with hdd/backuptest/targets). The name also omitted IDENTIFIER, so two jobs
# that -j exists precisely to keep apart shared one file.
#
# Sharing the resume counter is untidy. Sharing the IN-FLIGHT file is not: that
# file records which snapshot currently holds `zfs hold`, and one job clearing
# another's record means that hold is never released. A hold that outlives its
# job blocks pruning, and on a pvesr-replicated dataset it wedges PVE
# replication permanently -- see the hold/pvesr note in snapsend.sh.
#
# Same shape as the invocation lock, which had been doing this correctly all
# along: NUL-delimited fields so no value can impersonate a boundary, through a
# stable hash. Reported as F3 in docs/internal/reviews/REV-20260729-001.md.
job_state_key() {
    local tgt="$1" src="${2:-}"
    printf '%s\0%s\0%s\0%s' "$(basename "$0")" "${IDENTIFIER:-}" "$src" "$tgt" \
        | md5sum | cut -d' ' -f1
}

# The pre-v3 name, kept only so the one-time handover below can find them.
legacy_state_file() {
    echo "${LOCKDIR:-/var/run}/$(basename "$0").$1.$(echo "$2" | tr '/' '_')"
}

# Resume-attempt counter is kept under LOCKDIR (same override as the lock), so a
# non-root run (LOCKDIR=~/run) can actually write it -- on the old hardcoded
# /var/run the counter was unwritable for non-root, reads always saw 0, the
# MAX_RESUME_ATTEMPTS guard never tripped, and a stuck resume was retried every
# run forever. LOCKDIR is set before process_dataset runs.
resume_state_file() {
    echo "${LOCKDIR:-/var/run}/$(basename "$0").resume-attempts.$(job_state_key "$1" "${2:-}")"
}

read_resume_attempts() {
    cat "$(resume_state_file "$1" "${2:-}")" 2>/dev/null || echo 0
}

increment_resume_attempts() {
    local f
    f=$(resume_state_file "$1" "${2:-}")
    echo "$(($(read_resume_attempts "$1" "${2:-}") + 1))" > "$f"
}

reset_resume_attempts() {
    rm -f "$(resume_state_file "$1" "${2:-}")"
}

###############################################################################
# HOLD-BASED PROTECTION FOR IN-FLIGHT SNAPSHOTS
###############################################################################
# A snapshot that is the source of a `zfs send` currently in flight -- or that
# a stuck receive_resume_token still depends on -- must not be pruned by a
# delsnaps.sh run that happens to land in the same window. `zfs hold` is the
# right primitive: it is enforced by ZFS itself (a plain `zfs destroy` on a
# held snapshot fails), and unlike anything tracked in this script's own
# state, it survives the process exiting, so it keeps protecting the
# snapshot across every subsequent cron invocation for as long as a resume
# stays stuck (see MAX_RESUME_ATTEMPTS above). Same HOLD_TAG is duplicated
# (not sourced) into delsnaps.sh so it can recognize a hold placed by this
# pair of scripts and report it as "in-flight, skipped" instead of the
# generic dependent-clone error -- keep the two in sync if this ever changes.
HOLD_TAG="zfssnapall_inflight"

# A dataset Proxmox VE replicates with `pvesr` must never be held, and this is
# the one exception to "a hold is free protection".
#
# pvesr moves data with `zfs send -Rpv | zfs recv -F` (PVE's ZFSPoolPlugin), and
# a forced receive of a REPLICATION stream is specified to destroy every
# destination snapshot the sending side no longer has. Since the source runs its
# own retention, that pruning happens on essentially every sync. A held snapshot
# cannot be destroyed, so the receive aborts -- and it does not merely skip one
# cycle, it stays broken until a human releases the hold.
#
# Seen in production 2026-07-25: leaked holds on pve2's replica of
# subvol-107-disk-0 stopped Nextcloud replication for 14h (FailCount 24), and on
# the way there ZFS had quietly renamed four snapshots it could not delete to
# `recv-<pid>-1`, which is what a forced receive does with a destination
# snapshot that refuses to go away.
#
# Skipping the hold here costs nothing real: the hold exists to stop
# delsnaps.sh pruning a snapshot mid-send, but on a pvesr-managed dataset the
# snapshot set is not ours to defend -- pvesr rewrites it to mirror the source
# on every sync, so a hold cannot win that race, only break the sync.
#
# The probe cannot tell a replication SOURCE from a TARGET (both carry
# `__replicate_` snapshots) and deliberately does not try: erring toward "skip
# the hold" trades a little pruning protection for never wedging replication,
# and on a source the hold was not buying much anyway -- pvesr there only
# destroys its OWN `__replicate_` bookkeeping snapshots, which this tool never
# holds.
declare -A PVESR_MANAGED_CACHE=()
is_pvesr_managed() {
    local ds="$1" remote_user="${2:-}" remote_host="${3:-}"
    local key="${remote_host}:${ds}" found out prc=0
    if [ -z "${PVESR_MANAGED_CACHE[$key]+x}" ]; then
        # A-M2 (audit 2026-12-04): a probe that FAILED (ssh, zfs list) read as "0 replicate
        # snapshots" = not pvesr, cached for the run -- and the hold this function exists to
        # prevent was then placed, wedging pvesr. A failed probe now answers "managed" (skip
        # the hold: the direction the comment above already chose for doubt) and is NOT
        # cached, so the next call asks again.
        if [ -n "$remote_host" ]; then
            out=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" \
                "zfs list -t snapshot -H -o name -d 1 '$ds' && echo __zsa_probe_ok__" 2>/dev/null) || prc=$?
            case "$out" in *__zsa_probe_ok__) ;; *) [ "$prc" -ne 0 ] || prc=1 ;; esac
        else
            out=$(zfs list -t snapshot -H -o name -d 1 "$ds" 2>/dev/null) || prc=$?
        fi
        if [ "$prc" -ne 0 ]; then
            log 1 "pvesr probe of ${remote_host:+$remote_host:}$ds failed (rc $prc) -- treated as Proxmox-replicated: no hold this time"
            return 0
        fi
        found=$(printf '%s\n' "$out" | grep -c '@__replicate_') || found=0
        [[ "$found" =~ ^[0-9]+$ ]] || found=0
        if [ "$found" -gt 0 ]; then PVESR_MANAGED_CACHE[$key]=1; else PVESR_MANAGED_CACHE[$key]=0; fi
    fi
    [ "${PVESR_MANAGED_CACHE[$key]}" -eq 1 ]
}

# A PVESR TARGET LOSES SNAPSHOTS UNDER A RUNNING COPY (pve1, 2026-11-14).
# pvesr receives with `zfs recv -F` from a `zfs send -R -I` stream, and that receive
# destroys every snapshot the source no longer has -- the source's own retention
# pruned it. This tool places no hold there (above: a hold wedges pvesr), so a
# snapshot this run listed can be gone when its step starts: the step fails and,
# without this, the whole dataset failed with it. Measured on the lab (pve9b,
# OpenZFS 2.1.11): a snapshot destroyed WHILE a send of it runs is harmless (the
# send keeps it, or -I holds the range); one destroyed between the plan and the
# step's start fails with "cannot open ...: dataset does not exist".
# The engine therefore plans such a dataset again ONCE after a failure, when pvesr's
# receive into it has ended. Nothing is forced and nothing is skipped: the second
# plan is an ordinary run over what is on the source now.
#
# pvesr_recv_running <dataset> [user host] -> 0 a `zfs recv` into <dataset> runs now,
# 1 none, 2 could not look (ps refused or ssh failed). pvesr's receive is
# `zfs recv -F -x encryption -- <dataset>` (pve-storage ZFSPoolPlugin), so the last
# argument is the dataset -- or one of its parents, for a -R stream into a parent.
pvesr_recv_running() {
    local ds="$1" remote_user="${2:-}" remote_host="${3:-}" out
    if [ -n "$remote_host" ]; then
        out=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" "ps -ww -eo args=" 2>/dev/null) || return 2
    else
        out=$(ps -ww -eo args= 2>/dev/null) || return 2
    fi
    printf '%s\n' "$out" | awk -v ds="$ds" '
        ($1 == "zfs" || $1 ~ /\/zfs$/) && ($2 == "recv" || $2 == "receive") {
            # -d/-e name only a parent of what they create; not a receive INTO ds
            for (i = 3; i < NF; i++) if ($i == "-d" || $i == "-e") next
            if ($NF == ds || index(ds, $NF "/") == 1) f = 1
        }
        END { exit !f }'
}

# pvesr_secs <value> <default> -- a count of seconds read as DECIMAL, 0..86400, else
# <default>. REV-20261115-198 F1: a digits-only check let "00" through as a step that
# never advanced the wait, and "08"/"09" reached $(( )) as invalid octal.
pvesr_secs() {
    local v="$1"
    case "$v" in ''|*[!0-9]*) printf '%s' "$2"; return ;; esac
    v="${v#"${v%%[!0]*}"}"
    [ -n "$v" ] || v=0
    if [ "${#v}" -gt 5 ] || [ "$v" -gt 86400 ]; then printf '%s' "$2"; return; fi
    printf '%s' "$v"
}

# pvesr_retry_wait <dataset> [user host] -- waits until no receive into <dataset> runs,
# at most $PVESR_WAIT_MAX s (default 900; 0 = do not wait), looking every
# $PVESR_WAIT_STEP s (10; 0 is 10); the last nap is cut so this wait never sleeps past
# the bound. When it cannot look, it waits $PVESR_RETRY_DELAY s (60) once instead --
# a separate, fixed wait, not counted against PVESR_WAIT_MAX.
pvesr_retry_wait() {
    local ds="$1" remote_user="${2:-}" remote_host="${3:-}" waited=0 r nap
    local max step delay
    max=$(pvesr_secs "${PVESR_WAIT_MAX:-}" 900)
    step=$(pvesr_secs "${PVESR_WAIT_STEP:-}" 10)
    [ "$step" -gt 0 ] || step=10
    delay=$(pvesr_secs "${PVESR_RETRY_DELAY:-}" 60)
    while :; do
        pvesr_recv_running "$ds" "$remote_user" "$remote_host"; r=$?
        [ "$r" -eq 0 ] || break
        if [ "$waited" -ge "$max" ]; then
            log 0 "a receive into '$ds' is still running after ${max} s -- planning it again anyway"
            return 0
        fi
        [ "$waited" -gt 0 ] || log 1 "a receive into '$ds' (pvesr) is running -- waiting for it to end"
        nap=$step; [ $((max - waited)) -ge "$nap" ] || nap=$((max - waited))
        sleep "$nap"; waited=$((waited + nap))
    done
    if [ "$r" -eq 2 ]; then
        log 1 "could not see whether pvesr is receiving into '$ds' -- waiting ${delay} s"
        sleep "$delay"
    fi
    return 0
}

# pvesr_planned_gone <send command> [user host] -- 0 when a snapshot the failed step
# named (`ds@snap` words of its `zfs send`) is gone from the source: the case pvesr's
# forced receive produces. 1 when every one is still there -- the failure was something
# else (ENOSPC, the network, a resume) and planning again would only repeat it, or when
# it cannot be told (dataset_presence logs that). Code review 2026-11-15: the retry used
# to follow ANY failed step on a pvesr dataset.
pvesr_planned_gone() {
    local w
    for w in $1; do
        case "$w" in *@*) ;; *) continue ;; esac
        dataset_presence "$w" "${2:-}" "${3:-}"
        [ $? -eq 1 ] && return 0
    done
    return 1
}

# The hold itself is placed by acquire_inflight (below): best-effort as before -- a hold
# that fails to apply (a non-root user missing the delegated 'hold' permission) does not
# abort a backup -- but only after its record is durable, and its outcome is read by GUID.

# Best-effort in the other direction too: releasing a hold that is already
# gone (already released, or never got placed) is not an error worth failing
# a run over.
# Give up on a dataset that is already holding its in-flight snapshot: release
# the hold and forget the in-flight record, so a failure BEFORE the transfer
# starts does not strand an un-prunable snapshot forever.
#
# The transfer-failure path is different and deliberately keeps the hold when a
# resume token exists -- a later run needs that exact snapshot. Everything that
# fails earlier (target creation, ancestor creation, a refused force-full-send)
# has nothing to come back for. Found live: a delegated non-root run failing to
# create the target left a held snapshot behind on every attempt, and `zfs
# destroy` then reported the misleading "dataset is busy".
# The held snapshot lives on the SOURCE, which is local for snapsend but may be
# remote for snapget -- hence the optional remote args.
# REV-20261128-B01 F2: one cleanup for every path (abort, transfer failure, success,
# stuck/resumed resume, "already on the target"). It reads the record -- the ONLY reference
# to the hold -- and drops it only when the hold is proved gone (release_inflight).
# rc 1 = not proved; the record stays for a later run (release_stale_inflight retries it).
abort_held_snapshot() {
    local snap="$1" tgt_dataset="$2" remote_user="${3:-}" remote_host="${4:-}"
    # The record is keyed by (target, source); the source is the held snapshot's dataset.
    # Until 2026-11-28 this cleared the key without the source -- another file -- so the
    # record was never dropped here.
    release_inflight "$tgt_dataset" "${snap%@*}" "$remote_user" "$remote_host"
}

# snap_name_by_guid <dataset> <guid> [remote_user] [remote_host]  (REV-20261128-B01 F1)
#   0  exactly one snapshot of <dataset> (depth 1) carries <guid>; its short name is printed
#   1  the list was read and no snapshot carries it
#   2  not known: empty guid, the list could not be read, or more than one carries it
# GUIDs are compared as TEXT: they are 64-bit, and awk compares numeric-looking fields
# as doubles, so two GUIDs above 2^53 that differ in the last digits compare equal.
snap_name_by_guid() {
    local ds="$1" g="$2" ru="${3:-}" rh="${4:-}" gl out rc
    [ -n "$g" ] || return 2
    gl=$(RECURSIVE=0 get_snapshot_guids "$ds" "$ru" "$rh") || return 2
    out=$(printf '%s\n' "$gl" | awk -F'\t' -v g="$g" '
        ($2 "") == (g "") { n++; s = $1 }
        END { if (n == 1) print s; exit (n == 1 ? 0 : (n > 1 ? 2 : 1)) }')
    rc=$?
    [ $rc -eq 0 ] && [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
    [ $rc -eq 1 ] && return 1
    return 2
}

# release_held <snapshot> <guid> [remote_user] [remote_host]
#   0  the HOLD_TAG hold is gone: released, verified absent, or no snapshot carries <guid>
#   1  not known (lookup failed, more than one match, release refused and not verified)
# With a GUID the snapshot is found by its GUID only -- never by the old name, which a
# rename may have given to ANOTHER snapshot (REV-20261128-B01 F1: releasing that one's hold
# and reporting success). Without a GUID (a record written before 2026-11-28) the name is
# all there is: it is released by name, and a name that no longer exists is "gone" only
# when no snapshot of the dataset carries the tag at all -- a renamed, still-held snapshot
# keeps the record, with the command to finish it by hand.
release_held() {
    local snap="$1" guid="$2" ru="${3:-}" rh="${4:-}" ds="${1%@*}" name rc i
    if [ -n "$guid" ]; then
        # REV-20261128-B01 round 3 (W6 design 4): the outcome is read by the GUID, never by
        # the name a lookup gave -- a rename between the lookup and the release would make
        # "that name is gone" look like "released" while the renamed snapshot keeps the hold.
        for i in 1 2 3; do
            name=$(guid_hold_state "$ds" "$guid" "$ru" "$rh"); rc=$?
            case $rc in
                0) return 0 ;;
                1) [ "$name" != "${snap#*@}" ] && log 1 "Hold: ${snap} is now ${ds}@${name} on the source (same GUID $guid) -- releasing it there"
                   zfs_at "$ru" "$rh" release "$HOLD_TAG" "${ds}@${name}" >/dev/null 2>&1 ;;
                *) log 0 "Hold: could not read which snapshot of $ds carries GUID $guid, or its holds (unreadable, ambiguous, or renamed while read) -- the hold '$HOLD_TAG' on it is not proved gone"
                   return 1 ;;
            esac
        done
        name=$(guid_hold_state "$ds" "$guid" "$ru" "$rh") && return 0
        log 0 "Hold: '$HOLD_TAG' is still on the snapshot of $ds carrying GUID $guid${name:+ (now @$name)} after 3 releases"
        return 1
    fi
    release_hold_verified "$snap" "$ru" "$rh"; rc=$?
    [ $rc -eq 0 ] && return 0
    [ $rc -eq 3 ] || return 1
    # The name is gone. A legacy record cannot tell a rename from a destroy.
    local held
    held=$(snaps_held_by_tag "$ds" "$ru" "$rh") || { log 0 "Hold: $snap is gone and the holds on $ds could not be read -- a renamed snapshot may still carry '$HOLD_TAG'"; return 1; }
    if [ -n "$held" ]; then
        log 0 "Hold: $snap is gone, but '$HOLD_TAG' is still on: $(printf '%s ' $held)-- the record of this run names the old name only (written before 2026-11-28) and cannot tell which. Check it and release by hand: zfs release $HOLD_TAG <snapshot>"
        return 1
    fi
    return 0
}

# snaps_held_by_tag <dataset> [remote_user] [remote_host]: the snapshots of <dataset>
# (depth 1) that carry HOLD_TAG, one per line. rc 1 = could not read.
snaps_held_by_tag() {
    local ds="$1" ru="${2:-}" rh="${3:-}" refs names out
    # Two checked calls, no remote pipe: the remote login shell is not ours to set pipefail in.
    if [ -n "$rh" ]; then
        refs=$(ssh -n "${SSH_OPTS[@]}" "$ru@$rh" "zfs list -H -o name,userrefs -t snapshot -d 1 '$ds'") || return 1
    else
        refs=$(zfs list -H -o name,userrefs -t snapshot -d 1 "$ds") || return 1
    fi
    # M5 (owner 2026-12-05 "A"): a name with a space is never one of ours (the package holds
    # only what it made), so it is skipped -- and the remote call below cannot split it.
    names=$(printf '%s\n' "$refs" | awk -F'\t' '$2 ~ /^[0-9]+$/ && $2 > 0 && $1 !~ /[ \t]/ { print $1 }')
    [ -n "$names" ] || return 0
    if [ -n "$rh" ]; then
        out=$(ssh -n "${SSH_OPTS[@]}" "$ru@$rh" "zfs holds -H $(printf "'%s' " $names)") || return 1
    else
        # M5 (audit): ZFS accepts a space in a dataset or snapshot name (measured, 2.2.10),
        # so the list goes in as an array, one name per element, never word-split.
        local -a _hn
        mapfile -t _hn <<<"$names"
        out=$(zfs holds -H "${_hn[@]}") || return 1
    fi
    printf '%s\n' "$out" | awk -F'\t' -v t="$HOLD_TAG" '$2 == t { print $1 }'
}

# zfs_at <user> <host> <zfs args...>: one zfs call, local when <host> is empty. Its status
# is the call's (ssh's 255 included); output and stderr are the caller's.
zfs_at() {
    local ru="$1" rh="$2"; shift 2
    if [ -n "$rh" ]; then ssh -n "${SSH_OPTS[@]}" "$ru@$rh" "zfs $(printf "'%s' " "$@")"
    else zfs "$@"; fi
}

# guid_hold_state <dataset> <guid> [user] [host]  (REV-20261128-B01 round 3)
#   0  no snapshot carries <guid>, or the one that does is read without HOLD_TAG
#   1  the snapshot carrying <guid> holds HOLD_TAG; its current short name is printed
#   2  not known: lookup unreadable or ambiguous, holds unreadable, or renamed on every read
# The name is looked up again after `zfs holds`: an answer read under a name that moved
# meanwhile belongs to whatever carries that name now, so it is read again (3 times).
guid_hold_state() {
    local ds="$1" g="$2" ru="${3:-}" rh="${4:-}" n n2 out hrc rc i
    for i in 1 2 3; do
        n=$(snap_name_by_guid "$ds" "$g" "$ru" "$rh"); rc=$?
        [ $rc -eq 1 ] && return 0
        [ $rc -eq 0 ] || return 2
        out=$(zfs_at "$ru" "$rh" holds -H "${ds}@${n}" 2>/dev/null); hrc=$?
        n2=$(snap_name_by_guid "$ds" "$g" "$ru" "$rh"); rc=$?
        [ $rc -eq 1 ] && return 0
        [ $rc -eq 0 ] || return 2
        [ "$n2" = "$n" ] || continue
        [ $hrc -eq 0 ] || return 2
        if printf '%s\n' "$out" | awk -F'\t' -v t="$HOLD_TAG" '$2 == t { f = 1 } END { exit !f }'; then
            printf '%s\n' "$n"; return 1
        fi
        return 0
    done
    return 2
}

# acquire_inflight <tgt> <src> <snapshot> <guid> [user] [host]  (REV-20261128-B01 round 3,
# W6 design 2 and ruling 1). The record is written and read back BEFORE the hold, so a hold
# never exists without the reference that releases it.
#   0  held with its record (or already held by this job's record of the same GUID); or not
#      held -- by policy (pvesr, GUID unknown), because the name already carries the shared
#      tag (another job's), or best-effort (zfs refused, or the hold proved absent on the
#      name still carrying <guid>) -- then no record is left
#   1  the member fails: the name could not be read or no longer carries <guid> before the
#      hold (nothing placed); the record could not be written; or the outcome could not be
#      tied to <guid> -- the record is KEPT as pending and nothing is released
#
# Round 4 (REV-20261128-B01, Reviewer 2026-11-28): `zfs hold` addresses a NAME, and the name
# can stop being G between the lookup and the hold (G renamed away, another snapshot H given
# the name). So the record says "pending" while the hold is attempted, the name's identity is
# read immediately before and after, and an outcome that cannot be tied to G stays pending:
# the member fails and nothing is released -- the hold may be another job's snapshot's.
# Never resolved by the absence of a hold on G alone.
#   name_hold_state <snapshot> [user] [host]: "<guid> TAB <0|1 held>", rc 0; rc 2 unreadable
name_hold_state() {
    local snap="$1" ru="${2:-}" rh="${3:-}" gg out
    gg=$(zfs_at "$ru" "$rh" get -H -o value guid "$snap" 2>/dev/null) || return 2
    case "$gg" in ""|*[!0-9]*) return 2 ;; esac
    out=$(zfs_at "$ru" "$rh" holds -H "$snap" 2>/dev/null) || return 2
    if printf '%s\n' "$out" | awk -F'\t' -v t="$HOLD_TAG" '$2 == t { f = 1 } END { exit !f }'; then
        printf '%s\t1\n' "$gg"
    else
        printf '%s\t0\n' "$gg"
    fi
}
acquire_inflight() {
    local tgt="$1" src="$2" snap="$3" g="$4" ru="${5:-}" rh="${6:-}" st before after hrc rf
    if is_pvesr_managed "${snap%@*}" "$ru" "$rh"; then
        log 2 "Not holding $snap -- ${snap%@*} is replicated by Proxmox VE (pvesr); a hold there blocks its forced receive and wedges replication"
        return 0
    fi
    if [ -z "$g" ]; then
        log 2 "Not holding $snap -- its GUID is not known, and a hold without the GUID in its record could not be released safely; continuing without in-flight protection"
        return 0
    fi
    rf=$(inflight_snap_file "$tgt" "$src")
    # The same snapshot already held by this job (release_stale_inflight kept it: same GUID).
    st=$(read_inflight_state "$tgt" "$src")
    case "$st" in ok*) [ "$(printf '%s\n' "$st" | cut -f3)" = "$g" ] && return 0 ;; esac
    # Identity immediately before: the name must be G, and not already held under the tag
    # (shared by every job -- a hold that is there is someone else's, not ours to record).
    before=$(name_hold_state "$snap" "$ru" "$rh") || {
        log 0 "Could not read the GUID and holds of $snap before holding it -- no hold placed, failing this member"
        return 1; }
    if [ "${before%	*}" != "$g" ]; then
        log 0 "$snap no longer carries GUID $g (now ${before%	*}) -- renamed since it was chosen; no hold placed, failing this member"
        return 1
    fi
    if [ "${before#*	}" = 1 ]; then
        log 1 "$snap already carries '$HOLD_TAG' from another job -- not recording it as this run's; continuing without in-flight protection of our own"
        return 0
    fi
    if ! write_inflight_record "$tgt" "$src" "$snap" "$g" pending; then
        log 0 "Could not write and read back the in-flight record of $snap ($rf) -- no hold placed, failing this member"
        return 1
    fi
    zfs_at "$ru" "$rh" hold "$HOLD_TAG" "$snap" >/dev/null 2>&1; hrc=$?
    # A definite refusal is zfs's own answer (rc 1 or 2; zfs itself never exits 255); zfs
    # places nothing on a refused single-snapshot hold. ssh 255 says nothing either way.
    if [ $hrc -ne 0 ] && [ $hrc -ne 255 ]; then
        if clear_inflight_snap "$tgt" "$src"; then
            log 2 "Could not place hold on $snap (zfs refused it, rc $hrc -- missing delegated 'hold'?) -- continuing without in-flight protection"
            return 0
        fi
        log 0 "zfs refused the hold on $snap, and the pending record $rf could not be removed -- failing this member"
        return 1
    fi
    # Identity immediately after: the name is still G -> the outcome belongs to G.
    after=$(name_hold_state "$snap" "$ru" "$rh"); st=$?
    if [ $st -eq 0 ] && [ "${after%	*}" = "$g" ]; then
        if [ "${after#*	}" = 1 ]; then
            write_inflight_record "$tgt" "$src" "$snap" "$g" && return 0
            log 0 "Held $snap, but its record $rf could not be finalised -- left pending, failing this member"
            return 1
        fi
        if [ $hrc -ne 0 ] && clear_inflight_snap "$tgt" "$src"; then
            log 2 "The hold on $snap did not land (ssh $hrc) -- continuing without in-flight protection"
            return 0
        fi
    fi
    log 0 "Hold on $snap: the outcome cannot be tied to GUID $g (hold rc $hrc; the name now reads '${after:-unreadable}') -- the name may have been given to another snapshot, whose hold is not ours to release. Record $rf KEPT as pending, failing this member. Reconcile by hand: zfs holds on ${snap%@*}'s snapshots, release only this job's hold, then remove the record"
    return 1
}

# bookmark_resumed <src> <tgt> <src_user> <src_host> <tgt_user> <tgt_host>
# After a RESUMED transfer, before its hold is released (REV-20261128-B01 round 2): the
# resume branch returns without the normal path's bookmark, so a pvesr target could destroy
# the resumed snapshot as soon as the hold went, and the old bookmark does not match the
# target's new head -- the next run would need a full resend. The record's GUID is
# bookmarked, but only when exactly one target snapshot carries it (the stream landed).
bookmark_resumed() {
    local src="$1" tgt="$2" su="$3" sh="$4" tu="$5" th="$6" st g n
    [ "${RECURSIVE:-0}" -ne 1 ] || return 0
    st=$(read_inflight_state "$tgt" "$src")
    case "$st" in
        none) log 1 "Bookmark after the resume: no in-flight record (no hold was placed) -- not refreshed"; return 1 ;;
        ok*) ;;
        pending*) log 1 "Bookmark after the resume: the in-flight record is pending (hold outcome never proved) -- not refreshed"; return 1 ;;
        *) log 1 "Bookmark after the resume: the in-flight record has no usable GUID (older or malformed) -- not refreshed"; return 1 ;;
    esac
    g=$(printf '%s\n' "$st" | cut -f3)
    # Ruling 2: anchor only after the target is proved to carry the GUID (the stream landed).
    if ! snap_name_by_guid "$tgt" "$g" "$tu" "$th" >/dev/null; then
        log 1 "Bookmark after the resume: no single snapshot of $tgt carries GUID $g -- not refreshed"
        return 1
    fi
    n=$(printf '%s\n' "$st" | cut -f2); n="${n#*@}"
    record_send_bookmark "$src" "$n" "$tgt" "$su" "$sh" "${IDENTIFIER:-}" "$g"
}

# unanchored <tgt> <src> [src_user] [src_host]: called when the bookmark of the sent point
# was not made (round 3, W6 design 9). rc 1 = the member fails: a hold stands, and it is KEPT
# with its record until a run anchors that point; or the source is pvesr's, which holds
# nothing, so nothing protects the sent point any more. rc 0 = neither (no hold was placed
# on a source that is not pvesr's): a warning, as before.
unanchored() {
    local tgt="$1" src="$2" su="${3:-}" sh="${4:-}"
    if [ "$(read_inflight_state "$tgt" "$src")" != none ]; then
        log 0 "Unanchored: no verified bookmark carries the point just sent from $src -- its hold '$HOLD_TAG' and record are KEPT, reported as FAILED; the next run makes the bookmark, then releases"
        return 1
    fi
    if is_pvesr_managed "$src" "$su" "$sh"; then
        log 0 "Unanchored: no verified bookmark carries the point just sent from $src, which Proxmox VE replicates and which is never held -- pvesr may destroy that snapshot, and the next run may need a full resend. Reported as FAILED"
        return 1
    fi
    log 1 "Warning: no verified bookmark carries the point just sent from $src (no hold was placed) -- the common snapshot alone anchors the next increment"
    return 0
}

# anchor_stale_inflight <src> <tgt> <su> <sh> <tu> <th>: before a NEW hold replaces the
# record of an earlier run (round 3, W6 design 9): that run's point is bookmarked first when
# the target still carries its GUID. rc 0 = anchored, or nothing to anchor (no record with a
# GUID, -R, the target no longer carries it); rc 1 = the target carries it and no bookmark
# could be made, or the target could not be read -- the hold stays, the member fails.
anchor_stale_inflight() {
    local src="$1" tgt="$2" su="$3" sh="$4" tu="$5" th="$6" st g n rc
    [ "${RECURSIVE:-0}" -ne 1 ] || return 0
    st=$(read_inflight_state "$tgt" "$src")
    case "$st" in ok*) ;; *) return 0 ;; esac
    g=$(printf '%s\n' "$st" | cut -f3)
    snap_name_by_guid "$tgt" "$g" "$tu" "$th" >/dev/null; rc=$?
    [ $rc -eq 1 ] && return 0
    if [ $rc -ne 0 ]; then
        log 0 "Could not read whether $tgt still carries GUID $g (the earlier run's point) -- keeping its hold and failing this member"
        return 1
    fi
    n=$(printf '%s\n' "$st" | cut -f2); n="${n#*@}"
    record_send_bookmark "$src" "$n" "$tgt" "$su" "$sh" "${IDENTIFIER:-}" "$g" && return 0
    log 0 "The earlier run's point (GUID $g) is still not anchored by a bookmark -- keeping its hold and failing this member"
    return 1
}

# release_inflight <tgt> <src> [remote_user] [remote_host]: release the hold the record
# names and drop the record only when the hold is proved gone. rc 1 = the record stays.
release_inflight() {
    local tgt="$1" src="$2" ru="${3:-}" rh="${4:-}" st snap guid
    st=$(read_inflight_state "$tgt" "$src")
    case "$st" in
        none) return 0 ;;
        bad) log 0 "The in-flight record $(inflight_snap_file "$tgt" "$src") is unreadable or malformed -- kept; the hold it stands for is not known to be gone. Check it and 'zfs holds' on $src's snapshots by hand"
             return 1 ;;
        pending*)
             # Round 4: an acquisition whose outcome was never tied to its GUID. Releasing
             # by GUID could leave a hold on whatever snapshot took the name; releasing by
             # name could free another job's. Neither is automatic.
             log 0 "The in-flight record $(inflight_snap_file "$tgt" "$src") is PENDING: the hold on $(printf '%s\n' "$st" | cut -f2) (GUID $(printf '%s\n' "$st" | cut -f3)) was attempted and its outcome never proved. Kept, failing this member. Reconcile by hand: zfs holds on $src's snapshots, release only this job's hold, then remove the record"
             return 1 ;;
    esac
    snap=$(printf '%s\n' "$st" | cut -f2)
    guid=$(printf '%s\n' "$st" | cut -f3)
    if release_held "$snap" "$guid" "$ru" "$rh"; then
        clear_inflight_snap "$tgt" "$src" && return 0
        log 0 "The hold of $snap is gone, but its record $(inflight_snap_file "$tgt" "$src") could not be removed"
        return 1
    fi
    log 0 "Keeping the in-flight record of $snap${guid:+ (GUID $guid)} -> $tgt: its hold '$HOLD_TAG' is not proved gone. The next run retries the release before it places a new hold; by hand: zfs release $HOLD_TAG <the snapshot carrying that GUID>"
    return 1
}

# Which exact snapshot is currently held for a given target -- tracked
# separately from the resume-attempt counter (same LOCKDIR, same per-target
# naming) because a stuck resume can span many cron invocations, and by the
# time it is abandoned or succeeds, process_dataset's local $snapshot variable
# from the ORIGINAL attempt is long gone. Reading `zfs holds` back and
# matching on tag would work too, but requires re-deriving the exact
# snapshot name from a possibly-remote host; recording it once, right where
# it is created, is simpler and avoids an extra round trip.
inflight_snap_file() {
    echo "${LOCKDIR:-/var/run}/$(basename "$0").inflight-snap.$(job_state_key "$1" "${2:-}")"
}

# The record: line 1 the snapshot name, line 2 "guid <n>" (REV-20261128-B01 F2, from
# 2026-11-28; a record without line 2 is an older one and is read by name only). Line 1
# stays alone on its line: clean-relationships.sh matches the record's lines exactly and
# adopt_legacy_state reads the name's dataset.
# write_inflight_record <tgt> <src> <snapshot> <guid>: temp file, mv, read back (round 3,
# W6 design 2). rc 1 = not durable; no record of this run is left half-written. The temp
# name starts with a dot so clean-relationships.sh's `*.inflight-snap.*` never reads it.
#   write_inflight_record <tgt> <src> <snapshot> <guid> pending  -- line 3 "pending" (round 4):
#   the hold on <snapshot> is being attempted and its outcome is not proved yet.
write_inflight_record() {
    local f t want="ok"
    f=$(inflight_snap_file "$1" "${2:-}")
    t="$(dirname "$f")/.$(basename "$f").tmp.$$"
    if [ "${5:-}" = pending ]; then
        { printf '%s\nguid %s\npending\n' "$3" "$4" > "$t"; } 2>/dev/null || { rm -f "$t"; return 1; }
        want=pending
    else
        { printf '%s\nguid %s\n' "$3" "$4" > "$t"; } 2>/dev/null || { rm -f "$t"; return 1; }
    fi
    mv -f "$t" "$f" 2>/dev/null || { rm -f "$t"; return 1; }
    [ "$(read_inflight_state "$1" "${2:-}")" = "$(printf '%s\t%s\t%s' "$want" "$3" "$4")" ]
}

# read_inflight_state <tgt> <src> (round 3, W6 design 3) prints one line:
#   none                 no record
#   ok<TAB>N<TAB>G       snapshot N, GUID G, held
#   pending<TAB>N<TAB>G  a hold on name N (GUID G when attempted) whose outcome is not proved
#                        (round 4): kept for manual reconciliation, never resolved by GUID alone
#   legacy<TAB>N         written before 2026-11-28: line 2 absent or empty
#   bad                  unreadable, line 1 without '@', line 2 not "guid <digits>", or a
#                        line 3 other than "pending" (or anything after it)
read_inflight_state() {
    local f l1 l2 l3 g
    f=$(inflight_snap_file "$1" "${2:-}")
    [ -e "$f" ] || { echo none; return 0; }
    { l1=$(sed -n 1p "$f") && l2=$(sed -n 2p "$f") && l3=$(sed -n '3,$p' "$f"); } 2>/dev/null \
        || { echo bad; return 0; }
    case "$l1" in *@*) ;; *) echo bad; return 0 ;; esac
    case "$l3" in ""|pending) ;; *) echo bad; return 0 ;; esac
    if [ -z "$l2" ]; then
        [ -z "$l3" ] || { echo bad; return 0; }
        printf 'legacy\t%s\n' "$l1"; return 0
    fi
    g="${l2#guid }"
    case "$l2:$g" in
        "guid "*:[0-9]*) case "$g" in
                             *[!0-9]*) echo bad ;;
                             *) printf '%s\t%s\t%s\n' "${l3:-ok}" "$l1" "$g" ;;
                         esac ;;
        *) echo bad ;;
    esac
}

clear_inflight_snap() {
    rm -f "$(inflight_snap_file "$1" "${2:-}")"
}

# Lab L9 (pve10, 2026-11-25): the failure path keeps the hold while a resume token
# exists. When the token then disappears without a resume -- the target was destroyed
# or `zfs receive -A` was run by hand -- the resume branch never runs, and the next run
# used to record its own snapshot over the old one, leaving the old hold with nothing
# that would ever release it. Called right before a NEW hold is placed: by then the
# resume branch has either resumed or abandoned (both clear the record), so a record
# still naming another snapshot is stale.
#
# REV-20261125-B01 F1: the record is the ONLY reference to that hold, so it is dropped only
# when the hold is known to be gone; release_snapshot's blanket `|| true` is not that.
# rc 1 = not known (ssh failed, release refused, holds unreadable): the record stays for a
# later run and the caller must not place a new hold over it (acquire_inflight would
# overwrite the reference) -- it fails this member before anything is touched.
release_stale_inflight() {
    local tgt="$1" src="$2" snap="$3" remote_user="${4:-}" remote_host="${5:-}" guid="${6:-}" st old oldg
    st=$(read_inflight_state "$tgt" "$src")
    case "$st" in
        none) return 0 ;;
        bad|pending*) release_inflight "$tgt" "$src" "$remote_user" "$remote_host"; return 1 ;;
    esac
    old=$(printf '%s\n' "$st" | cut -f2)
    oldg=$(printf '%s\n' "$st" | cut -f3)
    # Round 3 (W6 design 6, ruling 3): the same snapshot is the same GUID. A record GUID
    # with no new GUID to compare is not known to be the same: fail before anything is
    # written. A legacy record (no GUID) is never "the same" by its name alone -- it is
    # released by the legacy rule first, and a new hold follows only when that is proved.
    if [ -n "$oldg" ]; then
        if [ -z "$guid" ]; then
            log 0 "The in-flight record names $old (GUID $oldg), and the GUID of $snap is not known -- not known to be the same snapshot; keeping the record and failing this member"
            return 1
        fi
        [ "$oldg" = "$guid" ] && return 0
    fi
    log 1 "Releasing the hold on $old${oldg:+ (GUID $oldg)} -- left by an earlier transfer whose resume state or cleanup is gone"
    if ! release_inflight "$tgt" "$src" "$remote_user" "$remote_host"; then
        log 0 "Could not release the hold '$HOLD_TAG' on $old${remote_host:+ on $remote_user@$remote_host}, nor confirm it is gone -- keeping its record and failing this member, so the hold is not lost. Release it by hand (zfs release $HOLD_TAG <the snapshot${oldg:+ with GUID $oldg}>) or let a later run retry."
        return 1
    fi
}

# release_hold_verified <snapshot> [remote_user] [remote_host]
#   0  the HOLD_TAG hold is gone: released now, or `zfs holds` read the snapshot and the tag
#      is not there
#   3  zfs said the snapshot does not exist (the hold went with it -- or, after a rename,
#      it is on the same snapshot under another name; release_held tells them apart)
#   1  not known: release failed and the check proved nothing (ssh 255, permission, pool)
release_hold_verified() {
    local snap="$1" ru="${2:-}" rh="${3:-}" out rc
    if [ -n "$rh" ]; then
        ssh -n "${SSH_OPTS[@]}" "$ru@$rh" "zfs release '$HOLD_TAG' '$snap'" >/dev/null 2>&1 && return 0
        out=$(ssh -n "${SSH_OPTS[@]}" "$ru@$rh" "zfs holds -H '$snap'" 2>/dev/null); rc=$?
    else
        zfs release "$HOLD_TAG" "$snap" >/dev/null 2>&1 && return 0
        out=$(zfs holds -H "$snap" 2>/dev/null); rc=$?
    fi
    if [ $rc -eq 0 ]; then
        # `zfs holds -H`: "<snapshot> TAB <tag> TAB <time>" per hold.
        printf '%s\n' "$out" | awk -F'\t' -v t="$HOLD_TAG" '$2 == t { f = 1 } END { exit f }' && return 0
        log 0 "The hold '$HOLD_TAG' is still on $snap after zfs release failed"
        return 1
    fi
    dataset_presence "$snap" "$ru" "$rh"
    [ $? -eq 1 ] && return 3
    return 1
}

# One-time handover from the pre-v3 file names, run once per dataset before any
# state is read. Called for its effect; safe to run when there is nothing to do.
#
# The in-flight file is ADOPTED rather than deleted, and only when its CONTENT
# proves it belongs to this job: the recorded value is "<source-dataset>@<snap>",
# so the source it names either matches ours or it does not. That is what makes
# this safe where a rename could not be -- the old NAME is ambiguous by
# construction (that is the bug), but the old CONTENT is not. A file that is not
# ours is left where it is; the job it does belong to will claim it on its own
# next run.
#
# Deleting them instead would have been the obvious move and the wrong one: the
# recorded snapshot is what a later run releases the hold on, so dropping the
# record leaks exactly the hold this whole fix is about.
#
# The resume COUNTER is not adopted. Its content is a bare number, so nothing in
# it can say whose it is, and guessing is worse than starting over: the counter
# only guards against retrying a stuck resume forever, so a one-time reset costs
# at most one extra attempt cycle. The stale file is removed so it cannot
# accumulate.
adopt_legacy_state() {
    local tgt="$1" src="${2:-}" legacy new recorded
    legacy="$(legacy_state_file inflight-snap "$tgt")"
    new="$(inflight_snap_file "$tgt" "$src")"
    if [ -f "$legacy" ] && [ ! -f "$new" ]; then
        recorded="$(cat "$legacy" 2>/dev/null)"
        if [ -n "$recorded" ] && [ "${recorded%%@*}" = "$src" ]; then
            mv "$legacy" "$new" 2>/dev/null \
                && log 2 "adopted pre-v3 in-flight record for $src -> $tgt"
        fi
    fi
    legacy="$(legacy_state_file resume-attempts "$tgt")"
    [ -f "$legacy" ] && rm -f "$legacy"
    return 0
}

###############################################################################
# BOOKMARK-BACKED INCREMENTAL FALLBACK
###############################################################################
# A ZFS bookmark (dataset#mark) records only a snapshot's txg+GUID -- zero
# data blocks -- yet `zfs send -i` only needs that txg to compute a diff
# against a newer snapshot. So a bookmark survives deleting the snapshot it
# was made from and still anchors one more incremental. This is what saves a
# run from falling back to a FULL send when the common-base snapshot has
# already been pruned off the source (e.g. pvesr's ~12h retention on pve0)
# before this tool got around to shipping it onward.
#
# Scope for v1: single dataset only, no recursion. A recursive stream would
# need a bookmark (and a GUID match) on every child dataset, which none of
# this bookkeeping does yet -- callers gate these functions on
# `[ $RECURSIVE -ne 1 ]` and fall straight through to FULL otherwise.
#
# How syncoid avoids this problem: it doesn't send a single `-R` stream at
# all. `getchilddatasets()` enumerates the tree and `syncdataset()` -- the
# same single-dataset sync/bookmark logic used without -r -- runs once per
# child, in dependency order. So bookmarking "just works" per child with zero
# extra machinery, because recursion there is a loop over the single-dataset
# path, not a distinct code path. If -R here is ever replaced by an
# equivalent per-child loop calling process_dataset(), these functions need
# no changes to cover it -- confirmed by reading syncoid's source, 2026-07-22.
#
# Orphaned bookmarks (audit M4, 2026-12-05): each successful transfer replaces
# the one bookmark it keeps per target, so they do not grow per run. A target
# that stops being used leaves its `#tgt-<tag>` bookmark on the source. Pruning
# exists -- `delsnaps.sh -B`, emitted for a `[prune-bookmarks:]` section -- but
# no verb writes such a section by itself, and removing a relation does not
# touch the source's bookmarks. Automatic removal is the owner's decision.

# Emit the GUID of one dataset@snapshot. Mirrors get_timestamp's remote-vs-
# local branching but reads the `guid` property instead of `creation`.
# divergence_summary <recv_base> <written bytes> <target snapshots, oldest first...>
#
# P-0 (owner, 2026-10-08, "odmrazam", variant D3): what `zfs recv -F` is about
# to discard on a BACKUP copy, as one sentence for the log. Snapshots after the
# common base are named (they are destroyed); otherwise the bytes written after
# it (they are rolled back). Pure: both engines call it with what they already
# hold, so the sentence is the same whichever side runs the receive.
divergence_summary() {
    local base="$1" written="$2"; shift 2
    local s n=0 names=""
    while IFS= read -r s; do
        [ -n "$s" ] && { names="$names $s"; n=$((n + 1)); }
    done < <(snaps_after "$base" "$@")
    if [ "$n" -gt 0 ]; then
        printf '%d snapshot(s) after @%s that the source no longer has:%s' "$n" "$base" "$names"
    else
        printf '%s byte(s) written after @%s' "$written" "$base"
    fi
}

# W14 (owner 2026-10-11, measured on pve9b): a replica that takes its OWN snapshots
# off a relationship's copy leaves one replica_ snapshot there after every run, and
# the next pull of the relationship discards it -- correctly, the copy follows its
# source, and the replica carries on from its bookmark. Logged at level 0 that was
# "the copy diverged" every hour for nothing. When EVERY snapshot being discarded
# is a replica's (prefix replica_, the one the GUI's replica uses) and nothing was
# written on the copy, it is the normal work of a replica: said at level 2. Any
# other divergence is still said at level 0.
only_replica_snaps() {   # <written after base> <snapshot names...> -> 0 = only replica_, nothing written
    local written="$1" s n=0; shift
    case "$written" in ''|0) ;; *) return 1 ;; esac
    for s in "$@"; do
        [ -n "$s" ] || continue
        case "$s" in replica_*) n=$((n + 1)) ;; *) return 1 ;; esac
    done
    [ "$n" -gt 0 ]
}

# snaps_after <base> <snapshots, oldest first...> -- the names after <base>,
# one per line. A snapshot taken on the copy with nothing written before it
# adds no bytes, so `written@<base>` stays 0 and only this list shows that the
# copy moved (measured on pve9, 2026-10-08: pull then kept it, push's -F
# destroyed it in silence).
snaps_after() {
    local base="$1" s seen=0; shift
    for s in "$@"; do
        [ "$seen" -eq 1 ] && printf '%s\n' "$s"
        [ "$s" = "$base" ] && seen=1
    done
}

get_snapshot_guid() {
    local dataset="$1"
    local snap="$2"
    local remote_user="${3:-}"
    local remote_host="${4:-}"
    local guid
    if [ -n "$remote_host" ]; then
        guid=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" \
            "zfs get -H -o value guid '${dataset}@${snap}' 2>/dev/null") || return 1
    else
        guid=$(zfs get -H -o value guid "${dataset}@${snap}" 2>/dev/null) || return 1
    fi
    [ -n "$guid" ] && echo "$guid"
}

# Batch form of get_snapshot_guid: one "name<TAB>guid" line per snapshot,
# oldest first. Used by find_common_snapshot's GUID-fallback scan so a
# dataset with N snapshots costs one `zfs list` call instead of N `zfs get`
# calls. Mirrors get_sorted_snapshots' depth/RECURSIVE handling exactly --
# the two must walk the same set of snapshots or the fallback would compare
# a name-based list against a differently-scoped GUID list.
get_snapshot_guids() {
    local dataset="$1"
    local remote_user="${2:-}"
    local remote_host="${3:-}"
    local depth_option="-d 1"
    [ "${RECURSIVE:-0}" -eq 1 ] && depth_option=""

    # REV-20261104-186 round 4: the list and the filter each have their status checked, as in
    # get_sorted_snapshots. A pipe into awk used to return awk's 0 with no rows when `zfs
    # list` or ssh failed, and find_common_snapshot read that as "no shared GUID" -> null.
    # rc 1 = could not list (logged here); an empty list with rc 0 still means no snapshots.
    local _out _rc
    if [ -n "$remote_host" ]; then
        _out=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" \
            "zfs list -H -o name,guid -t snapshot -s creation $depth_option '$dataset' 2>/dev/null")
        _rc=$?
        if [ $_rc -eq 255 ]; then
            log 0 "Cannot reach $remote_user@$remote_host over ssh (exit 255) while listing the snapshot GUIDs of '$dataset' -- a CONNECTION-level failure (authentication, host key, network or DNS), NOT an empty dataset."
            return 1
        elif [ $_rc -ne 0 ]; then
            log 0 "Could not list the snapshot GUIDs of '$dataset' on $remote_user@$remote_host (exit $_rc) -- treating this as a failure, not as an empty dataset."
            return 1
        fi
    else
        _out=$(zfs list -H -o name,guid -t snapshot -s creation $depth_option "$dataset" 2>/dev/null) || {
            log 0 "Could not list the snapshot GUIDs of '$dataset' (exit $?) -- treating this as a failure, not as an empty dataset."
            return 1
        }
    fi
    [ -n "$_out" ] || return 0
    local _l
    while IFS= read -r _l; do
        [ -z "$_l" ] && continue
        case "$_l" in
            *@*$'\t'?*) ;;
            *) log 0 "The snapshot GUID list of '$dataset' contains a line that is not 'snapshot<TAB>guid' ('$_l') -- treating this as a failure, not as a list."; return 1 ;;
        esac
    done <<< "$_out"
    awk -F'\t' '{split($1,a,"@"); print a[2]"\t"$2}' <<< "$_out" || {
        log 0 "Could not filter the snapshot GUID list of '$dataset' (exit $?) -- treating this as a failure, not as a list."
        return 1
    }
}

###############################################################################
# SSH FAILURE DISCRIMINATION -- "could not ask" vs "asked, and the answer is no"
###############################################################################
# A remote probe is one ssh call whose exit status carries two completely
# different events, and every call site here used to collapse both into a single
# "not found":
#
#   0      ssh connected, the check ran, the dataset IS there
#   1      ssh connected, the check ran, the dataset is NOT there
#   255    ssh never ran anything -- authentication failure, host key
#          verification failure, host unreachable/refused, DNS failure
#   other  ssh connected but the check itself could not run
#          (127 = no `zfs` in this account's PATH, 126 = not executable)
#
# 255 is ssh's own reserved status and `zfs list` never returns it, so for a
# probe whose remote command is a single `zfs list` it is an unambiguous
# discriminator. That is the whole trick; the rest is phrasing.
#
# Why this is worth a shared helper instead of an inline `-eq 255`: the wrong
# message has now cost real debugging time twice on the same day (2026-07-29).
# First when -K was being dropped by snapget's -R expansion (17e6ce1) -- ssh
# printed "Permission denied (publickey)" and snapget printed "Source dataset
# not found on remote host" for a dataset that existed and a key that worked.
# Then again, reproduced deliberately by pointing -k at a known_hosts file
# holding a wrong host key: ssh printed "Host key verification failed" and
# snapget still blamed the dataset. It is the same class as the delsnaps.sh bug
# where an ssh failure read as "nothing to prune" -- that one was silent, this
# one at least exited 1.
#
# An unreachable peer and a missing dataset call for opposite repairs (fix the
# link vs. fix the config), so one message covering both is worse than none: it
# sends the reader to the wrong half of the system.
REMOTE_PROBE_RC=0     # raw exit status of the last probe_dataset/remote_list
REMOTE_PROBE_ERR=""   # ssh's own local stderr from the last probe_dataset

# A peer whose gate has been disabled (zfs-backup.sh disable-client) refuses
# every data-plane command with RC_DISABLED and a line that names itself:
#
#     PAIR_DISABLED: relationship pve1 is disabled by administrator
#
# Measured on site-a 2026-08-20: that sentence arrived, and this library
# reported "e.g. no 'zfs' in this account's PATH" -- it had the answer in hand
# and guessed a different one. Same family as the exit-255 confusion the block
# above exists to end: an administrative block and a broken deployment call for
# opposite repairs, so one message covering both sends the reader to the wrong
# half of the system.
#
# The exit code is the contract (zfs-pair-gate.sh RC_DISABLED); the text is
# corroboration and is not always captured -- remote_list deliberately lets the
# peer's stderr flow straight through, so there the code is all we have. Either
# is sufficient, because a false positive here costs a more specific message
# and nothing else.
PAIR_GATE_RC_DISABLED=93
remote_refused_by_gate() {   # <rc> [captured output] -> 0 when the gate refused
    [ "${1:-}" = "$PAIR_GATE_RC_DISABLED" ] && return 0
    case "${2-}" in *"PAIR_DISABLED:"*) return 0 ;; esac
    return 1
}

# probe_dataset DATASET [REMOTE_USER] [REMOTE_HOST] [ROLE]
#   0  the dataset exists
#   1  ssh worked (or the check was local) and the dataset genuinely is not there
#   2  the question could not be answered -- the reason is already logged at
#      level 0. A caller must NEVER treat this as 1.
# REV-20261104-186 (F1/F4/F5): does a dataset exist -- three answers, never two.
# probe_dataset's LOCAL branch reads every failure of `zfs list` as "absent" (1), and over
# ssh a remote `zfs list` rc 1 is also "absent"; a permission or pool error then looks
# like a missing dataset. The decisions REV-186 names (destroy, upgrade to full, an empty
# list) need the difference, so "absent" here requires zfs's own words.
#   dataset_presence <dataset> [remote_user] [remote_host]
#   0 exists   1 does not exist (zfs said so)   2 unknown -- logged at level 0
dataset_presence() {
    local ds="$1" ru="${2:-}" rh="${3:-}" errf rc why
    errf=$(mktemp) || { log 0 "mktemp failed while checking whether '$ds' exists"; return 2; }
    if [ -n "$rh" ]; then
        ssh -n "${SSH_OPTS[@]}" "$ru@$rh" "zfs list -H -o name -- '$ds'" >/dev/null 2>"$errf"
    else
        zfs list -H -o name -- "$ds" >/dev/null 2>"$errf"
    fi
    rc=$?
    why=$(head -c 400 "$errf" | tr '\n' ' '); rm -f "$errf"
    [ $rc -eq 0 ] && return 0
    if [ $rc -ne 255 ] && printf '%s' "$why" | grep -q 'dataset does not exist'; then
        return 1
    fi
    log 0 "Could not establish whether '$ds'${rh:+ on $ru@$rh} exists (exit $rc) -- treating this as UNKNOWN, not as a missing dataset.${why:+ Said: $why}"
    return 2
}

# REV-20261104-186 F1: the protected-snapshot check before a force-full destroy is a
# FAIL-CLOSED precondition. It used to be `zfs list ... 2>/dev/null | grep ... || true`,
# so a listing that failed (ssh 255, a pool error, no zfs in PATH) produced the same
# empty answer as "nothing reserved by Proxmox VE here", and `zfs destroy -R` followed.
#   list_protected_snaps <dataset> [remote_user] [remote_host]
#   0  the answer is known: PROTECTED_SNAPS holds the reserved snapshots (may be empty;
#      a target that genuinely does not exist has none)
#   1  the answer is NOT known -- already logged at level 0; the caller must not destroy
list_protected_snaps() {
    local ds="$1" ru="${2:-}" rh="${3:-}" out rc errf line
    PROTECTED_SNAPS=""
    dataset_presence "$ds" "$ru" "$rh"
    case $? in
        0) ;;
        1) return 0 ;;
        *) log 0 "Refusing the destructive full transfer: it could not be established whether '$ds' exists, so it cannot be proven that nothing reserved by Proxmox VE would be destroyed."
           return 1 ;;
    esac
    errf=$(mktemp) || { log 0 "Refusing the destructive full transfer: mktemp failed before the protected-snapshot check of '$ds'."; return 1; }
    if [ -n "$rh" ]; then
        out=$(ssh -n "${SSH_OPTS[@]}" "$ru@$rh" "zfs list -t snapshot -H -o name -r '$ds'" 2>"$errf")
        rc=$?
    else
        out=$(zfs list -t snapshot -H -o name -r -- "$ds" 2>"$errf")
        rc=$?
    fi
    if [ $rc -ne 0 ]; then
        local why; why=$(head -c 400 "$errf" | tr '\n' ' ')
        rm -f "$errf"
        log 0 "Refusing the destructive full transfer: listing the snapshots under '$ds'${rh:+ on $ru@$rh} failed (exit $rc) -- without that list it cannot be proven that nothing reserved by Proxmox VE (replication/migration/vzdump) would be destroyed.${why:+ zfs/ssh said: $why}"
        return 1
    fi
    rm -f "$errf"
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        case "$line" in
            "$ds"@*|"$ds"/*@*) ;;
            *) log 0 "Refusing the destructive full transfer: the snapshot list of '$ds' contains a line that is not a snapshot under it ('$line') -- the answer cannot be trusted."
               return 1 ;;
        esac
    done <<< "$out"
    PROTECTED_SNAPS=$(printf '%s\n' "$out" | grep -E '@(__replicate_|__migration__|vzdump)') || PROTECTED_SNAPS=""
    return 0
}

# REV-20261104-186 F4: the -F collision scan's target -> source mapping. The scan used
# to take the BASENAME of every line of `zfs list -r` and hang it under the source root,
# so tgt/a/b was compared with src/b -- on a nested tree a false "collision", and -F
# upgraded to a destroying full transfer. Every descendant now maps by its COMPLETE
# path relative to the target root; a line that is not the root or under it is refused.
#   collision_scan_pairs <src_root> <tgt_root> <listing of zfs list -r tgt_root>
#   0  COLLISION_PAIRS = "tgt_child<TAB>src_child" lines (root excluded)
#   1  the listing cannot be trusted (no root, or a line outside it) -- logged
collision_scan_pairs() {
    local src="$1" tgt="$2" listing="$3" line rel seen_root=0
    COLLISION_PAIRS=""
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        if [ "$line" = "$tgt" ]; then seen_root=1; continue; fi
        case "$line" in
            "$tgt"/*) rel="${line#"$tgt"/}" ;;
            *) log 0 "-F collision scan: '$line' is not under the target root '$tgt' -- the listing cannot be trusted"; return 1 ;;
        esac
        case "$rel" in
            ''|/*|*/|*//*) log 0 "-F collision scan: malformed child path '$line' under '$tgt'"; return 1 ;;
        esac
        COLLISION_PAIRS+="${line}"$'\t'"${src}/${rel}"$'\n'
    done <<< "$listing"
    if [ "$seen_root" -ne 1 ]; then
        log 0 "-F collision scan: the listing of '$tgt' does not contain the root itself -- not a complete walk"
        return 1
    fi
    return 0
}

probe_dataset() {
    local dataset="$1" remote_user="${2:-}" remote_host="${3:-}" role="${4:-dataset}"
    REMOTE_PROBE_ERR=""
    if [ -z "$remote_host" ]; then
        zfs list -H "$dataset" >/dev/null 2>&1
        REMOTE_PROBE_RC=$?
        [ $REMOTE_PROBE_RC -eq 0 ] && return 0
        return 1
    fi
    # The remote command discards its own output ON THE REMOTE SIDE, so the
    # `2>&1` out here captures nothing but ssh's local diagnostics -- the one
    # line that says why. Worth capturing rather than letting it drift to stderr
    # unattached: in cron mail it would sit apart from the log line that draws a
    # conclusion from it, which is exactly how this survived twice.
    REMOTE_PROBE_ERR=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" \
        "zfs list -H '$dataset' >/dev/null 2>&1" 2>&1)
    REMOTE_PROBE_RC=$?
    case $REMOTE_PROBE_RC in
        0) return 0 ;;
        1) return 1 ;;
    esac
    local why="${REMOTE_PROBE_ERR//$'\n'/ | }"
    [ -n "$why" ] || why="(ssh printed nothing)"
    if [ $REMOTE_PROBE_RC -eq 255 ]; then
        log 0 "Cannot reach $remote_user@$remote_host over ssh (exit 255) while checking whether the $role '$dataset' exists -- a CONNECTION-level failure (authentication, host key, network or DNS), NOT a missing dataset. ssh said: $why"
    elif remote_refused_by_gate "$REMOTE_PROBE_RC" "$REMOTE_PROBE_ERR"; then
        log 0 "$remote_host REFUSES this relationship: its pair gate is DISABLED, so the check on the $role '$dataset' was never allowed to run. Nothing is wrong with the dataset, the account or the link. Lift it from the collector with 'zfs-backup.sh enable-client <name>', or on $remote_host as root. Gate said: $why"
    else
        log 0 "Reached $remote_user@$remote_host over ssh, but the existence check for the $role '$dataset' could not run (exit $REMOTE_PROBE_RC -- e.g. no 'zfs' in this account's PATH). Treating this as UNKNOWN, not as a missing dataset. Output: $why"
    fi
    return 2
}

# remote_list REMOTE_USER REMOTE_HOST WHAT CMD -- the listing counterpart.
# Echoes the remote command's stdout unchanged.
#   0  the listing is COMPLETE and can be trusted, including when it is empty
#      (that then genuinely means "nothing there")
#   2  ssh could not deliver a listing -- reason logged at level 0, and the
#      empty output must not be read as an answer
#
# rc 1 counts as a real (empty) answer, not as case 2: `zfs list` exits 1 for
# "no such dataset", which for a listing IS the empty result, and every caller
# below already passes `2>/dev/null` for exactly that case. 126/127/255 are
# different -- there the command never produced a listing at all.
#
# Unlike probe_dataset this does not capture ssh's stderr: here stdout is the
# payload, so ssh's own message is left to flow to this script's stderr as
# before, and the log line points at it.
remote_list() {
    local remote_user="$1" remote_host="$2" what="$3" cmd="$4"
    local out
    out=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" "$cmd")
    REMOTE_PROBE_RC=$?
    if [ $REMOTE_PROBE_RC -eq 0 ] || [ $REMOTE_PROBE_RC -eq 1 ]; then
        [ -n "$out" ] && printf '%s\n' "$out"
        return 0
    fi
    if [ $REMOTE_PROBE_RC -eq 255 ]; then
        log 0 "Cannot reach $remote_user@$remote_host over ssh (exit 255) while $what -- a CONNECTION-level failure (authentication, host key, network or DNS); ssh's own reason is on stderr above. Treating the result as UNKNOWN, not as an empty list."
    elif remote_refused_by_gate "$REMOTE_PROBE_RC" "$out"; then
        log 0 "$remote_host REFUSES this relationship: its pair gate is DISABLED, so $what was never allowed to run. Nothing is wrong with the data or the link. Lift it with 'zfs-backup.sh enable-client <name>' from the collector, or on $remote_host as root. Treating the result as UNKNOWN, not as an empty list."
    else
        log 0 "Reached $remote_user@$remote_host over ssh, but $what failed on the remote side (exit $REMOTE_PROBE_RC). Treating the result as UNKNOWN, not as an empty list."
    fi
    return 2
}

# True when the dataset exists. Needed by the -w (raw send) path: raw streams
# carry their own dataset properties, so the leaf target must be created by
# `zfs recv` rather than pre-created by us -- which means "target missing" is a
# normal first-send state there, not a failure, and has to be told apart from
# a genuine lookup error.
#
# Three-valued since the ssh-discrimination fix, because "the target is not
# there" and "I could not reach the host to look" lead to opposite actions and
# this function's answer feeds a first-send-vs-incremental decision:
#   0 exists, 1 genuinely absent, 2 could not determine (already logged).
# Remote callers MUST handle 2 separately -- `if ! target_exists ...` alone
# would read an unreachable host as a brand-new target and start a full send.
# snapget.sh's own calls pass no remote args (its target is always local), so
# they can never see 2.
target_exists() {
    local dataset="$1"
    local remote_user="${2:-}"
    local remote_host="${3:-}"
    probe_dataset "$dataset" "$remote_user" "$remote_host" "target dataset"
}

# W19 (owner 2026-10-11, measured on pve9b with file-backed pools): a target that
# sits under an ENCRYPTED dataset -- a replica medium formatted with encryption, a
# relationship landing in an encrypted pool -- cannot be pre-created. The leaf
# would inherit the parent's encryption, and the first FULL receive refuses to
# replace it: "zfs receive -F cannot be used to destroy an encrypted filesystem".
# Exactly the -w case, for the same reason, so it gets the -w treatment: the leaf
# is left for recv, which creates it under the parent and it inherits the key.
# Answers for the NEAREST EXISTING ancestor of <target>, because on a first send
# the parent may not exist yet and is about to be created under it. Fail-open:
# anything it cannot read (a pair gate that does not allow `zfs get`, an old ZFS
# without the property) answers "not encrypted" -- the old behaviour.
target_parent_encrypted() {   # <target> [remote_user] [remote_host] -> 0 = encrypted
    local target="$1" remote_user="${2:-}" remote_host="${3:-}" d enc
    d="${target%/*}"
    [ "$d" = "$target" ] && return 1
    local cmd="d='$d'; while :; do e=\$(zfs get -H -o value encryption \"\$d\" 2>/dev/null) && { echo \"\$e\"; exit 0; }; case \"\$d\" in */*) d=\"\${d%/*}\" ;; *) exit 1 ;; esac; done"
    if [ -n "$remote_host" ]; then
        enc=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" "$cmd" 2>/dev/null) || return 1
    else
        enc=$(sh -c "$cmd" 2>/dev/null) || return 1
    fi
    case "$enc" in ''|off|-) return 1 ;; esac
    return 0
}

# Warn when a dataset is only a container for its children and neither -r nor
# -R was given. This is the quietest way to end up with a useless backup: the
# send SUCCEEDS -- the parent is a real dataset and its (empty) contents ship
# fine -- so the run reports success, the stats log records success, and the
# staleness monitor is happy, while the data nobody explicitly named is simply
# absent from the target. Nothing anywhere else in the pipeline notices.
#
# `-d 1` on purpose: one level is enough to prove the dataset is a container,
# and it costs one cheap `zfs list` instead of walking the whole tree. The
# parent itself comes back in that listing too, so it is filtered out by exact
# name (grep -vxF, not an order assumption).
#
# WARNING, never fatal -- sending a parent alone is legitimate (its own
# properties and data still replicate, and a job may deliberately split parent
# and children across schedules). Logged at level 0 because a default-verbosity
# cron run is the one place this mistake survives unnoticed, and every
# production job today names a leaf, so this stays silent unless something is
# actually off. (2026-12-01: not a WARNING under zfs-job.sh, see below.)
warn_if_unrecursed_children() {
    local dataset="$1"
    local remote_user="${2:-}"
    local remote_host="${3:-}"

    local children
    if [ -n "$remote_host" ]; then
        # An unreachable host used to land here as an empty listing, i.e. as
        # "this dataset has no children" -- the silent half of the ssh-status
        # class described above. remote_list says so instead; a warning we could
        # not compute is simply not issued.
        children=$(remote_list "$remote_user" "$remote_host" \
            "listing the children of '$dataset'" \
            "zfs list -H -o name -t filesystem,volume -r -d 1 '$dataset' 2>/dev/null") \
            || return 0
        children=$(printf '%s' "$children" | grep -vxF "$dataset")
    else
        children=$(zfs list -H -o name -t filesystem,volume -r -d 1 "$dataset" 2>/dev/null \
            | grep -vxF "$dataset")
    fi
    [ -z "$children" ] && return 0

    local count
    count=$(printf '%s\n' "$children" | wc -l)
    # Under zfs-job.sh the scope is a stored decision ("[-]" in the GUI's tree: this dataset
    # without its children), repeated every run. Still said, still at level 0, not as a WARNING.
    if [ -n "${ZFS_JOB_LABEL:-}" ]; then
        log 0 "Note: $dataset has $count child dataset(s) but neither -r nor -R was given -- this job covers $dataset itself only."
    else
    log 0 "WARNING: $dataset has $count child dataset(s) but neither -r nor -R was given -- only $dataset itself is being sent, its children are NOT. Add -R (independent per-dataset jobs) or -r (one atomic recursive stream) if you meant to include them."
    fi
    log 2 "Children not included: $(printf '%s' "$children" | tr '\n' ' ')"
    return 0
}

# Create every MISSING ancestor of TARGET, one level at a time, each with
# canmount=noauto. Existing levels are left exactly as they are.
#
# This exists because `zfs create -p` applies its -o properties to the FINAL
# dataset only: every level it invents along the way gets canmount=on, and ZFS
# then tries to mount it. On Linux an unprivileged user cannot mount at all --
# no amount of `zfs allow` grants CAP_SYS_ADMIN -- so a delegated account
# bootstrapping a multi-level target path failed with
#   cannot mount '<intermediate>': Insufficient privileges
# even though it was allowed to create the dataset. Found live on site-a
# pve1 via `-X` on a middle dataset, which is precisely the case that asks for
# an intermediate to be created and left empty.
#
# Ancestors are pure structure -- they never receive a stream -- so noauto is
# right for them regardless of -U, which stays a property of the leaf.
ensure_target_ancestors() {
    local target="$1" remote_user="${2:-}" remote_host="${3:-}"
    local parent="${target%/*}"
    [ "$parent" = "$target" ] && return 0    # a bare pool name: nothing above it

    local -a parts=()
    local oldifs="$IFS"
    IFS='/' read -ra parts <<< "$parent"
    IFS="$oldifs"
    [ ${#parts[@]} -le 1 ] && return 0       # parent IS the pool

    local acc="${parts[0]}" i cmd=""
    for ((i = 1; i < ${#parts[@]}; i++)); do
        acc="$acc/${parts[$i]}"
        cmd+="zfs list -H '$acc' >/dev/null 2>&1 || zfs create -o canmount=noauto '$acc' || exit 1; "
    done
    [ -z "$cmd" ] && return 0

    if [ -n "$remote_host" ]; then
        ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" "$cmd exit 0"
        local rc=$?
        # A write, not a probe -- but on a push this is the FIRST remote call
        # that can fail, so it is where the operator meets an unreachable peer.
        # The caller reports "Failed to create the ancestor path", which is true
        # and says nothing about why; 255 means we never got there at all, and
        # no amount of fixing permissions or names on the peer will help.
        [ $rc -eq 255 ] && log 0 "Cannot reach $remote_user@$remote_host over ssh (exit 255) while creating the ancestor path of '$target' -- a CONNECTION-level failure (authentication, host key, network or DNS), NOT a rejected create."
        return $rc
    fi
    sh -c "$cmd exit 0"
}

###############################################################################
# HOST VALIDATION -- refuse a loopback transfer (remote host is actually this
# same machine), and cache the answer per remote for the whole run
###############################################################################
# Byte-identical between snapsend.sh and snapget.sh before this moved here --
# the remote side of a run is the SAME host for every dataset in DATASETS, so
# calling this once per dataset (as both scripts did, from inside
# process_dataset) paid a full `ssh ... cat /etc/machine-id` round trip per
# dataset for an answer that cannot change mid-run. Cached here the same way
# pool_health/csend_pool_has already are: one entry per remote_user@remote_host,
# a real question asked at most once, everything after that a lookup.
declare -A VALIDATED_REMOTE_CACHE=()

validate_remote_host() {
    local remote_user="$1"
    local remote_host="$2"

    [ -z "$remote_host" ] && return 0  # Skip check for local transfers

    local key="$remote_user@$remote_host"
    [ -n "${VALIDATED_REMOTE_CACHE[$key]+x}" ] && return 0

    # Get local machine ID (works on systemd-based distros)
    local local_machine_id
    local_machine_id=$(cat /etc/machine-id 2>/dev/null || echo "UNKNOWN")

    # Get remote machine ID through SSH
    local remote_machine_id _vrc=0 _verrf _verr="" _vtry=1 _vwait
    _verrf=$(mktemp 2>/dev/null) || _verrf=/dev/null
    # #M1 (collector 2026-12-20): several jobs of one relationship start in the same minute;
    # past sshd's MaxStartups (default 10:30:100) the source drops new connections BEFORE
    # authentication ("kex_exchange_identification: ... Connection reset by peer"), and one
    # hourly run ended rc 1. Only that pre-authentication drop is retried, at most twice, after
    # a short, spread wait; a refusal, a timeout or an authentication failure is not.
    while :; do
        _vrc=0
        remote_machine_id=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" \
            "cat /etc/machine-id 2>/dev/null || echo 'UNKNOWN'" 2>"$_verrf") || _vrc=$?
        [ "$_vrc" -eq 255 ] && [ "$_vtry" -lt 3 ] && [ "$_verrf" != /dev/null ] \
            && grep -Eq 'kex_exchange_identification|ssh_exchange_identification|Connection reset by peer|Connection closed by remote host' "$_verrf" 2>/dev/null \
            || break
        _vwait=$(( _vtry * 3 + RANDOM % 4 ))
        log 1 "ssh to $remote_user@$remote_host was dropped before authentication (sshd busy: MaxStartups?) -- attempt $((_vtry + 1)) of 3 in ${_vwait}s"
        sleep "$_vwait"
        _vtry=$((_vtry + 1))
    done
    # M3 (audit 2026-12-04): a failed ssh gave an empty id, which differs from the local
    # one, so the check "passed" and was cached for the whole run. Unread is not proven:
    # nothing is cached, and the caller does not transfer this dataset. What ssh said goes
    # into the message: a peer whose gate refuses (PAIR_DISABLED) must read as that refusal,
    # not as a bare rc (test/snaponly, "peer gate disabled").
    if [ "$_vrc" -ne 0 ] || [ -z "$remote_machine_id" ]; then
        [ "$_verrf" != /dev/null ] && _verr=$(head -c 400 "$_verrf" 2>/dev/null | tr '\n' ' ')
        [ "$_verrf" != /dev/null ] && rm -f "$_verrf"
        # #220 (lab 2026-12-09): ssh's own exit 255 is the connection, not the loopback check --
        # it is named as the CONNECTION-level failure in the words probe_dataset uses, with ssh's
        # reason, since this check now runs before (and instead of) that probe.
        if [ "$_vrc" -eq 255 ]; then
            log 0 "Cannot reach $remote_user@$remote_host over ssh (exit 255) while reading its machine-id (the loopback check) -- a CONNECTION-level failure (authentication, host key, network or DNS), not transferring. ssh said: ${_verr:-(ssh printed nothing)}"
            return 1
        fi
        log 0 "ERROR: could not read the machine-id of $remote_host over ssh (rc=$_vrc)${_verr:+: ${_verr% }} -- the loopback check is not proven, not transferring"
        return 1
    fi
    [ "$_verrf" != /dev/null ] && rm -f "$_verrf"

    # Core safety check
    if [[ "$local_machine_id" != "UNKNOWN" && "$local_machine_id" == "$remote_machine_id" ]]; then
        log 0 "CRITICAL: Remote host $remote_host has identical machine-id to local system"
        log 0 "This indicates loopback transfer attempt. Aborting."
        exit 1
    fi

    # Fallback check for non-systemd systems
    if [[ "$local_machine_id" == "UNKNOWN" ]]; then
        local local_hostname
        local_hostname=$(hostname -f)
        local remote_hostname
        remote_hostname=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" "hostname -f") || remote_hostname=""
        if [ -z "$remote_hostname" ]; then
            log 0 "ERROR: could not read the hostname of $remote_host over ssh -- the loopback check is not proven, not transferring"
            return 1
        fi

        if [[ "$local_hostname" == "$remote_hostname" ]]; then
            log 0 "CRITICAL: Remote hostname matches local ($local_hostname)"
            log 0 "Possible loopback transfer. Use local mode instead."
            exit 1
        fi
    fi

    VALIDATED_REMOTE_CACHE["$key"]=1
}

# Echoes "yes" when COMPRESSOR is confirmed present on the remote host, "no"
# otherwise -- cached per (remote, compressor) for the whole run, same idiom as
# above: the remote does not gain or lose a binary mid-run, so this is a real
# `command -v` over ssh at most once per compressor per run, a lookup after
# that.
declare -A REMOTE_COMPRESSOR_CACHE=()

remote_has_compressor() {
    local remote_user="$1" remote_host="$2" compressor="$3" key val
    key="$remote_user@$remote_host/$compressor"
    if [ -n "${REMOTE_COMPRESSOR_CACHE[$key]+x}" ]; then
        printf '%s' "${REMOTE_COMPRESSOR_CACHE[$key]}"
        return 0
    fi
    if ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" "command -v $compressor >/dev/null 2>&1"; then
        val=yes
    else
        val=no
    fi
    REMOTE_COMPRESSOR_CACHE["$key"]="$val"
    printf '%s' "$val"
}

# True when NAME matches any of the caller's EXCLUDE_PATTERNS (-X). The patterns
# are extended regexes matched unanchored against the full dataset name, which is
# syncoid's --exclude behaviour -- so `data/vm-1` catches `vm-10` too unless the
# caller anchors it. Reads the array from the caller's scope rather than taking
# it as arguments: both callers already keep it global, and passing an array
# through bash costs more clarity than it buys.
dataset_excluded() {
    local name="$1" pat
    [ ${#EXCLUDE_PATTERNS[@]} -eq 0 ] && return 1
    for pat in "${EXCLUDE_PATTERNS[@]}"; do
        printf '%s\n' "$name" | grep -Eq -- "$pat" && return 0
    done
    return 1
}

# Emit a dataset's `encryption` property ("off" for unencrypted). Empty when the
# dataset does not exist.
dataset_encryption() {
    local dataset="$1"
    local remote_user="${2:-}"
    local remote_host="${3:-}"
    if [ -n "$remote_host" ]; then
        ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" \
            "zfs get -H -o value encryption '$dataset' 2>/dev/null"
    else
        zfs get -H -o value encryption "$dataset" 2>/dev/null
    fi
}

# Refuse a run whose rawness does not match what the existing target was seeded
# with. ZFS rejects these itself, but with messages that do not say what to do
# ("cannot perform raw receive on top of existing unencrypted dataset",
# "inherited key must be loaded"), and the refusal happens deep inside the pipe
# where it reads as a generic transfer failure.
#
# Verified on zfs-2.1.9: this only matters when the SOURCE is encrypted. For an
# unencrypted source, raw and non-raw streams interoperate freely in both
# directions and the two seedings are indistinguishable by property -- so the
# check deliberately does nothing there rather than guessing.
#
# Returns 0 to proceed, 1 to refuse. Skip it under -f, which destroys the target
# and therefore has no seeding left to conflict with.
check_raw_compatibility() {
    local src_dataset="$1" src_user="$2" src_host="$3"
    local tgt_dataset="$4" tgt_user="$5" tgt_host="$6"
    local raw="$7"

    local src_enc
    src_enc=$(dataset_encryption "$src_dataset" "$src_user" "$src_host")
    [ -z "$src_enc" ] && return 0
    [ "$src_enc" = "off" ] && return 0

    # Target absent = nothing seeded yet, any rawness is fine.
    local tgt_enc
    tgt_enc=$(dataset_encryption "$tgt_dataset" "$tgt_user" "$tgt_host")
    [ -z "$tgt_enc" ] && return 0

    if [ "$raw" -eq 1 ] && [ "$tgt_enc" = "off" ]; then
        log 0 "Refusing raw send: $src_dataset is encrypted ($src_enc) but the existing target $tgt_dataset is NOT ($tgt_enc)."
        log 0 "A raw stream cannot be received on top of an unencrypted dataset -- ZFS would reject it as \"cannot perform raw receive on top of existing unencrypted dataset\"."
        log 0 "The target was seeded by a non-raw run (note: a FAILED non-raw run also leaves an empty target behind). Either drop -w to keep sending decrypted, or destroy $tgt_dataset and let -w re-seed it from scratch."
        return 1
    fi

    if [ "$raw" -ne 1 ] && [ "$tgt_enc" != "off" ]; then
        log 0 "Refusing non-raw send: the existing target $tgt_dataset is encrypted ($tgt_enc), so it was seeded by a raw (-w) run."
        log 0 "A decrypted stream cannot be received into it -- ZFS would reject it as \"inherited key must be loaded\"."
        log 0 "Either add -w to keep this target raw, or destroy $tgt_dataset and let a non-raw run re-seed it."
        return 1
    fi

    return 0
}

###############################################################################
# SSH CONNECTION REUSE (ControlMaster)
###############################################################################
# One run makes many small ssh calls (timestamps, snapshot lists, property
# reads, target creation) plus the big transfer. Without multiplexing each of
# them pays a full handshake.
#
# Measured 2026-07-22, pve0 -> pve1 on a gigabit LAN: a bare `ssh host true`
# takes 150-230 ms, of which essentially all is handshake. With ControlMaster
# the same call costs ~8 ms, and the measured transfer throughput rose from
# 83.6 to 104.0 MB/s once the handshake stopped being counted inside it.
#
# Failure is non-fatal by construction: ControlMaster=auto falls back to an
# ordinary connection if the master cannot be created, so a bad socket path
# degrades to today's behaviour instead of breaking the run.

# Socket for the multiplexer. Lives in the tuning cache dir, NEVER in /var/run:
# that is tmpfs and, more importantly, not writable by the non-root zfsbackup
# account. Returns empty when no usable path exists, which disables reuse.
#
# The name is kept short on purpose -- a unix socket path is capped around 104
# characters, and ssh appends nothing but what we pass. Hence host_port rather
# than ssh's own %h/%p/%r tokens plus a long directory.
tune_control_path() {
    local host="$1"
    local dir safe p
    dir=$(tune_cache_dir) || return 0
    [ -n "$dir" ] || return 0
    safe=$(printf '%s' "$host" | tr -c 'a-zA-Z0-9.\-_' '_')
    # $$ -- the socket is PER RUN, not per host. Keyed by host+port alone it
    # was SHARED by every concurrent run against the same source, and
    # tune_ssh_close's '-O exit' meant the FIRST run to finish killed the
    # common master and tore down every sibling's in-flight transfer:
    # ssh died 255 with no words, mbuffer saw a clean EOF, recv said
    # 'failed to read from stream', sshd logged nothing, and the victim was
    # whoever was still transferring -- measured in the passive lab, where
    # three same-minute relationships lost a random member on every tick
    # with fresh data (the single-dataset one always survived: it finished
    # first, so it was the killer, not the victim). Sharing a master ACROSS
    # runs was never the goal -- the measured win (150-230ms -> ~8ms per
    # call) is the many small calls WITHIN one run, and that is preserved.
    p="${dir}/cm.${safe}_${PORT:-22}.$$"
    [ ${#p} -lt 100 ] && printf '%s' "$p"
}

# Appends multiplexing options to SSH_OPTS. Call once, AFTER SSH_OPTS is built
# and only when the run actually talks to a remote host. Sets TUNE_SOCK so the
# matching tune_ssh_close can shut the master down afterwards.
TUNE_SOCK=""
tune_ssh_enable() {
    local host="$1"
    [ -n "$host" ] || return 0
    TUNE_SOCK=$(tune_control_path "$host")
    if [ -z "$TUNE_SOCK" ]; then
        log 2 "ControlMaster disabled (no writable short socket path) -- each ssh call pays a full handshake"
        return 0
    fi
    SSH_OPTS+=(-o ControlMaster=auto -o "ControlPath=$TUNE_SOCK" -o ControlPersist=60)
    log 3 "ControlMaster socket: $TUNE_SOCK"
}

# Closes the multiplexer. Without this the master lingers for ControlPersist
# seconds after the script exits, holding a connection open for no reason.
# Best-effort: never fails the run.
tune_ssh_close() {
    local remote="$1"
    [ -n "$TUNE_SOCK" ] && [ -n "$remote" ] || return 0
    ssh -n -o "ControlPath=$TUNE_SOCK" -O exit "$remote" >/dev/null 2>&1 || true
    TUNE_SOCK=""
}

###############################################################################
# LINK TUNING (opt-in, -A)
###############################################################################
# Decides ONE thing: whether compressing the stream is worth it for this link
# and this data. That narrow scope is a measurement result, not an oversight --
# see the numbers below.
#
# Deliberately NOT tuned here:
#
#   mbuffer -m. Measured 2026-07-22, pve0 <-> pve1, 2 GB incompressible, real
#   `zfs recv` on the far side: 16M/128M/1G gave 109.9/109.3/109.8 MB/s to an
#   SSD target and 89.3/-/78.3-88.8 MB/s to a slow HDD target. A 64x change in
#   buffer size moved nothing beyond run-to-run noise, even in the slow-consumer
#   case that most favours a big buffer. Two sizing formulas (bandwidth x delay,
#   then bandwidth x recv-stall) were both refuted by that table, so there is
#   nothing here to tune -- just pick a small constant.
#
#   zstd level. On a slow link every level is far faster than the link, so the
#   highest ratio wins; but measured across levels the ratio barely moves
#   (1.293 -> 1.323 from -3 to -19, for 53x the CPU). Level choice is worth
#   ~2%, compress-or-not is worth ~29%. Only the latter is decided here.
#
# Everything degrades to the caller's existing settings: an unwritable cache,
# a failed probe, a missing snapshot, or a nonsensical measurement all leave
# COMPRESSION untouched rather than failing the backup.

TUNE_CACHE_TTL=$((7 * 24 * 3600))
TUNE_PROBE_VERSION=2
TUNE_SAMPLE_MB=64      # sample of a real `zfs send` stream used to measure ratio
TUNE_MARGIN_PCT=5      # below this gain, not worth burning CPU

# First writable persistent directory, or empty. NOT LOCKDIR: that is /var/run
# (tmpfs, wiped on reboot) for root but a real on-disk directory for the
# zfsbackup account, so a cache with a multi-day TTL would silently get two
# different lifetimes depending on who ran the script.
tune_cache_dir() {
    local candidates=() d
    if [ -n "${ZFS_SNAP_CACHE_DIR:-}" ]; then
        candidates=("$ZFS_SNAP_CACHE_DIR")
    else
        [ "$(id -u)" -eq 0 ] && candidates+=("/var/lib/zfs-snap")
        [ -n "${HOME:-}" ] && [ "$HOME" != "/" ] && candidates+=("$HOME/.cache/zfs-snap")
    fi
    for d in "${candidates[@]}"; do
        mkdir -p "$d" 2>/dev/null || continue
        [ -w "$d" ] && { printf '%s' "$d"; return 0; }
    done
    return 0
}

# TWO caches, because the verdict has two inputs with different scopes.
#
#   linktune.<host>_<port>            MB/s the link can carry. A property of the
#                                     HOST (one host = one VPN link, agreed with
#                                     the operator), so every dataset in a run
#                                     shares it and only the first pays the probe.
#   streamtune.<host>_<port>.<hash>   ratio and pipeline rates. A property of the
#                                     DATA: the same host measured 2.34x on one
#                                     dataset and 1.29x on another. Keying this
#                                     per host too meant DATASETS[0]'s ratio
#                                     silently decided for every other dataset in
#                                     the run -- the bug this split fixes.
#
# The user@ part is stripped from the host in both, so root and zfsbackup share
# one measurement of the same link and the same data.
#
# What is cached is the MEASUREMENT, never the verdict: the verdict is recomputed
# from cached numbers on every run, so a change to TUNE_MARGIN_PCT or to
# tune_decide takes effect at once instead of after the TTL drains.
tune_cache_file() {
    local host="$1" dir safe
    dir=$(tune_cache_dir)
    [ -n "$dir" ] || return 1
    safe=$(printf '%s' "$host" | tr -c 'a-zA-Z0-9.\-_' '_')
    printf '%s/linktune.%s_%s' "$dir" "$safe" "${PORT:-22}"
}

# Dataset is HASHED, not escaped. Names contain '/' and can be long, and any
# tr-style sanitiser would let 'tank/a-b' and 'tank/a_b' collapse onto one file,
# i.e. one dataset's ratio applied to another -- exactly the failure being fixed.
tune_stream_cache_file() {
    local host="$1" dataset="$2" dir safe hash
    dir=$(tune_cache_dir)
    [ -n "$dir" ] || return 1
    safe=$(printf '%s' "$host" | tr -c 'a-zA-Z0-9.\-_' '_')
    hash=$(printf '%s' "$dataset" | md5sum | cut -c1-16)
    printf '%s/streamtune.%s_%s.%s' "$dir" "$safe" "${PORT:-22}" "$hash"
}

# Echoes a cached line if it is fresh AND was produced by the current probe
# method, returns 1 otherwise. The version must MATCH, not merely be present:
# bumping TUNE_PROBE_VERSION is the only way a change to HOW we measure can
# invalidate numbers from the old method, and without the comparison the field
# would be written and never read.
#
# ZFS_SNAP_RETUNE=1 forces a miss. Its name must stay in sync with the -A docs
# in both scripts; it is the only documented way to re-probe before the TTL.
tune_cache_read() {
    local f="$1" now="$2" line at ver
    [ "${ZFS_SNAP_RETUNE:-0}" -ne 1 ] || return 1
    [ -r "$f" ] || return 1
    line=$(cat "$f" 2>/dev/null) || return 1
    at=$(tune_field measured_at "$line")
    ver=$(tune_field probe_version "$line")
    [ -n "$at" ] && [ "$ver" = "$TUNE_PROBE_VERSION" ] || return 1
    [ $((now - at)) -lt $TUNE_CACHE_TTL ] && [ $((now - at)) -ge 0 ] || return 1
    printf '%s' "$line"
}

# Exact key match by splitting on whitespace, not a sed pattern: a regex loose
# enough to find `ratio=` also finds it inside `xratio=`, and the fields here
# deliberately share suffixes (raw_mbps, comp_mbps, link_mbps).
tune_field() {
    local k="$1" tok
    for tok in $2; do
        case "$tok" in
            "$k"=*) printf '%s' "${tok#*=}"; return 0 ;;
        esac
    done
    return 1
}

# Write-then-rename, and failure is swallowed: a cache that cannot be written is
# a slower next run, never a failed backup.
tune_cache_write() {
    local f="$1"; shift
    printf '%s\n' "$*" > "$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f" 2>/dev/null || true
}

# Measures how fast this link moves incompressible bytes, in MB/s. Uses
# /dev/urandom precisely BECAUSE it is incompressible -- compressible probe data
# would measure the compressor instead of the link.
tune_probe_link() {
    local remote="$1" mb=32 t0 t1
    t0=$(date +%s.%N)
    dd if=/dev/urandom bs=1M count=$mb 2>/dev/null \
        | ssh "${SSH_OPTS[@]}" "$remote" "cat > /dev/null" 2>/dev/null || return 1
    t1=$(date +%s.%N)
    awk -v a="$t0" -v b="$t1" -v mb="$mb" \
        'BEGIN{d=b-a; if(d<=0){exit 1} printf "%.4f", mb/d}'
}

# Measures compression ratio and pipeline rate on a REAL `zfs send` stream from
# the dataset being backed up -- never on synthetic data. Ratio is a property of
# the DATA: the same host measured 2.34x on one dataset and 1.29x on another, so
# a table of ratios would be fiction.
#
# Three passes, not two. The first is a discarded warm-up: without it the first
# pass reads from disk and the second from ARC, so whichever runs second looks
# faster regardless of what it measures. That artefact was observed live
# (compressed pass "faster" than raw, which is arithmetically impossible).
#
# Streams throughout -- no temp files, so there is no way to fill a pool.
#
# Runs WHERE THE DATA IS. snapsend reads a local dataset, but snapget's source
# is the remote host and its compressor runs there too (snapget.sh:383,
# `ssh host "zfs send | $COMPRESS_PIPE"`), so probing locally would measure the
# wrong machine's disk and CPU entirely. Pass $2 to probe the remote side.
tune_probe_stream() {
    local dataset="$1" remote="${2:-}" script out raw_b raw_t comp_b comp_t

    # One self-contained snippet, run on whichever side owns the data, so the
    # sample never crosses the network -- only the four numbers come back.
    # The sampled send is a shell FUNCTION inside the snippet, `h`, not a
    # command string handed to eval three times (until 2026-09-03): the
    # snapshot name is expanded once, by the snippet's own shell, as one word.
    script='
      snap=$(zfs list -t snapshot -H -o name -s creation '"'$dataset'"' 2>/dev/null | tail -1)
      [ -n "$snap" ] || exit 1
      h() { zfs send "$snap" 2>/dev/null | head -c '"$((TUNE_SAMPLE_MB * 1048576))"'; }
      h | cat > /dev/null || exit 1
      t0=$(date +%s.%N); rb=$(h | wc -c) || exit 1; t1=$(date +%s.%N)
      t2=$(date +%s.%N); cb=$(h | '"$COMPRESS_PIPE"' | wc -c) || exit 1; t3=$(date +%s.%N)
      echo "$rb $t0 $t1 $cb $t2 $t3"
    '
    if [ -n "$remote" ]; then
        out=$(ssh -n "${SSH_OPTS[@]}" "$remote" "$script" 2>/dev/null) || return 1
    else
        out=$(sh -c "$script" 2>/dev/null) || return 1
    fi

    local t0 t1 t2 t3
    read -r raw_b t0 t1 comp_b t2 t3 <<< "$out"
    [ -n "${t3:-}" ] || return 1
    [ "${raw_b:-0}" -gt 0 ] && [ "${comp_b:-0}" -gt 0 ] || return 1
    raw_t=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.4f", b-a}')
    comp_t=$(awk -v a="$t2" -v b="$t3" 'BEGIN{printf "%.4f", b-a}')

    awk -v rb="$raw_b" -v rt="$raw_t" -v cb="$comp_b" -v ct="$comp_t" 'BEGIN{
        if (rt<=0 || ct<=0) exit 1
        mb = rb/1048576
        raw = mb/rt; comp = mb/ct
        # Compression cannot make the source produce input bytes faster, so
        # comp > raw is always measurement error -- but the size of the error
        # says what kind, and only one kind is worth discarding.
        #
        # A LARGE excess means the runs were skewed (the artefact the warm-up
        # pass exists to prevent: one pass off disk, the next off ARC). Refuse,
        # rather than cache a lie for a week.
        if (comp > raw*1.5) exit 1
        # A SMALL one is expected and harmless. The two passes are not perfectly
        # symmetric -- the raw pass pushes all 64 MB into `wc`, the compressed
        # pass only the compressed bytes -- and a disk-bound source is noisy well
        # past a few percent (measured 88-120 MB/s for one unchanged setting).
        # Both effects grow exactly when compression works, so rejecting here
        # threw the measurement away on the datasets -A most needs to judge:
        # observed live on pve0 refusing both an incompressible dataset and a
        # highly compressible one, while ordinary VM disks (1.26x, 3.21x) passed.
        # Clamping keeps the usable part -- the true rate cannot exceed raw, so
        # raw is the honest estimate -- and errs against compression, never for it.
        if (comp > raw) comp = raw
        printf "%.4f %.4f %.4f", rb/cb, raw, comp
    }'
}

# Convert an mbuffer rate spec (the -b value: plain bytes/s, or a b/k/M/G
# suffix, 1024-based exactly like mbuffer's own parser) into MB/s, so it can be
# compared against a probed link speed. Emits nothing when there is no limit or
# the spec is unparseable; every caller reads that as "no cap".
bwlimit_to_mbps() {
    local spec="${1:-}"
    [ -n "$spec" ] || return 0
    awk -v s="$spec" 'BEGIN{
        n = s; sub(/[bkKmMgG]$/, "", n)
        if (n !~ /^[0-9]+$/) exit 0
        u = substr(s, length(s), 1)
        mult = 1
        if (u == "k" || u == "K") mult = 1024
        else if (u == "m" || u == "M") mult = 1048576
        else if (u == "g" || u == "G") mult = 1073741824
        printf "%.4f", (n * mult) / 1048576
    }'
}

# effective = min(what the pipeline can produce, what the link can carry).
# Both sides in MB/s of UNCOMPRESSED data delivered, so they are comparable.
tune_decide() {
    local link="$1" ratio="$2" raw="$3" comp="$4"
    awk -v l="$link" -v r="$ratio" -v raw="$raw" -v c="$comp" -v m="$TUNE_MARGIN_PCT" 'BEGIN{
        plain = (raw < l ? raw : l)
        wcomp = (c < l*r ? c : l*r)
        if (plain <= 0) exit 1
        gain = (wcomp/plain - 1) * 100
        printf "%s %.1f", (gain > m ? "yes" : "no"), gain
    }'
}

# Entry point. Sets COMPRESSION (and logs why). Never returns non-zero in a way
# that could abort the caller -- every failure path just leaves settings alone.
# $3 ("remote"/"local") says which side owns the DATA -- snapsend sends local
# data to a remote host, snapget pulls remote data to a local target. The link
# probe always targets the remote host either way; only the stream probe cares.
tune_apply() {
    local remote="$1" dataset="$2" data_side="${3:-local}"
    # Deliberately a SEPARATE statement: inside one `local`, every word is
    # expanded before any assignment happens, so `host="${remote#*@}"` on the
    # line above would read an empty `remote` and yield "". That silently made
    # the cache filename host-less, i.e. every host sharing one cache entry --
    # a measurement of one link being applied to another.
    local host="${remote#*@}"
    local lf sf now cached verdict gain link stream ratio raw comp stream_remote=""
    [ "$data_side" = "remote" ] && stream_remote="$remote"

    lf=$(tune_cache_file "$host") && sf=$(tune_stream_cache_file "$host" "$dataset") || {
        log 1 "Link tuning: no writable cache dir -- leaving compression settings as given"
        return 0
    }
    now=$(date +%s)

    # --- link: per host, so this probe runs once per run no matter how many
    #     datasets follow. 32 MB of urandom per dataset would be a real cost.
    if cached=$(tune_cache_read "$lf" "$now"); then
        link=$(tune_field link_mbps "$cached")
        log 3 "Link tuning: cached link=${link}MB/s for $host"
    else
        link=$(tune_probe_link "$remote") || {
            log 1 "Link tuning: link probe failed -- leaving compression settings as given"
            return 0
        }
        tune_cache_write "$lf" \
            "measured_at=$now probe_version=$TUNE_PROBE_VERSION link_mbps=$link host=$host"
    fi

    # --- stream: per host AND dataset, because the ratio is a property of the
    #     data. This is the whole point of the split.
    if cached=$(tune_cache_read "$sf" "$now"); then
        ratio=$(tune_field ratio "$cached")
        raw=$(tune_field raw_mbps "$cached")
        comp=$(tune_field comp_mbps "$cached")
        log 3 "Link tuning: cached ratio=${ratio} for $dataset"
    else
        stream=$(tune_probe_stream "$dataset" "$stream_remote") || {
            log 1 "Link tuning: stream probe failed or gave an implausible result -- leaving compression settings as given"
            return 0
        }
        read -r ratio raw comp <<< "$stream"
        tune_cache_write "$sf" \
            "measured_at=$now probe_version=$TUNE_PROBE_VERSION ratio=$ratio raw_mbps=$raw comp_mbps=$comp dataset=$dataset"
    fi

    # A truncated or hand-edited cache file parses to empty fields, and awk would
    # happily turn those into 0 and a confident "no". Checked here rather than
    # trusted, so a damaged cache degrades to the caller's settings like every
    # other failure path in this section.
    [ -n "$link" ] && [ -n "$ratio" ] && [ -n "$raw" ] && [ -n "$comp" ] || {
        log 1 "Link tuning: cached measurement unreadable -- leaving compression settings as given"
        return 0
    }

    # -b makes the link slower than the probe just measured, and the whole
    # compress-or-not verdict turns on link speed: throttled to 2 MB/s,
    # compressing is obviously worth it even though the probe clocked the LAN at
    # 110 MB/s. Applied to the value on its way into tune_decide rather than
    # cached with it -- the measurement is a property of the link and stays
    # valid for a week, the cap is a property of this one invocation.
    local cap
    cap=$(bwlimit_to_mbps "${BWLIMIT:-}")
    if [ -n "$cap" ] && awk -v c="$cap" -v l="$link" 'BEGIN{exit !(c>0 && c<l)}'; then
        log 2 "Link tuning: -b $BWLIMIT (${cap} MB/s) is below the measured ${link} MB/s -- deciding against the limit, not the raw link"
        link="$cap"
    fi

    # `read` succeeds on the empty output of a failed awk, so its exit status
    # says nothing about tune_decide. The verdict itself is what gets checked.
    read -r verdict gain <<< "$(tune_decide "$link" "$ratio" "$raw" "$comp")"
    [ -n "$verdict" ] || {
        log 1 "Link tuning: could not evaluate -- leaving compression settings as given"
        return 0
    }

    [ "$verdict" = "yes" ] && COMPRESSION=1 || COMPRESSION=0
    log 1 "Link tuning: $dataset link=${link}MB/s ratio=${ratio} -> compress=${verdict} (gain ${gain}%)"
    return 0
}

###############################################################################
# COMPRESSED SEND (zfs send -c)
###############################################################################
# Sends records as they already sit on disk instead of decompressing them to
# build the stream and recompressing them on receive. Measured 2026-07-22 with
# `zfs send -nP` against real production snapshots on pve0:
#
#   hdd/data/vm-101-disk-0             6.6 GB -> 5.5 GB   (-18%)
#   rpool/data/vm-100-disk-0         342.2 GB -> 249.1 GB (-27%)
#   hdd/lxc/subvol-102-disk-0          1.1 GB -> 0.6 GB   (-47%)
#   hdd/backups/pve1/rpool/ROOT/pve-1  4.0 GB -> 1.7 GB   (-56%)
#
# Unlike -z this is not a trade: there is no compressor in the pipe, so it costs
# no CPU -- it SAVES the decompress/recompress that a plain send pays on both
# ends. That is why it applies to local transfers too, where -z is dropped.
#
# On by default because of those numbers, and because probing on zfs-2.1.9 found
# no interaction to be careful about:
#   full / -I incremental / -R recursive / -w raw / compression=off source  all OK
#   resume tokens are INDIFFERENT to it -- a token from a -c send resumes with or
#     without -c, and a token from a plain send resumes with -c. (Note how much
#     kinder that is than -w, where adding the flag to a resume aborts with
#     SIGABRT -- see the comment in process_dataset.)
#   a target already fed PLAIN streams accepts a -c incremental, and a target fed
#     -c accepts a plain incremental again, so switching is reversible mid-history
#
# The ONE hazard is the receiving pool. Probed exactly:
#
#   target features        source compression=off | lz4 | zstd
#   none (zpool create -d)          fail    fail    fail
#   lz4_compress only                ok      ok     fail
#
# So lz4_compress is required for a compressed stream AT ALL, even from an
# uncompressed dataset -- the stream FORMAT is what is gated, not the payload --
# and zstd-compressed records additionally need zstd_compress. Failure is not
# subtle ("pool must be upgraded to receive this stream") but it happens at recv
# time, i.e. after the send has started, so it is checked up front instead.
#
# Set ZFS_SNAP_NO_COMPRESSED_SEND=1 to force plain sends. Deliberately an env var
# rather than a flag: the guard below already handles the only known failure, so
# a CLI flag would be one more thing to thread through gen-cron configs for a
# case that should not arise.

# Cache per (pool, remote) -- one zpool query per run, not per dataset.
declare -A CSEND_POOL_CACHE=()

# "enabled" and "active" both mean the pool can take it; "disabled" cannot.
csend_pool_has() {
    # Same split, same reason, as pool_health below: a key built inside the
    # `local` that declares its own inputs is expanded against the OUTER scope.
    # Not left alone merely because no caller trips it today -- half a fix to a
    # bug with a twin is how the twin becomes permanent.
    local pool="$1" feature="$2" remote="$3" val
    local key="$pool/$feature/$remote"
    if [ -n "${CSEND_POOL_CACHE[$key]+x}" ]; then
        printf '%s' "${CSEND_POOL_CACHE[$key]}"
        return 0
    fi
    if [ -n "$remote" ]; then
        val=$(ssh -n "${SSH_OPTS[@]}" "$remote" "zpool get -H -o value feature@$feature '$pool'" 2>/dev/null)
    else
        val=$(zpool get -H -o value "feature@$feature" "$pool" 2>/dev/null)
    fi
    case "$val" in
        enabled|active) val=yes ;;
        *)              val=no  ;;   # disabled, absent, or the query failed
    esac
    CSEND_POOL_CACHE["$key"]="$val"
    printf '%s' "$val"
}

# Echoes "-c" when a compressed send is safe for this transfer, nothing
# otherwise. Never fails the caller: an unanswerable question (query error,
# unreadable property) resolves to a plain send, which always works.
#
# BOTH sides are parameters because the two scripts are mirror images --
# snapsend reads a local dataset and writes to a possibly-remote pool, snapget
# reads a remote dataset and writes locally. Passing the wrong one asks the wrong
# machine about its pool, which is the sort of mistake that only shows up as an
# unexplained fallback to plain sends.
compressed_send_flag() {
    local src_dataset="$1" tgt_dataset="$2" tgt_remote="${3:-}" src_remote="${4:-}" pool comp
    [ "${ZFS_SNAP_NO_COMPRESSED_SEND:-0}" -ne 1 ] || return 0

    pool="${tgt_dataset%%/*}"
    [ -n "$pool" ] || return 0

    [ "$(csend_pool_has "$pool" lz4_compress "$tgt_remote")" = "yes" ] || {
        log 2 "Compressed send unavailable: target pool '$pool' lacks feature@lz4_compress"
        return 0
    }

    if [ -n "$src_remote" ]; then
        comp=$(ssh -n "${SSH_OPTS[@]}" "$src_remote" "zfs get -H -o value compression '$src_dataset'" 2>/dev/null)
    else
        comp=$(zfs get -H -o value compression "$src_dataset" 2>/dev/null)
    fi
    case "$comp" in
        zstd*)
            [ "$(csend_pool_has "$pool" zstd_compress "$tgt_remote")" = "yes" ] || {
                log 2 "Compressed send unavailable: '$src_dataset' uses $comp but target pool '$pool' lacks feature@zstd_compress"
                return 0
            }
            ;;
    esac

    printf '%s' "-c"
}

###############################################################################
# POOL HEALTH -- alert on DEGRADED/FAULTED pools, source and target
###############################################################################
# Cache per (pool, remote) -- one zpool query per run, same idiom as
# csend_pool_has above.
declare -A POOL_HEALTH_CACHE=()

pool_health() {
    # Two statements, not one. `local pool="$1" key="$pool/..."` expands $pool
    # BEFORE the builtin runs, so it reads the OUTER scope: unbound under set -u
    # if no caller happens to have a `pool` variable, and silently the WRONG
    # VALUE if one does. This worked only by dynamic-scope accident --
    # check_pool_health declares its own `local pool` just before calling here,
    # so the key came out right for the one caller that exists. Found 2026-08-20
    # by unit-testing this function directly for the first time; the cache key
    # is the thing at stake, so a wrong one crosses pools.
    local pool="$1" remote="$2" val
    local key="$pool/$remote"
    if [ -n "${POOL_HEALTH_CACHE[$key]+x}" ]; then
        printf '%s' "${POOL_HEALTH_CACHE[$key]}"
        return 0
    fi
    if [ -n "$remote" ]; then
        # The exit status is read, not discarded. Without it a peer whose gate
        # is DISABLED produced an empty answer that fell through to "UNKNOWN"
        # -- and check_pool_health MAILS on anything that is not ONLINE, so an
        # administrative block raised a storage alarm. Measured on site-a
        # 2026-08-20: "Pool 'hdd' on 192.168.28.99 is UNKNOWN" for a pool that
        # was perfectly healthy and simply not ours to ask about right then.
        # Only the code is needed here: stderr stays discarded so a chatty ssh
        # banner cannot contaminate the health VALUE, and the code alone is the
        # gate's contract.
        local rc
        val=$(ssh -n "${SSH_OPTS[@]}" "$remote" "zpool list -H -o health '$pool'" 2>/dev/null)
        rc=$?
        remote_refused_by_gate "$rc" && val="PAIR-DISABLED"
    else
        val=$(zpool list -H -o health "$pool" 2>/dev/null)
    fi
    [ -n "$val" ] || val="UNKNOWN"
    POOL_HEALTH_CACHE["$key"]="$val"
    printf '%s' "$val"
}

# Checks the pool backing $dataset and, if it is not ONLINE, mails
# NOTIFY_SCRIPT directly -- bypassing process_dataset's own return code on
# purpose. A DEGRADED pool with a surviving mirror leg still sends fine, so
# tying this to transfer success would either mask a real disk failure behind
# a "job succeeded" exit code, or falsely report a working transfer as failed.
# notify-fail.sh's own cooldown (default 4h) keeps this from mailing every run
# even though the check itself runs on every invocation.
#
# remote_host="" means check locally. Called once per side from
# process_dataset in both snapsend.sh (local src always, remote tgt if any)
# and snapget.sh (remote src if any, local tgt always) -- one execution
# therefore reports BOTH ends of a push/pull from wherever it already runs,
# so the other side never needs its own separate pool-health cron/alert for
# the same relationship.
check_pool_health() {
    local dataset="$1" remote_user="${2:-}" remote_host="${3:-}"
    local pool health remote host_desc
    pool="${dataset%%/*}"
    [ -n "$pool" ] || return 0
    if [ -n "$remote_host" ]; then
        remote="$remote_user@$remote_host"
        host_desc="$remote_host"
    else
        remote=""
        host_desc="$(hostname -f 2>/dev/null || hostname)"
    fi
    health=$(pool_health "$pool" "$remote")
    [ "$health" = "ONLINE" ] && return 0
    # An administrative block is not a storage fault, and must not raise a
    # storage alarm. Said out loud rather than passed over in silence -- the
    # run is about to fail anyway and this is half of why -- but no mail: the
    # instrument for "this relationship stopped copying" is check-snap-age,
    # which goes stale on its own schedule and says so in those terms.
    if [ "$health" = "PAIR-DISABLED" ]; then
        log 0 "Pool '$pool' on $host_desc could not be checked: that peer's pair gate REFUSES this relationship (disable-client). The pool is not necessarily unhealthy -- we were not allowed to ask. No pool alert raised for this."
        return 0
    fi
    log 0 "Pool '$pool' on $host_desc is $health"
    # Send the vdev table with the alert, not just the word DEGRADED. "pool
    # DEGRADED: rpool" tells the reader to go and log in; the config/status
    # excerpt tells them WHICH disk, and whether it is resilvering or dead. The
    # header lines (state/status/action) plus the tree are the useful part;
    # scan/errors detail can stay in the log.
    local detail=""
    if [ -n "$remote" ]; then
        detail=$(ssh -n "${SSH_OPTS[@]}" "$remote" "zpool status '$pool' 2>/dev/null | head -n 24")
    else
        detail=$(zpool status "$pool" 2>/dev/null | head -n 24)
    fi
    "$NOTIFY_SCRIPT" "$host_desc pool $health: $pool" "$detail" 2>/dev/null || true
}

###############################################################################
# CATCH-UP THRESHOLD (-T) -- auto-decide -i (skip intermediates) from how many
# of a dataset's OWN snapshot intervals have elapsed since the common base
###############################################################################
# -i (skip-intermediates) is a hard switch: -I (all intermediates) or -i (diff
# only), nothing in between. A THRESHOLD expressed in absolute time or an
# absolute snapshot count creates a cliff at an arbitrary line -- 23h offline
# on an hourly job keeps everything, 26h keeps nothing, for a 3-hour
# difference that means nothing on its own. The fix: express the threshold
# relative to THIS dataset's own observed cadence ("more than N of ITS OWN
# intervals have elapsed"), not an absolute number. The same threshold N then
# lands at a sensible place for every tier without per-tier configuration --
# N=24 means "about a day" for an hourly job (own interval ~1h) and "about
# 24 days" for a daily job (own interval ~24h), so a dataset offline 5 days
# on a daily cadence stays under threshold and keeps sending every daily,
# while an hourly dataset offline 26 hours crosses it and catches up in one
# diff. One number, two different absolute cliffs, both in the right place.
#
# Measured, not assumed (same house style as tune_apply's link/ratio probe):
# the interval is the gap between the two NEWEST snapshots on the SOURCE
# matching this run's own -m prefix (empty prefix = no filter, same
# convention -e's own lookup uses). Every unmeasurable case -- fewer than two
# matching snapshots, a zero/negative interval, a common snapshot whose own
# creation time can't be read -- resolves to "no", i.e. keep the safe default
# (-I, all intermediates). This never fails the caller.
auto_skip_intermediates() {
    local src_dataset="$1" message="$2" common_snapshot="$3" threshold="$4"
    local remote_user="${5:-}" remote_host="${6:-}"

    local listing
    if [ -n "$remote_host" ]; then
        listing=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" \
            "zfs list -Hp -o name,creation -t snapshot -s creation -d 1 '$src_dataset' 2>/dev/null")
    else
        listing=$(zfs list -Hp -o name,creation -t snapshot -s creation -d 1 "$src_dataset" 2>/dev/null)
    fi
    [ -n "$listing" ] || { printf 'no'; return 0; }

    local -a names=() times=()
    local name time suffix
    while IFS=$'\t' read -r name time; do
        [ -z "$name" ] && continue
        suffix="${name##*@}"
        if [ -n "$message" ]; then
            case "$suffix" in
                "$message"*) ;;
                *) continue ;;
            esac
        fi
        names+=("$suffix")
        times+=("$time")
    done <<< "$listing"

    # Fewer than two matching snapshots: no cadence to measure yet (this run's
    # very first cycle for this prefix, or a message that matches nothing).
    [ ${#names[@]} -ge 2 ] || { printf 'no'; return 0; }

    local newest_t="${times[-1]}" prev_t="${times[-2]}"
    local own_interval=$(( newest_t - prev_t ))
    # Degenerate (two snapshots the same second, or a clock oddity): refuse to
    # guess rather than divide by -- effectively -- nothing.
    [ "$own_interval" -gt 0 ] || { printf 'no'; return 0; }

    # common_snapshot's creation time, reusing this same listing where
    # possible (it is almost always in there) -- a direct lookup only when it
    # is not, e.g. an older snapshot from before the current -m convention.
    local common_t="" i
    for ((i = 0; i < ${#names[@]}; i++)); do
        if [ "${names[$i]}" = "$common_snapshot" ]; then
            common_t="${times[$i]}"
            break
        fi
    done
    if [ -z "$common_t" ]; then
        # A bookmark base (REV-20261112-195 F3) comes as its full name,
        # dataset#bookmark; a bookmark has its own creation time.
        local base_full="${src_dataset}@${common_snapshot}"
        case "$common_snapshot" in *'#'*) base_full="$common_snapshot" ;; esac
        if [ -n "$remote_host" ]; then
            common_t=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" \
                "zfs get -Hp -o value creation '${base_full}'" 2>/dev/null)
        else
            common_t=$(zfs get -Hp -o value creation "${base_full}" 2>/dev/null)
        fi
    fi
    [ -n "$common_t" ] || { printf 'no'; return 0; }

    local elapsed=$(( $(date +%s) - common_t ))
    if [ "$elapsed" -gt $(( own_interval * threshold )) ]; then
        printf 'yes'
    else
        printf 'no'
    fi
}

###############################################################################
# QUIESCE (-q) -- application-consistent snapshots of Proxmox guests
###############################################################################
# A ZFS snapshot of a running guest is CRASH-consistent: the image is whatever
# the guest happened to have on its virtual disk at that instant, exactly as if
# the power had been cut. Databases survive that (they replay their WAL on
# start), but they pay a recovery, and anything not yet fsync'd is gone.
#
# Quiescing asks the guest to flush and hold still first. Two mechanisms, because
# Proxmox has two kinds of guest:
#
# WINDOWS GUESTS: THE FREEZE WINDOW IS HARD-LIMITED TO ~10 SECONDS. Measured on
# a live win2008 guest (pve1 VM 106, 2026-07-31) while testing the deadman: hold
# it longer and the guest agent answers
#     couldn't hold writes: fsfreeze is limited up to 10 seconds
# and the freeze lapses on its own. VSS imposes it, not qemu. This is fine for
# what this code does -- `zfs snapshot` is effectively instantaneous -- but it
# means nothing may be added between freeze and snapshot that could take
# seconds: no network round trip, no `zfs list`, no retry loop. It is also why
# the whole freeze/snapshot/thaw sequence runs in ONE remote invocation rather
# than three, and why a test that deliberately holds a Windows guest frozen to
# observe something else is testing an impossible state.
#
#   qemu (VM)  -- a real freeze. `qm guest cmd <id> fsfreeze-freeze` runs INSIDE the guest via
#                 qemu-guest-agent, which also runs /etc/qemu/fsfreeze-hook --
#                 that is where a database's own quiesce belongs (MySQL FLUSH
#                 TABLES WITH READ LOCK, Postgres backup mode). Without such a
#                 hook this flushes the guest's page cache and freezes its
#                 filesystems: filesystem-consistent, not application-consistent.
#   lxc  (CT)  -- CANNOT BE FROZEN AT ALL on this stack. Containers have no
#                 guest agent, and freezing their dataset from the host does not
#                 work either: ZFS does not implement the FIFREEZE ioctl, so
#                 `fsfreeze -f` on any ZFS mountpoint returns "Operation not
#                 supported" -- measured on pve0 against a live container subvol
#                 AND against a freshly created empty dataset, so it is ZFS-wide,
#                 not a property of one filesystem. The best available is a FLUSH:
#                 `pct exec <id> -- sync` pushes the container's dirty pages into
#                 ZFS before the snapshot. That is strictly weaker than a freeze
#                 -- writes are never blocked, so a write landing between the sync
#                 and the snapshot is still caught mid-flight -- and it is named
#                 `sync` rather than `fs` so nobody reads it as a freeze.
#
# THE FREEZE WINDOW MUST CONTAIN ONLY `zfs snapshot`. A frozen filesystem blocks
# writes, so a guest stays stalled for as long as the window is open. Taking the
# snapshot is instantaneous; SENDING it is not (342 GB in one production case).
# The caller is therefore expected to freeze, snapshot every dataset in ONE
# atomic `zfs snapshot` call, thaw, and only then transfer.
#
# THAW IS GUARANTEED, not best-effort. A guest left frozen is an outage, so
# quiesce_freeze_pending registers what it froze and quiesce_thaw_all is wired to an EXIT
# trap by the caller -- it runs on success, on failure, and on Ctrl-C.

# What is currently frozen, so the thaw is exact rather than a guess. Only VMs
# ever appear here: the container path flushes and returns, holding nothing.
declare -a QUIESCE_FROZEN=()
# Guests already handled in this run, VM or container alike. One guest owns
# several datasets (VM 107 has three disks, CT 102 has two), and quiescing is a
# property of the GUEST, not of the disk: freezing a VM twice would need thawing
# it twice, and re-syncing a container only widens the gap between the flush and
# the snapshot. Without this the second disk of a running VM hit the
# "already frozen" branch and shouted about it at log level 0.
declare -a QUIESCE_HANDLED=()
# VMs that quiesce_prepare decided to freeze but deliberately did NOT freeze yet.
# They are frozen by quiesce_freeze_pending, immediately before the snapshot --
# see the freeze-window block below for why the two are separated.
declare -a QUIESCE_PENDING_VMS=()

# Proxmox names guest disks vm-<id>-disk-N (VM) and subvol-<id>-disk-N (CT).
# That convention IS the dataset-to-guest mapping -- there is no property to ask.
# Anything that does not match belongs to no guest and is simply not quiesced.
quiesce_guest_id() {
    local ds="$1" leaf="${1##*/}"
    case "$leaf" in
        vm-*-disk-*|subvol-*-disk-*)
            leaf="${leaf#vm-}"; leaf="${leaf#subvol-}"
            printf '%s' "${leaf%%-disk-*}"
            ;;
        *) return 1 ;;
    esac
}

# ---- how guests are reached, decided ONCE ----------------------------------
#
# Two routes, exactly as the remote half below already had:
#
#   direct  -- root on this host: qm/pct straight up.
#   helper  -- a delegated account: everything through zfs-quiesce-helper, the
#              one command that account may run as root, installed by
#              `deploy.sh --backup-user=NAME --allow-quiesce`.
#
# The local path had only the first, and DEGRADED instead of failing when it was
# unavailable. Found on site-a pve1, 2026-08-01, minutes after the managed
# block moved from root to the account: `qm status` as a non-root user dies with
# "Unable to load access control list" (exit 21), the old probe read that empty
# output as "not running", and every guest was logged as stopped. The snapshots
# were taken unfrozen, the job exited 0, and nothing alerted. Three running
# guests, a config asking for `quiesce = auto`, and a backup that quietly stopped
# being what it claimed to be -- the exact failure the comment above the remote
# path already claimed this path refused to produce.
#
# `-f /etc/pve/.../<id>.conf` is why it got that far: the directory is
# world-searchable, so guest DETECTION kept working for an account that cannot
# read a single byte of the file or reach the cluster IPC at all.
QUIESCE_HELPER="${QUIESCE_HELPER:-/usr/local/sbin/zfs-quiesce-helper}"
# Overridable so the suite can drive the real code against a fake /etc/pve
# instead of stubbing the function that reads it -- a stub cannot regress.
# Deliberately NOT a privilege boundary: it is on the caller's side of sudo, and
# a guest still has to pass the helper's own whitelist before anything freezes.
QUIESCE_PVE_DIR="${QUIESCE_PVE_DIR:-/etc/pve}"
QUIESCE_VIA=""

# Called before the first freeze. Since 2026-08-27 the default answer to "this
# host cannot quiesce" is to degrade -- take the crash-consistent snapshot, name
# it `_crash_`, exit 8 -- and `,strict` restores the refusal. Neither answer is
# silent, which was the original objection and still is: every path below states
# its diagnosis BEFORE asking the gate which of the two it gets.
quiesce_init() {   # <mode>
    [ "$1" = "no" ] && return 0
    [ -n "$QUIESCE_VIA" ] && return 0
    # #P11/#D13 (B38 adversarial pass): every guest of the job on its skip list = nothing to
    # freeze, so no privilege is needed (a delegated account without the helper degraded such a
    # job). The run's DATASETS and RECURSIVE (snapsend and snapget alike) say what the job covers;
    # 'none' is a route no guest is ever reached through -- quiesce_prepare skips them all first.
    if quiesce_all_skipped "${RECURSIVE:-0}" ${DATASETS[@]+"${DATASETS[@]}"}; then
        QUIESCE_VIA=none
        log 1 "Quiesce: every guest of this job is on its skip list (quiesce_skip) -- nothing to freeze"
        return 0
    fi
    if [ "$(id -u)" = "0" ]; then
        if ! qm list >/dev/null 2>&1 && ! pct list >/dev/null 2>&1; then
            # THE DIAGNOSIS COMES FIRST, and that ordering is the whole of the
            # 2026-08-27 lesson. These messages used to sit AFTER the gate, so
            # the moment degrading became the default every one of them was
            # skipped -- the operator got "DEGRADING" nightly and never the
            # sentence saying what was wrong or how to fix it. A default that
            # keeps working while quietly dropping the remedy turns a fixable
            # misconfiguration into a permanent one. Found by the suite's own
            # positive control, not by reading the diff.
            log 0 "Quiesce: running as root but neither qm nor pct works here -- is this a Proxmox host?"
            quiesce_degrade_gate "" "neither qm nor pct works on this host" && return 1
            log 0 "Quiesce: refusing -- NOTHING was snapshotted for this dataset. That is what ',strict' asks for; a tier without it would have taken a crash-consistent snapshot instead and reported it."
            exit 3
        fi
        QUIESCE_VIA=direct
        return 0
    fi
    if [ -x "$QUIESCE_HELPER" ] && sudo -n "$QUIESCE_HELPER" status >/dev/null 2>&1; then
        QUIESCE_VIA=helper
        log 2 "Quiesce: reaching guests through $QUIESCE_HELPER (this account is not root)"
        return 0
    fi
    # THE MEASURED CASE (pve9/pve1/pve2, 2026-08-25). A delegated account without
    # the quiesce helper reaches exactly here, and every tier that asked for -q
    # then produced nothing at all -- daily, weekly and monthly included.
    log 0 "Quiesce: this account is not root and cannot use $QUIESCE_HELPER through sudo, so it cannot freeze anything. Grant it with: deploy.sh --backup-user=$(id -un) --datasets=\"...\" --allow-quiesce"
    quiesce_degrade_gate "" "this account cannot reach the guests (not root, and no usable $QUIESCE_HELPER)" && return 1
    log 0 "Quiesce: refusing -- NOTHING was snapshotted for this dataset. That is what ',strict' asks for; a tier without it would have taken a crash-consistent snapshot instead and reported it."
    exit 3
}

# ONE line for both routes, the same shape the helper speaks and the remote
# script parses:
#   id=<n> kind=qemu|lxc|absent running=yes|no frozen=yes|no|unknown
#
# Returns non-zero when the state could NOT be determined, which is a different
# answer from "no" and must never again be collapsed into one. Measured on pve1:
# `qm status` exits 0 for a stopped guest and 21 when it cannot reach the
# cluster, so the two are distinguishable -- the old code just discarded it.
quiesce_guest_status() {   # <id>
    local id="$1"
    if [ "$QUIESCE_VIA" = helper ]; then
        sudo -n "$QUIESCE_HELPER" status "$id" 2>/dev/null || return 1
        return 0
    fi
    local kind st running=no frozen=unknown
    if   [ -f "$QUIESCE_PVE_DIR/qemu-server/${id}.conf" ]; then kind=qemu
    elif [ -f "$QUIESCE_PVE_DIR/lxc/${id}.conf" ];         then kind=lxc
    else printf 'id=%s kind=absent running=no frozen=unknown\n' "$id"; return 0; fi
    case "$kind" in
        qemu) st=$(qm  status "$id" 2>/dev/null) || return 1 ;;
        lxc)  st=$(pct status "$id" 2>/dev/null) || return 1 ;;
    esac
    case "$st" in *running*) running=yes ;; esac
    if [ "$kind" = qemu ] && [ "$running" = yes ]; then
        case "$(qm guest cmd "$id" fsfreeze-status 2>/dev/null)" in
            *frozen*) frozen=yes ;;
            *thawed*) frozen=no  ;;
        esac
    fi
    printf 'id=%s kind=%s running=%s frozen=%s\n' "$id" "$kind" "$running" "$frozen"
}

quiesce_field() {   # <status line> <name>
    local rest="${1#*$2=}"
    printf '%s' "${rest%% *}"
}

quiesce_do_freeze() {   # <id> <kind>
    if [ "$QUIESCE_VIA" = helper ]; then
        sudo -n "$QUIESCE_HELPER" freeze "$1" >/dev/null 2>&1
        return $?
    fi
    case "$2" in
        qemu) qm guest cmd "$1" fsfreeze-freeze >/dev/null 2>&1; return $? ;;
        lxc)  pct exec "$1" -- sync >/dev/null 2>&1; return $? ;;
    esac
    return 1
}

quiesce_do_thaw() {   # <id>
    if [ "$QUIESCE_VIA" = helper ]; then
        sudo -n "$QUIESCE_HELPER" thaw "$1" >/dev/null 2>&1
        return $?
    fi
    qm guest cmd "$1" fsfreeze-thaw >/dev/null 2>&1
    return $?
}

# Freezes whatever owns $1, if anything, and remembers it.
#
# Returns 0 when there is genuinely NOTHING TO QUIESCE -- a dataset that owns no
# guest, a guest that does not exist on this node, a guest that is switched off.
# In each of those the snapshot is as consistent as it can possibly be, and
# failing the backup would be failing it for succeeding.
#
# Everything else REFUSES (exit 3). REV-20260801-023: an unreachable agent, a
# guest already frozen by someone else, a freeze that did not take -- these are
# not "reasons to take an ordinary snapshot". They are the run failing to deliver
# the consistency class that `-q` asked for, and a caller who asked for -q and
# silently received crash-consistent is exactly the outcome this whole path
# exists to prevent. -q is not best-effort; if a best-effort policy is ever
# wanted it has to be a separately named mode that does not claim consistency.
# Pass 1: everything SLOW, and nothing that freezes a VM. Flushes containers,
# refuses on anything that means -q cannot be delivered, and records which VMs
# quiesce_freeze_pending should freeze later. Named `prepare` rather than
# `freeze` since REV-20260801-024 because that is now the whole distinction.
quiesce_prepare() {
    local ds="$1" mode="$2" id line kind running frozen
    [ "$mode" = "no" ] && return 0

    id=$(quiesce_guest_id "$ds") || { log 3 "Quiesce: '$ds' is not a Proxmox guest disk -- nothing to freeze"; return 0; }
    # Check AND mark here, as soon as the owning guest is known -- before the
    # running check, not after. The decision being deduplicated is "what do we do
    # about guest N", and that is settled once however it turns out. Marking only
    # on the freeze path left stopped guests to be re-examined per disk, which on
    # a recursive job over a whole pool means a `qm status` and a log line for
    # every disk of every stopped VM.
    case " ${QUIESCE_HANDLED[*]} " in
        *" $id "*) log 3 "Quiesce: guest $id already handled in this run"; return 0 ;;
    esac
    QUIESCE_HANDLED+=("$id")
    if quiesce_skipped "$id"; then
        log 1 "Quiesce: guest $id is on this job's skip list (quiesce_skip) -- not frozen; its disks are crash-consistent in this snapshot"
        return 0
    fi

    # quiesce_init already proved the route works, so a guest whose state cannot
    # be read now is a specific refusal -- most likely one that is outside this
    # account's quiesce whitelist -- and not a reason to snapshot it unfrozen.
    if ! line=$(quiesce_guest_status "$id"); then
        log 0 "Quiesce: could not determine the state of guest $id via ${QUIESCE_VIA:-direct}. If this account is delegated, that guest is probably outside its quiesce whitelist -- add its dataset to deploy.sh --datasets."
        quiesce_degrade_gate "" "the state of guest $id could not be read via ${QUIESCE_VIA:-direct}" && return 1
        log 0 "Quiesce: refusing -- NOTHING was snapshotted for this dataset. That is what ',strict' asks for; a tier without it would have taken a crash-consistent snapshot instead and reported it."
        exit 3
    fi
    kind=$(quiesce_field "$line" kind)
    running=$(quiesce_field "$line" running)
    frozen=$(quiesce_field "$line" frozen)

    [ "$kind" = absent ] && { log 2 "Quiesce: no guest $id on this node -- skipping"; return 0; }
    [ "$running" = yes ] || { log 3 "Quiesce: guest $id is not running -- nothing to freeze"; return 0; }

    # An explicit mode that does not fit this guest quiesces NOTHING, so under -q
    # it is a refusal like any other. Beyond the letter of REV-20260801-023,
    # which is about running QEMU guests -- but it is the same rule, and leaving
    # two known silent downgrades behind while fixing four would be pointless.
    # NOT degradable, deliberately, and neither is the "already frozen" case
    # below. `,degrade` answers "the freeze did not happen THIS TIME" -- an
    # environment fact that changes. A mode that cannot ever fit this guest is a
    # config error that will never fix itself, and degrading it would mean the
    # operator is told their guests are quiesced for as long as the config
    # survives. `auto` is the field value that never lands here.
    case "$mode/$kind" in
        agent/lxc)  log 0 "Quiesce: guest $id is a container, which has no qemu-guest-agent, so 'quiesce=agent' would freeze nothing at all. Refusing rather than taking a snapshot that is not what was asked for -- use quiesce=sync or auto."; exit 3 ;;
        sync/qemu)  log 0 "Quiesce: guest $id is a VM; sync-in-guest is the container fallback and does nothing here, so 'quiesce=sync' would freeze nothing at all. Refusing rather than taking a snapshot that is not what was asked for -- use quiesce=agent or auto."; exit 3 ;;
    esac

    case "$kind" in
        qemu)
            # A freeze this run does not own is not this run's quiesce. We cannot
            # prove where its application boundary is, and we deliberately will
            # not thaw it -- so there is nothing here to report as success.
            # Reviewer contract, 2026-08-26: a foreign freeze stays a fatal
            # refusal with or without `,degrade`. Somebody else's window is not
            # ours to end, and we cannot say what application state it holds.
            case "$frozen" in
                yes) log 0 "Quiesce: guest $id was ALREADY frozen before this run started. This run does not own that freeze, cannot say what application state it captured, and will not thaw someone else's. Refusing. Investigate the guest -- most likely a previous run died between freeze and thaw -- and thaw it with 'qm guest cmd $id fsfreeze-thaw' once you know why."; exit 3 ;;
                unknown)
                    log 0 "Quiesce: could not read fsfreeze-status for running VM $id (agent missing, disabled or busy), so whether a freeze would take is unknown."
                    quiesce_degrade_gate "" "fsfreeze-status is unreadable for running VM $id (agent missing, disabled or busy)" && return 1
                    log 0 "Quiesce: refusing -- NOTHING was snapshotted for this dataset. That is what ',strict' asks for; a tier without it would have taken a crash-consistent snapshot instead and reported it."; exit 3 ;;
            esac
            # NOT frozen here. Deferred to quiesce_freeze_pending, which runs
            # immediately before the snapshot -- see the window note below.
            QUIESCE_PENDING_VMS+=("$id")
            log 2 "Quiesce: VM $id will be frozen just before the snapshot"
            ;;
        lxc)
            # A flush, not a freeze -- nothing is registered for thawing because
            # nothing is held. Weaker than a freeze by design (see the block
            # comment above), but it is what -q promises for a container, and a
            # flush that did not happen is still a promise not kept.
            #
            # Done HERE, in the slow pass, precisely because it is the slow part:
            # measured 16 s for one container on site-a pve1.
            if quiesce_do_freeze "$id" lxc; then
                log 1 "Quiesce: flushed container $id (pct exec sync) -- ZFS cannot be frozen, so this is a flush, not a freeze"
            else
                log 0 "Quiesce: 'pct exec $id -- sync' failed, so the container's dirty pages were never pushed into ZFS."
                quiesce_degrade_gate "" "the flush of container $id failed" && return 1
                log 0 "Quiesce: refusing -- NOTHING was snapshotted for this dataset. That is what ',strict' asks for; a tier without it would have taken a crash-consistent snapshot instead and reported it."
                exit 3
            fi
            ;;
    esac
    return 0
}

# ------------------------------------------------------------------------------
# THE FREEZE WINDOW IS A DEADLINE, NOT A SEQUENCE (REV-20260801-024)
#
# Measured on site-a pve1, 2026-08-01: VM 106 (ostype win10) frozen at
# 18:21:21, snapshot at 18:21:39 -- EIGHTEEN SECONDS, of which 16 were one
# `pct exec 101 -- sync`. VSS hard-limits a Windows freeze to ~10 s and releases
# it on its own; the guest agent says so out loud ("couldn't hold writes:
# fsfreeze is limited up to 10 seconds"). So the snapshot was almost certainly
# taken after the guest had already thawed itself, and every check in the code
# reported success, because the freeze DID take -- it just was not still in
# force when it mattered.
#
# A successful fsfreeze-freeze is therefore not evidence of anything by the time
# `zfs snapshot` runs. Three things follow, and all three are needed:
#
#   1. ORDER. Everything slow and non-freezing happens first (quiesce_prepare
#      above flushes containers and merely REMEMBERS which VMs to freeze). VMs
#      are frozen only immediately before the snapshot.
#   2. RE-CHECK. Every VM is asked again, right before `zfs snapshot`, whether
#      it is still frozen. Not frozen, or unreadable, aborts before the snapshot.
#   3. DEADLINE. The elapsed time from the first freeze is measured and logged,
#      and exceeding the budget is a FAILURE, not a warning -- a proxy for the
#      cases the re-check cannot see, and the only guard for a guest whose agent
#      cheerfully reports "frozen" it can no longer honour.
#
# The budget is deliberately well under the ~10 s VSS limit, and deliberately
# tunable: a host with several slow-to-freeze Windows guests in ONE job can
# exceed it legitimately, and the right answer there is a smaller job or a
# considered override, not a silently longer window.
QUIESCE_MAX_WINDOW="${QUIESCE_MAX_WINDOW:-5}"
QUIESCE_FREEZE_EPOCH=0

# Pass 2. Freezes every VM quiesce_prepare deferred. Refusals leave whatever is
# already frozen to the caller's EXIT trap, which is why the trap is installed
# before any of this runs.
# W5 (audit 2026-12-04): THE LOCAL DEADMAN. The EXIT trap thaws on every exit bash
# itself sees -- not on `kill -9`, not on the OOM killer. The pull path has a detached
# deadman on the source host (REMOTE QUIESCE below); this is the same idea for a freeze on
# THIS host. Armed before the first freeze, it watches this run's process and thaws every
# VM the state file lists when the process is gone, or after QUIESCE_LOCAL_DEADMAN seconds
# (a run stopped, not killed). The state file is written BEFORE each freeze (a thaw of a
# guest that is not frozen changes nothing) and rewritten by quiesce_thaw_all; once nothing
# is left frozen the file is removed and the deadman stopped. setsid when available, so a
# process-group kill does not take the deadman with the run. QUIESCE_LOCAL_DEADMAN=0 turns
# it off (test/quiesce does, outside its own W5 case, so a stray deadman cannot thaw
# through a later case's stub).
QUIESCE_LOCAL_DEADMAN="${QUIESCE_LOCAL_DEADMAN:-120}"
QUIESCE_LOCAL_STATE=""
QUIESCE_LOCAL_DEADMAN_PID=""
quiesce_local_deadman_arm() {
    case "$QUIESCE_LOCAL_DEADMAN" in ''|*[!0-9]*|0) return 0 ;; esac
    [ -n "$QUIESCE_LOCAL_DEADMAN_PID" ] && kill -0 "$QUIESCE_LOCAL_DEADMAN_PID" 2>/dev/null && return 0
    QUIESCE_LOCAL_STATE=$(mktemp "${TMPDIR:-/tmp}/zfs-quiesce-frozen.XXXXXX" 2>/dev/null) || {
        QUIESCE_LOCAL_STATE=""
        log 0 "Quiesce: could not create the deadman's state file -- a run killed with -9 inside the freeze window would leave the guest frozen (the EXIT trap still thaws on every ordinary exit)"
        return 1
    }
    local launch=()
    command -v setsid >/dev/null 2>&1 && launch=(setsid)
    "${launch[@]}" bash -c '
        p=$1 f=$2 max=$3 via=$4 helper=$5 t=0
        while kill -0 "$p" 2>/dev/null && [ -e "$f" ] && [ "$t" -lt "$max" ]; do sleep 1; t=$((t + 1)); done
        [ -e "$f" ] || exit 0
        why="the backup run (pid $p) vanished inside the freeze window"
        kill -0 "$p" 2>/dev/null && why="the freeze outlived ${max}s"
        while IFS= read -r id; do
            [ -n "$id" ] || continue
            if [ "$via" = helper ]; then sudo -n "$helper" thaw "$id"; else qm guest cmd "$id" fsfreeze-thaw; fi >/dev/null 2>&1 \
                && logger -t zfs-quiesce "DEADMAN: thawed VM $id -- $why" \
                || logger -t zfs-quiesce "DEADMAN: thaw of VM $id FAILED -- $why; thaw it by hand: qm guest cmd $id fsfreeze-thaw"
        done < "$f"
        rm -f "$f"
    ' _ "$$" "$QUIESCE_LOCAL_STATE" "$QUIESCE_LOCAL_DEADMAN" "$QUIESCE_VIA" "$QUIESCE_HELPER" >/dev/null 2>&1 </dev/null &
    QUIESCE_LOCAL_DEADMAN_PID=$!
    return 0
}
# Rewrites the state file to the VMs still frozen; with none left, removes it and stops
# the deadman. Called by quiesce_thaw_all.
quiesce_local_deadman_sync() {
    [ -n "$QUIESCE_LOCAL_STATE" ] || return 0
    local entry
    if [ "${#QUIESCE_FROZEN[@]}" -eq 0 ]; then
        rm -f "$QUIESCE_LOCAL_STATE"
        [ -n "$QUIESCE_LOCAL_DEADMAN_PID" ] && kill "$QUIESCE_LOCAL_DEADMAN_PID" 2>/dev/null
        QUIESCE_LOCAL_STATE="" QUIESCE_LOCAL_DEADMAN_PID=""
        return 0
    fi
    for entry in "${QUIESCE_FROZEN[@]}"; do printf '%s\n' "${entry#qemu:}"; done > "$QUIESCE_LOCAL_STATE.new" \
        && mv -f "$QUIESCE_LOCAL_STATE.new" "$QUIESCE_LOCAL_STATE"
}

quiesce_freeze_pending() {
    local id
    [ "${#QUIESCE_PENDING_VMS[@]}" -eq 0 ] && return 0
    quiesce_local_deadman_arm || :
    for id in "${QUIESCE_PENDING_VMS[@]}"; do
        [ -n "$QUIESCE_LOCAL_STATE" ] && printf '%s\n' "$id" >> "$QUIESCE_LOCAL_STATE"
        if quiesce_do_freeze "$id" qemu; then
            # The clock starts when the FIRST guest is actually frozen, not when
            # we start asking. Measured on pve1: `fsfreeze-freeze` on a Windows
            # guest takes ~4 s to return, all of it VSS preparing to freeze --
            # the guest is not frozen during it, and VSS's own ~10 s timer does
            # not start until the freeze engages. Counting that preparation
            # against the budget put a perfectly healthy production job at
            # "window 5s (budget 5s)", one second from failing for no reason.
            [ "$QUIESCE_FREEZE_EPOCH" -eq 0 ] && QUIESCE_FREEZE_EPOCH=$(date +%s)
            QUIESCE_FROZEN+=("qemu:$id")
            log 1 "Quiesce: froze VM $id via qemu-guest-agent"
        else
            # A-W1 (audit 2026-12-04): a freeze that RETURNED an error (a timeout while a
            # slow VSS engaged) can still leave the guest frozen, and only guests on
            # QUIESCE_FROZEN are thawed later. The guest was not frozen when this run
            # started (checked in quiesce_prepare), so a freeze here is ours: thaw it now,
            # best effort -- a thaw of a guest that is not frozen changes nothing.
            quiesce_do_thaw "$id" || log 1 "Quiesce: thaw of VM $id after its failed freeze did not succeed (it was most likely never frozen)"
            # Guests frozen earlier in this same loop are still frozen here, so
            # the gate thaws before it agrees to anything.
            log 0 "Quiesce: VM $id did not respond to fsfreeze-freeze (agent missing, disabled or busy) -- -q asked for a frozen snapshot and this would not be one."
            quiesce_degrade_gate "" "VM $id did not respond to fsfreeze-freeze (agent missing, disabled or busy)" && return 1
            log 0 "Quiesce: refusing -- NOTHING was snapshotted for this dataset. That is what ',strict' asks for; a tier without it would have taken a crash-consistent snapshot instead and reported it."
            exit 3
        fi
    done
    QUIESCE_PENDING_VMS=()
    return 0
}

# Pass 3, and the whole point of the exercise: is the promise still true NOW?
# Returns non-zero and says why; the caller must not snapshot on a failure.
quiesce_still_frozen() {   # [context label]
    local what="${1:-}" entry gid line frozen elapsed=0
    [ "${#QUIESCE_FROZEN[@]}" -eq 0 ] && return 0

    for entry in "${QUIESCE_FROZEN[@]}"; do
        case "$entry" in qemu:*) gid="${entry#qemu:}" ;; *) continue ;; esac
        if ! line=$(quiesce_guest_status "$gid"); then
            log 0 "Quiesce: could not re-read the state of VM $gid immediately before the snapshot, so whether it is still frozen is unknown. Refusing."
            return 1
        fi
        frozen=$(quiesce_field "$line" frozen)
        if [ "$frozen" != yes ]; then
            log 0 "Quiesce: VM $gid is no longer frozen (fsfreeze-status: $frozen) at the moment of the snapshot. A Windows guest releases a VSS freeze after about 10 seconds on its own, so this snapshot would be crash-consistent while claiming otherwise. Refusing."
            return 1
        fi
    done

    # After the per-guest checks, not before: the checks themselves cost time,
    # and the number that matters is the one at the snapshot boundary.
    [ "$QUIESCE_FREEZE_EPOCH" -gt 0 ] && elapsed=$(( $(date +%s) - QUIESCE_FREEZE_EPOCH ))
    if [ "$elapsed" -gt "$QUIESCE_MAX_WINDOW" ]; then
        log 0 "Quiesce: the freeze window is ${elapsed}s, over the ${QUIESCE_MAX_WINDOW}s budget, and a Windows guest drops a VSS freeze at about 10s regardless of what fsfreeze-status says. Refusing rather than snapshotting on a freeze that may already be gone. Raise QUIESCE_MAX_WINDOW only if you know the guests involved can hold it."
        return 1
    fi
    log 1 "Quiesce: freeze window ${elapsed}s (budget ${QUIESCE_MAX_WINDOW}s), ${#QUIESCE_FROZEN[@]} VM(s) confirmed still frozen${what:+ before $what}"
    return 0
}

# Which datasets to look for guests in. A RECURSIVE job names a PARENT --
# pve1's hourly job is `snapsend.sh -r rpool/data`, one line covering every VM on
# the pool -- and a parent's name matches no guest-disk pattern at all. Deriving
# guests from the argument alone therefore quiesced NOTHING on exactly the jobs
# that cover the most machines, while logging "not a Proxmox guest disk" and
# reporting success: a config that promised consistency and silently delivered
# none. So under -r the dataset is expanded to its children first.
#
# Only the NAMES are expanded. The snapshot itself stays a single recursive
# `zfs snapshot -r parent@snap`, which is already atomic across the whole tree.
quiesce_scope() {
    local ds="$1" recursive="${2:-0}"
    if [ "$recursive" -eq 1 ]; then
        zfs list -H -o name -r "$ds" 2>/dev/null
    else
        printf '%s\n' "$ds"
    fi
}

# Thaws everything this run froze, in reverse order, and empties the list so a
# second call is harmless -- the EXIT trap fires even after an explicit thaw.
# Every failure is shouted at log level 0: a guest that will not thaw is the one
# outcome here that is worse than no quiescing at all.
# Snapshots THIS invocation created inside the freeze window, in creation order.
#
# REV-20260802-030. A multi-pool job is N separate `zfs snapshot` commands and
# the boundary can fail between them, so the run can end having created pool A's
# snapshot and refused pool B's. Keeping A was defensible for A -- it was taken
# while the freeze held -- and wrong for the SET, which is what everything
# downstream actually reads:
#
#   * snapsend -e picks src_snaps[-1], the NEWEST matching the prefix. A later
#     tier job would ship pool A at time T and pool B at T-1 as though both were
#     the current tier, silently;
#   * check-snap-age.sh compares the newest snapshot per dataset against a
#     threshold, so ONE missed interval on pool B stays inside the warn window
#     and nothing says "this set is partial";
#   * count-based retention gives the orphan a slot in pool A's ladder that has
#     no counterpart anywhere.
#
# So the set is removed rather than explained. The alternative -- marking
# incomplete sets and teaching every send, base-selection, prune and monitor
# path to ignore them -- is a great deal of machinery for a state that should
# not outlive the run that made it.
declare -a QUIESCE_CREATED=()

# Destroys exactly what this run created, and nothing else: names are recorded
# as they are created, never derived, so a pre-existing snapshot can never be
# matched by accident. Returns non-zero if any survivor could not be removed,
# leaving those in QUIESCE_CREATED for the caller to name.
quiesce_destroy_created() {   # <recursive flag, "" or -r>
    local rflag="$1" s left=() rc=0
    [ "${#QUIESCE_CREATED[@]}" -eq 0 ] && return 0
    for s in "${QUIESCE_CREATED[@]}"; do
        # shellcheck disable=SC2086
        if zfs destroy $rflag "$s" 2>/dev/null; then
            log 1 "Quiesce: removed $s -- it belonged to a set that was never completed"
        else
            left+=("$s"); rc=1
        fi
    done
    QUIESCE_CREATED=("${left[@]}")
    return "$rc"
}

# The one exit for "this set will never be completed". ONE outcome reaches the
# operator, which is the whole point of REV-20260802-030's UX criterion:
#
#   nothing committed, rollback complete   -> the caller's own code (3 for a
#                                             failed boundary, 1 for a failed
#                                             `zfs snapshot`), so WHY is not
#                                             lost when the state is stated
#   rollback INCOMPLETE, these remain      -> exit 7, named individually, and it
#                                             outranks the reason because the
#                                             state now needs a human
#
# Thaw happens either way and last: a guest left frozen is an outage, and it
# must not depend on whether the cleanup worked.
# ------------------------------------------------------------------------------
# DEGRADE -- what happens when the freeze does not happen
#
# OWNER DIRECTION, 2026-08-27: "chce, zeby snapshots sie tworzyly domyslnie
# pomimo porazki flush buffers." The DEFAULT is now to take the snapshot.
#
# It used to be the opposite, and the reasoning for that is still sound as far as
# it goes: a caller who asked for application consistency and silently received
# crash consistency is worse off than one whose job failed loudly, because only
# the second one finds out (REV-20260730-006 section 2).
#
# What it cost was MEASURED, not imagined. On pve9/pve1/pve2 (2026-08-25) the
# `prod` profile produced NOTHING for three of its four tiers, because a
# delegated account could not reach the guests and every tier that asks for -q
# refused rather than snapshot. For an hourly tier that is one interval out of
# twenty-four. For daily, weekly and monthly it is the durable artifact -- the
# copy that was supposed to still be there next week, next month, next year.
#
# So the owner weighed the two and inverted the default: a crash-consistent copy
# that EXISTS beats an application-consistent one that does not, PROVIDED it says
# what it is. The silent fallback this engine has always refused is still refused
# -- silence was the objection, not the fallback. It is said three ways, and all
# three are still required:
#
#   1. the snapshot NAME carries `_crash_`, so the fact survives the run, the
#      log, the host it was taken on, and the six months before anyone reads it;
#   2. the run exits 8, not 0, so cron's notifier fires;
#   3. the log says which quiesce failed and why.
#
# THE WAY BACK IS `,strict`, per tier, and it restores the old behaviour exactly:
# no snapshot, and the run fails. It exists because "no snapshot" is the right
# answer for a dataset whose whole point is that a crash-consistent copy of it is
# useless -- a database whose restore procedure begins by discarding one.
#
# `,degrade` is still accepted and now asks for what it would get anyway. Kept
# deliberately rather than removed: `profiles/prod.conf` and every crontab this
# fleet has generated since 2026-08-26 carry it, and a qualifier that started
# erroring would turn an hourly `git pull` into an estate-wide outage. It also
# still documents intent, which is worth something on a line an operator reads.
#
# WHAT DEGRADING DOES NOT EXCUSE -- unchanged, and none of it is affected by
# which way the default points:
#   * a THAW that did not take -- a guest left frozen is an outage, and an outage
#     is not improved by taking a snapshot afterwards;
#   * a foreign freeze found already in place -- somebody else's window is not
#     ours to end;
#   * a ROLLBACK that could not remove this run's own snapshots -- degrading on
#     top of a half-finished quiesced set would leave two overlapping answers to
#     "what is the current tier snapshot", which is REV-20260802-030 again.
# Each of those stays fatal, with or without any qualifier.
QUIESCE_DEGRADE="${QUIESCE_DEGRADE:-1}"
QUIESCE_DEGRADED=0

# The ONE parser, so `-q` means the same thing in snapsend.sh and snapget.sh.
# Sets QUIESCE_MODE (the bare mode every function below expects) and
# QUIESCE_DEGRADE. Prints its own message and returns 1 on anything it does not
# accept -- a qualifier that is quietly ignored is a promise quietly dropped.
quiesce_parse_mode() {   # <raw -q value>
    # TWO statements on purpose. `local raw="$1" mode="$raw"` does NOT work:
    # bash expands every word on the line before the builtin assigns any of
    # them, so `mode` would come out EMPTY and every bare mode -- `auto`, the
    # one production uses -- would be rejected as unknown. Measured here, not
    # reasoned about, because it fails silently in the safe-looking direction.
    local raw="$1" qual="" deg mode skip=""
    # #P11/#D13: ',skip=ID[:ID...]' is the LAST part and is taken off first; what is left keeps
    # the grammar below unchanged. IDs are Proxmox guest numbers, nothing else.
    case "$raw" in
        *,skip=*)
            skip="${raw##*,skip=}"
            raw="${raw%,skip=*}"
            case ":$skip:" in
                *::*|*[!0-9:]*) echo "Error: -q '$1' -- 'skip=' takes guest numbers separated by ':', e.g. skip=106:101." >&2; return 1 ;;
            esac
            case "$raw" in *skip=*|no|no,*) echo "Error: -q '$1' -- one 'skip=' list, last, after a mode that freezes." >&2; return 1 ;; esac
            # B38 F2: canonical numbers -- 'skip=0106' is VM 106, the name guest_id reads.
            # B38 F4: leading zeros go as text, never by arithmetic (which wraps at 2^64 onto
            # another guest); what is left must be a Proxmox VMID, ^[1-9][0-9]{2,8}$
            # (PVE::JSONSchema pve_verify_vmid), or the whole -q is refused.
            local _id _n=""
            for _id in ${skip//:/ }; do
                _id="${_id#"${_id%%[!0]*}"}"
                [[ "$_id" =~ ^[1-9][0-9]{2,8}$ ]] || { echo "Error: -q '$1' -- 'skip=' takes Proxmox guest numbers (100..999999999)." >&2; return 1; }
                _n="$_n $_id"
            done
            skip="$_n " ;;
        *skip=*) echo "Error: -q '$1' -- 'skip=' comes after the mode, e.g. auto,degrade,skip=106." >&2; return 1 ;;
    esac
    mode="$raw"
    case "$raw" in
        *,*)
            mode="${raw%%,*}"
            qual="${raw#*,}"
            # Exactly one qualifier, spelled exactly one way. `,strict,strict`
            # and `,Strict` land here too, which is the point: a typo in the one
            # field that decides fail-open against fail-closed must not be read
            # as the permissive half of itself.
            case "$qual" in
                degrade|strict) ;;
                *) echo "Error: -q '$raw' -- ',$qual' is not a qualifier. There are two, and each may appear at most once: ',strict' takes NO snapshot when the freeze fails, and ',degrade' takes a crash-consistent one -- which is the default since 2026-08-27, so writing it changes nothing." >&2; return 1 ;;
            esac ;;
    esac
    # The default, and the whole of the 2026-08-27 change: a failed freeze
    # degrades unless the tier said `,strict`. The `no` check below reads `qual`
    # -- what was WRITTEN -- and not `deg`: with the default at 1 a bare `no`
    # would otherwise be indistinguishable from `no,degrade` and be rejected,
    # and `no` is snapsend/snapget's built-in -q value, so that would have
    # refused every run in the fleet.
    deg=1
    [ "$qual" = strict ] && deg=0
    case "$mode" in
        agent|sync|auto) ;;
        no)
            if [ -n "$qual" ]; then
                echo "Error: -q 'no,$qual' -- ',$qual' says what to do when a freeze FAILS, and 'no' never freezes, so the pair asks for nothing. Either name the mode you want quiesced, or drop -q entirely." >&2
                return 1
            fi
            # Nothing is ever frozen, so nothing can fail to freeze. Pinned to 0
            # rather than left at the default so no later reader of
            # QUIESCE_DEGRADE can conclude that an un-quiesced run degraded.
            deg=0 ;;
        fs) echo "Error: -q fs is gone -- ZFS does not implement FIFREEZE, so no ZFS mountpoint can be frozen from the host (measured). Use -q sync for containers, which flushes them instead." >&2; return 1 ;;
        *) echo "Error: -q '$raw' -- expected no, agent, sync or auto, each optionally with ',strict' or ',degrade'." >&2; return 1 ;;
    esac
    QUIESCE_MODE="$mode"
    QUIESCE_DEGRADE="$deg"
    QUIESCE_SKIP="$skip"
    return 0
}

# #P11/#D13 (2026-12-20): a guest on the skip list (-q MODE[,QUAL],skip=ID[:ID...], from the
# section's quiesce_skip) is not frozen; the rest of the tree is, and the snapshot is taken as
# usual. That guest's disks are crash-consistent in it -- the operator chose it, so the run is
# neither degraded nor renamed '_crash_'.
quiesce_skipped() {   # <guest id> -> 0 when it is on QUIESCE_SKIP
    case " ${QUIESCE_SKIP:-} " in *" $1 "*) return 0 ;; esac
    return 1
}
# Local runs (snapsend): 1 when the job HAS a skip list and every guest disk in its scope is on
# it -- then there is nothing to freeze and no privilege is needed (B38 adversarial pass: a
# delegated account without the helper degraded such a job). A listing that fails says 0: the
# ordinary path below refuses it as before.
quiesce_all_skipped() {   # <recursive 0|1> <dataset>...
    local rec="$1" ds d l g qs="${QUIESCE_SKIP:-}"; shift
    [ -n "${qs// /}" ] || return 1
    for ds in "$@"; do
        l=$(quiesce_scope "$ds" "$rec") || return 1
        while IFS= read -r d; do
            g=$(quiesce_guest_id "$d") || continue
            quiesce_skipped "$g" || return 1
        done <<< "$l"
    done
    return 0
}

# The ONE name builder, so PUSH and PULL cannot drift. The marker goes between
# the family and the timestamp -- `automated_daily_crash_2026-08-26_20-50-40` --
# and that position is load-bearing in three places that were checked in the
# frozen scripts rather than assumed:
#
#   * delsnaps.sh matches a family with a PREFIX comparison, so the degraded
#     snapshot still belongs to `automated_daily` and is still pruned by that
#     tier's retention;
#   * delsnaps.sh orders candidates with `zfs list -s creation`, by creation
#     time and not lexically, so an insert before the timestamp reorders nothing;
#   * check-snap-age.sh uses the same prefix match, so the monitor still sees a
#     fresh snapshot for the family and stays green.
#
# The last one is a DELIBERATE division of labour, not an oversight: the age
# monitor answers "is there a recent snapshot" -- there is -- while the fact that
# it is crash-consistent is reported by the run's own exit status and mail. An
# age monitor that flagged it would re-report the same degradation every 15
# minutes for the snapshot's whole life, which is the alert flood this estate
# already measured once and removed.
#
# Fixed, not configurable: these snapshots travel between hosts (pvesr, and the
# collector pulling from its sources), so a per-host name would mean different
# things depending on where you were standing. The only reader is a human.
quiesce_crash_message() {   # <message prefix> -> the prefix with the crash marker
    local m="$1"
    while [ "${m%_}" != "$m" ]; do m="${m%_}"; done
    [ -n "$m" ] || { printf '%s' 'crash_'; return 0; }
    printf '%s' "${m}_crash_"
}

# Called at every point the local path would otherwise refuse. Returns 0 only
# when the run is left in a state a crash-consistent set may safely be taken
# from: nothing of this run's own still on disk, and nothing still frozen.
#
# Returning 1 means the caller must do exactly what it did before -- refuse.
quiesce_degrade_gate() {   # <recursive flag> <reason> -> 0 = the caller must degrade
    local rflag="$1" reason="$2" ok=1 s
    [ "${QUIESCE_DEGRADE:-0}" -eq 1 ] || return 1

    # Roll back first. Anything this run created was made inside a freeze that
    # has now failed somewhere, so it belongs to a set that will never be
    # completed -- the same reasoning quiesce_abandon_set exists for. The only
    # difference is that this one does not exit.
    if ! quiesce_destroy_created "$rflag"; then
        ok=0
        log 0 "Quiesce: cannot degrade -- ROLLBACK INCOMPLETE. These snapshots were created by this run and could NOT be removed, and a crash-consistent set on top of a half-finished quiesced one would leave two overlapping answers to what the current tier snapshot is:"
        for s in "${QUIESCE_CREATED[@]}"; do
            log 0 "Quiesce:   $s   (remove with: zfs destroy $rflag $s)"
        done
    fi
    # Thaw ALWAYS, and before deciding anything: a guest left frozen is an
    # outage, and it must not depend on whether the cleanup worked.
    quiesce_thaw_all || ok=0
    if [ "$ok" -ne 1 ]; then
        log 0 "Quiesce: NOT degrading -- this run left state behind (named above). Degrading covers a failed FREEZE, never a failed CLEANUP, and that is true whether it was asked for or is simply the default. Refusing, exactly as ',strict' would."
        return 1
    fi
    QUIESCE_DEGRADED=1
    log 0 "Quiesce: $reason -- DEGRADING (the default since 2026-08-27; name ',strict' on this tier to refuse instead): nothing is frozen, nothing of this run is left on disk, and the snapshots about to be taken will be crash-consistent, with '_crash_' in their names and a non-zero exit status."
    return 0
}

quiesce_abandon_set() {   # <recursive flag> <exit code when the rollback is clean>
    local rflag="$1" rc="${2:-3}" s
    if quiesce_destroy_created "$rflag"; then
        log 0 "Quiesce: nothing committed -- every snapshot this run created has been removed"
    else
        rc=7
        log 0 "Quiesce: ROLLBACK INCOMPLETE. These snapshots were created by this run and could NOT be removed; they are part of a set that was never completed, and something downstream will treat them as ordinary snapshots until they are dealt with:"
        for s in "${QUIESCE_CREATED[@]}"; do
            log 0 "Quiesce:   $s   (remove with: zfs destroy $rflag $s)"
        done
    fi
    quiesce_thaw_all || :
    exit "$rc"
}

# Set when a thaw did not take. The caller must fail the run on it
# (REV-20260801-023): a guest left frozen is an outage, and an outage the job
# reported as a successful backup is an outage nobody goes looking for.
QUIESCE_THAW_FAILED=0

quiesce_thaw_all() {
    local i entry gid left=()
    for (( i=${#QUIESCE_FROZEN[@]}-1; i>=0; i-- )); do
        entry="${QUIESCE_FROZEN[$i]}"
        case "$entry" in
            qemu:*)
                gid="${entry#qemu:}"
                if quiesce_do_thaw "$gid"; then
                    log 1 "Quiesce: thawed VM $gid"
                    continue
                fi
                # One retry before giving up. The common cause of a first failure
                # is an agent still busy with the freeze, and the cost of asking
                # twice is nothing next to leaving a guest frozen.
                if quiesce_do_thaw "$gid"; then
                    log 0 "Quiesce: thawed VM $gid on the second attempt -- the first thaw failed, which is worth knowing"
                    continue
                fi
                QUIESCE_THAW_FAILED=1
                # KEPT, not dropped: this is the recovery state. The EXIT trap
                # calls this function again after an explicit mid-run call, so
                # keeping the id here IS the retry, and an emptied list would be
                # this run forgetting the one thing it must not forget.
                left+=("$entry")
                log 0 "Quiesce: FAILED TO THAW VM $gid -- that guest is still frozen and needs manual 'qm guest cmd $gid fsfreeze-thaw'"
                ;;
        esac
    done
    QUIESCE_FROZEN=("${left[@]}")
    quiesce_local_deadman_sync
    QUIESCE_HANDLED=()
    QUIESCE_PENDING_VMS=()
    QUIESCE_FREEZE_EPOCH=0
    [ "$QUIESCE_THAW_FAILED" -eq 1 ] && return 1
    return 0
}

###############################################################################
# REMOTE QUIESCE -- the pull (snapget.sh) half of -q
###############################################################################
# Everything above freezes guests on THIS host. snapget.sh pulls: the guest
# lives on the REMOTE source, so the freeze, the snapshot and the thaw all have
# to happen over there. That is not "the same code with ssh in front of it",
# for two reasons that drove this whole design:
#
# 1. THE THAW MUST SURVIVE LOSING THE CONNECTION. Locally, an EXIT trap is
#    enough: the process that froze is the process that thaws. Over ssh it is
#    not -- a dropped link, a killed local job or a rebooted collector would
#    leave a PRODUCTION GUEST FROZEN, which is an outage, and strictly worse
#    than never having quiesced at all. So the freeze/snapshot/thaw sequence
#    runs ENTIRELY INSIDE ONE remote invocation, which carries its own EXIT
#    trap AND a setsid-detached deadman timer that thaws unconditionally if
#    the main path never gets there. The deadman's output is fully redirected:
#    a background process still holding the ssh channel's stdout would make
#    every quiesced run hang until it expired.
#
# 2. IT ALSO MAKES THE FREEZE WINDOW SHORTER. A frozen guest blocks writes, so
#    the window must contain only `zfs snapshot`. Doing it in one remote script
#    keeps network latency out of the window entirely, instead of paying a
#    round-trip per freeze, per snapshot and per thaw.
#
# PRIVILEGES -- measured, not assumed (pve1 192.168.11.11, 2026-07-30):
# `qm`/`pct` need root. A delegated pull account (the `--as=delegated` default,
# which is the whole point of the pairing model) cannot use them: it cannot
# even READ /etc/pve/qemu-server/<id>.conf, which is 0640 root:www-data, and
# `qm guest cmd` as a non-root user dies with "Unable to load access control
# list" because it cannot reach the PVE cluster IPC. Verified with a real
# throwaway account, not inferred from the mode bits.
#
# So remote quiesce needs either root (`--pair --as=root`) or the narrow helper:
# `deploy.sh --join <package> --allow-quiesce` on the SOURCE host installs
# zfs-quiesce-helper plus a sudo rule for that one script, scoped to the guests
# whose disks live under the datasets already delegated. Deliberately opt-in and
# decided locally: whoever can freeze can cause an outage by never thawing, and
# the thaw here is performed by a script the COLLECTOR streams. This function
# picks the route once, up front (QVIA), and does NOT
# silently fall back to a crash-consistent snapshot when the privileges are
# missing: it reports the specific reason and fails, because someone who asked
# for -q and quietly got crash-consistent is exactly the outcome the local
# quiesce path already refuses to produce.
#
# The remote script below is a CONSTANT. Every dataset/snapshot name reaches it
# as a positional PARAMETER (printf %q on the way out), never interpolated into
# the code it runs -- the project's "treat dataset and remote values as data,
# never execute them" rule. It deliberately re-implements the guest-detection
# logic above instead of sourcing this library: the peer may be on a different
# revision of the repo, and for a delegated account /root/scripts is unreadable
# anyway. Same reasoning as update-control.sh's duplicated state helpers.
#
# Exit codes: 0 ok, 3 insufficient privileges, 4 the atomic snapshot failed
# (guests were thawed either way), 1 anything else.
read -r -d '' ZFS_REMOTE_QUIESCE_SCRIPT <<'REMOTE_QUIESCE_EOF'
set -u
mode=$1; deadman=$2; rflag=$3; qwindow=$4; shift 4
qskip=${QSKIP:-}   # #P11/#D13: guest numbers not to freeze, " 106 101 "; set by quiesce_remote_run
nscope=$1; shift
scopes=(); i=0
while [ "$i" -lt "$nscope" ]; do scopes+=("$1"); shift; i=$((i+1)); done
nsnap=$1; shift
snaps=(); i=0
while [ "$i" -lt "$nsnap" ]; do snaps+=("$1"); shift; i=$((i+1)); done

# Two ways to reach a guest, decided ONCE here:
#
#   direct  -- we are root on the source: qm/pct straight up, as before.
#   helper  -- we are a delegated account: everything goes through
#              zfs-quiesce-helper, installed by `deploy.sh --join
#              --allow-quiesce`. That script is the only thing this account may
#              run as root, and it accepts guest ids, never commands.
#
# Privilege probe FIRST, before anything is frozen: a run that cannot thaw must
# never start freezing. `sudo -n` so a missing rule fails immediately instead of
# blocking on a password prompt that nothing will ever answer.
QHELPER=/usr/local/sbin/zfs-quiesce-helper
guest_id() {
    local leaf=${1##*/}
    case "$leaf" in
        vm-*-disk-*|subvol-*-disk-*)
            leaf=${leaf#vm-}; leaf=${leaf#subvol-}
            printf '%s' "${leaf%%-disk-*}" ;;
        *) return 1 ;;
    esac
}
# U188 (lab pve11, 2026-11-11): only a scope that names a guest disk can freeze anything
# (prep_one below skips every other one). Without one there is nothing to freeze, so no
# privilege, no setsid and no deadman are needed -- before this, a delegated account
# without the helper refused here (rc 3) and every quiesced tier of a plain dataset
# degraded to a '_crash_' set with rc 8, every night.
any_guest=0
# #P11/#D13: a guest on the skip list is not one to freeze -- a scope of skipped guests only
# needs no privilege either.
for _s in "${scopes[@]}"; do
    _g=$(guest_id "$_s") || continue
    case " $qskip " in *" $_g "*) continue ;; esac
    any_guest=1; break
done
if [ "$any_guest" -eq 0 ]; then
    QVIA=none
    echo "QLOG no guest disk in scope -- nothing to freeze"
elif [ "$(id -u)" = "0" ]; then
    QVIA=direct
    if ! qm list >/dev/null 2>&1 && ! pct list >/dev/null 2>&1; then
        echo "QERR running as root on the source host but neither qm nor pct works here -- is this a Proxmox host?" >&2
        exit 3
    fi
elif [ -x "$QHELPER" ] && sudo -n "$QHELPER" status >/dev/null 2>&1; then
    QVIA=helper
else
    echo "QERR this account cannot quiesce guests on the source host: it is not root, and $QHELPER is not usable through sudo. Re-pair with --as=root, or on the SOURCE host run: deploy.sh --join <package> --allow-quiesce" >&2
    exit 3
fi

# EVERY `return` below carries its status EXPLICITLY. `return` with no operand
# is NOT equivalent here, and the difference is a silent data-loss bug rather
# than a style point: thaw_all runs from the EXIT trap, and in a trap handler
# bash resolves a bare `return` against the status the shell was exiting with,
# not against the last command in the function. So `sudo ...; return` reported a
# FAILED thaw as success -- the id was dropped from the recovery list, the state
# file was deleted, the deadman was killed, and the run exited 0 with a
# PRODUCTION GUEST LEFT FROZEN. Exactly the failure REV-20260730-006 F3 was
# about, reintroduced through the refactor that fixed it.
#
# Measured 2026-07-31 on real hosts: bash 5.1.4 (Debian 11 / PVE 7) reproduces
# it, bash 5.3.9 does not. The dev box runs 5.3, so no local suite could ever
# have caught this -- only running it on the actual host did. test/quiesce
# therefore guards it statically instead (no bare `return` in this script).
#
# One line, one format, whichever way we got it:
#   id=<n> kind=qemu|lxc|absent running=yes|no frozen=yes|no|unknown
gq_status() {
    if [ "$QVIA" = helper ]; then
        sudo -n "$QHELPER" status "$1" 2>/dev/null
        return $?
    fi
    local id="$1" kind st running=no frozen=unknown
    if   [ -f "/etc/pve/qemu-server/$id.conf" ]; then kind=qemu
    elif [ -f "/etc/pve/lxc/$id.conf" ];        then kind=lxc
    else echo "id=$id kind=absent running=no frozen=unknown"; return 0; fi
    case "$kind" in
        qemu) st=$(qm  status "$id" 2>/dev/null) ;;
        lxc)  st=$(pct status "$id" 2>/dev/null) ;;
    esac
    case "$st" in *running*) running=yes ;; esac
    if [ "$kind" = qemu ] && [ "$running" = yes ]; then
        case "$(qm guest cmd "$id" fsfreeze-status 2>/dev/null)" in
            *frozen*) frozen=yes ;;
            *thawed*) frozen=no  ;;
        esac
    fi
    echo "id=$id kind=$kind running=$running frozen=$frozen"
}
gq_field() { # gq_field <status-line> <name>
    local rest="${1#*$2=}"
    printf '%s' "${rest%% *}"
}
gq_freeze() {
    if [ "$QVIA" = helper ]; then sudo -n "$QHELPER" freeze "$1" >/dev/null 2>&1; return $?; fi
    case "$2" in
        qemu) qm guest cmd "$1" fsfreeze-freeze >/dev/null 2>&1 ;;
        lxc)  pct exec "$1" -- sync >/dev/null 2>&1 ;;
    esac
}
gq_thaw() {
    if [ "$QVIA" = helper ]; then sudo -n "$QHELPER" thaw "$1" >/dev/null 2>&1; return $?; fi
    qm guest cmd "$1" fsfreeze-thaw >/dev/null 2>&1
}

frozen_file=$(mktemp) || { echo "QERR mktemp failed on the source host" >&2; exit 1; }

# The exact command a human needs if everything automatic has failed. It differs
# by route: a delegated account has no qm, so telling it to run one would be
# useless advice at the worst possible moment.
thaw_hint() {
    if [ "$QVIA" = helper ]; then echo "sudo -n $QHELPER thaw $1"
    else echo "qm guest cmd $1 fsfreeze-thaw"; fi
}

# REV-20260730-006 §4: this used to end with an unconditional `: > $frozen_file`,
# which wiped the state EVEN WHEN THE THAW HAD FAILED. The deadman then saw an
# empty file and did nothing -- the last automatic rescue path disappeared in
# exactly the case it exists for. Only ids that were actually thawed are removed
# now; the rest stay, so the deadman can keep retrying, and the run reports a
# failure instead of a success.
thaw_all() {
    [ -s "$frozen_file" ] || return 0
    local id rc=0 left
    left=$(mktemp "${frozen_file}.XXXXXX") || { echo "QERR mktemp failed while thawing -- leaving the frozen list untouched for the deadman" >&2; return 1; }
    while read -r id; do
        [ -n "$id" ] || continue
        if gq_thaw "$id"; then
            echo "QLOG thawed VM $id"
        else
            printf '%s\n' "$id" >> "$left"
            echo "QERR FAILED TO THAW VM $id -- it is STILL FROZEN. Manual fix on the source host: $(thaw_hint "$id")" >&2
            rc=1
        fi
    done < "$frozen_file"
    # ATOMIC replacement (REV-20260731-007 §2 F3): the deadman may read this
    # file at any moment. A truncate-then-write would give it a window in which
    # the list looks empty, and "empty" is exactly the state that makes it stand
    # down. mktemp put $left in the same directory, so rename cannot cross a
    # filesystem; the copy fallback exists only in case it somehow does.
    mv -f "$left" "$frozen_file" 2>/dev/null || {
        cat "$left" > "$frozen_file" 2>/dev/null; rm -f "$left"
    }
    return "$rc"
}

# Single exit path. Keeps the frozen list on disk whenever a guest is still
# frozen -- that file IS the deadman's mandate, so removing it would be the same
# bug as §4 in another place -- and only stops the deadman once nothing is left
# frozen.
on_exit() {
    local ec=$?
    thaw_all || ec=6
    if [ -s "$frozen_file" ]; then
        echo "QERR guest(s) still frozen; the deadman is left running to keep retrying: $(tr '\n' ' ' < "$frozen_file")" >&2
    else
        rm -f "$frozen_file"
        [ -n "${deadman_pid:-}" ] && kill "$deadman_pid" 2>/dev/null
    fi
    exit "$ec"
}
trap on_exit EXIT

# The deadman. setsid so a SIGHUP from a dying ssh session does not take it
# with us, and every stream redirected so it never holds the ssh channel open.
deadman_pid=""
# REV-20260730-006 §3: this used to warn and carry on freezing when setsid was
# missing. The whole design rests on the thaw surviving a lost connection, so a
# run that cannot arm the deadman must not freeze anything at all -- a warning
# is not a safety net.
if [ "$any_guest" -eq 1 ] && ! command -v setsid >/dev/null 2>&1; then
    echo "QERR setsid is not available on the source host, so the deadman cannot be detached -- refusing to freeze anything. Without it a dropped connection would leave a guest frozen indefinitely." >&2
    exit 3
fi
if [ "$any_guest" -eq 1 ]; then
    # Polls in short steps instead of one long `sleep $deadman`, for a reason
    # found in live testing (pve0->pve1, 2026-07-30): killing the setsid'd
    # wrapper does NOT kill its `sleep` child, so every quiesced run left a
    # stray `sleep 120` behind for the rest of the timeout. Harmless in
    # itself -- the state file is gone by then, so it would have done nothing
    # -- but it is litter, and a stale deadman outliving its run is exactly
    # the kind of thing that becomes a real bug the day an mktemp name gets
    # reused. The state file's EXISTENCE is the "this run is still going"
    # signal: the EXIT trap removes it on every normal path, so the deadman
    # notices within one poll and exits; if the run is SIGKILLed the trap
    # never runs, the file stays, and the deadman thaws exactly as intended.
    setsid bash -c '
        waited=0
        while [ "$waited" -lt "$1" ]; do
            [ -e "$2" ] || exit 0
            sleep 5
            waited=$((waited + 5))
        done
        [ -s "$2" ] || exit 0
        # REV-20260730-006 §4: retry, do not give up after one pass. A thaw can
        # fail because the agent is momentarily busy; one attempt and silence
        # would leave a production guest frozen for good.
        attempt=0
        while [ "$attempt" -lt 12 ] && [ -s "$2" ]; do
            attempt=$((attempt + 1))
            left=$(mktemp "$2.XXXXXX") || break
            while read -r gid; do
                [ -n "$gid" ] || continue
                # Thaw the same way the run froze -- a delegated account has no
                # qm, so a hardcoded qm here would mean the safety net silently
                # does nothing for exactly the accounts that need it.
                if [ "$3" = helper ]; then
                    sudo -n "$4" thaw "$gid" >/dev/null 2>&1 || printf '%s\n' "$gid" >> "$left"
                else
                    qm guest cmd "$gid" fsfreeze-thaw >/dev/null 2>&1 || printf '%s\n' "$gid" >> "$left"
                fi
            done < "$2"
            mv -f "$left" "$2" 2>/dev/null || { cat "$left" > "$2" 2>/dev/null; rm -f "$left"; }
            [ -s "$2" ] || break
            logger -t zfs-quiesce "DEADMAN: thaw attempt $attempt left guest(s) frozen: $(tr "\n" " " < "$2")" 2>/dev/null
            sleep 5
        done
        if [ -s "$2" ]; then
            logger -t zfs-quiesce "DEADMAN: GAVE UP after $attempt attempts -- guest(s) STILL FROZEN: $(tr "\n" " " < "$2") -- manual thaw required" 2>/dev/null
        else
            rm -f "$2"
            logger -t zfs-quiesce "DEADMAN: thawed guest(s) after ${1}s -- the controlling backup run vanished mid-window" 2>/dev/null
        fi
    ' _ "$deadman" "$frozen_file" "$QVIA" "$QHELPER" >/dev/null 2>&1 </dev/null &
    deadman_pid=$!
    # Armed, or we do not proceed: a pid that is already gone is not a safety net.
    if [ -z "$deadman_pid" ] || ! kill -0 "$deadman_pid" 2>/dev/null; then
        echo "QERR the deadman could not be started on the source host -- refusing to freeze anything" >&2
        exit 3
    fi
fi

handled=" "
pending_vms=" "
# PASS 1. Everything slow, and nothing that freezes a VM.
#
# The local path learned this on 2026-08-01 (REV-20260801-024) and this copy
# did not. A container flush measured SIXTEEN SECONDS on site-a pve1, and
# doing it after a VM freeze puts the snapshot outside the ~10 s window VSS is
# willing to hold. Running freeze/snapshot/thaw in ONE invocation kept network
# latency out of the window -- it never kept `pct exec <id> -- sync` out of it.
prep_one() {
    local ds="$1" id info kind running frozen
    id=$(guest_id "$ds") || return 0
    case "$handled" in *" $id "*) return 0 ;; esac
    handled="$handled$id "
    case " $qskip " in *" $id "*)
        echo "QLOG guest $id is on this job's skip list (quiesce_skip) -- not frozen; its disks are crash-consistent in this snapshot"
        return 0 ;;
    esac
    # One status call, whichever way we can reach the guest. Reading
    # /etc/pve/*.conf directly is exactly what a delegated account cannot do
    # (0640 root:www-data), which is why this goes through gq_status.
    # A status that could not be READ is not the same answer as "there is no
    # such guest here", and this copy used to collapse the two: gq_status's exit
    # code was discarded, an empty reply gave an empty `kind`, and the `*` arm
    # below reported "no guest -- skipping" and returned SUCCESS. So a helper
    # that could not answer looked exactly like a host with nothing to freeze,
    # and the run went on to call itself quiesced. The local path has refused
    # this since REV-20260801-023; the remote one did not.
    if ! info=$(gq_status "$id"); then
        echo "QERR could not determine the state of guest $id on the source host (helper or qm/pct did not answer) -- refusing rather than reading an unreadable status as 'no such guest'" >&2
        return 1
    fi
    kind=$(gq_field "$info" kind)
    running=$(gq_field "$info" running)
    frozen=$(gq_field "$info" frozen)
    # Not a failure: there is nothing to quiesce. A dataset whose guest does not
    # live here is a replica, and a stopped guest is not writing.
    case "$kind" in
        qemu|lxc) ;;
        *) echo "QLOG no guest $id on the source host -- skipping"; return 0 ;;
    esac
    [ "$running" = yes ] || { echo "QLOG guest $id is not running -- nothing to freeze"; return 0; }
    # A failure: the operator named a mode this guest cannot honour, so the
    # quiesce they asked for is not going to happen. `auto` cannot land here --
    # it picks the method from the guest kind.
    # RETURN 2, NOT 1, and the difference is the whole point of this block: 2 is
    # the class that `,degrade` must never cover. A mode that cannot ever fit
    # this guest is a config error that will not fix itself, so degrading it
    # would tell the operator their guests are quiesced for as long as the
    # config survives. The local path keeps these fatal by simply not calling
    # the degrade gate; over ssh the only thing that crosses is an exit code, so
    # the CLASS has to be carried in one.
    case "$mode/$kind" in
        agent/lxc) echo "QERR guest $id is a container and cannot be frozen by qemu-guest-agent -- use quiesce=sync or auto" >&2; return 2 ;;
        sync/qemu) echo "QERR guest $id is a VM and 'sync' is the container fallback -- use quiesce=agent or auto" >&2; return 2 ;;
    esac
    case "$kind" in
        qemu)
            # Also class 2. Somebody else's freeze window is not ours to end and
            # we cannot say what application state it holds, so this stays a
            # fatal refusal with `,degrade` exactly as without it.
            if [ "$frozen" = yes ]; then
                echo "QERR guest $id was ALREADY frozen before this run -- leaving it alone, someone should investigate. Refusing to snapshot: this run did not establish the freeze and must not claim it did." >&2
                return 2
            fi
            # REV-20260801-023 ported: on a RUNNING qemu guest an unreadable
            # fsfreeze-status means the agent is not answering, so whether a
            # freeze would take is unknown. Freezing anyway and hoping is how
            # -q quietly becomes best-effort.
            if [ "$frozen" != no ]; then
                echo "QERR could not read fsfreeze-status for running VM $id (agent missing, disabled or busy), so whether a freeze would take is unknown -- refusing rather than snapshotting on a maybe" >&2
                return 1
            fi
            pending_vms="$pending_vms$id "
            echo "QLOG VM $id will be frozen just before the snapshot" ;;
        lxc)
            if gq_freeze "$id" lxc; then
                echo "QLOG flushed container $id (sync) -- a flush, not a freeze: ZFS has no FIFREEZE"
            else
                echo "QERR flushing container $id failed" >&2
                return 1
            fi ;;
    esac
    return 0
}

# REV-20260730-006 §2: the result of every preparation is COLLECTED. This loop
# used to discard it, so a failed freeze printed QERR and the run went on to
# snapshot anyway and exit 0 -- an operator who asked for application-consistent
# got crash-consistent and was told it worked. If any discovered, running guest
# in scope could not be quiesced, no snapshot is taken at all; the EXIT trap
# still thaws whatever did get frozen.
#
# TWO counters, not one. Collapsing them is the defect the reviewer found on
# 428feb4f: every prep failure exited 5, the local side degrades 5, and so a
# foreign freeze and an impossible mode -- both of which the contract keeps
# fatal -- produced a `*_crash_*` set on the PULL path while the PUSH path
# correctly refused. The remote exit codes discriminated CLEANLINESS (was
# anything left frozen, was anything left on disk) and said nothing about CAUSE.
prep_failed=0
prep_fatal=0
for ds in "${scopes[@]}"; do
    prep_one "$ds"; prc=$?
    case "$prc" in
        0) ;;
        2) prep_fatal=$((prep_fatal + 1)) ;;
        *) prep_failed=$((prep_failed + 1)) ;;
    esac
done
# Fatal outranks degradable: if any guest is in a state this job must not touch,
# the whole set is refused whatever else was wrong.
if [ "$prep_fatal" -gt 0 ]; then
    echo "QERR $prep_fatal guest(s) are in a state this job must not quiesce (named above) -- NOT taking a snapshot, and NOT degrading either: ',degrade' answers a freeze that failed, not a freeze that must not be attempted" >&2
    exit 9
fi
if [ "$prep_failed" -gt 0 ]; then
    echo "QERR $prep_failed guest(s) could not be quiesced -- NOT taking a snapshot, because it would be crash-consistent while reporting success" >&2
    exit 5
fi

# PASS 2. Freeze the VMs, with nothing left to do but the snapshot.
freeze_epoch=0
for id in $pending_vms; do
    if gq_freeze "$id" qemu; then
        # The clock starts when a guest is actually FROZEN, not when we start
        # asking: fsfreeze-freeze on a Windows guest takes ~4 s to return and
        # the guest is not frozen during it (measured on pve1, 2026-08-01).
        [ "$freeze_epoch" -eq 0 ] && freeze_epoch=$(date +%s)
        echo "$id" >> "$frozen_file"
        echo "QLOG froze VM $id via qemu-guest-agent"
    else
        # A-W1: a failed freeze can still leave the guest frozen; it is not on the list
        # the trap thaws, so it is thawed here, best effort.
        gq_thaw "$id" || echo "QLOG thaw of VM $id after its failed freeze did not succeed (most likely it was never frozen)"
        echo "QERR VM $id did not respond to fsfreeze-freeze (agent missing, disabled or busy)" >&2
        exit 5
    fi
done

# PASS 3, and the whole point: is the promise still true NOW? A successful
# fsfreeze-freeze proves nothing by the time zfs snapshot runs -- VSS releases
# a Windows freeze after about 10 s on its own and says nothing to anyone.
#
# A FUNCTION, because it has to run before EVERY pool (REV-20260802-029). ZFS
# is atomic within a pool and cannot be atomic across pools, so a multi-pool
# job is N separate commands and a slow first one can eat the whole window.
boundary_ok() {   # <what>
    local what="$1" id info elapsed=0
    [ -s "$frozen_file" ] || return 0
    while read -r id; do
        [ -n "$id" ] || continue
        info=$(gq_status "$id")
        if [ "$(gq_field "$info" frozen)" != yes ]; then
            echo "QERR VM $id is no longer frozen before $what (fsfreeze-status: $(gq_field "$info" frozen)) -- that snapshot would be crash-consistent while claiming otherwise" >&2
            return 1
        fi
    done < "$frozen_file"
    [ "$freeze_epoch" -gt 0 ] && elapsed=$(( $(date +%s) - freeze_epoch ))
    if [ "$elapsed" -gt "$qwindow" ]; then
        echo "QERR the freeze window is ${elapsed}s before $what, over the ${qwindow}s budget, and a Windows guest drops a VSS freeze at about 10s regardless of what fsfreeze-status says -- refusing" >&2
        return 1
    fi
    echo "QLOG freeze window ${elapsed}s (budget ${qwindow}s), $(grep -c . "$frozen_file") VM(s) confirmed still frozen before $what"
    return 0
}

# REV-20260802-030. A multi-pool job is N commands and the boundary can fail
# between them, so this run can end having created pool A and refused pool B.
# Keeping A was defensible for A and wrong for the SET: snapsend/snapget -e
# take the newest matching snapshot, so a later tier job would ship one pool at
# T and the other at T-1 as though both were current. The set is removed rather
# than explained.
# The ledger of what THIS invocation created. An array, not a file.
#
# It was a file until REV-20260802-032, and the review is about the cost of
# that: an append can fail, `zfs snapshot` is atomic per POOL, so by the time
# one does, the whole group exists and earlier pools may exist too. Handling
# that meant a second inventory for what the first could not hold, two places
# for the rollback to read, and a rule that a snapshot must appear in exactly
# one of them or be destroyed twice.
#
# None of it is necessary. Nothing outside this shell ever read the file -- not
# the deadman, not on_exit, not a subshell -- so the storage that could fail
# bought nothing. One array, appended to only AFTER `zfs snapshot` returns
# success, cannot fail to record and cannot under-report; a planned name is not
# evidence that a snapshot exists, so the cleanup never destroys on a guess.
# The local path has always worked this way. Now both are the same shape.
created=()
destroy_one() {   # <snapshot>
    if [ -n "$rflag" ]; then zfs destroy "$rflag" "$1" 2>/dev/null; else zfs destroy "$1" 2>/dev/null; fi
}
# One snapshot's worth of rollback. Shared by both inventories so they cannot
# drift, and it touches ab_* directly rather than returning a status: it must
# run in THIS shell, never a subshell, or the flags it sets would be lost.
abandon_one() {   # <snapshot> <why>
    ab_any=1
    if destroy_one "$1"; then
        echo "QLOG removed $1 -- it belonged to a set that was never completed"
    else
        if [ "$ab_header" -eq 0 ]; then
            echo "QERR ROLLBACK INCOMPLETE after $2. These snapshots were created by this run and could NOT be removed:" >&2
            ab_header=1
        fi
        echo "QERR   $1   (remove by hand: zfs destroy $rflag $1)" >&2
        ab_failed=1
    fi
}
abandon_set() {   # <why> <exit code when the rollback is clean>
    # NO second temporary file (REV-20260802-031). The previous version staged
    # survivors in one, and if that mktemp failed while a destroy also failed,
    # the survivor could not be recorded -- so the function printed "nothing
    # committed" and returned the clean code while an ordinary-looking snapshot
    # from an incomplete set was still there for the next -e job to pick up.
    # A reporting path that can fail open is not a contract.
    #
    # Each survivor is therefore printed the moment it is known, and a flag --
    # which cannot fail to be set -- decides the exit code.
    local why="$1" s rc="${2:-5}"
    ab_failed=0; ab_header=0; ab_any=0
    if [ "${#created[@]}" -gt 0 ]; then
        for s in "${created[@]}"; do
            abandon_one "$s" "$why"
        done
    fi
    if [ "$ab_any" -eq 0 ]; then
        echo "QLOG nothing committed -- this run had created no snapshot yet"
    elif [ "$ab_failed" -eq 1 ]; then
        rc=7
    else
        echo "QLOG nothing committed -- every snapshot this run created has been removed"
    fi
    exit "$rc"
}

# One atomic `zfs snapshot` per pool, exactly like the local path: a pool is
# the widest unit ZFS will snapshot atomically, and every guest stays frozen
# until the last group is done.
pools=""
for s in "${snaps[@]}"; do
    p=${s%%/*}
    case " $pools " in *" $p "*) ;; *) pools="$pools $p" ;; esac
done
rc=0
for p in $pools; do
    if ! boundary_ok "the snapshot of pool $p"; then abandon_set "the boundary check before pool $p" 5; fi
    group=()
    for s in "${snaps[@]}"; do [ "${s%%/*}" = "$p" ] && group+=("$s"); done
    if [ -n "$rflag" ]; then
        zfs snapshot "$rflag" "${group[@]}" || abandon_set "the snapshot of pool $p" 4
    else
        zfs snapshot "${group[@]}" || abandon_set "the snapshot of pool $p" 4
    fi
    # Recorded only now, with the whole group at once: `zfs snapshot` is atomic
    # per pool, so its success is the evidence that every member exists, and an
    # array append cannot fail the way the old ledger file could
    # (REV-20260802-031, REV-20260802-032).
    created+=("${group[@]}")
done

# Thawing, stopping the deadman and deciding whether the frozen list may be
# removed all happen in on_exit -- ONE place, so every path out of this script
# (including a failed snapshot or a `set -u` abort) goes through it.
case "$rc" in
    0) ;;
    4) echo "QERR the atomic snapshot failed on the source host -- refusing to fall back to unquiesced snapshots" >&2 ;;
    # 5 already said which pool and why, and abandon_set exits from
    # inside the loop -- so that code never arrives here. Pools snapshotted
    # before the failure do NOT keep their snapshots (REV-20260802-030): they
    # were consistent individually and part of an incomplete set collectively,
    # and the set is what everything downstream reads.
    *) echo "QERR stopped before completing every pool -- no unquiesced snapshot was taken" >&2 ;;
esac
exit "$rc"
REMOTE_QUIESCE_EOF

# Runs the remote script. $1 user, $2 host, $3 mode, $4 recursive flag ("-r"
# or ""), $5 deadman seconds, then the scope datasets, then "--", then the
# snapshot names to create. Relays the remote's QLOG/QERR lines into this
# run's own log so a frozen-guest failure is as visible as a local one.
quiesce_remote_run() {
    local user="$1" host="$2" mode="$3" rflag="$4" deadman="$5"; shift 5
    # Same budget the local path uses, carried to the far side: the window
    # is a property of the guest being frozen, not of who asked.
    local qwindow="${QUIESCE_MAX_WINDOW:-5}"
    local -a scopes=() snaps=()
    local seen_sep=0 a
    for a in "$@"; do
        if [ "$a" = "--" ]; then seen_sep=1; continue; fi
        if [ "$seen_sep" -eq 0 ]; then scopes+=("$a"); else snaps+=("$a"); fi
    done
    local args
    args=$(printf '%q ' "$mode" "$deadman" "$rflag" "$qwindow" "${#scopes[@]}" "${scopes[@]}" "${#snaps[@]}" "${snaps[@]}")
    local out rc qenv=""
    # Digits and spaces only (quiesce_parse_mode), so the assignment needs no quoting beyond %q.
    local qs="${QUIESCE_SKIP:-}"
    [ -n "${qs// /}" ] && qenv="QSKIP=$(printf '%q' "$QUIESCE_SKIP") "
    out=$(printf '%s' "$ZFS_REMOTE_QUIESCE_SCRIPT" | ssh "${SSH_OPTS[@]}" "$user@$host" "${qenv}bash -s -- $args" 2>&1); rc=$?
    local line
    while IFS= read -r line; do
        case "$line" in
            QLOG\ *) log 1 "Quiesce[$host]: ${line#QLOG }" ;;
            QERR\ *) log 0 "Quiesce[$host]: ${line#QERR }" ;;
            "")      ;;
            *)       log 2 "Quiesce[$host]: $line" ;;
        esac
    done <<< "$out"
    # DEGRADE over ssh. The remote script is shipped and run by `bash -s`, so no
    # function defined in this file exists over there and nothing can be called
    # across the boundary -- the only thing that crosses it is an exit code. That
    # turns out to be enough, because the remote script's existing contract
    # ALREADY distinguishes the states that matter, and it does so structurally:
    #
    #   rc 3  refused before freezing anything (no privilege, no setsid, deadman
    #         not armed). Nothing was frozen, nothing was created. This is the
    #         code the measured pve9/pve1/pve2 failure returned.
    #   rc 5  quiesce failed after that point -- but abandon_set has removed
    #         every snapshot this run created and the EXIT trap has thawed every
    #         guest it froze, because a failure in EITHER of those turns the code
    #         into 7 or 6 respectively instead of reaching us as 5.
    #
    # So 3 and 5 both mean "the source host is in the state it was in before we
    # asked", which is exactly the precondition for a crash-consistent set.
    # Everything else is deliberately NOT degradable:
    #   rc 4  `zfs snapshot` itself failed -- the crash snapshot would use the
    #         same command on the same pool, so degrading would just fail again;
    #   rc 6  a guest is still frozen -- an outage, and reviewer contract
    #         condition 3 keeps it fatal;
    #   rc 7  the rollback left snapshots behind -- condition 4;
    #   other ssh or the far side broke, which is a link failure and must not be
    #         reported as a quiesce policy decision.
    # 3 and 5 ONLY. rc 9 is deliberately absent: it is the remote script saying
    # the cause is one the contract keeps fatal, and adding it here would undo
    # the two counters that produce it.
    if [ "${QUIESCE_DEGRADE:-0}" -eq 1 ]; then
        case "$rc" in
            3|5)
                QUIESCE_DEGRADED=1
                log 0 "Quiesce: $host could not quiesce (reason above) -- DEGRADING (the default since 2026-08-27; name ',strict' on this tier to refuse instead). The source host is unchanged: nothing is frozen there and no snapshot of this run remains, so the set about to be taken will be crash-consistent, named with '_crash_', and reported with a non-zero exit status."
                return 8 ;;
        esac
    fi
    case "$rc" in
        0) return 0 ;;
        3) log 0 "Quiesce: $host cannot run remote quiesce safely (see the reason above) -- nothing was frozen. Either re-pair with --as=root, or on that host run: deploy.sh --join <package> --allow-quiesce."; return 3 ;;
        4) return 4 ;;
        5) log 0 "Quiesce: a guest on $host could not be quiesced, so NO snapshot was taken -- a crash-consistent snapshot reported as success is the outcome -q exists to prevent."; return 5 ;;
        9) log 0 "Quiesce: a guest on $host is in a state this job must not quiesce -- a freeze somebody else established, or a mode that cannot fit that guest at all (the reason is above). This is NOT degradable: ',degrade' answers a freeze that failed, not one that must not be attempted."; return 9 ;;
        7) log 0 "Quiesce: $host could not remove the snapshots of an incomplete set (named above) -- they are still there and something downstream will treat them as ordinary snapshots until they are dealt with."; return 7 ;;
        6) log 0 "Quiesce: a guest on $host is STILL FROZEN after the thaw failed. The deadman is retrying; if it gives up, thaw it by hand -- the exact command is in the lines above."; return 6 ;;
        *) log 0 "Quiesce: the remote quiesce run failed on $host (exit $rc)"; return 1 ;;
    esac
}

# Short, stable per-target suffix for bookmark names -- lets one source
# dataset feed several targets without their bookmarks colliding or
# overwriting each other. Optional $2 (-i/--identifier) folds a second,
# independent job to the SAME target into the hash too, so it gets its own
# bookmark instead of clobbering the first job's incremental base.
bookmark_target_tag() {
    printf '%s\0%s' "$1" "${2:-}" | md5sum | cut -c1-8
}

# #Z20261222-1 (owner 2026-12-22, a production collector: two rotating disks of one replica
# share the pool name, so they shared one #tgt-<tag> anchor -- each copy moved it to its own
# disk, and the other disk came back with no base: "shares no common snapshot"). The anchor
# of a REMOVABLE medium is the disk's own: med-<pool GUID>-<tag>. A different prefix, so the
# age-based [prune-bookmarks:] (default pattern "tgt-") never takes the anchor of a disk that
# sits in a safe for months; the pool GUID first, so withdrawing a disk can find its anchors
# by name. The tag stays bookmark_target_tag, so a reader that knows the target and -j
# (capacity-guard) matches med-*-<tag> without the GUID of a disk that is not here.
# A medium is a pool the media gate has accepted (its <label>.disk.<guid> record, written at
# attach before the engine runs). Only for an engine whose target is LOCAL: snapget.sh,
# known by its name ($0), or ANCHOR_TARGET_LOCAL=1 (a test that sources this file). snapsend
# pushes to another host, where a local pool of the same name would be the wrong disk. A pool
# GUID or record that cannot be read gives the old name, as before. find_bookmark_base
# matches by GUID, so either name anchors.
anchor_mark() {   # <tgt_dataset> [identifier] -> the anchor's bookmark name, without '#'
    local tag pg f loc="${ANCHOR_TARGET_LOCAL:-}"
    tag=$(bookmark_target_tag "$1" "${2:-}")
    [ -n "$loc" ] || case "${0##*/}" in snapget.sh) loc=1 ;; esac
    if [ "$loc" = 1 ]; then
        pg=$(zpool get -H -o value guid "${1%%/*}" 2>/dev/null)
        if [[ "$pg" =~ ^[0-9]+$ ]]; then
            for f in "${MEDIA_STATE_DIR:-/var/lib/zfs-snapshot-all/media}"/*.disk."$pg"; do
                [ -f "$f" ] && { printf 'med-%s-%s\n' "$pg" "$tag"; return 0; }
            done
        fi
    fi
    printf 'tgt-%s\n' "$tag"
}

# Look for a bookmark on $src_dataset whose GUID matches $tgt_head_guid --
# the ZFS-level proof that the bookmark's txg is a valid incremental base for
# whatever the target currently holds. Echoes "src_dataset#mark" on a match,
# nothing otherwise. Deliberately GUID-only, never name-based: a stale or
# renamed bookmark (source rolled back, target rebuilt independently) has a
# different GUID and correctly falls through to FULL instead of being
# trusted on a guess.
find_bookmark_base() {
    local src_dataset="$1"
    local tgt_head_guid="$2"
    local remote_user="${3:-}"
    local remote_host="${4:-}"
    [ -z "$tgt_head_guid" ] && return 0
    local marks
    if [ -n "$remote_host" ]; then
        marks=$(ssh -n "${SSH_OPTS[@]}" "$remote_user@$remote_host" \
            "zfs list -H -t bookmark -o name,guid '$src_dataset' 2>/dev/null")
    else
        marks=$(zfs list -H -t bookmark -o name,guid "$src_dataset" 2>/dev/null)
    fi
    [ -z "$marks" ] && return 0
    local name guid
    while IFS=$'\t' read -r name guid; do
        [ "$guid" = "$tgt_head_guid" ] && { echo "$name"; return 0; }
    done <<< "$marks"
}

# A BOOKMARK NEWER THAN THE COMMON SNAPSHOT (2026-11-11), shared by the run and
# the -n plan of both engines so the two never disagree. Echoes the source's
# bookmark carrying the target head's GUID when that head is NOT the common
# snapshot itself -- a head that is the common one under another name (renamed
# on the target) keeps the ordinary -I. Prints nothing otherwise.
# Usage: bookmark_beats_common <src_dataset> <common> <tgt_head_guid> [user host]
bookmark_beats_common() {
    local src="$1" common="$2" head="$3" ruser="${4:-}" rhost="${5:-}" bm cg
    [ -n "$head" ] || return 0
    bm=$(find_bookmark_base "$src" "$head" "$ruser" "$rhost")
    [ -n "$bm" ] || return 0
    cg=$(get_snapshot_guid "$src" "$common" "$ruser" "$rhost")
    [ -n "$cg" ] && [ "$cg" = "$head" ] && return 0
    echo "$bm"
}

# After a successful transfer, refresh the per-target bookmark on the SOURCE
# to the snapshot that was just sent. This is the insurance policy itself:
# if the source's own retention deletes that snapshot before the next run,
# the bookmark (metadata only) still anchors the next incremental. Only one
# bookmark is kept per target (the old one is destroyed first), so this
# doesn't accumulate across runs -- see the orphan-pruning gap noted above.
# Best-effort: a failure here (e.g. missing 'zfs allow bookmark,destroy'
# delegation for a non-root sender) logs a warning but does not fail the
# transfer that already succeeded.
record_send_bookmark() {
    local src_dataset="$1"
    local sent_snap="$2"
    local tgt_dataset="$3"
    local remote_user="${4:-}"
    local remote_host="${5:-}"
    local identifier="${6:-}"
    local sent_guid="${7:-}"
    local tag mark full new name rc
    # #61 (lab pve9b 2026-11-27): the snapshot may carry another name by now -- pvesr renames
    # the one it is receiving to @recv-<pid>-N while a replica sends it, and its next forced
    # receive destroys it. The bookmark follows the GUID that was sent, whatever the name is.
    # REV-20261128-B01 F1: the GUID decides, never the old name -- a rename may have given
    # that name to another snapshot, and a bookmark on it would anchor a point that was
    # never sent. No exact GUID, no refresh: the previous bookmark stays.
    # The callers release the in-flight hold only AFTER this, so pvesr cannot destroy the
    # snapshot between the lookup and the bookmark; a rename still can, hence the GUID check
    # of every bookmark made here before the old one is destroyed.
    mark=$(anchor_mark "$tgt_dataset" "$identifier")
    full="${src_dataset}#${mark}"
    new="${full}-new"
    if [ -z "$sent_guid" ]; then
        log 1 "Warning: the GUID of ${src_dataset}@${sent_snap} is not known -- bookmark $full NOT refreshed, the previous one stays (non-fatal)"
        return 1
    fi
    name=$(snap_name_by_guid "$src_dataset" "$sent_guid" "$remote_user" "$remote_host"); rc=$?
    if [ $rc -ne 0 ]; then
        log 1 "Warning: no single snapshot of $src_dataset carries the sent GUID $sent_guid ($([ $rc -eq 1 ] && echo none || echo 'list unreadable or more than one')) -- bookmark $full NOT refreshed, the previous one stays (non-fatal)"
        return 1
    fi
    [ "$name" != "$sent_snap" ] && log 1 "Bookmark: ${src_dataset}@${sent_snap} is now @${name} on the source (same GUID $sent_guid) -- bookmarking that"
    # Round 3 (W6 design 8, ruling 2): both members are read first, a member is destroyed only
    # while the OTHER one exists with a verified GUID, and a new member is made before the one
    # it replaces goes. An unknown read destroys nothing. find_bookmark_base matches by GUID,
    # so whichever member carries the sent GUID anchors the next increment.
    local fg ng frc nrc snapf="${src_dataset}@${name}" ru="$remote_user" rh="$remote_host"
    fg=$(bm_zfs "$ru" "$rh" state "$full"); frc=$?
    ng=$(bm_zfs "$ru" "$rh" state "$new"); nrc=$?
    if [ $frc -eq 2 ] || [ $nrc -eq 2 ]; then
        log 1 "Warning: failed to refresh bookmark $full: $full or $new could not be read -- nothing destroyed, the previous bookmark stays"
        return 1
    fi
    if [ $frc -eq 0 ] && [ "$fg" = "$sent_guid" ]; then
        [ $nrc -eq 0 ] && bm_zfs "$ru" "$rh" destroy-if "$new"
        return 0
    fi
    if [ $frc -eq 1 ]; then
        # No final member: make it; a spare (any GUID) goes only after it is verified.
        if ! bm_zfs "$ru" "$rh" bookmark "$snapf" "$full" "$sent_guid"; then
            log 1 "Warning: failed to refresh bookmark $full: could not make it with GUID $sent_guid${ng:+ -- $new (GUID $ng) stays}"
            return 1
        fi
        [ $nrc -eq 0 ] && bm_zfs "$ru" "$rh" destroy-if "$new"
        return 0
    fi
    # The final member exists with another GUID. The spare slot must be free (or already the
    # sent GUID) before the new anchor is made there; the final member stays meanwhile.
    if [ $nrc -eq 0 ] && [ "$ng" != "$sent_guid" ]; then
        if ! bm_zfs "$ru" "$rh" destroy-if "$new"; then
            log 1 "Warning: failed to refresh bookmark $full: could not destroy the old spare $new -- $full stays"
            return 1
        fi
        nrc=1
    fi
    if [ $nrc -eq 1 ] && ! bm_zfs "$ru" "$rh" bookmark "$snapf" "$new" "$sent_guid"; then
        log 1 "Warning: failed to refresh bookmark $full: could not make $new with GUID $sent_guid -- the previous one stays"
        return 1
    fi
    if ! bm_zfs "$ru" "$rh" destroy-if "$full"; then
        log 1 "Warning: failed to refresh bookmark $full: could not destroy the previous one -- $new anchors the next increment"
        return 1
    fi
    if ! bm_zfs "$ru" "$rh" bookmark "$snapf" "$full" "$sent_guid"; then
        log 1 "Warning: failed to refresh bookmark $full: could not make it with GUID $sent_guid -- $new anchors the next increment"
        return 1
    fi
    bm_zfs "$ru" "$rh" destroy-if "$new"
    return 0
}

# bm_zfs <user> <host> state <bookmark>        rc 0 present (its GUID printed), 1 absent
#                                              (zfs's own "not found" answer), 2 unknown
# bm_zfs <user> <host> destroy-if <bookmark>   rc 0 = proved absent afterwards; else 1
# bm_zfs <user> <host> bookmark <snapshot> <bookmark> <guid>  rc 0 = made AND carries <guid>
# Local when <host> is empty. Absent is only zfs's own answer: any other failure, ssh's 255
# included, is unknown (REV-20261128-B01 round 2 F1).
bm_zfs() {
    local ru="$1" rh="$2" op="$3" a="$4" b="${5:-}" g="${6:-}" got errf rc why
    case "$op" in
        state)
            errf=$(mktemp) || return 2
            got=$(zfs_at "$ru" "$rh" list -H -t bookmark -o guid "$a" 2>"$errf"); rc=$?
            why=$(head -c 400 "$errf"); rm -f "$errf"
            if [ $rc -eq 0 ]; then
                case "$got" in ''|*[!0-9]*) return 2 ;; esac
                printf '%s\n' "$got"; return 0
            fi
            # Measured 2026-11-28: a missing bookmark of an existing dataset is "cannot open
            # '<ds>#<bm>': no such pool or dataset" (ZFS 2.1.11 pve9, 2.2.10 pve10); a
            # missing dataset is "dataset does not exist".
            [ $rc -eq 1 ] && printf '%s' "$why" | grep_q -E 'no such pool or dataset|does not exist' && return 1
            return 2 ;;
        destroy-if)
            bm_zfs "$ru" "$rh" state "$a" >/dev/null; rc=$?
            [ $rc -eq 1 ] && return 0
            [ $rc -eq 0 ] || return 1
            zfs_at "$ru" "$rh" destroy "$a" >/dev/null 2>&1
            bm_zfs "$ru" "$rh" state "$a" >/dev/null
            [ $? -eq 1 ] ;;
        bookmark)
            zfs_at "$ru" "$rh" bookmark "$a" "$b" >/dev/null 2>&1 || return 1
            got=$(zfs_at "$ru" "$rh" get -H -o value guid "$b" 2>/dev/null) || return 1
            [ "$got" = "$g" ] ;;
    esac
}

# EXCLUSION STEP PLAN (REV-20261107-191, round 3). A single `-I common latest`
# carries every snapshot between the two ends, the -E families included. This
# plans the same interval as steps whose ENDPOINTS are the root dataset's own
# snapshots that are not excluded -- a `zfs send -i root@x root@y` needs both
# to exist on the root, so no endpoint is ever taken from a descendant's name.
# Under -r (atomic, one -R stream) the descendants' snapshots are listed too,
# and an excluded one there (pvesr's __replicate_ lives on the zvols, not on
# their parent) counts as well. Order is createtxg: pool-wide, so the root's
# snapshots and its descendants' compare. A step whose own interval holds an
# excluded snapshot is `-i` (it carries the two ends only); a clean step stays
# `-I`, so what -I carried there is still carried. A tie on createtxg counts
# against the step (conservative: -i).
# Prints "<-I|-i> <snapshot name>" per step, oldest first; prints NOTHING when
# no excluded snapshot lies inside or the ends cannot be placed -- the caller
# then keeps its single -I. rc 1 only when the list itself could not be read.
# Usage: exclusion_step_plan <dataset> <common> <latest> <recursive 0|1> [user host]
exclusion_step_plan() {
    local ds="$1" common="$2" latest="$3" rec="$4" ruser="${5:-}" rhost="${6:-}"
    local depth="-d 1" out
    [ "$rec" -eq 1 ] && depth="-r"
    if [ -n "$rhost" ]; then
        out=$(ssh -n "${SSH_OPTS[@]}" "$ruser@$rhost" \
            "zfs list -H -p -o name,createtxg -t snapshot $depth '$ds'") || return 1
    else
        out=$(zfs list -H -p -o name,createtxg -t snapshot $depth "$ds") || return 1
    fi
    printf '%s\n' "$out" | awk -F'\t' -v root="$ds" -v c="$common" -v l="$latest" \
        -v xs="${EXCLUDE_SNAPS[*]}" '
        BEGIN { nx = split(xs, X, " ") }
        {
            at = index($1, "@"); if (at == 0) next
            d = substr($1, 1, at - 1); s = substr($1, at + 1)
            n++; D[n] = d; S[n] = s; T[n] = $2 + 0
            if (d == root && s == c) ct = T[n]
            if (d == root && s == l) lt = T[n]
        }
        END {
            if (ct == "" || lt == "" || lt <= ct) exit 0
            m = 0
            for (i = 1; i <= n; i++) {
                if (T[i] < ct || T[i] > lt) continue
                if (D[i] == root && S[i] == c) continue
                x = 0
                for (k = 1; k <= nx; k++) if (index(S[i], X[k]) == 1) { x = 1; break }
                if (!x && (D[i] != root || T[i] == ct)) continue
                # excluded entries sort before an endpoint of the same createtxg
                m++; K[m] = sprintf("%020d %d %s", T[i], x ? 0 : 1, S[i])
            }
            # insertion sort: the interval is short
            for (i = 2; i <= m; i++) { v = K[i]; j = i - 1
                while (j >= 1 && K[j] > v) { K[j + 1] = K[j]; j-- }
                K[j + 1] = v }
            seg = 0; hid = 0; ns = 0
            for (i = 1; i <= m; i++) {
                split(K[i], f, " ")
                if (f[2] == 0) { seg = 1; hid++; continue }
                ns++; P[ns] = (seg ? "-i" : "-I") " " f[3]; seg = 0; last = f[3]
            }
            if (hid == 0 || ns == 0 || last != l) exit 0
            for (i = 1; i <= ns; i++) print P[i]
        }'
}

# BOOKMARK BRIDGE (2026-11-11). `zfs send -I` cannot start at a bookmark --
# measured on pve9, ZFS 2.1.11: "multiple snapshots cannot be sent from a
# bookmark" -- so an increment anchored by a bookmark carries only its two ends,
# and every snapshot the source made after the bookmark and before <latest>
# (the dailies of a long collector outage) would never reach the target. This
# names the bridge: the OLDEST snapshot of <dataset> created after the bookmark
# and before <latest> that -E does not exclude (EXCLUDE_SNAPS prefixes, as in
# exclusion_step_plan). The caller sends `-i #bookmark @bridge`, then the usual
# `-I @bridge @latest`. Prints nothing when there is none: the single -i is then
# the whole interval -- printed only when the list was read AND holds both the
# bookmark and <latest>. Anything less is unknown, not "none in between":
# rc 1 when the list could not be read, rc 3 when it lacks either end
# (REV-20261112-195 F2); the callers refuse rather than skip the snapshots.
# Usage: bookmark_bridge_snap <dataset> <dataset#bookmark> <latest> [user host]
bookmark_bridge_snap() {
    local ds="$1" bm="$2" latest="$3" ruser="${4:-}" rhost="${5:-}" out
    if [ -n "$rhost" ]; then
        out=$(ssh -n "${SSH_OPTS[@]}" "$ruser@$rhost" \
            "zfs list -H -p -o name,createtxg -t snapshot,bookmark -d 1 '$ds'") || return 1
    else
        out=$(zfs list -H -p -o name,createtxg -t snapshot,bookmark -d 1 "$ds") || return 1
    fi
    printf '%s\n' "$out" | awk -F'\t' -v b="$bm" -v l="${ds}@${latest}" \
        -v xs="${EXCLUDE_SNAPS[*]}" '
        BEGIN { nx = split(xs, X, " ") }
        { N[NR] = $1; T[NR] = $2 + 0; if ($1 == b) bt = T[NR]; if ($1 == l) lt = T[NR] }
        END {
            if (bt == "" || lt == "") exit 3
            if (lt <= bt) exit 0
            best = ""
            for (i = 1; i <= NR; i++) {
                at = index(N[i], "@"); if (at == 0) continue
                if (T[i] <= bt || T[i] >= lt) continue
                s = substr(N[i], at + 1); x = 0
                # never pvesr'\''s own: it renames or destroys them every sync,
                # and a send from one blocks its receive (handoff test B)
                if (index(s, "__replicate_") == 1) continue
                for (k = 1; k <= nx; k++) if (index(s, X[k]) == 1) { x = 1; break }
                if (x) continue
                if (best == "" || T[i] < bestt) { best = s; bestt = T[i] }
            }
            if (best != "") print best
        }'
}

# EXCLUSION-SAFE BASE FOR A FIRST FULL -R STREAM (REV-20261107-191, round 4).
# `zfs send -R root@x` carries every snapshot up to @x, in the root and in every
# descendant -- the -E families included; there is no per-snapshot filter in a
# replication stream. So the first full stream (atomic -r, or -H) may only name
# a root snapshot that has NO excluded snapshot at or before it anywhere in the
# subtree (createtxg, pool-wide; a tie counts as before). The rest of the way to
# <latest> is then the ordinary step plan (exclusion_step_plan).
# Prints <latest> when nothing excluded lies at or before it; else the newest
# non-excluded root snapshot older than the oldest excluded one; prints nothing
# and returns 3 when there is no such snapshot (the caller refuses to send).
# rc 1 when the list could not be read.
# Usage: exclusion_full_base <dataset> <latest> [user host]
exclusion_full_base() {
    local ds="$1" latest="$2" ruser="${3:-}" rhost="${4:-}" out res
    if [ -n "$rhost" ]; then
        out=$(ssh -n "${SSH_OPTS[@]}" "$ruser@$rhost" \
            "zfs list -H -p -o name,createtxg -t snapshot -r '$ds'") || return 1
    else
        out=$(zfs list -H -p -o name,createtxg -t snapshot -r "$ds") || return 1
    fi
    res=$(printf '%s\n' "$out" | awk -F'\t' -v root="$ds" -v l="$latest" \
        -v xs="${EXCLUDE_SNAPS[*]}" '
        BEGIN { nx = split(xs, X, " ") }
        {
            at = index($1, "@"); if (at == 0) next
            d = substr($1, 1, at - 1); s = substr($1, at + 1)
            n++; D[n] = d; S[n] = s; T[n] = $2 + 0
            if (d == root && s == l) lt = T[n]
        }
        END {
            if (lt == "") exit 0
            mx = ""
            for (i = 1; i <= n; i++) {
                if (T[i] > lt) continue
                for (k = 1; k <= nx; k++) if (index(S[i], X[k]) == 1) {
                    if (mx == "" || T[i] < mx) mx = T[i]; break }
            }
            if (mx == "") { print l; exit 0 }
            bt = ""; b = ""
            for (i = 1; i <= n; i++) {
                if (D[i] != root || T[i] >= mx) continue
                x = 0
                for (k = 1; k <= nx; k++) if (index(S[i], X[k]) == 1) { x = 1; break }
                if (x) continue
                if (bt == "" || T[i] > bt) { bt = T[i]; b = S[i] }
            }
            if (b != "") print b
        }')
    [ -n "$res" ] || return 3
    printf '%s\n' "$res"
}
