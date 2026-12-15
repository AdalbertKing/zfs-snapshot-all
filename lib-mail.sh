# lib-mail.sh -- can this host deliver its mail, and its route through a mail provider.
#
# Split out of deploy.sh on 2026-12-12 (REV-20261212-B12, F10 Poczta, #181) so the GUI's
# mail window (zfs-backup.sh mail) runs the SAME code as deploy.sh --smtp-relay: the
# delivery verdict, the test mail with its result from the postfix log, the relay setup
# with its backup and restore, and the sender rewrite. Sourced by deploy.sh and
# zfs-backup.sh; needs from the includer only log, warn (both have them) and, for
# installing libsasl2-modules, apt_install_with_fallback when it exists.
#
# Globals it reads (the includer sets them): SMTP_RELAY SMTP_USER SMTP_PASSWORD SMTP_FROM,
# NOTIFY_EMAIL NOTIFY_EMAIL_GIVEN REPO_DIR, MAIL_PROBE_WAIT, SMTP_POSTFIX_DIR, ZFS_MAIL_LOG.

# smtp_relay_args_check RELAY USER FROM -- prints why the values are unusable, rc 1.
# They end up in postfix maps and main.cf, so they are checked as data before anything
# runs: a host name, a port, an account and an address, no spaces, no control characters.
smtp_relay_args_check() {
    local relay="$1" user="$2" from="$3" host port
    host="${relay%%:*}"; port=587
    case "$relay" in *:*) port="${relay#*:}" ;; esac
    case "$host" in
        ''|-*|*[!A-Za-z0-9.-]*) echo "--smtp-relay: '$host' is not a host name (letters, digits, dots, hyphens)"; return 1 ;;
    esac
    case "$port" in
        ''|*[!0-9]*) echo "--smtp-relay: port '$port' is not a number"; return 1 ;;
    esac
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || { echo "--smtp-relay: port $port is out of range"; return 1; }
    case "$user" in
        *[[:space:]]*|*[[:cntrl:]]*|-*) echo "--smtp-user: '$user' contains a space or control character, or starts with '-'"; return 1 ;;
    esac
    if [ -n "$from" ]; then
        case "$from" in
            *[[:space:]]*|*[[:cntrl:]]*|*[\<\>\"\']*) echo "--smtp-from: '$from' is not a plain address"; return 1 ;;
            ?*@?*.?*) ;;
            *) echo "--smtp-from: '$from' is not an address (name@domain)"; return 1 ;;
        esac
    fi
    return 0
}

# ---- can this host actually DELIVER an alert? ------------------------------
#
# `command -v mail` only proves a client binary exists. Delivery needs an MTA
# behind it, and the two are separate packages: on Proxmox the installer sets
# postfix up for us, which is why this never surfaced here, but a plain Debian
# can end up with mailutils and no working transport at all. A deploy that
# "succeeded" onto a host whose alerts silently go nowhere is the same class of
# failure as a quiesce that returns 0 without freezing anything -- so it gets a
# verdict of its own rather than a warning that scrolls past.
#
# What is deliberately NOT inferred: whether REMOTE delivery works. Debian's
# "Local only" postfix profile sets inet_interfaces=loopback-only, which stops
# it RECEIVING and says nothing about whether it can send outbound -- reading
# main.cf would produce a confident wrong answer. The queue after a real send
# is the only honest signal, and that is what the test-mail path checks.

# The sendmail(8) interface every MTA on Debian provides -- postfix, exim4,
# msmtp-mta, ssmtp, nullmailer. Checked by path, not `command -v`: /usr/sbin is
# not on every PATH this script may be invoked with.
mta_present() {
    [ -x /usr/sbin/sendmail ] || [ -x /usr/lib/sendmail ]
}

# Which one, for the operator who now has to fix it. Best-effort, never fatal.
mta_name() {
    if command -v postconf >/dev/null 2>&1;   then echo postfix
    elif command -v exim4 >/dev/null 2>&1;    then echo exim4
    elif command -v msmtp >/dev/null 2>&1;    then echo msmtp
    elif mta_present;                         then echo "an MTA"
    else                                           echo none
    fi
}

# Messages still waiting. Empty output means "could not tell" -- NOT zero, so a
# caller cannot read an unsupported MTA as proof of an empty queue. That rule
# has to hold when the queue COMMAND fails, too: piping a failed postqueue into
# the awk below used to hit the END{print 0} branch and report a queue nobody
# could inspect as empty (REV-20260806-046 F2), so the exit status is checked
# before any counting happens.
mail_queue_depth() {
    local out
    if command -v postqueue >/dev/null 2>&1; then
        out=$(postqueue -p 2>/dev/null) || return 0
        printf '%s\n' "$out" | awk '/^-- [0-9]+ Kbytes in [0-9]+ Request/ {print $5; f=1} END {if (!f) print 0}'
    elif command -v exim4 >/dev/null 2>&1; then
        exim4 -bpc 2>/dev/null
    fi
}

# One line of verdict, in every mode. This is a PASSIVE audit: it can prove
# negatives (no mail(1), no MTA, mail stuck in the queue, a queue nobody can
# read) but it cannot prove delivery -- only the test-mail probe below observes
# an actual dispatch, and even that only shows the message left THIS host.
# Returns non-zero when the host cannot be shown ready: missing pieces and a
# stuck queue are failures, an unreadable queue is UNVERIFIED and still counts.
# Return 0 means "prerequisites present, nothing queued" -- never "can send"
# (REV-20260806-046 F1: that claim was never in the evidence).
alert_delivery_verdict() {
    if ! command -v mail >/dev/null 2>&1; then
        warn "  ALERTING IS NOT WIRED UP: no 'mail' command. Every backup failure on this host would be silent."
        warn "    fix: apt-get install mailutils   (pulls a default MTA on Debian)"
        return 1
    fi
    if ! mta_present; then
        warn "  ALERTING IS NOT WIRED UP: 'mail' exists but no MTA provides sendmail(8), so nothing can leave this host."
        warn "    fix: deploy.sh --smtp-relay=SMTP-SERVER:587 --smtp-user=ACCOUNT   (installs and configures postfix for your mail provider),"
        warn "         or apt-get install postfix / exim4 / msmtp-mta and configure it yourself"
        return 1
    fi
    local q; q=$(mail_queue_depth)
    case "$q" in ''|*[!0-9]*)
        # Unreadable queue is NOT an empty queue -- and non-numeric garbage is
        # unreadable, not "not greater than zero". Until REV-20260806-046 F2
        # this branch log()ged and returned 0, so a host whose queue could not
        # be inspected at all still ended "audit clean": a verdict derived
        # from missing data, the same fail-open shape as reporting a backup
        # fine because the check itself did not run. warn() feeds PROBLEMS,
        # so --check-only ends non-zero, matching the contract above.
        warn "  alert delivery UNVERIFIED: $(mta_name) present but its queue cannot be inspected here -- dispatch is unproven, not proven"
        warn "    this audit can read postfix (postqueue) and exim4 queues; anything else needs a manual look"
        return 1
    ;; esac
    if [ "$q" -gt 0 ]; then
        warn "  mail transport present ($(mta_name)) but $q message(s) are STUCK IN THE QUEUE -- alerts are being written and not delivered."
        mail_queue_explain
        warn "    look: mailq   and   tail -20 /var/log/mail.log"
        return 1
    fi
    # An empty queue proves only that nothing is WAITING. It says nothing
    # about routing, DNS/MX, relay auth or sender acceptance -- outbound 25
    # can be walled off and this branch still runs. "This host can send" was
    # a confident positive derived from the absence of queued work; what the
    # evidence supports is prerequisites-OK, delivery unverified.
    log "  alert delivery: $(mta_name) present, no queued mail -- prerequisites OK; actual delivery UNVERIFIED in this run (--test-mail probes it)"
    return 0
}

# The ACTIVE half of the verdict: submit one real message, then watch the
# local queue. Extracted from the Phase 4 inline block (REV-20260806-046 F3)
# so test/alertmail/run.sh can pin its claims to its evidence. What a drained
# queue proves is BOUNDED: the message left this MTA. A smarthost can still
# bounce it, a recipient can still reject it, a bounce can arrive after the
# three-second look -- so the strongest statement this function may make is
# "local dispatch observed", never end-to-end delivery. Returns non-zero when
# the probe could not submit or the message is still sitting in the queue.
alert_delivery_probe() {
    local email="$1" q_before q_after
    log "sending a test email to probe delivery from THIS host..."
    # Sent directly, NOT through notify-fail.sh: since v4 that only queues, so
    # routing the delivery smoke test through it would prove nothing about mail.
    q_before=$(mail_queue_depth)
    local sent_at h body msgid
    sent_at=$(date '+%Y-%m-%d %H:%M:%S')
    h=$(hostname -f 2>/dev/null || hostname)
    body="deploy.sh: test delivery from $h at $sent_at"
    # REV-20261122-B01 F2: the message carries its own Message-ID, so the log line about
    # ITS hand-over can be found (postfix logs "QID: message-id=<...>"). mail(1) on Debian
    # (bsd-mailx, mailutils) takes -a as a header -- measured on pve14, pve10, pve13. A
    # mail(1) that refuses it is retried without; the result is then UNKNOWN, not guessed.
    msgid="zfs-backup-probe-$(date +%s)-$$@$h"
    if ! printf '%s\n' "$body" | mail -a "Message-ID: <$msgid>" -s "[ZFS BACKUP] test na $h" "$email" 2>/dev/null; then
        msgid=""
        printf '%s\n' "$body" | mail -s "[ZFS BACKUP] test na $h" "$email"
    fi
    if [ "$?" -ne 0 ]; then
        # Until REV-046 the submission was fire-and-forget: mail(1) could exit
        # non-zero and the run still told the operator to go check an inbox.
        warn "  the test message was NOT ACCEPTED: mail(1) exited non-zero -- nothing was submitted, so nothing can arrive"
        warn "    look: tail -20 /var/log/mail.log"
        return 1
    fi
    # Then actually LOOK. Until 2026-08-04 this was fire-and-forget: it told the
    # operator to check an inbox and a log by hand, which on a fresh host is
    # exactly the check nobody performs. A message still queued a few seconds
    # later has not been delivered -- that is not proof of permanent failure
    # (a deferred retry may still succeed), but it is proof that "the mail was
    # sent" is not yet true, and saying so beats implying it is.
    # Polled, not one fixed look: a relay login (U3) takes a few seconds, and a drained
    # queue ends the wait at once.
    local waited=0
    while :; do
        sleep 1; waited=$((waited + 1))
        q_after=$(mail_queue_depth)
        [ "$q_after" = 0 ] && break
        [ "$waited" -ge "${MAIL_PROBE_WAIT:-3}" ] && break
    done
    case "$q_after" in
    ''|*[!0-9]*)
        log "check the target inbox ($email) and/or 'tail -20 /var/log/mail.log' to confirm delivery."
        log "  (queue depth could not be read for $(mta_name) -- no verdict on dispatch, only that mail(1) accepted it)"
        ;;
    0)
        log "  local queue empty after the submission; recipient delivery is NOT independently verified. Confirm arrival at $email."
        mail_dispatch_result "$msgid" "$sent_at" || return 1
        ;;
    *)
        warn "  the test message is STILL QUEUED ($q_after in the queue, ${q_before:-?} before the send) -- it has not been delivered yet"
        mail_queue_explain
        warn "    this host can hold mail but has not shown it can send it. Look: mailq / tail -20 /var/log/mail.log"
        return 1
        ;;
    esac
    return 0
}

# --- why mail waits, and how to get it out (first install 2026-11-18, U2/U3) ---------------
# U2: deploy saw the test mail stuck in the queue and said only "look: mailq". postfix
# writes WHY next to every deferred message; that line is the answer, so it is shown,
# with the one remedy each known cause has. Explanation lines carry four spaces, so
# they do not count as extra problems in warn().

# mail_queue_flush -- #R4 (a production host 2026-12-15): after a new route, the mails stuck on the
# old one are sent again over it at once (postqueue -f); else the probe that follows reads their
# old deferral reason and fails. postfix only; nothing else is touched.
mail_queue_flush() {
    command -v postqueue >/dev/null 2>&1 || return 0
    postqueue -f >/dev/null 2>&1 || :
    return 0
}

# mail_direct_route_check RECIPIENT -- #R2 (a production host 2026-12-15): postfix sending straight to
# the recipient's MX on port 25, the port blocked by the provider: 9 mails waited a week and
# nobody knew. With no relay (postconf relayhost empty) the MX is looked up (dig, else host;
# no MX = the domain itself) and port 25 is tried. rc 1 = said loudly (warn); rc 0 = a relay,
# a local recipient, or port 25 answers. A lookup tool missing is UNVERIFIED, said, rc 0.
mail_direct_route_check() {
    local rcpt="$1" relay dom mx
    command -v postconf >/dev/null 2>&1 || return 0
    relay=$(postconf -h relayhost 2>/dev/null)
    if [ -n "$relay" ]; then log "  mail route: relay $relay"; return 0; fi
    case "$rcpt" in *@*) dom="${rcpt##*@}" ;; *) log "  mail route: local recipient '$rcpt', no outbound check"; return 0 ;; esac
    case "$dom" in ''|*[!A-Za-z0-9.-]*) warn "  mail route: the recipient's domain '$dom' is not a host name -- not checked"; return 1 ;; esac
    if command -v dig >/dev/null 2>&1; then
        mx=$(dig +short MX "$dom" 2>/dev/null | sort -n | awk 'NF >= 2 { print $2; exit }')
    elif command -v host >/dev/null 2>&1; then
        mx=$(host -t MX "$dom" 2>/dev/null | awk '/mail is handled by/ { print $NF; exit }')
    else
        log "  mail route: direct to the recipient's mail server, port 25 UNVERIFIED (no dig or host to find it)"
        return 0
    fi
    mx="${mx%.}"; [ -n "$mx" ] || mx="$dom"
    if smtp_port_open "$mx" 25; then
        log "  mail route: direct to $mx:25 (mail server of $dom) -- the port answers"
        return 0
    fi
    warn "  MAIL WILL NOT LEAVE THIS HOST: no relay, and port 25 of $mx (mail server of $dom) does not answer from here"
    warn "    alerts wait in the queue unseen. Send through your provider: deploy.sh --smtp-relay=SERVER:587 --smtp-user=ACCOUNT, or F10 -> Poczta (relay and login)"
    return 1
}

# mail_queue_reasons -- distinct deferral reasons from the postfix queue, at most 3.
# Empty when the queue cannot be read or the MTA is not postfix.
mail_queue_reasons() {
    command -v postqueue >/dev/null 2>&1 || return 0
    postqueue -p 2>/dev/null \
        | sed -n 's/^[[:space:]]*(\(.*\))[[:space:]]*$/\1/p' | sort -u | head -3
}

# mail_reason_hint REASON -- the remedy for a known cause, or nothing. MAIL_HINT_TOOL=window
# (zfs-backup.sh mail, the F10 window) names the window's fields instead of deploy.sh options.
mail_reason_hint() {
    if [ "${MAIL_HINT_TOOL:-}" = window ]; then
        case "$1" in
            *"connect to "*":25: "*|*"connect to "*":25:"*)
                echo "outbound port 25 is blocked or unreachable from here -- send through your mail provider: F10 -> Poczta -> relay SERVER:587 and the login of a sending mailbox" ;;
            *"Sender address rejected"*|*"sender address rejected"*|*"5.7.1"*[Ss]"ender"*)
                echo "the server refuses the sender address of this host (root@<host>) -- F10 -> Poczta -> sender: an address that server accepts" ;;
            *"DMARC"*|*"SPF"*|*"not authorized to send"*)
                echo "the server will not accept mail from this host's domain -- F10 -> Poczta: relay and login of a sending mailbox, sender = that mailbox's address" ;;
            *"Relay access denied"*|*"relay access denied"*|*"Authentication required"*|*"authentication required"*|*"5.7.0"*|*"not permitted to relay"*)
                echo "the server relays only for logged-in users -- F10 -> Poczta -> login (and its password)" ;;
            *"SASL authentication failed"*|*"authentication failed"*|*" 535 "*|*" 535-"*)
                echo "the mail server rejected the login -- F10 -> Poczta -> login: type the password again" ;;
            *"must issue a STARTTLS"*|*"TLS is required"*|*"Cannot start TLS"*|*"TLS handshake"*)
                echo "TLS with the mail server failed -- port 465 needs TLS from the first byte (relay SERVER:465), 587 uses STARTTLS" ;;
            *"Host or domain name not found"*|*"Name service error"*|*"No address associated"*)
                echo "a host name in the route does not resolve -- check DNS on this host (getent hosts NAME)" ;;
            *"Connection timed out"*|*"Connection refused"*|*"Network is unreachable"*|*"No route to host"*)
                echo "this host cannot reach the mail server -- a firewall, a wrong port, or no route" ;;
        esac
        return 0
    fi
    case "$1" in
        *"connect to "*":25: "*|*"connect to "*":25:"*)
            echo "outbound port 25 is blocked or unreachable from here -- send through your mail provider instead: deploy.sh --smtp-relay=SMTP-SERVER:587 --smtp-user=ACCOUNT" ;;
        *"Sender address rejected"*|*"sender address rejected"*|*"5.7.1"*[Ss]"ender"*)
            echo "the server refuses the sender address of this host (root@<host>) -- give it one it accepts: deploy.sh --smtp-relay=... --smtp-from=ACCOUNT@DOMAIN" ;;
        *"DMARC"*|*"SPF"*|*"not authorized to send"*)
            echo "the server will not accept mail from this host's domain -- log in with your account and send as it: deploy.sh --smtp-relay=SERVER:587 --smtp-user=ACCOUNT --smtp-from=ACCOUNT@DOMAIN" ;;
        *"Relay access denied"*|*"relay access denied"*|*"Authentication required"*|*"authentication required"*|*"5.7.0"*|*"not permitted to relay"*)
            echo "the server relays only for logged-in users -- add --smtp-user=ACCOUNT (the password is asked for)" ;;
        *"SASL authentication failed"*|*"authentication failed"*|*" 535 "*|*" 535-"*)
            echo "the mail server rejected the login -- run deploy.sh --smtp-relay=... --smtp-user=... again and retype the password" ;;
        *"must issue a STARTTLS"*|*"TLS is required"*|*"Cannot start TLS"*|*"TLS handshake"*)
            echo "TLS with the mail server failed -- port 465 needs TLS from the first byte (--smtp-relay=SERVER:465), 587 uses STARTTLS" ;;
        *"Host or domain name not found"*|*"Name service error"*|*"No address associated"*)
            echo "a host name in the route does not resolve -- check DNS on this host (getent hosts NAME)" ;;
        *"Connection timed out"*|*"Connection refused"*|*"Network is unreachable"*|*"No route to host"*)
            echo "this host cannot reach the mail server -- a firewall, a wrong port, or no route; test: deploy.sh --check-only --smtp-relay=SERVER:PORT" ;;
    esac
}

mail_queue_explain() {
    local r h shown=0
    while IFS= read -r r; do
        [ -n "$r" ] || continue
        warn "    why: $r"
        h=$(mail_reason_hint "$r"); [ -n "$h" ] && warn "    fix: $h"
        shown=1
    done <<EOF
$(mail_queue_reasons)
EOF
    if [ "$shown" = 0 ] && command -v exim4 >/dev/null 2>&1; then
        warn "    why: exim4 keeps it in its log -- tail -20 /var/log/exim4/mainlog"
    fi
}

# mail_dispatch_result MSGID SINCE -- after a drained queue, what postfix logged for THIS
# message: its queue id from the cleanup line "QID: message-id=<MSGID>", then the last
# delivery line of that queue id. A drained queue is not a sent message: live, pve14
# 2026-11-22, the relay answered "550 5.7.1 rejected by DMARC", postfix bounced the
# message, the queue emptied, and the probe used to say "LEFT THIS MTA".
# REV-20261122-B01 F2: only a line of THIS message's queue id counts. No such line
# (journald keeping only warnings, no /var/log/mail.log, not postfix, no Message-ID)
# is UNKNOWN and said so -- never another message's result.
#   rc 1 only for status=bounced of this message; otherwise rc 0.
mail_dispatch_result() {
    local msgid="$1" since="$2" src="" qid="" line="" why h ml="${ZFS_MAIL_LOG:-/var/log/mail.log}"
    if [ -z "$msgid" ]; then
        log "  hand-over UNKNOWN: mail(1) did not take the Message-ID header, so no log line can be tied to this message -- confirm arrival at the inbox"
        return 0
    fi
    if ! command -v postconf >/dev/null 2>&1; then
        log "  hand-over UNKNOWN: only postfix logs are read here, this host runs $(mta_name) -- confirm arrival at the inbox"
        return 0
    fi
    if command -v journalctl >/dev/null 2>&1; then
        src=$(journalctl --since "$since" -o cat 2>/dev/null)
        qid=$(printf '%s\n' "$src" | grep -F "message-id=<$msgid>" | head -1 | sed -n 's/^\([0-9A-Za-z]*\): message-id=.*/\1/p')
        [ -n "$qid" ] && line=$(printf '%s\n' "$src" | grep "^$qid: .*status=" | tail -1)
    fi
    if [ -z "$qid" ] && [ -r "$ml" ]; then
        qid=$(grep -F "message-id=<$msgid>" "$ml" 2>/dev/null | head -1 \
              | sed -n 's/.*postfix\/cleanup\[[0-9]*\]: \([0-9A-Za-z]*\): message-id=.*/\1/p')
        if [ -n "$qid" ]; then
            line=$(grep " $qid: .*status=" "$ml" 2>/dev/null | tail -1)
            line="${line#*]: }"
        fi
    fi
    case "$line" in
        *status=bounced*)
            warn "  the mail server REFUSED the test message (queue id $qid) -- it will never arrive:"
            why="${line#*status=bounced }"; why="${why#(}"; why="${why%)}"
            warn "    why: $why"
            h=$(mail_reason_hint "$why"); [ -n "$h" ] && warn "    fix: $h"
            return 1 ;;
        *relay=local*status=sent*)
            log "  postfix log: $line"
            log "  delivered on this host (local delivery); a forward from there is another message, not followed here" ;;
        "")
            if [ -n "$qid" ]; then
                log "  hand-over UNKNOWN: no delivery line for this message (queue id $qid) -- cannot verify; confirm arrival at the inbox"
            else
                log "  hand-over UNKNOWN: postfix's record of this message (Message-ID <$msgid>) is in neither the journal nor /var/log/mail.log -- journald may keep only warnings (MaxLevelStore); cannot verify, confirm arrival at the inbox"
            fi ;;
        *)
            log "  postfix log: $line" ;;
    esac
    return 0
}

# smtp_port_open HOST PORT -- a TCP connection can be opened, within 8 seconds.
smtp_port_open() {
    timeout 8 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null
}

# smtp_read_password -- into SMTP_PASSWORD: the file's first line, or the terminal
# without echo. Before Phase 1, so a missing password stops the run before it changes
# anything.
smtp_confirm_host() {
    local fq ips site ans
    fq=$(hostname -f 2>/dev/null || hostname)
    ips=$(hostname -I 2>/dev/null | tr -s ' ' | sed 's/ $//')
    site=""
    [ -x "${REPO_DIR:-}/zfs-backup.sh" ] && site=$("$REPO_DIR/zfs-backup.sh" settings get alerts.site 2>/dev/null | tail -1)
    case "$site" in -|*[[:space:]]*) site="" ;; esac
    local who="this host: $fq${ips:+ ($ips)}, firm: ${site:-[none set]}"
    log "  mail relay ${SMTP_RELAY} goes on $who"
    if [ -z "$SMTP_PASSWORD_FILE" ] && { : < /dev/tty; } 2>/dev/null; then
        printf 'Configure the mail relay %s on %s? [y/N] ' "$SMTP_RELAY" "$who" > /dev/tty
        IFS= read -r ans < /dev/tty || ans=""
        case "$ans" in y|Y|yes|YES|t|T|tak|TAK) ;; *) die "mail relay not configured: not confirmed for $fq (nothing changed)" ;; esac
    fi
}

smtp_read_password() {
    if [ -n "$SMTP_PASSWORD_FILE" ]; then
        [ -r "$SMTP_PASSWORD_FILE" ] || die "--smtp-password-file: cannot read '$SMTP_PASSWORD_FILE'"
        IFS= read -r SMTP_PASSWORD < "$SMTP_PASSWORD_FILE" || [ -n "$SMTP_PASSWORD" ] \
            || die "--smtp-password-file: '$SMTP_PASSWORD_FILE' is empty"
    elif { : < /dev/tty; } 2>/dev/null; then
        printf 'SMTP password for %s at %s: ' "$SMTP_USER" "${SMTP_RELAY%%:*}" > /dev/tty
        IFS= read -rs SMTP_PASSWORD < /dev/tty
        echo > /dev/tty
    else
        die "--smtp-user needs a password and there is no terminal to ask on -- use --smtp-password-file=FILE"
    fi
    [ -n "$SMTP_PASSWORD" ] || die "the SMTP password is empty"
    case "$SMTP_PASSWORD" in *[[:cntrl:]]*) die "the SMTP password contains a control character" ;; esac
}

# smtp_relay_preflight -- before Phase 1 (REV-20261122-B01 F1). --smtp-relay configures
# postfix; it never replaces another MTA. Replacing exim4/msmtp is a package swap with no
# way back inside this run (the reviewer: "outside the claimed rollback transaction"), so
# a host whose mail already goes through another MTA is refused before anything changes,
# with the command that converts it. A host with NO MTA gets postfix now, BEFORE Phase 1
# installs mailutils: on Debian mailutils pulls exim4 in as the default MTA (pve14,
# 2026-11-18), and installing postfix after it would be exactly that swap. This install is
# not undone if a later step fails, and the run says so.
smtp_relay_preflight() {
    command -v postconf >/dev/null 2>&1 && return 0
    if mta_present; then
        die "--smtp-relay configures postfix, and this host's mail goes through $(mta_name) -- it does not replace another mail transport; nothing was changed.
    To switch to postfix: apt-get install postfix (apt removes $(mta_name); choose \"Local only\"), then run deploy.sh with --smtp-relay again."
    fi
    log "no mail transport on this host: installing postfix for --smtp-relay (\"Local only\"); this install is NOT undone if a later step fails"
    printf '%s\n' "postfix postfix/main_mailer_type select Local only" \
                  "postfix postfix/mailname string $(hostname -f 2>/dev/null || hostname)" \
        | debconf-set-selections 2>/dev/null || true
    ( export DEBIAN_FRONTEND=noninteractive; apt_install_with_fallback postfix ) \
        || die "postfix could not be installed${APT_LAST_ERR:+: $APT_LAST_ERR} -- nothing else was changed"
    command -v postconf >/dev/null 2>&1 || die "postfix was installed but postconf is not on PATH -- stopping before Phase 1"
}

# smtp_relay_setup -- U3: postfix sends through RELAY (host[:port], 587 default) with
# the account's login, TLS required, and the sender of this host rewritten to an
# address the server accepts (a provider answered "553 5.7.1 Sender address rejected" for
# root@pve.<site>.lan). A working configuration of that install, 2026-11-18, is the model.
#
# Before any change, main.cf, sasl_passwd(.db) and smtp_generic are copied to one
# backup directory; any failure puts them back (or removes what did not exist) and
# returns 1. Success is read back from postconf, not assumed from rc 0.
smtp_relay_setup() {
    local pd="${SMTP_POSTFIX_DIR:-/etc/postfix}" host port hp from old ts bak f rc=0
    host="${SMTP_RELAY%%:*}"; port=587
    case "$SMTP_RELAY" in *:*) port="${SMTP_RELAY#*:}" ;; esac
    hp="[$host]:$port"
    from="$SMTP_FROM"
    [ -z "$from" ] && case "$SMTP_USER" in ?*@?*.?*) from="$SMTP_USER" ;; esac

    log "  mail relay: $hp${SMTP_USER:+, login $SMTP_USER}${from:+, sender $from}"
    if ! smtp_port_open "$host" "$port"; then
        warn "  cannot open a connection to $host:$port from this host -- nothing was changed (firewall, wrong port or name?)"
        return 1
    fi

    # postfix comes from smtp_relay_preflight, before Phase 1 (REV-20261122-B01 F1).
    if ! command -v postconf >/dev/null 2>&1; then
        warn "  postfix is not installed -- the mail relay was not configured; nothing was changed"
        return 1
    fi
    if [ -n "$SMTP_USER" ] && command -v dpkg >/dev/null 2>&1 && ! dpkg -s libsasl2-modules >/dev/null 2>&1; then
        # Without it postfix has no SASL mechanism and every login fails ("no mechanism available").
        # Adds a library and replaces nothing; it stays if a later step fails, and that is said.
        log "  installing libsasl2-modules (postfix's login mechanisms; stays installed even if a later step fails)"
        ( export DEBIAN_FRONTEND=noninteractive
          if declare -F apt_install_with_fallback >/dev/null; then apt_install_with_fallback libsasl2-modules
          else apt-get install -y -q libsasl2-modules >/dev/null 2>&1; fi ) \
            || { warn "  libsasl2-modules could not be installed -- postfix could not log in; the mail configuration is unchanged"; return 1; }
    fi

    bak=$(mail_postfix_snapshot) || return 1
    old=$(postconf -h relayhost 2>/dev/null)
    [ -n "$old" ] && [ "$old" != "$hp" ] && log "  replacing relayhost $old (saved in $bak)"

    # A subshell: the first failing step ends it with rc 1, and the restore below runs.
    (
        postconf -e "relayhost = $hp" \
                    "smtp_tls_security_level = encrypt" \
                    "smtp_tls_wrappermode = $([ "$port" = 465 ] && echo yes || echo no)" || exit 1
        # A "Local only" profile routes everything to error:; the relay needs smtp.
        [ "$(postconf -h default_transport 2>/dev/null)" = error ] && { postconf -e "default_transport = smtp" || exit 1; }
        [ "$(postconf -h relay_transport 2>/dev/null)" = error ] && { postconf -e "relay_transport = smtp" || exit 1; }
        if [ -n "$SMTP_USER" ]; then
            ( umask 077; printf '%s %s:%s\n' "$hp" "$SMTP_USER" "$SMTP_PASSWORD" > "$pd/sasl_passwd" ) || exit 1
            postmap "hash:$pd/sasl_passwd" || exit 1
            chmod 600 "$pd/sasl_passwd" "$pd/sasl_passwd.db" 2>/dev/null
            postconf -e "smtp_sasl_auth_enable = yes" \
                        "smtp_sasl_password_maps = hash:$pd/sasl_passwd" \
                        "smtp_sasl_security_options = noanonymous" \
                        "smtp_sasl_tls_security_options = noanonymous" || exit 1
        else
            postconf -e "smtp_sasl_auth_enable = no" || exit 1
        fi
        exit 0
    ) || rc=1
    [ "$rc" = 0 ] && [ -n "$from" ] && { smtp_sender_rewrite "$pd" "$from" || rc=1; }
    if [ "$rc" = 0 ]; then
        postfix check >/dev/null 2>&1 || { warn "  'postfix check' failed on the new configuration"; rc=1; }
    fi
    if [ "$rc" = 0 ]; then
        systemctl reload-or-restart postfix >/dev/null 2>&1 || postfix reload >/dev/null 2>&1 \
            || { warn "  postfix did not reload"; rc=1; }
    fi
    if [ "$rc" = 0 ] && [ "$(postconf -h relayhost 2>/dev/null)" != "$hp" ]; then
        warn "  postconf reads relayhost as '$(postconf -h relayhost 2>/dev/null)', not $hp"; rc=1
    fi
    if [ "$rc" != 0 ]; then
        if mail_postfix_restore "$bak"; then
            warn "  the mail relay was NOT configured; the postfix files are put back from $bak (packages installed by this run stay installed)"
        else
            warn "  the mail relay was NOT configured AND the postfix files could not all be put back -- restore them by hand from $bak"
        fi
        return 1
    fi
    log "  postfix now sends through $hp (previous files in $bak)"
    return 0
}

# mail_effective_recipient -- where this host's alerts really go: --email when given,
# else the host setting alerts.email as zfs-backup.sh resolves it (an existing host keeps
# its address in /etc/zfs-alert.conf or settings.conf, which a re-run never overwrites;
# the test mail used to go to the built-in default instead).
mail_effective_recipient() {
    local v=""
    if [ "$NOTIFY_EMAIL_GIVEN" = 0 ] && [ -x "${REPO_DIR:-}/zfs-backup.sh" ]; then
        v=$("$REPO_DIR/zfs-backup.sh" settings get alerts.email 2>/dev/null | tail -1)
    fi
    case "$v" in ''|*[[:space:]]*) v="$NOTIFY_EMAIL" ;; esac
    printf '%s
' "$v"
}

# smtp_sender_rewrite DIR FROM -- smtp_generic_maps: every address of THIS host
# (myhostname, myorigin) leaves as FROM. Exact-domain regexps, so a recipient's address
# is never rewritten; a domain equal to the alert recipient's is skipped for the same
# reason. An smtp_generic_maps someone else set is left alone.
smtp_sender_rewrite() {
    local pd="$1" from="$2" cur want map d o seen="" rdom
    want="regexp:$pd/smtp_generic"
    cur=$(postconf -h smtp_generic_maps 2>/dev/null)
    if [ -n "$cur" ] && [ "$cur" != "$want" ]; then
        warn "  smtp_generic_maps is already '$cur' -- left alone; if the server refuses root@<host>, add $from there"
        return 0
    fi
    local to; to=$(mail_effective_recipient)
    rdom="${to##*@}"; [ "$rdom" = "$to" ] && rdom=""
    # 2026-11-25 (two firms' reports read "From: <the owner>"): with the sender rewritten to
    # the recipient's own address, a mail client that shows contacts by name hides the
    # sender's display name, so every host's mail looks like the admin's own. Said, not
    # refused -- some providers allow nothing else.
    if [ -n "$to" ] && [ "$(printf '%s' "$from" | tr 'A-Z' 'a-z')" = "$(printf '%s' "$to" | tr 'A-Z' 'a-z')" ]; then
        warn "  the sender $from is also the alert recipient: a mail client may show every host's mail as the recipient's own contact name. Use a separate sending mailbox (--smtp-user/--smtp-from)."
    fi
    map=""
    o=$(postconf -xh myorigin 2>/dev/null)
    case "$o" in /*) o=$(head -1 "$o" 2>/dev/null) ;; esac
    for d in "$(postconf -xh myhostname 2>/dev/null)" "$o"; do
        case "$d" in ''|*'$'*) continue ;; esac
        case " $seen " in *" $d "*) continue ;; esac
        seen="$seen $d"
        if [ -n "$rdom" ] && [ "$d" = "$rdom" ]; then
            warn "  not rewriting @$d: it is the alert recipient's domain too"
            continue
        fi
        map="$map/@$(printf '%s' "$d" | sed 's/[].[^$*+?(){}|\\]/\\&/g')\$/ $from
"
    done
    [ -n "$map" ] || { warn "  no host domain to rewrite to $from -- the server may refuse root@<host>"; return 0; }
    printf '%s' "$map" > "$pd/smtp_generic" || return 1
    chmod 644 "$pd/smtp_generic" 2>/dev/null   # addresses only; readable like main.cf, as on a working install
    postconf -e "smtp_generic_maps = $want" || return 1
}

# ---- the mail window (F10 Poczta, #181, owner 2026-12-07; REV-20261212-B12) -------------
# What zfs-backup.sh mail reads and changes. Every change goes through mail_postfix_saved:
# the files are copied first and put back when any step, 'postfix check' or the reload
# fails -- the same transaction smtp_relay_setup has.

# mail_route_read -- three lines: relay, login, sender ("-" for none). The password is
# never read out of sasl_passwd, only the account in front of it.
mail_route_read() {
    local pd="${SMTP_POSTFIX_DIR:-/etc/postfix}" r l="-" s="-" m
    command -v postconf >/dev/null 2>&1 || { printf -- '-\n-\n-\n'; return 0; }
    r=$(postconf -h relayhost 2>/dev/null); r="${r#[}"; r="${r/]/}"; [ -n "$r" ] || r="-"
    if [ "$(postconf -h smtp_sasl_auth_enable 2>/dev/null)" = yes ] && [ -r "$pd/sasl_passwd" ]; then
        l=$(awk 'NF>=2 {sub(/:.*/, "", $2); print $2; exit}' "$pd/sasl_passwd" 2>/dev/null); [ -n "$l" ] || l="-"
    fi
    m=$(postconf -h smtp_generic_maps 2>/dev/null)
    if [ "$m" = "regexp:$pd/smtp_generic" ] && [ -r "$pd/smtp_generic" ]; then
        s=$(awk 'NF>=2 {print $2; exit}' "$pd/smtp_generic" 2>/dev/null); [ -n "$s" ] || s="-"
    elif [ -n "$m" ]; then
        s="($m)"
    fi
    printf '%s\n%s\n%s\n' "$r" "$l" "$s"
}

# mail_postfix_snapshot -- copy the postfix files this program writes into a NEW directory
# and print its path; rc 1 (and nothing printed) if any copy fails. The directory is
# mktemp'd: two transactions in one second never share it, and an ".absent" marker of an
# earlier one can never stand in this one (REV-20261212-B12 NOTE).
mail_postfix_snapshot() {
    local pd="${SMTP_POSTFIX_DIR:-/etc/postfix}" bak f
    bak=$(umask 077; mktemp -d "$pd/zfs-backup-relay.bak-$(date +%Y%m%d-%H%M%S).XXXXXX" 2>/dev/null) \
        || { warn "  cannot create a backup directory in $pd -- mail is unchanged"; return 1; }
    for f in main.cf sasl_passwd sasl_passwd.db smtp_generic; do
        if [ -e "$pd/$f" ]; then cp -p "$pd/$f" "$bak/$f" || { warn "  cannot save $pd/$f -- mail is unchanged"; return 1; }
        else : > "$bak/$f.absent" || { warn "  cannot write $bak -- mail is unchanged"; return 1; }; fi
    done
    printf '%s\n' "$bak"
}

# mail_postfix_restore DIR -- put the files of a snapshot back and reload postfix.
# rc 1 when any file could not be put back: the caller says so, never "nothing changed".
mail_postfix_restore() {
    local pd="${SMTP_POSTFIX_DIR:-/etc/postfix}" bak="$1" f rc=0
    for f in main.cf sasl_passwd sasl_passwd.db smtp_generic; do
        if [ -e "$bak/$f.absent" ]; then rm -f "$pd/$f" || rc=1
        elif [ -e "$bak/$f" ]; then cp -p "$bak/$f" "$pd/$f" || rc=1
        else rc=1; fi
    done
    systemctl reload-or-restart postfix >/dev/null 2>&1 || postfix reload >/dev/null 2>&1 \
        || warn "  postfix did not reload after the files were put back"
    return "$rc"
}

# mail_postfix_saved FUNCTION [ARGS] -- run FUNCTION between a copy of the postfix files and
# their restore on failure; reload postfix on success. rc of the whole: 0 or 1.
mail_postfix_saved() {
    local bak rc=0
    command -v postconf >/dev/null 2>&1 || { warn "  postfix is not installed here -- nothing was changed (deploy.sh --smtp-relay installs it)"; return 1; }
    bak=$(mail_postfix_snapshot) || return 1
    "$@" || rc=1
    [ "$rc" = 0 ] && { postfix check >/dev/null 2>&1 || { warn "  'postfix check' failed on the new configuration"; rc=1; }; }
    [ "$rc" = 0 ] && { systemctl reload-or-restart postfix >/dev/null 2>&1 || postfix reload >/dev/null 2>&1 || { warn "  postfix did not reload"; rc=1; }; }
    if [ "$rc" != 0 ]; then
        if mail_postfix_restore "$bak"; then
            warn "  nothing changed: the postfix files are put back from $bak"
        else
            warn "  the change failed AND the postfix files could not all be put back -- restore them by hand from $bak"
        fi
        return 1
    fi
    log "  postfix reloaded (previous files in $bak)"
    return 0
}

# mail_sender_set FROM -- the sender alone (no relay), e.g. an address of the firm's own
# domain the recipient's server accepts (#182, DMARC). "-" removes OUR rewrite only.
mail_sender_set() {
    local pd="${SMTP_POSTFIX_DIR:-/etc/postfix}" from="$1"
    if [ "$from" = - ]; then
        [ "$(postconf -h smtp_generic_maps 2>/dev/null)" = "regexp:$pd/smtp_generic" ] || { log "  no sender rewrite of this program to remove"; return 0; }
        postconf -e "smtp_generic_maps =" || return 1
        log "  sender rewrite removed: mail leaves as root@$(postconf -h myhostname 2>/dev/null)"
        return 0
    fi
    smtp_sender_rewrite "$pd" "$from" || return 1
    [ "$(postconf -h smtp_generic_maps 2>/dev/null)" = "regexp:$pd/smtp_generic" ] || return 1
    log "  mail of this host leaves as $from"
}

# mail_relay_off -- straight from this host again: no relayhost, no login. The sender
# rewrite and sasl_passwd's backup stay; sasl_passwd itself is emptied (it holds a password).
mail_relay_off() {   # [FROM|-]  also the sender, in the same transaction
    local pd="${SMTP_POSTFIX_DIR:-/etc/postfix}"
    # TLS back to opportunistic (Debian's default): "encrypt" was for the relay; straight to
    # the recipients' servers it would refuse every one without TLS (lab 2026-12-12).
    postconf -e "relayhost =" "smtp_sasl_auth_enable = no" "smtp_tls_security_level = may" "smtp_tls_wrappermode = no" || return 1
    if [ -e "$pd/sasl_passwd" ]; then
        : > "$pd/sasl_passwd" && postmap "hash:$pd/sasl_passwd" || return 1
    fi
    log "  no mail relay: postfix delivers straight to each recipient's mail server (port 25)"
    [ -z "${1:-}" ] || mail_sender_set "$1"
}

# mail_health -- one line; rc 0 fine, 1 mail is not getting out, 3 cannot tell.
# Not getting out (owner 2026-12-07, F10 point 5): a message waiting over an hour, or one
# refused (status=bounced) in the last 24 hours.
mail_health() {
    local now old=0 n=0 b="" bl="" why ml="${ZFS_MAIL_LOG:-/var/log/mail.log}" t
    command -v postqueue >/dev/null 2>&1 || { echo "UNKNOWN: this host runs $(mta_name), not postfix -- only postfix is watched"; return 3; }
    now=$(date +%s)
    # The queue is read whole and its exit status kept (REV-20261212-B12 F1): a queue that
    # cannot be read, or a line of it without an arrival time, is "cannot tell", never an
    # empty queue. An empty queue is postqueue -j printing nothing with rc 0.
    local q qn
    if ! q=$(postqueue -j 2>/dev/null); then
        echo "UNKNOWN: the mail queue could not be read (postqueue -j failed)"; return 3
    fi
    qn=$(printf '%s\n' "$q" | grep -c '[^[:space:]]')
    while IFS= read -r t; do
        n=$((n + 1)); [ $((now - t)) -ge 3600 ] && old=$((old + 1))
    done < <(printf '%s\n' "$q" | sed -n 's/.*"arrival_time": *\([0-9][0-9]*\).*/\1/p')
    if [ "$n" -ne "$qn" ]; then
        echo "UNKNOWN: $qn queue entr(ies), $n with an arrival time -- postqueue -j output not understood"; return 3
    fi
    # Refusals: the journal, else the mail log. Neither readable is "cannot tell".
    local src=0 jo
    if command -v journalctl >/dev/null 2>&1 && jo=$(journalctl -u 'postfix*' --since "$(date -d '-24 hours' '+%F %T')" -o cat 2>/dev/null); then
        src=1; b=$(printf '%s\n' "$jo" | grep -E 'status=(bounced|sent)')
    fi
    if [ -z "$b" ] && [ -r "$ml" ]; then
        src=1
        b=$(tail -n 5000 "$ml" 2>/dev/null | awk -v d1="$(LC_ALL=C date '+%b %e')" -v d2="$(LC_ALL=C date -d '-1 day' '+%b %e')" 'index($0, d1)==1 || index($0, d2)==1' | grep -E 'status=(bounced|sent)')
    fi
    # Refusals AFTER the last message that did leave (sent, not local): a route fixed and
    # proved by a delivered mail clears the mark, a day-long stale one would teach the
    # operator to ignore it.
    local nb
    nb=$(printf '%s\n' "$b" | awk '/status=sent/ && !/relay=local/ {n=0; next} /status=bounced/ {n++; l=$0} END {print n + 0}')
    if [ "${nb:-0}" -gt 0 ]; then
        bl=$(printf '%s\n' "$b" | grep 'status=bounced' | tail -1); why="${bl#*status=bounced }"; why="${why#(}"; why="${why%)}"
        echo "BOUNCED: $nb mail(s) refused in 24 h since the last one that got out, last: $why"
        return 1
    fi
    if [ "$old" -gt 0 ]; then
        why=$(mail_queue_reasons | head -1)
        echo "WAITING: $old mail(s) in the queue over 1 h${why:+ -- $why}"
        return 1
    fi
    if [ "$src" -eq 0 ]; then
        echo "UNKNOWN: neither the postfix journal nor $ml could be read -- refusals cannot be checked"; return 3
    fi
    echo "OK: nothing refused in 24 h, ${n} in the queue, none over 1 h"
    return 0
}
