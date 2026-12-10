# lib-record.sh -- reading a KEY=VALUE file as DATA: relationship records,
# pairing manifests, the pause marker, the server conf. Sourced, never
# executed, by lib-backup-common.sh (for zfs-backup.sh and zfs-restore.sh) and
# by deploy.sh. It defines only the record_* functions below and expects the
# includer to provide `die` -- each program has its own, and the one refusal in
# here (a field named like a shell variable) must fail the way that program
# fails.
#
# It lives in its own file because deploy.sh cannot source lib-backup-common.sh:
# that file also defines die/warn and the server-conf paths, and deploy.sh has
# its own of each. One reader, two includers, no second copy.

# ------------------------------------------------------------------------------
# A RELATIONSHIP RECORD IS DATA, AND IS READ AS DATA
# ------------------------------------------------------------------------------
# Client records, pairing manifests and the peer conf are KEY=VALUE files that
# this package writes itself (write_client_field %q-quotes every value; deploy.sh
# writes the manifest from a heredoc). Until 2026-09-03 every reader `.`-sourced
# them -- which is to say, EXECUTED them as bash -- in one of two shapes:
#
#     u=$( . "$f" >/dev/null 2>&1; printf '%s' "${LOCAL_USER:-}" )    # one field
#     . "$cpath"                                                       # all fields
#
# Both shapes have the same two costs. A sourced file can run anything, so a
# record is trusted as CODE by the account that reads it -- root, or the delegated
# account -- and the "treat records as data" rule in docs/AI_PROJECT_RULES.md was
# a rule the readers did not apply. And a sourced record only ADDS variables: a
# field the file does not carry keeps whatever the previous record left behind.
# Measured three separate times, each fixed with its own ad-hoc list of resets:
# BANDWIDTH leaking from a capped client to an uncapped one (load_client_and_
# connection), EXCLUDE_1 leaking from a REMOVED record into an active one
# (migrate_read_record, whose comment records that the hand-picked list it
# replaced "found what that misses within the hour"), and PEER_HOST leaking
# across the remove-client peer scan (a subshell per record, plus a captured
# copy of the outer value). The shape of the defect is the mechanism, so the
# fix is one mechanism:
#
#   record_get  <file> <FIELD> [default]   one field, to stdout, nothing assigned
#   record_load <set> <file>               every field, assigned by name, after
#                                          clearing every field a previous load
#                                          into the same <set> assigned
#
# Neither executes the file. Values are unquoted the way bash would have read
# the word -- bare, backslash-escaped, '...', "..." and $'...' (the shapes
# printf %q produces, plus the heredoc shapes deploy.sh writes) -- with the one
# deliberate difference that "$VAR", `cmd` and $(cmd) inside a value stay
# LITERAL: a record cannot make its reader run anything. A bare value ends at
# the first unquoted blank; sourcing would have executed what followed it as a
# command, and this reader neither executes nor keeps it.
#
# Clearing assigns the EMPTY STRING rather than unsetting. Every reader in both
# programs asks for a field as ${FIELD:-}, ${FIELD:-default} or `[ -n ]`, under
# which empty and absent are the same answer; and several callers declare the
# fields `local` before loading (rux_resolve_name, rux_check_conflict,
# rux_verify_requested_scope, cmd_status's list view) precisely so that the load
# cannot touch the caller's globals. `unset` from inside this function would
# remove that local and send the assignment to the global behind it -- bash
# dynamic scoping -- which is the clobber those locals exist to prevent.
# The one enumeration over field NAMES, ${!EXCLUDE_@} in the legacy-field
# refusal, tolerates an empty member; the numbered reads use ${EXCLUDE_..._$i:-}.
#
# <set> is a word naming which KIND of file is being loaded (client, manifest,
# ...). It exists because the clearing must be per kind: load_client_and_
# connection loads the client record and then the peer manifest into the same
# shell, and clearing "everything the last load assigned" across both would wipe
# the record's fields the moment the manifest arrived. Each set remembers its
# own field names, in RECORD_FIELDS_<set>.
#
# Field names pass two gates. The SHAPE gate: [A-Z][A-Z0-9_]*, minus the names
# that would change how the READER behaves (PATH, IFS, HOME, ...). The SET
# gate: the name must be one this package WRITES into that kind of file
# (record_field_allowed, one list per <set>). The second gate exists because
# the first one is not a boundary: assigning by name into the reader's own
# shell means ANY uppercase name a record carries lands on whatever variable
# of the reader has that name. REV-20260904-134 measured it with DIE_MAIN_PID=
# in a client record -- the field disarmed the fatal die, and the reader ran
# on past a FATAL -- and the same holds for SRC_PROFILE_NAME, PEER_MODE and
# every other uppercase global of either program. A deny-list can only name
# the ones already thought of; a list of what the package writes is finite,
# and test/zfsbackup's records section derives the writers from the program
# text and asserts each is on it, so a new field is refused in the suite, not
# on a host.

record_unquote() {   # <word as it appears after KEY=>  -> REPLY, the value
    local s="$1" out="" i=0 c nx mode=bare
    local n=${#s}   # a second `local`: one statement expands all its words BEFORE assigning any of them
    # Fast path: a word with none of the characters a shell would interpret IS
    # its own value. This is the shape of nearly every field ever written.
    case "$s" in
        *[\\\'\"\$\`\ \	]*) ;;
        *) REPLY="$s"; return 0 ;;
    esac
    while [ "$i" -lt "$n" ]; do
        c="${s:$i:1}"
        case "$mode" in
        bare)
            case "$c" in
                \\) i=$((i + 1)); out+="${s:$i:1}" ;;
                \') mode=single ;;
                \") mode=double ;;
                \$) if [ "${s:$((i + 1)):1}" = "'" ]; then mode=ansi; i=$((i + 1)); else out+='$'; fi ;;
                ' '|'	') break ;;
                *) out+="$c" ;;
            esac ;;
        single)
            if [ "$c" = "'" ]; then mode=bare; else out+="$c"; fi ;;
        double)
            case "$c" in
                \\) nx="${s:$((i + 1)):1}"
                    case "$nx" in
                        \"|\\|\$|\`) i=$((i + 1)); out+="$nx" ;;
                        *) out+='\' ;;
                    esac ;;
                \") mode=bare ;;
                *) out+="$c" ;;
            esac ;;
        ansi)
            case "$c" in
                \\) nx="${s:$((i + 1)):1}"; i=$((i + 1))
                    case "$nx" in
                        n) out+=$'\n' ;;  t) out+=$'\t' ;;  r) out+=$'\r' ;;
                        a) out+=$'\a' ;;  b) out+=$'\b' ;;  f) out+=$'\f' ;;
                        v) out+=$'\v' ;;  e|E) out+=$'\e' ;;
                        \\) out+='\' ;;   \') out+="'" ;;   \") out+='"' ;;
                        [0-7])
                            # \NNN octal, up to three digits: the form %q uses
                            # for every byte outside the printable ASCII range,
                            # which under cron's C locale means every non-ASCII
                            # character of a dataset name.
                            local oct="$nx" k=1
                            while [ "$k" -lt 3 ]; do
                                case "${s:$((i + 1)):1}" in
                                    [0-7]) i=$((i + 1)); oct+="${s:$i:1}"; k=$((k + 1)) ;;
                                    *) break ;;
                                esac
                            done
                            printf -v c "\\$oct"; out+="$c" ;;
                        x)  local hex="" k=0
                            while [ "$k" -lt 2 ]; do
                                case "${s:$((i + 1)):1}" in
                                    [0-9a-fA-F]) i=$((i + 1)); hex+="${s:$i:1}"; k=$((k + 1)) ;;
                                    *) break ;;
                                esac
                            done
                            if [ -n "$hex" ]; then printf -v c "\\x$hex"; out+="$c"; else out+='\x'; fi ;;
                        *) out+="\\$nx" ;;
                    esac ;;
                \') mode=bare ;;
                *) out+="$c" ;;
            esac ;;
        esac
        i=$((i + 1))
    done
    REPLY="$out"
    # A quote opened and never closed is not a value. `.` refused such a file
    # outright (a parse error), and test/zfsbackup section 46 pins that a
    # record which cannot be read must REFUSE the coverage check, not vanish
    # from it: the reader has to say "malformed", not guess.
    [ "$mode" = bare ]
}

# A field name a record may carry. Refuses the ones that would change how THIS
# process behaves -- the reader's own environment is not the record's to set.
record_field_name_ok() {   # <name>
    case "$1" in
        *[!A-Z0-9_]*|[!A-Z]*) return 1 ;;
        PATH|IFS|HOME|SHELL|PWD|OLDPWD|CDPATH|ENV|BASH_ENV|GLOBIGNORE|LANG|LC_*|PS[0-9]|BASH*|TMPDIR|SERVER_CONF|CLIENTS_DIR) return 1 ;;
    esac
    return 0
}

# The SET gate: is <name> a field this package writes into a <set> record?
#
# Each list is a superset of TODAY'S writers on purpose. A record on a host may
# carry a field an older release wrote -- ENDPOINT_LAN_HOST before the U9
# endpoint shape, EXCLUDE_SNAP_1 / EXCLUDE_1 before the 2026-09-01 rename,
# PEER_JOIN_REMOTELY before it became a flag -- and such a record must still
# LOAD, so that the refusal downstream can say what to do with it (the legacy
# EXCLUDE_ die names the new spelling). Every name any release ever wrote is
# therefore kept: measured from `git log -p --all` on 2026-09-04 over
# write_client_field, the manifest heredocs and the appended stamps.
#
# A numbered field is one of exactly four families -- EXCLUDE_FAMILY_<n>,
# EXCLUDE_CHILD_<n>, and the legacy EXCLUDE_SNAP_<n> and EXCLUDE_<n> -- with
# nothing but digits after the family's prefix.
#
# server.conf says "edit by hand if needed"; the hand may only set the three
# fields the package reads from it. Anything else is not a server.conf.
#
# TIERS_EDITED (#94, never released) is no longer written or read; it stays
# allowed so a lab record that unreleased code wrote still loads (A-B62).
record_field_allowed() {   # <set> <name>
    case "$1" in
    client)
        case "$2" in
            CLIENT_NAME|PEER_HOST|STATE|ACTIVE_ENDPOINT|CREATED_ENDPOINT|INSTALLED_ENDPOINT|\
            CLIENT_TARGET|LANDING_LABEL|LOCAL_USER|PROFILE|SOURCE_PROFILE|PROFILE_DIGEST_RECORDED|\
            REQUESTED_DATASETS|MANAGED_DATASETS|MANAGED_PRUNE_SCOPE|MANAGED_SOURCES|RECURSION|PASSIVE|OWN_SNAPSHOTS|FAMILY_STAMP|RAW_SEND|BANDWIDTH|CRON_CONFIG|FAMILY_BORN_AT|\
            CREATED_AT|ACTIVATED_AT|SEED_COMPLETED_AT|REMOVED_AT|SOURCE_LEAVE_PENDING|TIERS_EDITED|\
            ENDPOINT_KNOWN|ENDPOINT_VERIFIED_AT|ENDPOINT_VERIFIED_FOR|\
            FINAL_CATCHUP_AT|FINAL_CATCHUP_EPOCH|FINAL_CATCHUP_ENDPOINT|FINAL_CATCHUP_HOST|FINAL_CATCHUP_PORT|\
            MOVED_AT|MOVED_FROM|MOVED_TO|RUX_MODE|RUX_SOURCE|RUX_TARGET|\
            ENDPOINT_LAN_HOST|ENDPOINT_LAN_PORT|ENDPOINT_VPN_HOST|ENDPOINT_VPN_PORT) return 0 ;;
            EXCLUDE_FAMILY_*|EXCLUDE_CHILD_*|EXCLUDE_SNAP_*|EXCLUDE_*)
                # Four families, each matched on its own: the prefix is the
                # family and what follows it must be digits only. (The first
                # cut tested only the last underscore-separated component and
                # so admitted EXCLUDE_FOO_1 -- REV-134 follow-up.)
                local _rfa_n
                case "$2" in
                    EXCLUDE_FAMILY_*) _rfa_n="${2#EXCLUDE_FAMILY_}" ;;
                    EXCLUDE_CHILD_*)  _rfa_n="${2#EXCLUDE_CHILD_}" ;;
                    EXCLUDE_SNAP_*)   _rfa_n="${2#EXCLUDE_SNAP_}" ;;
                    *)                _rfa_n="${2#EXCLUDE_}" ;;
                esac
                case "$_rfa_n" in ''|*[!0-9]*) return 1 ;; esac
                return 0 ;;
        esac ;;
    manifest)
        case "$2" in
            PEER_SAVED_ROLE|PEER_SAVED_DATASETS|PEER_SAVED_REQUESTED|PEER_SAVED_TARGET|PEER_SAVED_AS|PEER_SAVED_MODE|\
            PEER_SAVED_ACCOUNT|PEER_SAVED_PORT|PEER_SAVED_BANDWIDTH|PEER_SAVED_LOCAL_USER|PEER_SAVED_RECURSIVE_ROOTS|\
            PEER_ROTATING|PEER_CURRENT_PUBKEY|PEER_PREVIOUS_PUBKEY|\
            PEER_JOIN_ROLE|PEER_JOIN_AS|PEER_JOIN_MODE|PEER_JOIN_DATASETS|PEER_JOIN_REQUESTED|PEER_JOIN_TARGET|\
            PEER_JOIN_ACCOUNT|PEER_JOIN_ACCOUNT_UID|PEER_JOIN_FINGERPRINT|PEER_JOIN_GRANTED_DATASETS|PEER_JOIN_INITIATOR_ID|\
            PEER_JOIN_REMOTE|PEER_JOIN_REMOTE_AT|PEER_JOIN_REMOTE_FROM|PEER_JOIN_REMOTE_SESSION|PEER_JOIN_REMOTELY|\
            GRANTED_REMOTELY_BY) return 0 ;;
        esac ;;
    pause)
        # PAUSED_DISABLED (2026-10-18): disable-client marks ITS pause, so a reader that
        # does not ask the peer can offer enable-client instead of a plain resume.
        case "$2" in PAUSED_AT|PAUSED_REASON|PAUSED_BY_GRANT|PAUSED_DISABLED) return 0 ;; esac ;;
    server)
        case "$2" in DEFAULT_TARGET|CRON_CONFIG|LOCAL_USER) return 0 ;; esac ;;
    *)  die "record_load: '$1' is not a record set this package reads (client, manifest, pause, server)" ;;
    esac
    return 1
}

record_get() {   # <file> <FIELD> [default]  -> stdout. Last assignment wins; default when absent OR empty, like ${FIELD:-default}
    local _rg_file="$1" _rg_want="$2" _rg_line _rg_val=""
    [ -r "$_rg_file" ] || return 1
    while IFS= read -r _rg_line || [ -n "$_rg_line" ]; do
        case "$_rg_line" in "$_rg_want="*) ;; *) continue ;; esac
        # A malformed value reads as absent -- what the sourcing subshell
        # returned when `.` failed to parse the file -- and the status says so.
        record_unquote "${_rg_line#*=}" || { printf '%s' "${3:-}"; return 2; }
        _rg_val="$REPLY"
    done < "$_rg_file"
    [ -n "$_rg_val" ] || _rg_val="${3:-}"
    printf '%s' "$_rg_val"
}

# WHO MAY READ A RELATIONSHIP RECORD (owner note #70, 2026-12-02: the GUI run by
# the delegated account must show its relations; Owner 2026-12-02: by ACL).
# REV-20261202-B03 round 3 (design 6cbd476f, ruling ACCEPTED-WITH-CHANGE):
#
#   a record is owned by root, group::--- and other::---, and carries at most ONE
#   named entry, user:<UID of its LOCAL_USER>:r--, with mask::r-- -- stat then
#   reports 0640, because with an ACL the group-class bits ARE the mask. No named
#   group, no second user. Group membership plays no part.
#
# Anything else -- no setfacl, a filesystem without POSIX ACLs (ZFS: acltype=
# posixacl), an account with no UID here, a read-back that is not exactly that --
# leaves the record root-only, and root-only is VERIFIED (owner, mode, ACL entries),
# not assumed; what cannot even be proved root-only returns 1 and is not published.
# A record holds no secret -- the pairing keys are separate files -- but each
# account reads only its own records, not the others'.
#
# The file is pinned by an open descriptor: LOCAL_USER is read from it and every
# chown/chmod/setfacl/getfacl/stat goes through /proc/$BASHPID/fd/N, so a rename between
# the read and the grant cannot carry the grant onto another version. Writers
# protect the new file BEFORE they publish it (record_publish), so nobody meets an
# unprotected record; the in-place form is for the migration (record_protect_all).
# Root's records, and a record whose account does not exist here, stay root-only.
record_protect() {   # <record file> -> 0 = as intended (granted, or root-only with the reason on stderr); 1 = not even root-only proved
    local _rp_f="$1" _rp_fd _rp_p _rp_u _rp_id="" _rp_why="" _rp_rc=0
    exec {_rp_fd}<"$_rp_f" || return 1
    # $BASHPID, not $$: in a subshell (`$(record_protect_all ...)`, `( ... )`) the
    # descriptor belongs to the subshell. No pinned path = no grant on a guess.
    _rp_p="/proc/$BASHPID/fd/$_rp_fd"
    if [ ! -r "$_rp_p" ]; then
        exec {_rp_fd}<&-
        printf 'record %s: cannot pin it by descriptor (/proc) -- not protected\n' "$_rp_f" >&2
        return 1
    fi
    _rp_u=$(record_get "$_rp_p" LOCAL_USER 2>/dev/null)
    [ "$(id -u)" != 0 ] || chown root:root "$_rp_p" 2>/dev/null || _rp_rc=1
    chmod 0600 "$_rp_p" 2>/dev/null || _rp_rc=1
    ! command -v setfacl >/dev/null 2>&1 || setfacl -b "$_rp_p" 2>/dev/null || :
    if [ "$_rp_rc" = 0 ] && [ -n "$_rp_u" ] && [ "$_rp_u" != root ]; then
        _rp_id=$(id -u "$_rp_u" 2>/dev/null) || _rp_id=""
        case "$_rp_id" in
            ''|*[!0-9]*|0) _rp_id=""; _rp_why="account $_rp_u has no user id on this host" ;;
        esac
        [ -n "$_rp_why" ] || command -v setfacl >/dev/null 2>&1 \
            || _rp_why="setfacl is missing (install the 'acl' package)"
        [ -n "$_rp_why" ] || setfacl -m "u:$_rp_id:r,m::r" "$_rp_p" 2>/dev/null \
            || _rp_why="setfacl refused -- the filesystem takes no POSIX ACL (on ZFS: zfs set acltype=posixacl)"
        [ -n "$_rp_why" ] || record_access_is "$_rp_p" "$_rp_id" \
            || _rp_why="the ACL read back is not exactly user:$_rp_id:r-- with mask::r--"
        if [ -z "$_rp_why" ]; then exec {_rp_fd}<&-; return 0; fi
        # Failure cleanup: back to root-only, then prove it.
        ! command -v setfacl >/dev/null 2>&1 || setfacl -b "$_rp_p" 2>/dev/null || :
        chmod 0600 "$_rp_p" 2>/dev/null || :
        printf 'record %s stays root-only, %s cannot read it: %s\n' "$_rp_f" "$_rp_u" "$_rp_why" >&2
    fi
    if [ "$_rp_rc" != 0 ] || ! record_access_is "$_rp_p" ""; then
        printf 'record %s: root-only access could not be verified -- not published\n' "$_rp_f" >&2
        _rp_rc=1
    fi
    exec {_rp_fd}<&-
    return "$_rp_rc"
}

# The access check itself: <path> <uid> = exactly the one grant above; <path> ""
# = root-only (0600, no ACL entry beyond the three base ones). The owner is checked
# when running as root (only root writes records); getfacl is needed to prove a
# grant, and without it root-only is proved by mode and by ls showing no '+'.
record_access_is() {   # <path> <uid or ""> -> 0/1
    local _ra_p="$1" _ra_id="$2" _ra_want _ra_got
    if [ "$(id -u)" = 0 ]; then
        [ "$(stat -L -c %u "$_ra_p" 2>/dev/null)" = 0 ] || return 1
    fi
    if [ -n "$_ra_id" ]; then
        [ "$(stat -L -c %a "$_ra_p" 2>/dev/null)" = 640 ] || return 1
        _ra_want=$(printf '%s\n' "user::rw-" "user:$_ra_id:r--" "group::---" "mask::r--" "other::---" | LC_ALL=C sort)
    else
        [ "$(stat -L -c %a "$_ra_p" 2>/dev/null)" = 600 ] || return 1
        _ra_want=$(printf '%s\n' "user::rw-" "group::---" "other::---" | LC_ALL=C sort)
    fi
    if command -v getfacl >/dev/null 2>&1; then
        _ra_got=$(getfacl -n -c -- "$_ra_p" 2>/dev/null | sed 's/[[:space:]]*#.*//' | grep -v '^$' | LC_ALL=C sort) || return 1
        [ "$_ra_got" = "$_ra_want" ]
    else
        [ -z "$_ra_id" ] || return 1
        case "$(ls -lLd -- "$_ra_p" 2>/dev/null | cut -c11)" in '+') return 1 ;; esac
        return 0
    fi
}

# #231 (2026-12-10): one line per field. Most writers build the new version as
# `cat "$cpath"` plus the changed fields, so every activation appended another
# STATE/ACTIVATED_AT/MANAGED_*/... (a Metropolis record: 135 lines after 13 activations).
# Every reader takes the LAST assignment (record_get, record_load; deploy.sh and
# clean-relationships.sh use tail -1), so keeping only the last line of each field
# changes no value. Comments and blank lines stay where they are; a field keeps the
# position of its last assignment.
#
# REV-20261210-B04 round 2 (Reviewer):
# - F3: a record with a line the reader refuses (a malformed value, a name this package
#   does not write, a line that is neither a field nor a comment) is NOT compacted:
#   dropping a malformed earlier duplicate would turn a refused record into an accepted
#   one. It is published as written, and refused as before.
# - F1: the compacted version is written to its own temporary and replaces the
#   candidate by a rename only when it holds exactly the expected number of lines; a
#   short or failed write leaves the candidate whole. Only ever called on a candidate
#   (record_publish), never on a live record.
record_compact() {   # <candidate> -> 0 compacted, 1 left exactly as it was
    local _rc_f="$1" _rc_t _rc_l _rc_k _rc_n=0
    local -A _rc_keys=()
    while IFS= read -r _rc_l || [ -n "$_rc_l" ]; do
        case "$_rc_l" in
            [A-Z]*=*)
                _rc_k="${_rc_l%%=*}"
                record_field_name_ok "$_rc_k" && record_unquote "${_rc_l#*=}" || return 1
                [ -n "${_rc_keys[$_rc_k]+x}" ] || { _rc_keys[$_rc_k]=1; _rc_n=$((_rc_n + 1)); } ;;
            *)
                _rc_k="${_rc_l#"${_rc_l%%[![:space:]]*}"}"
                case "$_rc_k" in ''|'#'*) _rc_n=$((_rc_n + 1)) ;; *) return 1 ;; esac ;;
        esac
    done < "$_rc_f"
    _rc_t=$(record_tmp "$_rc_f.compact") || return 1
    awk 'NR == FNR { if ($0 ~ /^[A-Z][A-Za-z0-9_]*=/) { k = $0; sub(/=.*/, "", k); last[k] = FNR }; next }
         { if ($0 ~ /^[A-Z][A-Za-z0-9_]*=/) { k = $0; sub(/=.*/, "", k); if (last[k] != FNR) next }; print }' \
        "$_rc_f" "$_rc_f" > "$_rc_t" \
        && [ "$(wc -l < "$_rc_t")" -eq "$_rc_n" ] \
        && mv -f "$_rc_t" "$_rc_f" \
        || { rm -f "$_rc_t"; return 1; }
}

# A new record version: protected while it is still the temporary file, then moved
# into place (a rename keeps the inode, so the ACL travels with it). A temporary
# that cannot be proved root-only is removed, never published. It is compacted first
# (#231); a candidate record_compact leaves as it was is published as written.
record_publish() {   # <tmp> <record> -> 0, or 1 (tmp removed)
    record_compact "$1" || :
    record_protect "$1" || { rm -f "$1"; return 1; }
    mv -f "$1" "$2" || { rm -f "$1"; return 1; }
}

# The temporary a writer redirects into, created 0600 BEFORE anything is written,
# whatever the caller's umask: `} > "$(record_tmp "$f.new")"`. Prints the path, or
# nothing (the redirection then fails and the write with it).
record_tmp() {   # <path> -> stdout: path
    rm -f "$1" 2>/dev/null || return 1
    # umask, and chmod at once: a default ACL on the directory would override the umask.
    ( umask 077 && : > "$1" ) && chmod 0600 "$1" || return 1
    ! command -v setfacl >/dev/null 2>&1 || setfacl -b "$1" 2>/dev/null || :
    printf '%s' "$1"
}

# The same rule over every record in a directory, in place; prints how many changed
# owner, mode or ACL. For the records written before this (deploy.sh) -- including
# the rounds 1-2 group grant, which this drops.
record_protect_all() {   # <dir> -> stdout: count changed
    local _rpa_d="$1" _rpa_f _rpa_was _rpa_n=0
    # *.conf*: the records, and their archives (.conf.removed-<ts>) and leftovers
    # (.conf.new) -- an older grant on those must go as well.
    for _rpa_f in "$_rpa_d"/*.conf "$_rpa_d"/*.conf.*; do
        [ -f "$_rpa_f" ] || continue
        _rpa_was=$(record_access_state "$_rpa_f")
        record_protect "$_rpa_f" || continue
        [ "$(record_access_state "$_rpa_f")" = "$_rpa_was" ] || _rpa_n=$((_rpa_n + 1))
    done
    printf '%s' "$_rpa_n"
}
record_access_state() { stat -c '%u %g %a' "$1" 2>/dev/null; getfacl -n -c -- "$1" 2>/dev/null; }

# Returns 1 when the file cannot be read and 2 when it is not a record: a line
# that is neither blank, a comment nor KEY=value, or a value with an unclosed
# quote. Fields before the bad line are already assigned by then, which is
# also what `.` left behind when it stopped at a parse error; a caller that
# treats "cannot read" as "must refuse" (coverage_conflicts) checks the status.
record_load() {   # <set> <file> -> assigns every field; clears what the last load into <set> assigned
    local _rl_set="$1" _rl_file="$2" _rl_line _rl_key _rl_f _rl_mode="" _rl_target=""
    local _rl_seen="RECORD_FIELDS_$1"
    [ -r "$_rl_file" ] || return 1
    for _rl_f in ${!_rl_seen-}; do printf -v "$_rl_f" ''; done
    while IFS= read -r _rl_line || [ -n "$_rl_line" ]; do
        case "$_rl_line" in
            [A-Z]*=*) ;;
            *) # blank or comment lines pass; anything else is not a record
               _rl_f="${_rl_line#"${_rl_line%%[![:space:]]*}"}"
               case "$_rl_f" in ''|'#'*) continue ;; *) return 2 ;; esac ;;
        esac
        _rl_key="${_rl_line%%=*}"
        record_field_name_ok "$_rl_key" \
            || die "$_rl_file: '$_rl_key' is not a field name this package writes -- refusing to read the file as a record"
        record_field_allowed "$_rl_set" "$_rl_key" \
            || die "$_rl_file: '$_rl_key' is not a field name this package writes in a $_rl_set record -- refusing to read the file as a record"
        record_unquote "${_rl_line#*=}" || return 2
        printf -v "$_rl_key" '%s' "$REPLY"
        case "$_rl_key" in RUX_MODE) _rl_mode="$REPLY" ;; CLIENT_TARGET) _rl_target="$REPLY" ;; esac
        case " ${!_rl_seen-} " in
            *" $_rl_key "*) ;;
            *) printf -v "$_rl_seen" '%s' "${!_rl_seen-}${!_rl_seen:+ }$_rl_key" ;;
        esac
    done < "$_rl_file"
    # THE RELATIONSHIP'S KIND IS VALIDATED HERE, before any reader dispatches on
    # it (REV-20261017-152 F1.2). An unknown value used to load cleanly and fall
    # through to the copy meaning -- `snaponyl` with an empty target read as a
    # sync relationship. Absent stays the legacy meaning; anything present must
    # be a kind this package writes, and snaponly never names a target.
    if [ "$_rl_set" = client ]; then
        record_client_mode_ok "$_rl_mode" "$_rl_target" \
            || die "$_rl_file: RUX_MODE='$_rl_mode' with CLIENT_TARGET='$_rl_target' is not a relationship kind this package writes (backup, sync, local, snaponly; snaponly has no target) -- refusing to act on it"
    fi
}

# record_client_mode_ok <RUX_MODE> <CLIENT_TARGET> -> 0 when the pair is legal.
# Shared by record_load and by readers that use record_get on OTHER records
# (snaponly_assert_source_free), so both judge a record the same way.
record_client_mode_ok() {
    case "$1" in
        ''|backup|sync|local) return 0 ;;
        snaponly) [ -z "$2" ] ;;
        *) return 1 ;;
    esac
}
