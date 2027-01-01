#!/bin/bash
# Tests for deploy.sh's alert-delivery audit (REV-20260806-046) -- the
# mta_present/mta_name/mail_queue_depth/alert_delivery_verdict quartet that
# decides whether "this host's alerts can leave the building" counts against
# --check-only's exit code.
#
# The review's finding class is FALSE HEALTH: a verdict that reports a host
# able to send mail when the evidence it measured proves no such thing.
# Three concrete shapes, all pinned here:
#   F2  queue unreadable (unsupported MTA, failed postqueue, garbage output)
#       used to log() and return 0 -- "audit clean" on a host nobody inspected;
#   F1  an empty queue used to print "this host can send" -- a delivery claim
#       derived from the absence of queued work;
#   F3  a drained queue after the test mail used to read as "dispatched" --
#       true only of the LOCAL queue, silent about the relay/recipient.
#
# Functions are extracted from deploy.sh by sed pattern (the technique of
# test/pause, test/draftscope, test/joinmanifest -- deploy.sh's root check
# would otherwise abort the suite). mta_present() inspects absolute paths
# (/usr/sbin/sendmail), so cases override it per-scenario; everything that
# resolves through PATH (mail, postqueue, exim4, postconf) is stubbed with a
# per-case stub directory. Each case runs in a subshell with PROBLEMS=0 so
# the suite can assert the return code AND the PROBLEMS accounting agree with
# the emitted wording -- acceptance criterion 9 of the review.
#
# Run against an older deploy.sh (to show a case failing on the reviewed
# base): DEPLOY_SRC=/path/to/old/deploy.sh ./test/alertmail/run.sh
#
#   ./test/alertmail/run.sh
set -u
umask 022   # the guards trust no group-writable file; a Debian 13 login gives 0002 and the stubs would fail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
DEPLOY_SRC="${DEPLOY_SRC:-$REPO/deploy.sh}"
[ -r "$DEPLOY_SRC" ] || { echo "cannot read deploy.sh at $DEPLOY_SRC" >&2; exit 1; }

PASS=0; FAIL=0
ok()  { echo "PASS $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; shift; printf '  %s\n' "$@"; FAIL=$((FAIL+1)); }

# shellcheck disable=SC1091
. "$SCRIPT_DIR/../harness.sh"
# lib-mail.sh (2026-12-12, B12): the mail functions left deploy.sh; an older tree still has them there.
MAIL_SRC="${MAIL_SRC:-$(dirname "$DEPLOY_SRC")/lib-mail.sh}"; [ -r "$MAIL_SRC" ] || MAIL_SRC="$DEPLOY_SRC"
for fn in mta_present mta_name mail_queue_depth alert_delivery_verdict alert_delivery_probe \
          smtp_relay_args_check mail_queue_reasons mail_reason_hint mail_queue_explain mail_dispatch_result \
          smtp_port_open smtp_read_password smtp_relay_preflight smtp_relay_setup mail_effective_recipient smtp_sender_rewrite \
          mail_route_read mail_postfix_snapshot mail_postfix_restore mail_postfix_saved mail_sender_set mail_relay_off mail_health; do
    eval "$(product_fn "$MAIL_SRC" "$fn")"
done

# deploy.sh's own log/warn, verbatim: warn() must keep incrementing PROBLEMS,
# because that increment IS the audit result the review is about.
eval "$(grep -E '^(log|warn)\(\)' "$DEPLOY_SRC")"
eval "$(grep -E '^die\(\)' "$DEPLOY_SRC")"
declare -F warn >/dev/null || { echo "FATAL: could not extract warn() from $DEPLOY_SRC" >&2; exit 1; }

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT

# A stub PATH: only what a case puts there resolves. `mail` is a no-op
# accepting stdin; postqueue/exim4/postconf are (re)written per case.
STUB="$TMPD/stub"
mkdir -p "$STUB"
printf '#!/bin/sh\ncat >/dev/null\nexit 0\n' > "$STUB/mail"
chmod +x "$STUB"/*
# The verdict runs with PATH="$STUB" alone; mail_queue_explain pipes through these.
for _t in sed sort head tail grep cat; do
    ln -sf "$(command -v "$_t")" "$STUB/$_t"
done
# mail_queue_depth's real pipeline needs awk; keep it reachable next to the
# stubs, or a missing awk would fake the exact "emits nothing" result the
# failed-postqueue case is trying to prove.
AWKDIR="$(dirname "$(command -v awk)")"

# run_verdict <mta_present_rc> <queue_depth_output> -- runs the verdict in a
# subshell with PROBLEMS=0, stubbed mta_present and mail_queue_depth, and
# reports "rc=<rc> problems=<n>" on stdout; the verdict's own output goes to
# $TMPD/out. queue_depth_output "NONE" means emit nothing (unreadable).
run_verdict() {
    local mp_rc="$1" qd="$2"
    (
        PROBLEMS=0
        # Hermetic: the host running the suite may have a real postfix and journal.
        # Functions win over PATH. Case files $TMPD/pq (postqueue -p) and $TMPD/jr
        # (journal) are absent unless a case writes them. No exim4 function: it would
        # make `command -v exim4` true and add a line to every unexplained queue.
        postqueue() { cat "$TMPD/pq" 2>/dev/null; }
        journalctl() { cat "$TMPD/jr" 2>/dev/null; }
        postconf() { :; }
        eval "mta_present() { return $mp_rc; }"
        if [ "$qd" = "NONE" ]; then
            mail_queue_depth() { :; }
        else
            eval "mail_queue_depth() { printf '%s\n' \"$qd\"; }"
        fi
        PATH="$STUB" alert_delivery_verdict >"$TMPD/out" 2>&1
        echo "rc=$? problems=$PROBLEMS"
    )
}

# #R2 (a production host 2026-12-15): postfix sent straight to the recipient's MX, port 25 blocked by
# the provider, 9 mails stuck a week, nobody knew. With no relay, deploy looks up the MX and tries
# port 25: blocked -> MAIL WILL NOT LEAVE (warn = a counted problem); open -> said, no problem;
# a relay configured -> no port-25 check at all. Extracted on its own: an older tree lacks it.
if grep -q "^mail_direct_route_check() {" "$MAIL_SRC"; then eval "$(product_fn "$MAIL_SRC" mail_direct_route_check)"; fi
r2_run() {   # <relayhost> <port25 open 0|1> -> "rc=N problems=N" + $TMPD/r2.out
    ( PROBLEMS=0
      eval "postconf() { [ \"\$*\" = '-h relayhost' ] && echo '$1'; return 0; }"
      dig() { echo '10 mx1.example.net.'; }
      eval "smtp_port_open() { echo \"port \$1:\$2\" >> '$TMPD/r2.ports'; return $(( 1 - $2 )); }"
      mail_direct_route_check "ops@example.net" > "$TMPD/r2.out" 2>&1
      echo "rc=$? problems=$PROBLEMS" )
}
rm -f "$TMPD/r2.ports"; R2a=$(r2_run "" 0)
_r2m=$(grep -c 'MAIL WILL NOT LEAVE THIS HOST: no relay, and port 25 of mx1.example.net' "$TMPD/r2.out" 2>/dev/null)
R2b=$(r2_run "" 1)
R2c=$(r2_run "[smtp.example.net]:587" 0)
if [ "$R2a|${_r2m:-0}|$R2b|$R2c" = "rc=1 problems=1|1|rc=0 problems=0|rc=0 problems=0" ] \
   && [ "$(tr '\n' '|' < "$TMPD/r2.ports" 2>/dev/null)" = "port mx1.example.net:25|port mx1.example.net:25|" ]; then
    ok "#R2 no relay: port 25 of the recipient's MX blocked -> MAIL WILL NOT LEAVE, a problem; open -> fine; a relay -> not checked"
else
    bad "#R2 direct route check" "a=$R2a b=$R2b c=$R2c" "ports: $(tr '\n' '|' < "$TMPD/r2.ports" 2>/dev/null)" "$(cat "$TMPD/r2.out")"
fi

# ---------------------------------------------------------------------------
# Baseline hard failures: missing pieces stay loud. (Review criterion 3.)
# ---------------------------------------------------------------------------
# problems=1, not 2: the indented "fix:"/"look:" line under each verdict continues
# the same warn and is not a second problem (--check-only counted 2 for one stuck
# queue until 2026-11-04).
R=$( (
    PROBLEMS=0
    PATH="$TMPD/nowhere" alert_delivery_verdict >"$TMPD/out" 2>&1
    echo "rc=$? problems=$PROBLEMS"
) )
if [ "$R" = "rc=1 problems=1" ] && grep -q "no 'mail' command" "$TMPD/out"; then
    ok "no mail(1) at all: hard failure, PROBLEMS incremented"
else
    bad "no mail(1) at all: hard failure, PROBLEMS incremented" "got: $R" "$(cat "$TMPD/out")"
fi

R=$(run_verdict 1 "NONE")
if [ "$R" = "rc=1 problems=1" ] && grep -q "no MTA provides sendmail" "$TMPD/out"; then
    ok "mail(1) present but no MTA: hard failure, PROBLEMS incremented"
else
    bad "mail(1) present but no MTA: hard failure, PROBLEMS incremented" "got: $R" "$(cat "$TMPD/out")"
fi

R=$(run_verdict 0 "3")
if [ "$R" = "rc=1 problems=1" ] && grep -q "STUCK IN THE QUEUE" "$TMPD/out"; then
    ok "3 messages queued: hard failure, PROBLEMS incremented"
else
    bad "3 messages queued: hard failure, PROBLEMS incremented" "got: $R" "$(cat "$TMPD/out")"
fi

# ---------------------------------------------------------------------------
# F2: unverifiable queue state must NOT end as audit clean. The reviewed base
# log()ged and returned 0 here -- these three cases fail on it.
# ---------------------------------------------------------------------------
R=$(run_verdict 0 "NONE")
if [ "${R%% *}" = "rc=1" ] && [ "${R##* }" != "problems=0" ] && grep -qi "UNVERIFIED" "$TMPD/out"; then
    ok "F2: unreadable queue (unsupported MTA) is non-clean and says UNVERIFIED"
else
    bad "F2: unreadable queue (unsupported MTA) is non-clean and says UNVERIFIED" "got: $R" "$(cat "$TMPD/out")"
fi
if grep -qi "can send" "$TMPD/out"; then
    bad "F2: unreadable queue makes no positive delivery claim" "output claims 'can send': $(cat "$TMPD/out")"
else
    ok "F2: unreadable queue makes no positive delivery claim"
fi

R=$(run_verdict 0 "mailq: command garbage")
if [ "${R%% *}" = "rc=1" ] && [ "${R##* }" != "problems=0" ]; then
    ok "F2: non-numeric queue output fails closed (no arithmetic error read as empty)"
else
    bad "F2: non-numeric queue output fails closed (no arithmetic error read as empty)" "got: $R" "$(cat "$TMPD/out")"
fi

# mail_queue_depth itself: a postqueue that FAILS must emit nothing (unknown),
# not fall through awk's END{print 0} and report an empty queue.
printf '#!/bin/sh\nexit 69\n' > "$STUB/postqueue"; chmod +x "$STUB/postqueue"
Q=$(PATH="$STUB:$AWKDIR" mail_queue_depth)
if [ -z "$Q" ]; then
    ok "F2: mail_queue_depth emits nothing when postqueue itself fails"
else
    bad "F2: mail_queue_depth emits nothing when postqueue itself fails" "emitted: '$Q'"
fi

# ---------------------------------------------------------------------------
# F1: an empty queue with no fresh probe is READY/UNVERIFIED, never a
# delivery claim. The reviewed base printed "this host can send" here --
# the review's concrete counterexample is exactly this state with outbound
# 25 walled off. Wording is part of the contract: the case greps for it.
# ---------------------------------------------------------------------------
R=$(run_verdict 0 "0")
if [ "$R" = "rc=0 problems=0" ]; then
    ok "F1: empty queue, no probe: still audit-clean (prerequisites are OK)"
else
    bad "F1: empty queue, no probe: still audit-clean (prerequisites are OK)" "got: $R" "$(cat "$TMPD/out")"
fi
if grep -qi "can send" "$TMPD/out"; then
    bad "F1: empty queue makes no positive delivery claim" "output claims 'can send': $(cat "$TMPD/out")"
else
    ok "F1: empty queue makes no positive delivery claim"
fi
if grep -qi "UNVERIFIED" "$TMPD/out"; then
    ok "F1: empty queue names delivery as unverified, not merely omits the claim"
else
    bad "F1: empty queue names delivery as unverified, not merely omits the claim" "$(cat "$TMPD/out")"
fi

# ...and a postqueue that works keeps counting correctly, both shapes.
printf '#!/bin/sh\necho "Mail queue is empty"\n' > "$STUB/postqueue"
Q=$(PATH="$STUB:$AWKDIR" mail_queue_depth)
if [ "$Q" = "0" ]; then
    ok "F2 control: healthy empty postfix queue still reads as 0"
else
    bad "F2 control: healthy empty postfix queue still reads as 0" "emitted: '$Q'"
fi
printf '#!/bin/sh\nprintf -- "-- 5 Kbytes in 2 Requests.\\n"\n' > "$STUB/postqueue"
Q=$(PATH="$STUB:$AWKDIR" mail_queue_depth)
if [ "$Q" = "2" ]; then
    ok "F2 control: non-empty postfix queue still counts (2 requests -> 2)"
else
    bad "F2 control: non-empty postfix queue still counts (2 requests -> 2)" "emitted: '$Q'"
fi
rm -f "$STUB/postqueue"

# ---------------------------------------------------------------------------
# F3: the active probe. Submission status is checked (was fire-and-forget on
# the reviewed base), and a drained queue is claimed as LOCAL dispatch only
# -- the base said "the MTA accepted and dispatched it", which a smarthost
# bounce five seconds later would make false.
# ---------------------------------------------------------------------------
# run_probe <mail_rc> <q_before> <q_after> -- q values "NONE" emit nothing.
# mail_queue_depth consumes one line of $TMPD/qseq per call, so before/after
# can differ, exactly as two real queue looks straddling the send would.
#
# REV-20261122-B01 F2: the probe's mail carries its own Message-ID, and the result is read
# only for that id. The mail stub records the id it was given in $TMPD/msgid; the case
# files are templates with @MSGID@ where the id goes: $TMPD/jr (journal) is substituted
# when journalctl is called, $TMPD/maillog.tpl is written to $TMPD/maillog by the mail
# stub (the id is not known before the run). MAIL_NO_A=1: mail(1) refuses -a.
probe_reset() { rm -f "$TMPD/jr" "$TMPD/maillog" "$TMPD/maillog.tpl" "$TMPD/msgid"; }
run_probe() {
    local mail_rc="$1" qb="$2" qa="$3"
    printf '%s\n%s\n' "$qb" "$qa" > "$TMPD/qseq"
    rm -f "$TMPD/msgid" "$TMPD/maillog"
    (
        PROBLEMS=0
        MAIL_PROBE_WAIT=3
        MAIL_RC_V="$mail_rc"
        # Hermetic, as in run_verdict. mail_dispatch_result falls back to a mail.log file,
        # which a real postfix host has: it is pointed at a file of this suite, absent
        # unless a case writes it.
        export ZFS_MAIL_LOG="$TMPD/maillog"
        postqueue() { cat "$TMPD/pq" 2>/dev/null; }
        journalctl() { [ -f "$TMPD/jr" ] || return 0; sed "s/@MSGID@/$(cat "$TMPD/msgid" 2>/dev/null)/g" "$TMPD/jr"; }
        postconf() { :; }
        mail() {
            local a
            cat >/dev/null
            if [ -n "${MAIL_NO_A:-}" ]; then case " $* " in *" -a "*) return 1 ;; esac; fi
            while [ $# -gt 0 ]; do
                if [ "$1" = -a ]; then
                    a="$2"; a="${a#Message-ID: <}"; printf '%s' "${a%>}" > "$TMPD/msgid"
                fi
                shift
            done
            if [ -f "$TMPD/msgid" ] && [ -f "$TMPD/maillog.tpl" ]; then
                sed "s/@MSGID@/$(cat "$TMPD/msgid")/g" "$TMPD/maillog.tpl" > "$TMPD/maillog"
            fi
            return "$MAIL_RC_V"
        }
        sleep() { :; }
        # The probe polls: one line per look, the LAST line is never consumed.
        mail_queue_depth() {
            local v; v=$(head -n1 "$TMPD/qseq")
            [ "$(grep -c '' "$TMPD/qseq")" -gt 1 ] && sed -i '1d' "$TMPD/qseq"
            [ "$v" = "NONE" ] || printf '%s\n' "$v"
        }
        alert_delivery_probe "ops@example.invalid" >"$TMPD/out" 2>&1
        echo "rc=$? problems=$PROBLEMS"
    )
}

R=$(run_probe 1 "0" "0")
if [ "${R%% *}" = "rc=1" ] && [ "${R##* }" != "problems=0" ] && grep -q "NOT ACCEPTED" "$TMPD/out"; then
    ok "F3: mail(1) exiting non-zero is a failure, not a shrug toward the inbox"
else
    bad "F3: mail(1) exiting non-zero is a failure, not a shrug toward the inbox" "got: $R" "$(cat "$TMPD/out")"
fi

R=$(run_probe 0 "0" "1")
if [ "${R%% *}" = "rc=1" ] && [ "${R##* }" != "problems=0" ] && grep -q "STILL QUEUED" "$TMPD/out"; then
    ok "F3: a message still queued after the send stays a warned failure"
else
    bad "F3: a message still queued after the send stays a warned failure" "got: $R" "$(cat "$TMPD/out")"
fi

R=$(run_probe 0 "0" "0")
if [ "$R" = "rc=0 problems=0" ] && grep -q "local queue empty after the submission; " "$TMPD/out" && ! grep -q "LEFT THIS MTA" "$TMPD/out" \
        && grep -qi "not independently verified" "$TMPD/out"; then
    ok "F3: a drained queue is claimed as local dispatch, bounded explicitly"
else
    bad "F3: a drained queue is claimed as local dispatch, bounded explicitly" "got: $R" "$(cat "$TMPD/out")"
fi
if grep -qiE "accepted and dispatched|delivery works|can send" "$TMPD/out"; then
    bad "F3: a drained queue makes no end-to-end delivery claim" "$(cat "$TMPD/out")"
else
    ok "F3: a drained queue makes no end-to-end delivery claim"
fi

R=$(run_probe 0 "0" "NONE")
if [ "$R" = "rc=0 problems=0" ] && grep -q "no verdict on dispatch" "$TMPD/out"; then
    ok "F3: unreadable queue after the send stays bounded to 'mail(1) accepted it'"
else
    bad "F3: unreadable queue after the send stays bounded to 'mail(1) accepted it'" "got: $R" "$(cat "$TMPD/out")"
fi

R=$(run_probe 0 "0" "sendmail: garbage")
if [ "${R%% *}" = "rc=0" ] && grep -q "no verdict on dispatch" "$TMPD/out"; then
    ok "F3: non-numeric queue output after the send reads as unreadable, not drained"
else
    bad "F3: non-numeric queue output after the send reads as unreadable, not drained" "got: $R" "$(cat "$TMPD/out")"
fi

# ---------------------------------------------------------------------------
# U2 (Site-X 2026-11-18): a stuck test mail says WHY, with the one remedy its cause
# has. The reason is the "(...)" line postfix prints under a deferred message in
# `postqueue -p`; run_verdict/run_probe read it from $TMPD/pq.
# ---------------------------------------------------------------------------
write_pq() {   # <reason line(s)...> -- a real `postqueue -p` around them
    {
        printf '%s\n' "-Queue ID-  --Size-- ----Arrival Time---- -Sender/Recipient-------"
        printf '%s\n' "A1B2C3D4E5*     1234 Sun Nov 22 10:00:00  root@pve.site.lan"
        local r
        for r in "$@"; do printf '%s\n' "$r"; done
        printf '%s\n' "                                         ops@example.invalid"
        printf '%s\n' ""
        printf '%s\n' "-- 1 Kbytes in 1 Request."
    } > "$TMPD/pq"
}
REFUSED_REASON='(connect to mx.example.com[192.0.2.25]:25: Connection refused)'

write_pq "$REFUSED_REASON"
R=$(run_verdict 0 "1")
if [ "$R" = "rc=1 problems=1" ] \
        && grep -qF "why: connect to mx.example.com[192.0.2.25]:25: Connection refused" "$TMPD/out" \
        && grep -qF -- "--smtp-relay=SMTP-SERVER:587" "$TMPD/out"; then
    ok "U2: verdict on a stuck queue shows the reason and the fix, still one problem"
else
    bad "U2: verdict on a stuck queue shows the reason and the fix, still one problem" "got: $R" "$(cat "$TMPD/out")"
fi

R=$(run_probe 0 "0" "1")
if [ "${R%% *}" = "rc=1" ] && grep -q "STILL QUEUED" "$TMPD/out" \
        && grep -qF "why: connect to mx.example.com[192.0.2.25]:25: Connection refused" "$TMPD/out" \
        && grep -qF -- "--smtp-relay=SMTP-SERVER:587" "$TMPD/out"; then
    ok "U2: probe with a message still queued shows the reason and the fix"
else
    bad "U2: probe with a message still queued shows the reason and the fix" "got: $R" "$(cat "$TMPD/out")"
fi

# mail_reason_hint: one distinctive substring per known cause; an unknown reason is silent.
hint_case() {   # <reason> <substring> <label>
    local h; h=$(mail_reason_hint "$1")
    if [ -n "$h" ] && printf '%s' "$h" | grep -qF -- "$2"; then
        ok "U2: hint for $3 mentions '$2'"
    else
        bad "U2: hint for $3 mentions '$2'" "reason: $1" "hint: $h"
    fi
}
hint_case "SASL authentication failed; server x said: 535 5.7.8 Error: authentication failed" "rejected the login" "a failed login"
hint_case "host x said: 550 5.7.1 rejected by DMARC policy for example.net" "--smtp-from=ACCOUNT@DOMAIN" "a DMARC refusal"
hint_case "host x said: 553 5.7.1 Sender address rejected" "--smtp-from" "a rejected sender"
hint_case "host x said: 554 5.7.1 Relay access denied" "--smtp-user=ACCOUNT" "relay access denied"
hint_case "Host or domain name not found" "DNS" "an unresolvable name"
hint_case "connect to x[1.2.3.4]:587: Connection timed out" "cannot reach the mail server" "a connection timeout"
H=$(mail_reason_hint "foo bar")
if [ -z "$H" ]; then
    ok "U2: an unknown reason gets no hint"
else
    bad "U2: an unknown reason gets no hint" "hint: $H"
fi

write_pq "$REFUSED_REASON" "$REFUSED_REASON"
R=$(run_verdict 0 "2")
N=$(grep -c 'why: ' "$TMPD/out")
if [ "$N" = 1 ]; then
    ok "U2: two identical reason lines are shown once"
else
    bad "U2: two identical reason lines are shown once" "why lines: $N" "got: $R" "$(cat "$TMPD/out")"
fi
rm -f "$TMPD/pq"

# ---------------------------------------------------------------------------
# U2/U3: a drained queue is not a sent message. Live (pve14, 2026-11-22) the relay
# answered "550 5.7.1 rejected by DMARC policy", postfix bounced it, the queue
# emptied and the probe said LEFT THIS MTA. The postfix log line decides.
# ---------------------------------------------------------------------------
# REV-20261122-B01 F2: only the log lines of THIS message's queue id count. The id is found
# through the Message-ID the probe put in; another message's bounce or sent line, an old
# line in mail.log, or no line at all is UNKNOWN, never a verdict.
# probe_check LABEL WANT_RC R PATTERN... -- "+text" must be in $TMPD/out, "-text" must not.
# WANT_RC 0 means exactly "rc=0 problems=0"; 1 means rc=1 and a non-zero problem count.
probe_check() {
    local label="$1" want="$2" r="$3" why="" p; shift 3
    if [ "$want" = 0 ]; then
        [ "$r" = "rc=0 problems=0" ] || why="$why rc/problems '$r';"
    else
        { [ "${r%% *}" = "rc=1" ] && [ "${r##* }" != "problems=0" ]; } || why="$why rc/problems '$r';"
    fi
    for p in "$@"; do
        case "$p" in
            +*) grep -qF -- "${p#+}" "$TMPD/out" || why="$why missing '${p#+}';" ;;
            -*) grep -qF -- "${p#-}" "$TMPD/out" && why="$why unexpected '${p#-}';" ;;
        esac
    done
    if [ -z "$why" ]; then ok "$label"; else bad "$label" "wrong:$why" "$(cat "$TMPD/out")"; fi
}

# a: the journal holds this message's bounce
probe_reset
printf '%s\n' 'AAA111: message-id=<@MSGID@>' \
    'AAA111: to=<ops@example.com>, relay=mx.example.com[192.0.2.25]:587, delay=1.6, dsn=5.7.1, status=bounced (host mx.example.com[192.0.2.25] said: 550 5.7.1 rejected by DMARC policy for example.net (in reply to end of DATA command))' > "$TMPD/jr"
R=$(run_probe 0 "0" "0")
probe_check "F2: a drained queue with this message's own bounce is a failure with reason and fix" 1 "$R" \
    "+REFUSED" "+queue id AAA111" \
    "+why: host mx.example.com[192.0.2.25] said: 550 5.7.1 rejected by DMARC policy" "+--smtp-from="

# b: this message's own sent line
probe_reset
printf '%s\n' 'AAA111: message-id=<@MSGID@>' \
    'AAA111: to=<a@b.pl>, relay=mx.example.com[192.0.2.25]:587, delay=1.2, dsn=2.0.0, status=sent (250 2.0.0 Ok: queued as X)' > "$TMPD/jr"
R=$(run_probe 0 "0" "0")
probe_check "F2: this message's own sent line is shown, rc 0" 0 "$R" "+postfix log: AAA111:" "+status=sent"

# c: local delivery
probe_reset
printf '%s\n' 'AAA111: message-id=<@MSGID@>' \
    'AAA111: to=<root@h>, orig_to=<root>, relay=local, delay=0.03, dsn=2.0.0, status=sent (delivered to mailbox)' > "$TMPD/jr"
R=$(run_probe 0 "0" "0")
probe_check "F2: this message delivered locally says so, rc 0" 0 "$R" "+delivered on this host"

# d: nothing logged anywhere
probe_reset
R=$(run_probe 0 "0" "0")
probe_check "F2: nothing logged about the hand-over: UNKNOWN, rc 0, says journald may hide it" 0 "$R" \
    "+UNKNOWN" "+MaxLevelStore" "-postfix log:"

# e: somebody else's bounce in the same journal window
probe_reset
printf '%s\n' 'AAA111: message-id=<@MSGID@>' 'BBB222: message-id=<other@x>' \
    'BBB222: to=<z@y.pl>, relay=mx.example.com[192.0.2.25]:587, dsn=5.7.1, status=bounced (host mx said: 550 nope)' > "$TMPD/jr"
R=$(run_probe 0 "0" "0")
probe_check "F2: a concurrent unrelated bounce is not this message's result" 0 "$R" \
    "+UNKNOWN" "+queue id AAA111" "-REFUSED"

# f: somebody else's sent line only; this message not logged
probe_reset
printf '%s\n' 'BBB222: message-id=<other@x>' \
    'BBB222: to=<z@y.pl>, relay=mx.example.com[192.0.2.25]:587, dsn=2.0.0, status=sent (250 ok)' > "$TMPD/jr"
R=$(run_probe 0 "0" "0")
probe_check "F2: an unrelated sent line is not shown as this message's hand-over" 0 "$R" \
    "+UNKNOWN" "-postfix log:"

# g: an old message in mail.log, journal empty
probe_reset
printf '%s\n' 'Nov 22 10:00:00 h postfix/cleanup[1]: OLD999: message-id=<old@x>' \
    'Nov 22 10:00:01 h postfix/smtp[2]: OLD999: to=<a@b.pl>, relay=mx[1.2.3.4]:587, dsn=2.0.0, status=sent (250 ok)' > "$TMPD/maillog.tpl"
R=$(run_probe 0 "0" "0")
probe_check "F2: a stale message in mail.log is not this message's result" 0 "$R" \
    "+UNKNOWN" "-postfix log:"

# h: this message in mail.log, journal empty
probe_reset
printf '%s\n' 'Nov 22 10:00:00 h postfix/cleanup[1]: CCC333: message-id=<@MSGID@>' \
    'Nov 22 10:00:01 h postfix/smtp[2]: CCC333: to=<a@b.pl>, relay=mx[1.2.3.4]:587, dsn=2.0.0, status=sent (250 ok)' > "$TMPD/maillog.tpl"
R=$(run_probe 0 "0" "0")
probe_check "F2: this message found in mail.log (journal empty) shows its line, rc 0" 0 "$R" \
    "+postfix log: CCC333: to=<a@b.pl>"

# i: this message's bounce in mail.log
probe_reset
printf '%s\n' 'Nov 22 10:00:00 h postfix/cleanup[1]: CCC333: message-id=<@MSGID@>' \
    'Nov 22 10:00:01 h postfix/smtp[2]: CCC333: to=<a@b.pl>, relay=mx[1.2.3.4]:587, dsn=5.7.1, status=bounced (host mx said: 550 5.7.1 rejected by DMARC policy)' > "$TMPD/maillog.tpl"
R=$(run_probe 0 "0" "0")
probe_check "F2: this message's bounce in mail.log is a failure" 1 "$R" "+REFUSED" "+queue id CCC333"

# j: mail(1) refuses -a: retried without, result UNKNOWN
probe_reset
R=$(MAIL_NO_A=1 run_probe 0 "0" "0")
probe_check "F2: mail(1) refusing -a is retried without it, hand-over UNKNOWN, rc 0" 0 "$R" \
    "+did not take the Message-ID header"
probe_reset

# ---------------------------------------------------------------------------
# U3: --smtp-relay/--smtp-user/--smtp-from are data that end up in postfix maps;
# smtp_relay_args_check refuses what is not a host, a port, an account, an address.
# ---------------------------------------------------------------------------
args_ok() {   # <label> <relay> <user> <from>
    local label="$1" o rc; shift
    o=$(smtp_relay_args_check "$@"); rc=$?
    if [ "$rc" = 0 ] && [ -z "$o" ]; then
        ok "U3: args accepted: $label"
    else
        bad "U3: args accepted: $label" "rc=$rc out: $o"
    fi
}
args_bad() {   # <substring> <relay> <user> <from>
    local sub="$1" o rc; shift
    o=$(smtp_relay_args_check "$@"); rc=$?
    if [ "$rc" = 1 ] && printf '%s' "$o" | grep -qF -- "$sub"; then
        ok "U3: args refused ($sub): '$1' '$2' '$3'"
    else
        bad "U3: args refused ($sub): '$1' '$2' '$3'" "rc=$rc out: $o"
    fi
}
args_ok "host only" "smtp.example.com" "" ""
args_ok "host:465 and user" "smtp.example.com:465" "a@b.pl" ""
args_ok "host, user, from" "h" "u" "x@y.pl"
args_bad "not a host name" "-x" "" ""
args_bad "not a host name" "a b" "" ""
args_bad "out of range" "h:99999" "" ""
args_bad "not a number" "h:x" "" ""
args_bad "--smtp-user" "h" "u v" ""
args_bad "not an address" "h" "" "noat"
args_bad "not a plain address" "h" "" "a<b@c.pl"

# ---------------------------------------------------------------------------
# U3: smtp_relay_setup against a fake postfix directory. postconf is a small state
# store ($TMPD/pc, "key=value"); `postconf -e` also appends to the fake main.cf, so
# "main.cf is back to orig=1" proves the restore, not an untouched file.
# Inputs by environment: SMTP_RELAY SMTP_USER SMTP_FROM SMTP_PASSWORD RS_NOTIFY
# PORT_RC CHECK_RC RB_BROKEN NO_POSTCONF.
# ---------------------------------------------------------------------------
seed_pc() {   # [default_transport] [relay_transport]
    printf '%s\n' "myhostname=pve.site.lan" "myorigin=pve.site.lan" \
        "default_transport=${1:-error}" "relay_transport=${2:-error}" > "$TMPD/pc"
}
run_setup() {
    (
        PROBLEMS=0
        SMTP_POSTFIX_DIR="$TMPD/pf"
        rm -rf "$SMTP_POSTFIX_DIR"; mkdir -p "$SMTP_POSTFIX_DIR"
        printf '%s\n' "orig=1" > "$SMTP_POSTFIX_DIR/main.cf"
        : > "$TMPD/calls"
        SMTP_RELAY="${SMTP_RELAY:-}"; SMTP_USER="${SMTP_USER:-}"
        SMTP_FROM="${SMTP_FROM:-}"; SMTP_PASSWORD="${SMTP_PASSWORD:-}"
        NOTIFY_EMAIL="${RS_NOTIFY:-ops@example.invalid}"; NOTIFY_EMAIL_GIVEN=1
        smtp_port_open() { return "${PORT_RC:-0}"; }
        apt_install_with_fallback() { echo "apt $1" >> "$TMPD/calls"; return 0; }
        dpkg() { return 0; }
        debconf-set-selections() { cat >/dev/null; }
        postmap() { echo "postmap $1" >> "$TMPD/calls"; : > "${1#hash:}.db"; }
        postfix() { echo "postfix $1" >> "$TMPD/calls"; [ "$1" = check ] && return "${CHECK_RC:-0}"; return 0; }
        systemctl() { echo "systemctl $*" >> "$TMPD/calls"; return 0; }
        postconf() {
            local a k v line
            case "$1" in
                -e)
                    shift
                    for a in "$@"; do
                        k="${a%%=*}"; v="${a#*=}"
                        k="${k%"${k##*[![:space:]]}"}"
                        v="${v#"${v%%[![:space:]]*}"}"
                        { grep -v "^$k=" "$TMPD/pc" || true; } > "$TMPD/pc.new"
                        printf '%s=%s\n' "$k" "$v" >> "$TMPD/pc.new"
                        mv "$TMPD/pc.new" "$TMPD/pc"
                        printf '%s = %s\n' "$k" "$v" >> "$SMTP_POSTFIX_DIR/main.cf"
                    done ;;
                -h|-xh)
                    if [ "${RB_BROKEN:-0}" = 1 ] && [ "$2" = relayhost ]; then echo wrong; return 0; fi
                    line=$(grep "^$2=" "$TMPD/pc" | head -1)
                    printf '%s\n' "${line#*=}" ;;
            esac
            return 0
        }
        # NO_POSTCONF=1: a host without postfix. The stub function goes and PATH points
        # nowhere, so `command -v postconf` fails whatever this machine has installed.
        if [ "${NO_POSTCONF:-0}" = 1 ]; then unset -f postconf; PATH="$TMPD/nowhere"; fi
        smtp_relay_setup >"$TMPD/out" 2>&1
        echo "rc=$? problems=$PROBLEMS"
    )
}
pcval() { local l; l=$(grep "^$1=" "$TMPD/pc" | head -1); printf '%s' "${l#*=}"; }
pchas() { grep -q "^$1=" "$TMPD/pc"; }
bakdir() { ls -d "$TMPD/pf"/zfs-backup-relay.bak-* 2>/dev/null | head -1; }
PF="$TMPD/pf"

# j: full setup with a login on 587
seed_pc
R=$(SMTP_RELAY=smtp.example.com:587 SMTP_USER=acct@example.com SMTP_PASSWORD='p a:ss' run_setup)
BD=$(bakdir)
_why=""
[ "$R" = "rc=0 problems=0" ] || _why="$_why rc/problems '$R';"
[ "$(pcval relayhost)" = "[smtp.example.com]:587" ] || _why="$_why relayhost '$(pcval relayhost)';"
[ "$(pcval smtp_tls_security_level)" = "encrypt" ] || _why="$_why tls level;"
[ "$(pcval smtp_tls_wrappermode)" = "no" ] || _why="$_why wrappermode;"
[ "$(pcval smtp_sasl_auth_enable)" = "yes" ] || _why="$_why sasl enable;"
[ "$(pcval smtp_sasl_password_maps)" = "hash:$PF/sasl_passwd" ] || _why="$_why sasl maps;"
[ "$(pcval smtp_sasl_security_options)" = "noanonymous" ] || _why="$_why sasl options;"
[ "$(pcval default_transport)" = "smtp" ] || _why="$_why default_transport;"
[ "$(pcval relay_transport)" = "smtp" ] || _why="$_why relay_transport;"
[ "$(pcval smtp_generic_maps)" = "regexp:$PF/smtp_generic" ] || _why="$_why generic maps;"
[ "$(cat "$PF/sasl_passwd" 2>/dev/null)" = "[smtp.example.com]:587 acct@example.com:p a:ss" ] || _why="$_why sasl_passwd content;"
[ "$(stat -c %a "$PF/sasl_passwd" 2>/dev/null)" = "600" ] || _why="$_why sasl_passwd mode;"
[ "$(cat "$PF/smtp_generic" 2>/dev/null)" = '/@pve\.site\.lan$/ acct@example.com' ] || _why="$_why smtp_generic content;"
[ "$(stat -c %a "$PF/smtp_generic" 2>/dev/null)" = "644" ] || _why="$_why smtp_generic mode;"
[ -n "$BD" ] && [ "$(cat "$BD/main.cf" 2>/dev/null)" = "orig=1" ] && [ -e "$BD/sasl_passwd.absent" ] || _why="$_why backup dir;"
if [ -z "$_why" ]; then
    ok "U3: setup with a login writes relayhost, TLS, SASL, transports, sender rewrite and a backup"
else
    bad "U3: setup with a login writes relayhost, TLS, SASL, transports, sender rewrite and a backup" "wrong:$_why" "$(cat "$TMPD/out")" "$(cat "$TMPD/pc")"
fi

# k: port 465 is TLS from the first byte
seed_pc
R=$(SMTP_RELAY=smtp.example.com:465 SMTP_USER=acct@example.com SMTP_PASSWORD=x run_setup)
if [ "$R" = "rc=0 problems=0" ] && [ "$(pcval smtp_tls_wrappermode)" = "yes" ] \
        && [ "$(pcval relayhost)" = "[smtp.example.com]:465" ]; then
    ok "U3: port 465 sets smtp_tls_wrappermode=yes"
else
    bad "U3: port 465 sets smtp_tls_wrappermode=yes" "got: $R" "$(cat "$TMPD/out")" "$(cat "$TMPD/pc")"
fi

# l: no login, no sender: no SASL, no files, no rewrite
seed_pc
R=$(SMTP_RELAY=smtp.example.com:587 run_setup)
if [ "$R" = "rc=0 problems=0" ] && [ "$(pcval smtp_sasl_auth_enable)" = "no" ] \
        && [ ! -e "$PF/sasl_passwd" ] && [ ! -e "$PF/smtp_generic" ] && ! pchas smtp_generic_maps; then
    ok "U3: no user and no sender: SASL off, no sasl_passwd, no smtp_generic"
else
    bad "U3: no user and no sender: SASL off, no sasl_passwd, no smtp_generic" "got: $R" "$(cat "$TMPD/out")" "$(cat "$TMPD/pc")"
fi

# m: the port cannot be opened: nothing touched
seed_pc
R=$(PORT_RC=1 SMTP_RELAY=smtp.example.com:587 SMTP_USER=acct@example.com SMTP_PASSWORD=x run_setup)
if [ "$R" = "rc=1 problems=1" ] && grep -q "nothing was changed" "$TMPD/out" \
        && [ "$(cat "$PF/main.cf")" = "orig=1" ] && [ -z "$(bakdir)" ] && ! pchas relayhost; then
    ok "U3: closed port: refused before any change (no backup dir, no relayhost)"
else
    bad "U3: closed port: refused before any change (no backup dir, no relayhost)" "got: $R" "$(cat "$TMPD/out")" "$(cat "$TMPD/pc")"
fi

# n: postconf reads relayhost back wrong: everything put back
seed_pc
R=$(RB_BROKEN=1 SMTP_RELAY=smtp.example.com:587 SMTP_USER=acct@example.com SMTP_PASSWORD=x run_setup)
if [ "$R" != "rc=0 problems=0" ] && [ "${R%% *}" = "rc=1" ] \
        && grep -q "NOT configured" "$TMPD/out" && grep -q "put back" "$TMPD/out" \
        && grep -qF "packages installed by this run stay installed" "$TMPD/out" \
        && [ "$(cat "$PF/main.cf")" = "orig=1" ] \
        && [ ! -e "$PF/sasl_passwd" ] && [ ! -e "$PF/sasl_passwd.db" ] && [ ! -e "$PF/smtp_generic" ]; then
    ok "U3: relayhost read back wrong: rc 1, files put back, new files removed"
else
    bad "U3: relayhost read back wrong: rc 1, files put back, new files removed" "got: $R" "$(cat "$TMPD/out")" "main.cf: $(cat "$PF/main.cf")"
fi

# o: postfix check fails: everything put back
seed_pc
R=$(CHECK_RC=1 SMTP_RELAY=smtp.example.com:587 SMTP_USER=acct@example.com SMTP_PASSWORD=x run_setup)
if [ "${R%% *}" = "rc=1" ] && [ "$(cat "$PF/main.cf")" = "orig=1" ] && [ ! -e "$PF/sasl_passwd" ] \
        && grep -q "NOT configured" "$TMPD/out" \
        && grep -qF "packages installed by this run stay installed" "$TMPD/out"; then
    ok "U3: 'postfix check' failing: rc 1, main.cf and sasl_passwd put back"
else
    bad "U3: 'postfix check' failing: rc 1, main.cf and sasl_passwd put back" "got: $R" "$(cat "$TMPD/out")" "main.cf: $(cat "$PF/main.cf")"
fi

# p: somebody else's smtp_generic_maps stays
seed_pc
echo "smtp_generic_maps=hash:/etc/postfix/other" >> "$TMPD/pc"
R=$(SMTP_RELAY=smtp.example.com:587 SMTP_USER=acct@example.com SMTP_PASSWORD=x run_setup)
if [ "${R%% *}" = "rc=0" ] && grep -q "left alone" "$TMPD/out" && [ ! -e "$PF/smtp_generic" ] \
        && [ "$(pcval smtp_generic_maps)" = "hash:/etc/postfix/other" ]; then
    ok "U3: an existing smtp_generic_maps is left alone"
else
    bad "U3: an existing smtp_generic_maps is left alone" "got: $R" "$(cat "$TMPD/out")" "$(cat "$TMPD/pc")"
fi

# q: the alert recipient is in this host's own domain: not rewritten
seed_pc
R=$(RS_NOTIFY=ops@pve.site.lan SMTP_FROM=acct@example.com SMTP_RELAY=smtp.example.com:587 run_setup)
if grep -q "not rewriting @pve.site.lan" "$TMPD/out" && [ ! -e "$PF/smtp_generic" ]; then
    ok "U3: a recipient in the host's own domain is not rewritten"
else
    bad "U3: a recipient in the host's own domain is not rewritten" "got: $R" "$(cat "$TMPD/out")"
fi

# q2 (2026-11-25): the sender is the recipient's own address -> said; control: a different
# sender is not.
seed_pc
R=$(RS_NOTIFY=Acct@example.com SMTP_FROM=acct@example.com SMTP_RELAY=smtp.example.com:587 run_setup)
_q2a=$(grep -c "is also the alert recipient" "$TMPD/out")
seed_pc
R=$(RS_NOTIFY=ops@example.com SMTP_FROM=acct@example.com SMTP_RELAY=smtp.example.com:587 run_setup)
_q2b=$(grep -c "is also the alert recipient" "$TMPD/out")
if [ "$_q2a" -ge 1 ] && [ "$_q2b" -eq 0 ]; then
    ok "smtp-relay: sender == recipient is warned about (case-insensitive); a separate sender is not"
else
    bad "smtp-relay: sender == recipient warning" "same=$_q2a other=$_q2b" "$(cat "$TMPD/out")"
fi

# r: a default_transport somebody set to smtp stays smtp
seed_pc smtp
R=$(SMTP_RELAY=smtp.example.com:587 run_setup)
if [ "${R%% *}" = "rc=0" ] && [ "$(pcval default_transport)" = "smtp" ]; then
    ok "U3: default_transport already smtp stays smtp"
else
    bad "U3: default_transport already smtp stays smtp" "got: $R" "$(cat "$TMPD/out")" "$(cat "$TMPD/pc")"
fi

# F1 (REV-20261122-B01): setup no longer installs postfix; without it, it stops untouched.
seed_pc
R=$(NO_POSTCONF=1 SMTP_RELAY=smtp.example.com:587 SMTP_USER=acct@example.com SMTP_PASSWORD=x run_setup)
if [ "$R" = "rc=1 problems=1" ] && grep -qF "postfix is not installed" "$TMPD/out" \
        && [ -z "$(bakdir)" ] && ! grep -q "apt" "$TMPD/calls"; then
    ok "F1: setup without postconf: rc 1, 'postfix is not installed', no backup dir, nothing installed"
else
    bad "F1: setup without postconf: rc 1, 'postfix is not installed', no backup dir, nothing installed" "got: $R" "$(cat "$TMPD/out")" "calls: $(cat "$TMPD/calls")"
fi

# ---------------------------------------------------------------------------
# F1: smtp_relay_preflight, before Phase 1. A host with another MTA is refused (no package
# swap outside the rollback); a host with none gets postfix, and the run says it is not undone.
# run_preflight: HAVE_POSTCONF=1 postfix is there; MTA_RC=0 another MTA is present;
# APT_RC=1 the install fails; APT_MAKES_POSTCONF=0 the install leaves no postconf behind.
# postconf lives in a PATH directory ($TMPD/pfbin) -- the apt stub runs in a subshell
# (as in deploy.sh), so a function defined there would not survive it; a file does.
# die() exits the subshell, so "returned" printed after the call proves the preflight went on.
# ---------------------------------------------------------------------------
run_preflight() {
    local chmod_bin; chmod_bin=$(command -v chmod)
    rm -rf "$TMPD/pfbin"; mkdir -p "$TMPD/pfbin"
    : > "$TMPD/calls"
    if [ "${HAVE_POSTCONF:-0}" = 1 ]; then
        printf '#!/bin/sh\nexit 0\n' > "$TMPD/pfbin/postconf"; "$chmod_bin" +x "$TMPD/pfbin/postconf"
    fi
    CHMOD_BIN="$chmod_bin"
    (
        PROBLEMS=0
        apt_install_with_fallback() {
            echo "apt $1" >> "$TMPD/calls"
            [ "${APT_RC:-0}" = 0 ] || return 1
            if [ "${APT_MAKES_POSTCONF:-1}" = 1 ]; then
                printf '#!/bin/sh\nexit 0\n' > "$TMPD/pfbin/postconf"; "$CHMOD_BIN" +x "$TMPD/pfbin/postconf"
            fi
            return 0
        }
        debconf-set-selections() { while read -r _; do :; done; }
        eval "mta_present() { return ${MTA_RC:-1}; }"
        mta_name() { echo exim4; }
        hostname() { echo h; }
        PATH="$TMPD/pfbin"
        smtp_relay_preflight
        echo "returned"
    ) >"$TMPD/out" 2>&1
    echo "rc=$?"
}

R=$(HAVE_POSTCONF=1 run_preflight)
if [ "$R" = "rc=0" ] && [ ! -s "$TMPD/calls" ] && grep -q "returned" "$TMPD/out"; then
    ok "F1: postfix already there: preflight does nothing and returns"
else
    bad "F1: postfix already there: preflight does nothing and returns" "got: $R" "$(cat "$TMPD/out")" "calls: $(cat "$TMPD/calls")"
fi

R=$(MTA_RC=0 run_preflight)
if [ "$R" = "rc=1" ] && [ ! -s "$TMPD/calls" ] && ! grep -q "returned" "$TMPD/out" \
        && grep -qF "does not replace another mail transport" "$TMPD/out" \
        && grep -qF "nothing was changed" "$TMPD/out" \
        && grep -qF "apt-get install postfix" "$TMPD/out"; then
    ok "F1: another MTA present: refused before any install, with the conversion command"
else
    bad "F1: another MTA present: refused before any install, with the conversion command" "got: $R" "$(cat "$TMPD/out")" "calls: $(cat "$TMPD/calls")"
fi

R=$(run_preflight)
if [ "$R" = "rc=0" ] && grep -qF "apt postfix" "$TMPD/calls" \
        && grep -qF "NOT undone" "$TMPD/out" && grep -q "returned" "$TMPD/out"; then
    ok "F1: no MTA at all: postfix is installed and the run says that is not undone"
else
    bad "F1: no MTA at all: postfix is installed and the run says that is not undone" "got: $R" "$(cat "$TMPD/out")" "calls: $(cat "$TMPD/calls")"
fi

R=$(APT_RC=1 run_preflight)
if [ "$R" = "rc=1" ] && grep -qF "could not be installed" "$TMPD/out" && ! grep -q "returned" "$TMPD/out"; then
    ok "F1: postfix install failing stops the run before Phase 1"
else
    bad "F1: postfix install failing stops the run before Phase 1" "got: $R" "$(cat "$TMPD/out")"
fi

R=$(APT_MAKES_POSTCONF=0 run_preflight)
if [ "$R" = "rc=1" ] && grep -qF "postconf is not on PATH" "$TMPD/out" && ! grep -q "returned" "$TMPD/out"; then
    ok "F1: install that leaves no postconf stops the run"
else
    bad "F1: install that leaves no postconf stops the run" "got: $R" "$(cat "$TMPD/out")"
fi

# ---------------------------------------------------------------------------
# The operator guides QUOTE this verdict. A quote is an assertion, and this
# one went stale twice: REV-046 removed "this host can send" from the code,
# and both deployment guides kept printing it to the reader for a day --
# then REV-053 caught the same class again in the pause runbook. So the
# healthy-branch wording is pinned against the docs that reproduce it, not
# just against the code.
#
# Deliberately narrow: it checks the ONE line the guides quote verbatim, and
# only in the files that quote it. A general "docs must not contain stale
# strings" rule would need a list of every retired message, which nobody
# would maintain.
# ---------------------------------------------------------------------------
verdict_line=$(sed -n 's/.*log "  \(alert delivery: \$(mta_name) present, no queued mail[^"]*\)".*/\1/p' "$MAIL_SRC" | head -1)
verdict_doc=${verdict_line/\$(mta_name)/postfix}
if [ -z "$verdict_line" ]; then
    bad "the healthy verdict line can be located in lib-mail.sh (deploy.sh before B12)" "sed pattern no longer matches -- update this check with the wording"
else
    for guide in "$REPO/docs/pl/WDROZENIE-PROXMOX.md" "$REPO/docs/en/DEPLOYMENT-PROXMOX.md"; do
        name=$(basename "$guide")
        [ -r "$guide" ] || { echo "SKIP $name not present"; continue; }
        if ! grep -q "alert delivery: postfix present" "$guide"; then
            echo "SKIP $name no longer quotes the alert-delivery verdict"
        elif grep -qF "$verdict_doc" "$guide"; then
            ok "$name quotes the alert-delivery verdict exactly as deploy.sh emits it"
        else
            bad "$name quotes the alert-delivery verdict exactly as deploy.sh emits it" \
                "code:  $verdict_doc" "docs:  $(grep -m1 'alert delivery: postfix present' "$guide")"
        fi
    done
fi


# ---------------------------------------------------------------------------
# THE WEEKLY HEARTBEAT MUST FAIL CLOSED.
#
# Same finding class as the rest of this file: a claim of health the evidence
# does not support. The heartbeat exists for exactly one reason -- to prove the
# alert channel still carries on a week with nothing to report -- so a send that
# never left the host must not exit 0. The first cut piped into mail and then
# ran an unconditional exit 0, which meant a broken MTA produced a cheerful
# "channel fine" while nothing was delivered.
#
# This runs the REAL shipped script, not a grep of deploy.sh: the file deploy.sh
# installs (hostscripts/alert-digest.sh) is copied beside its alert-env.sh and
# the queue redirected into a temp dir and mail(1) stubbed. The day check is
# neutralised by pinning it to whatever today is -- an earlier hand-run of this
# control returned 0 and looked like a pass purely because the date had rolled
# past the heartbeat day and the branch never executed at all.
# ---------------------------------------------------------------------------
# THE SCRIPT IS A FILE, AND THE FILE IS WHAT RUNS (2026-09-03). Until this
# date the digest was an unquoted heredoc in deploy.sh, and this section began
# with three guards that only made sense for a heredoc: no comment may carry a
# backtick or a '$' (it would run at install time -- REV-20260902-133 found
# `Doba:` executing as root), no single quote may be backslash-escaped, and a
# rendering under a sentinel executable named `Doba:` must call nothing and
# print nothing. hostscripts/alert-digest.sh is copied, never expanded, so
# those properties hold by construction; what is pinned instead is that the
# generation is GONE from deploy.sh and that deploy.sh installs the file it
# ships (section host-scripts, below).
HS="$(dirname "$DEPLOY_SRC")/hostscripts"
_gen=$(grep -cE '^ *cat > "\$(NOTIFY|WARN|DIGEST|CAPACITY)_SCRIPT" <<' "$DEPLOY_SRC")
if [ "$_gen" -eq 0 ]; then
    ok "no host script is generated from a deploy.sh heredoc any more (REV-133's whole class)"
else
    bad "no host script is generated from a deploy.sh heredoc any more (REV-133's whole class)" "$_gen heredoc opener(s) still in $DEPLOY_SRC"
fi
# zfs-alert.conf IS still an unquoted heredoc (it expands ${ALERT_MODE} and
# friends), and 1.0.10 shipped a comment with `off` in backticks: a fresh
# install on pve1 SITE-C (2026-11-04) printed "off: command not found" and
# wrote the comment without the word. Rendered here as deploy.sh renders it,
# with a sentinel executable named `off` first on PATH: the sentinel must not
# run, nothing may reach stderr, and the comment must keep the backticks.
ac_dir=$(mktemp -d)
mkdir -p "$ac_dir/bin"
printf '#!/bin/sh\necho called >> "%s/off.calls"\n' "$ac_dir" > "$ac_dir/bin/off"
chmod +x "$ac_dir/bin/off"
{
    echo "ALERT_CONF='$ac_dir/zfs-alert.conf' ALERT_MODE=daily NOTIFY_EMAIL=root ALERT_SHARED_DIR=/var/lib/zfs-alert"
    sed -n '/^ *cat > "\$ALERT_CONF" <<EOF$/,/^EOF$/p' "$DEPLOY_SRC"
} > "$ac_dir/render.sh"
PATH="$ac_dir/bin:$PATH" bash "$ac_dir/render.sh" 2> "$ac_dir/err"
if [ -s "$ac_dir/zfs-alert.conf" ] && [ ! -s "$ac_dir/err" ] && [ ! -e "$ac_dir/off.calls" ] \
   && grep -q '^# `off` is honoured' "$ac_dir/zfs-alert.conf" \
   && grep -q '^ZFS_ALERT_MODE=daily' "$ac_dir/zfs-alert.conf"; then
    ok "zfs-alert.conf heredoc: no command runs at install, the comment keeps \`off\`, the mode still expands"
else
    bad "zfs-alert.conf heredoc renders clean" "stderr: $(cat "$ac_dir/err")" "calls: $(cat "$ac_dir/off.calls" 2>/dev/null)" \
        "$(grep -n 'is honoured\|^ZFS_ALERT_MODE' "$ac_dir/zfs-alert.conf" 2>/dev/null)"
fi
rm -rf "$ac_dir"
# The class, not the instance: no unquoted heredoc in deploy.sh may carry an
# unescaped backtick (command substitution at install time). `$(` is not
# checked -- the join manifest's $(date ...) is intended.
_bt=$(awk '
    !inh && /<<-?[A-Za-z_][A-Za-z0-9_]*[ \t]*$/ { t=$0; sub(/.*<<-?/,"",t); sub(/[ \t]*$/,"",t); inh=1; next }
    inh && $0 ~ "^[ \t]*" t "$" { inh=0; next }
    inh { l=$0; gsub(/\\\\/,"",l); gsub(/\\`/,"",l); if (l ~ /`/) print NR": "$0 }
' "$DEPLOY_SRC")
if [ -z "$_bt" ]; then
    ok "no unquoted heredoc in deploy.sh carries an unescaped backtick"
else
    bad "no unquoted heredoc in deploy.sh carries an unescaped backtick" "$_bt"
fi
# The digest under test is the shipped file beside its alert-env.sh; the conf
# lookup is pointed at nothing so a developer's /etc/zfs-alert.conf cannot leak
# into the run (the environment wins over the file either way).
export ZFS_ALERT_CONF=/dev/null
# U160 (2026-11-04): the mail is a table of relations now, rendered by python3 and sent with
# sendmail. The assertions below were written against the job-table body; that body is still
# the product -- the fallback when the relations mail cannot be built, and
# ZFS_DIGEST_LAYOUT=jobs -- so they keep guarding it, pinned here. No real sendmail and no
# zfs-backup on the host under test may take part. The relations mail has its own section.
export ZFS_DIGEST_LAYOUT=jobs ZFS_SENDMAIL=none ZFS_DIGEST_ZB=none
if [ ! -r "$HS/alert-digest.sh" ] || [ ! -r "$HS/alert-env.sh" ]; then
    bad "the alert-digest script and alert-env.sh ship as files in hostscripts/" \
        "missing under $HS"
elif ! grep -q 'cisza, kanal sprawny' "$HS/alert-digest.sh"; then
    bad "the shipped digest carries the weekly heartbeat" \
        "no heartbeat send found in $HS/alert-digest.sh"
else
    hb_dir=$(mktemp -d)
    cp "$HS/alert-digest.sh" "$hb_dir/digest.sh"
    cp "$HS/alert-env.sh"    "$hb_dir/alert-env.sh"
    # The quiet branch used to be reachable only on Mondays, and this suite
    # neutralised that with a sed over the day comparison -- a pin that broke
    # the moment the comparison was rewritten. ZFS_DIGEST_QUIET=daily is now
    # the supported way in, so the test uses the product's own knob instead of
    # rewriting the product. Every quiet-path run below sets it; without it the
    # case silently no-ops on six days out of seven and reports a pass.
    QUIET_ON="ZFS_DIGEST_QUIET=daily"
    if ! bash -n "$hb_dir/digest.sh" 2>/dev/null; then
        bad "the shipped digest is valid bash" "$(bash -n "$hb_dir/digest.sh" 2>&1 | head -3)"
    else
        mkdir -p "$hb_dir/bin"
        printf '#!/bin/sh\ncat >/dev/null\nexit 0\n' > "$hb_dir/bin/mail"
        chmod +x "$hb_dir/bin/mail"

        rm -f "$hb_dir/q" "$hb_dir/q.processing"
        hb_out=$(PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" \
                 env $QUIET_ON bash "$hb_dir/digest.sh" 2>&1); hb_rc=$?
        if [ "$hb_rc" -eq 0 ]; then
            ok "heartbeat: a delivered send exits 0"
        else
            bad "heartbeat: a delivered send exits 0" "rc=$hb_rc" "out: $hb_out"
        fi

        # The discriminating case. mail(1) fails; the heartbeat must say so.
        printf '#!/bin/sh\ncat >/dev/null\nexit 3\n' > "$hb_dir/bin/mail"
        rm -f "$hb_dir/q" "$hb_dir/q.processing"
        hb_out=$(PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" \
                 env $QUIET_ON bash "$hb_dir/digest.sh" 2>&1); hb_rc=$?
        if [ "$hb_rc" -ne 0 ]; then
            ok "heartbeat: a send that failed does NOT report success"
        else
            bad "heartbeat: a send that failed does NOT report success" \
                "mail(1) exited 3 and the digest still exited 0 -- the pulse is fail-open" \
                "out: $hb_out"
        fi
        if printf '%s' "$hb_out" | grep -q "NOT proven"; then
            ok "heartbeat: a failed send names the channel as unproven"
        else
            bad "heartbeat: a failed send names the channel as unproven" \
                "nothing on stderr told cron what broke" "out: $hb_out"
        fi

        # -------------------------------------------------------------------
        # THE QUIET REPORT CARRIES THE REPORT, AND ITS CADENCE IS SETTABLE.
        #
        # Owner, 2026-09-02: "Co, gdy nie ma warningow, ani alertow, czy raz w
        # tygodniu tez dostane taka statystyke? czy mozemy sparametryzowac
        # czestotliwosc maila informacyjnego?" He did not get it. The quiet mail
        # was one line and the state table plus the run figures were built after
        # the branch had already exited -- so the periodic report disappeared in
        # exactly the weeks worth reading, the ones where nothing is wrong.
        #
        # Three cases, and the two negatives are the point: "no mail arrived" is
        # not evidence of a working switch unless some other setting DOES mail.
        # -------------------------------------------------------------------
        printf '#!/bin/sh\nshift\ncat > "$HB_SENT"\nexit 0\n' > "$hb_dir/bin/mail"
        chmod +x "$hb_dir/bin/mail"
        # A log with one real run, so the table has a row to print. Written
        # here rather than reusing $_fakelog: that variable is created 140
        # lines further down, and reading it here would have silently passed
        # an empty ZFS_CRON_LOGS.
        printf '%sT08:00:00+00:00 ZFS-JOB BEGIN h daily backup (x)\n' "$(date +%Y-%m-%d)" >  "$hb_dir/qlog"
        printf '%sT08:00:06+00:00 ZFS-JOB END h daily backup (x) rc=0\n' "$(date +%Y-%m-%d)" >> "$hb_dir/qlog"
        _q_run() {  # <cadence> -> body in $hb_dir/sent, or no file at all
            rm -f "$hb_dir/q" "$hb_dir/q.processing" "$hb_dir/sent"
            HB_SENT="$hb_dir/sent" PATH="$hb_dir/bin:$PATH" \
            ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$hb_dir/qlog" \
                env ZFS_DIGEST_QUIET="$1" bash "$hb_dir/digest.sh" >/dev/null 2>&1
        }
        _today=$(printf 'mon tue wed thu fri sat sun' | cut -d' ' -f"$(date +%u)")
        _other=$(printf 'mon tue wed thu fri sat sun' | cut -d' ' -f"$(( $(date +%u) % 7 + 1 ))")

        _q_run "$_today"
        if [ -s "$hb_dir/sent" ] && grep -q 'czas ostatni' "$hb_dir/sent"; then
            ok "quiet report: on its cadence day it carries the run table, not one line"
        else
            bad "quiet report: on its cadence day it carries the run table, not one line" \
                "$(head -20 "$hb_dir/sent" 2>/dev/null || echo '<zaden mail nie wyszedl>')"
        fi

        _q_run "$_other"
        if [ ! -f "$hb_dir/sent" ]; then
            ok "quiet report: a day that is not the cadence day sends nothing"
        else
            bad "quiet report: a day that is not the cadence day sends nothing" \
                "cadence=$_other, dzis=$_today" "$(head -5 "$hb_dir/sent")"
        fi

        _q_run off
        if [ ! -f "$hb_dir/sent" ]; then
            ok "quiet report: 'off' silences it entirely"
        else
            bad "quiet report: 'off' silences it entirely" "$(head -5 "$hb_dir/sent")"
        fi

        # A MONTH IS A CADENCE TOO, AND SO IS A DAY OF THE MONTH.
        #
        # Owner, 2026-09-02: "Tych cichych bez bledow i podsumowan tygodniowych?
        # Albo miesiecznych?" The knob took weekdays, daily and off -- there was
        # no way to say "once a month". Window and cadence stay independent: a
        # monthly mail with ZFS_DIGEST_DAYS=30 is the monthly trend, a weekly one
        # with the same window is the same data read more often.
        # The day is FIXED (a stub `date` first on PATH answers +%d with 15): the cadence
        # takes days 1-28 only, so a test that used today failed on every 29th, 30th and
        # 31st (CI on main, 2026-10-29). Every other date call goes to the real date.
        printf '#!/bin/sh\n[ "$1" = "+%%d" ] && { echo 15; exit 0; }\nexec /bin/date "$@"\n' > "$hb_dir/bin/date"
        chmod +x "$hb_dir/bin/date"
        _dom=15
        _other_dom=$(( _dom % 28 + 1 ))

        _q_run "$_dom"
        if [ -s "$hb_dir/sent" ]; then
            ok "quiet report: a day-of-month cadence fires on that day"
        else
            bad "quiet report: a day-of-month cadence fires on that day" "dzis=$_dom"
        fi

        _q_run "$_other_dom"
        if [ ! -f "$hb_dir/sent" ]; then
            ok "quiet report: a day-of-month cadence is silent on every other day"
        else
            bad "quiet report: a day-of-month cadence is silent on every other day" \
                "cadence=$_other_dom, dzis=$_dom"
        fi
        rm -f "$hb_dir/bin/date"

        # On any day but the 1st the presence check alone cannot discriminate:
        # a broken `monthly` branch falls through to the unknown-value handler,
        # which is ALSO silent that day. stderr is therefore checked too -- the
        # fallthrough announces itself there, and that works every day.
        # 'monthly' is the 1st, spelled out because a bare "1" reads as a weekday
        # to half the people who will edit that file.
        _dom=$(date +%-d)       # the stub is gone: the real day (failed on every 1st, 2026-12-01)
        _q_run monthly
        if [ "$_dom" = "1" ]; then _want=present; else _want=absent; fi
        _got=$([ -f "$hb_dir/sent" ] && echo present || echo absent)
        HB_SENT="$hb_dir/sent" PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" \
        ZFS_CRON_LOGS="$hb_dir/qlog" \
            env ZFS_DIGEST_QUIET=monthly bash "$hb_dir/digest.sh" 2>"$hb_dir/emo" >/dev/null
        if [ "$_got" = "$_want" ] && ! grep -q "is not a weekday" "$hb_dir/emo" 2>/dev/null; then
            ok "quiet report: 'monthly' means the 1st"
        else
            bad "quiet report: 'monthly' means the 1st" "dzis=$_dom oczekiwano=$_want bylo=$_got"
        fi

        # Days that do not occur in every month are refused, not silently
        # accepted -- a report that skips February is worse than one that will
        # not be configured that way.
        _q_run 31
        if [ -n "$(ls "$hb_dir"/*.err 2>/dev/null)" ] || true; then :; fi
        HB_SENT="$hb_dir/sent" PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" \
        ZFS_CRON_LOGS="$hb_dir/qlog" \
            env ZFS_DIGEST_QUIET=31 bash "$hb_dir/digest.sh" 2>"$hb_dir/e31" >/dev/null
        if grep -q 'do not occur in every month' "$hb_dir/e31" 2>/dev/null; then
            ok "quiet report: a day above 28 is named as impossible rather than accepted"
        else
            bad "quiet report: a day above 28 is named as impossible rather than accepted" \
                "$(cat "$hb_dir/e31" 2>/dev/null | head -2)"
        fi


        # A day WITH findings mails whatever the cadence says. Suppressing an
        # alert on a schedule is not a cadence, it is a lost alert.
        rm -f "$hb_dir/q.processing" "$hb_dir/sent"
        printf '%s\tALERT\tvm-100\tzadanie padlo rc=8\n' "$(date +%s)" > "$hb_dir/q"
        HB_SENT="$hb_dir/sent" PATH="$hb_dir/bin:$PATH" \
        ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$hb_dir/qlog" \
            env ZFS_DIGEST_QUIET=off bash "$hb_dir/digest.sh" >/dev/null 2>&1
        if [ -s "$hb_dir/sent" ] && grep -q 'vm-100' "$hb_dir/sent"; then
            ok "quiet cadence governs ONLY the empty mail -- a finding still goes out under 'off'"
        else
            bad "quiet cadence governs ONLY the empty mail -- a finding still goes out under 'off'" \
                "$(head -20 "$hb_dir/sent" 2>/dev/null || echo '<alert przepadl>')"
        fi


        # -------------------------------------------------------------------
        # AN EVENT NOT FROM TODAY MUST CARRY ITS DATE.
        #
        # This digest runs at 07:00 over a queue filled the day before, so it
        # almost always reports yesterday. v9 printed bare times under a header
        # stamped `Doba: <send date>`, which reads as "this is happening now".
        # Measured 2026-09-02 on pve1.biuro.example: a pool repaired at 17:45
        # the previous day produced a morning mail saying `Doba: 2026-09-02`
        # over `(07:01 - 16:01)`, and the owner reasonably concluded the pool
        # was still degraded. It was not -- every event predated the repair.
        printf '#!/bin/sh\ncat > "$0.out"\nexit 0\n' > "$hb_dir/bin/mail"
        chmod +x "$hb_dir/bin/mail"
        rm -f "$hb_dir/q" "$hb_dir/q.processing" "$hb_dir/bin/mail.out"
        _yd=$(date -d yesterday '+%Y-%m-%d' 2>/dev/null)
        if [ -z "$_yd" ]; then
            bad "date: this platform can express yesterday" "date -d yesterday failed"
        else
            {   printf '%s\tALERT\tpool DEGRADED: rpool\tsprzed naprawy\n' "$(date -d "$_yd 07:01" +%s)"
                printf '%s\tALERT\tpool DEGRADED: rpool\tsprzed naprawy\n' "$(date -d "$_yd 16:01" +%s)"
                printf '%s\tWARN\tdzisiejsze\tdzis\n' "$(date +%s)"
            } > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _body=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            if printf '%s' "$_body" | grep -qF "($_yd 07:01 - 16:01)"; then
                ok "digest: an event from another day carries that day in its range"
            else
                bad "digest: an event from another day carries that day in its range" \
                    "expected ($_yd 07:01 - 16:01)" "$_body"
            fi
            # The header must name the period the events cover, never the send
            # date -- that substitution is the whole defect.
            if printf '%s' "$_body" | grep -q "ZDARZENIA Z OKRESU $_yd 07:01" \
               && ! printf '%s' "$_body" | grep -q "Doba:"; then
                ok "digest: the header names the covered period, not the send date"
            else
                bad "digest: the header names the covered period, not the send date" "$_body"
            fi
            # THE CONTROL, and it is why the date is conditional: today's own
            # events must stay compact. A date on every row is noise, and noise
            # is how the one row that mattered gets skipped.
            if printf '%s' "$_body" | grep -qE 'x1 +dzisiejsze +\([0-9]{2}:[0-9]{2}\)'; then
                ok "digest: an event from TODAY stays time-only"
            else
                bad "digest: an event from TODAY stays time-only" "$_body"
            fi

            # ---------------------------------------------------------------
            # THE STATE BLOCK COMES FIRST, AND IS A PROBE, NOT A REPLAY.
            #
            # Owner direction 2026-09-02: state first, period report second.
            # The point is not layout -- it is that a fault repaired since the
            # events cannot present itself as current.
            _st=$(printf '%s' "$_body" | grep -n 'STAN BIEZACY' | cut -d: -f1)
            _ev=$(printf '%s' "$_body" | grep -n 'ZDARZENIA Z OKRESU' | cut -d: -f1)
            if [ -n "$_st" ] && [ -n "$_ev" ] && [ "$_st" -lt "$_ev" ]; then
                ok "digest: the current-state block precedes the event list"
            else
                bad "digest: the current-state block precedes the event list" "$_body"
            fi

            # THE FALSE-ALARM CASE, as an assertion. The queue above holds only
            # stale ALERTs and nothing is actually wrong, so the verdict must
            # read OK. This is the whole reason the block exists.
            if printf '%s' "$_body" | grep -q 'STAN: OK'; then
                ok "digest: stale ALERTs alone do not make the current state bad"
            else
                bad "digest: stale ALERTs alone do not make the current state bad" "$_body"
            fi

            # A JOB DELETED FROM CRON MUST NOT PIN THE VERDICT.
            #
            # Found by running the first build of this against pve9: a lab job
            # had failed with rc=8 the previous day and then been removed, and
            # its last run -- frozen in the log for ever -- called the host
            # broken with nothing left to fix.
            #
            # Driven for real: a log carrying only that dead job, and a crontab
            # stub that does not list it.
            _fakelog="$hb_dir/cron.log"
            {   printf '%sT10:00:00+00:00 ZFS-JOB BEGIN h zombie job (gone)\n' "$_yd"
                printf '%sT10:00:05+00:00 ZFS-JOB END h zombie job (gone) rc=1\n' "$_yd"
            } > "$_fakelog"
            printf '#!/bin/sh\nexit 0\n' > "$hb_dir/bin/crontab"
            chmod +x "$hb_dir/bin/crontab"
            rm -f "$hb_dir/q" "$hb_dir/q.processing" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _dead=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            if printf '%s' "$_dead" | grep -q 'juz nie w cronie' \
               && printf '%s' "$_dead" | grep -q 'STAN: OK'; then
                ok "digest: a job that left cron is marked, and does not make the state bad"
            else
                bad "digest: a job that left cron is marked, and does not make the state bad" "$_dead"
            fi

            # THE CONTROL: the same dead job, but still listed in cron. Now its
            # failure IS the present tense and must show.
            cat > "$hb_dir/bin/crontab" <<'CTSTUB'
#!/bin/sh
echo '0 * * * * /x/zfs-job.sh "h zombie job (gone)" -- /x/y' 
CTSTUB
            chmod +x "$hb_dir/bin/crontab"
            rm -f "$hb_dir/q" "$hb_dir/q.processing" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _live=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            if printf '%s' "$_live" | grep -q 'PADL rc=1' \
               && printf '%s' "$_live" | grep -q 'STAN: UWAGA'; then
                ok "digest: a scheduled job whose last run failed DOES make the state bad"
            else
                bad "digest: a scheduled job whose last run failed DOES make the state bad" "$_live"
            fi

            # U157/U159/U160 (owner 2026-11-04, variant A): THE RELATIONS MAIL. Three relations
            # in cron (alfa ok, beta failed, gamma rc=8 = no quiesce) and delta, gone from cron.
            # The subject counts the relations needing attention; the table names them with the
            # GUI's verdicts and how many of their jobs; DO ZROBIENIA names beta's failed job,
            # its object and the CAUSE read from cron.log (the stderr zfs-job.sh appends before
            # END) -- not the queued detail, which is only the fallback; for gamma (rc=8) the
            # cause is the FIRST "Quiesce:" line, the reason, not the closing "DEGRADED" one;
            # delta is not shown at all; the statistics are an HTML attachment.
            # Controls: no sendmail -> mail -s with the ASCII body and no attachment;
            # ZFS_DIGEST_LAYOUT=jobs -> the job-table mail.
            cat > "$hb_dir/bin/crontab" <<'CTREL'
#!/bin/sh
echo '0 * * * * /x/zfs-job.sh "h profile__relacja-alfa__hourly snapshot (vm-1)" -- /x/y'
echo '0 1 * * * /x/zfs-job.sh "h profile__relacja-beta__daily snapshot (vm-2)" -- /x/y'
echo '0 2 * * * /x/zfs-job.sh "h profile__relacja-gamma__daily snapshot (vm-3)" -- /x/y'
CTREL
            chmod +x "$hb_dir/bin/crontab"
            _rl="$hb_dir/rel.log"
            {   for _r in "alfa__hourly snapshot (vm-1) rc=0" "beta__daily snapshot (vm-2) rc=1" \
                          "gamma__daily snapshot (vm-3) rc=8" "delta__daily snapshot (vm-4) rc=1"; do
                    printf '%sT10:00:00+00:00 ZFS-JOB BEGIN h profile__relacja-%s\n' "$_yd" "${_r% rc=*}"
                    case "$_r" in
                        beta*)  printf '%s 10:00:01 - przyczyna z logu\n' "$_yd" ;;
                        gamma*) printf '%s 10:00:01 - Quiesce: powod braku zamrozenia\n%s 10:00:02 - Quiesce: this run was DEGRADED\n' "$_yd" "$_yd" ;;
                    esac
                    printf '%sT10:00:03+00:00 ZFS-JOB END h profile__relacja-%s\n' "$_yd" "$_r"
                done; } > "$_rl"
            printf '#!/bin/sh\ncase "$1" in\n status) echo %s ;;\n monitor) echo %s ;;\nesac\n' \
                "'{\"relations\":[{\"name\":\"alfa\",\"state\":\"active\",\"mode\":\"local\",\"client_target\":\"\"},{\"name\":\"beta\",\"state\":\"active\",\"mode\":\"snaponly\"},{\"name\":\"gamma\",\"state\":\"active\",\"mode\":\"local\"}]}'" \
                "'{\"monitors\":[{\"label\":\"alfa\",\"pattern\":\"automated_hourly\",\"verdict\":\"OK\",\"reason\":\"\"}]}'" > "$hb_dir/bin/zb"
            printf '#!/bin/sh\ncat > "$0.eml"\nexit 0\n' > "$hb_dir/bin/sm"
            # a dotted host name, so the attachment check below tells the full name from the short one
            printf '#!/bin/sh\nif [ "${1:-}" = -f ]; then echo pve1.site-a.test; else echo pve1; fi\n' > "$hb_dir/bin/hostname"
            chmod +x "$hb_dir/bin/zb" "$hb_dir/bin/sm" "$hb_dir/bin/hostname"
            _relq() { printf '%s\tALERT\th profile__relacja-beta__daily snapshot (vm-2)\tpierwsza linia\001ostatnia linia bledu\n' "$(date +%s)" > "$hb_dir/q"; }
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/mail.out" "$hb_dir/bin/sm.eml"; _relq
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_rl" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/rel.err"
            _rm=$(python3 - "$hb_dir/bin/sm.eml" <<'PYREL' 2>&1
import sys, email, email.policy
m = email.message_from_binary_file(open(sys.argv[1], "rb"), policy=email.policy.default)
print("SUBJECT:", m["Subject"]); print("FROM:", m["From"])
for p in m.walk():
    if p.get_content_type() == "text/plain":
        print(p.get_content())
    if p.get_content_type() == "text/html":
        print("ATTACH:", p.get_filename(), "alfa" in p.get_content(), "beta" in p.get_content())
PYREL
)
            rm -f "$hb_dir/bin/hostname"   # the next cases read the real host name
            if printf '%s' "$_rm" | grep -q 'SUBJECT: *\[ZFS\]\[REPORT\] .*: 2 z 3 relacji wymaga uwagi' \
               && printf '%s' "$_rm" | grep -qF 'FROM: "zfs-backup pve1.site-a.test" <' \
               && printf '%s' "$_rm" | grep -q '^Host: pve1\.site-a\.test' && ! printf '%s' "$_rm" | grep -q 'BEZ FIRMY' \
               && printf '%s' "$_rm" | grep -qE '^beta +.*błąd biegu \(1 z 1 zadania\)' \
               && printf '%s' "$_rm" | grep -qE '^gamma +.*bez zamrożenia \(1 z 1 zadania\)' \
               && printf '%s' "$_rm" | grep -qE '^alfa +.*aktualne' \
               && printf '%s' "$_rm" | grep -q '^1\. beta -- 1 zadanie kończy się błędem' \
               && printf '%s' "$_rm" | grep -q '^   migawka dobowa, .* rc=1: vm-2$' \
               && printf '%s' "$_rm" | grep -q '^   przyczyna: przyczyna z logu$' \
               && ! printf '%s' "$_rm" | grep -q 'ostatnia linia bledu' \
               && printf '%s' "$_rm" | grep -q '^   przyczyna: Quiesce: powod braku zamrozenia$' \
               && ! printf '%s' "$_rm" | grep -q 'migawki lokalne' \
               && ! printf '%s' "$_rm" | grep -q 'delta' \
               && printf '%s' "$_rm" | grep -qF "ATTACH: statystyka-pve1.site-a.test-$(date +%Y-%m-%d).html True True"; then
                ok "digest U160: relations mail -- subject counts them, GUI verdicts, the failed job with its object and the cause from cron.log (rc=8: the Quiesce reason), a deleted relation absent, HTML attached under the full host name"
            else
                bad "digest U160: relations mail" "$_rm" "stderr: $(head -5 "$hb_dir/rel.err")"
            fi
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/mail.out"; _relq
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_rl" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL=none ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _ra=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/mail.out"; _relq
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_rl" ZFS_DIGEST_LAYOUT=jobs \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _rj=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            if printf '%s' "$_ra" | grep -q 'DO ZROBIENIA' && printf '%s' "$_ra" | grep -q 'Bez zalacznika' \
               && ! printf '%s' "$_ra" | LC_ALL=C grep -q '[^ -~]' \
               && printf '%s' "$_rj" | grep -q 'STAN BIEZACY' && ! printf '%s' "$_rj" | grep -q 'DO ZROBIENIA'; then
                ok "digest U160 controls: no sendmail -> the ASCII body by mail -s; ZFS_DIGEST_LAYOUT=jobs -> the job-table mail"
            else
                bad "digest U160 controls" "no sendmail: $_ra" "jobs: $(printf '%s' "$_rj" | head -5)"
            fi
            # #D8 (REV-20261210-B07): a copy on a replica's medium that no source feeds any more is
            # one line under STAN BIEZACY, from list-replicas --json ("orphans", "orphans_read").
            # Controls: "orphans":[] -> no such line; an orphan with no snapshot says "brak".
            cat > "$hb_dir/bin/zbd8" <<'ZBD8'
#!/bin/sh
[ "$1" = list-replicas ] && echo "{\"replicas\":[{\"name\":\"rm1\",\"source\":\"hdd/b\",\"sources\":[\"hdd/b\"],\"dst\":\"med/replica\",\"orphans\":$D8_ORPH,\"orphans_read\":\"now\"}]}"
exit 0
ZBD8
            chmod +x "$hb_dir/bin/zbd8"
            _d8run() {   # <orphans JSON array> -> the jobs mail body
                rm -f "$hb_dir/q.processing" "$hb_dir/bin/mail.out"; _relq
                D8_ORPH="$1" PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_rl" ZFS_DIGEST_LAYOUT=jobs \
                ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zbd8" bash "$hb_dir/digest.sh" >/dev/null 2>&1
                cat "$hb_dir/bin/mail.out" 2>/dev/null
            }
            _d8a=$(_d8run '[{"name":"med/replica/old","used":5000,"newest":1700000000},{"name":"med/replica/gone","used":0,"newest":0}]')
            _d8b=$(_d8run '[]')
            _d8t=$(date -d "@1700000000" '+%Y-%m-%d %H:%M')
            if printf '%s' "$_d8a" | grep -qF "  replika rm1: kopia bez zrodla med/replica/old, 4.9K, ostatnia migawka $_d8t (odczyt nosnika: teraz; sprawdz i usun recznie, jesli zbedna)" \
               && printf '%s' "$_d8a" | grep -qF "kopia bez zrodla med/replica/gone, 0B, ostatnia migawka brak (odczyt" \
               && printf '%s' "$_d8b" | grep -q 'STAN BIEZACY' && ! printf '%s' "$_d8b" | grep -q 'kopia bez zrodla'; then
                ok "digest #D8: STAN BIEZACY has one line per copy no source feeds any more (size, newest snapshot or 'brak', how to remove); none with an empty list"
            else
                bad "digest #D8: orphan lines" "with: $(printf '%s' "$_d8a" | head -12)" "without: $(printf '%s' "$_d8b" | head -5)"
            fi
            # #51 (a field host, 2026-11-27): growth-guard's alarm, queued by notify-fail.sh,
            # reached only the attachment; the body said "0 błędów". It is item 1 of DO
            # ZROBIENIA and the subject says [ALERT]. The job failure in the same queue stays
            # with its relation (control). On main: [REPORT], no ALARM line.
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/mail.out" "$hb_dir/bin/sm.eml"; _relq
            printf '%s\tALERT\tpve0: PODEJRZANY PRZYROST danych na źródle hdd/data/vm-105-disk-0 (możliwe szyfrowanie)\tPrzyrost między migawkami\001Strażnik niczego nie zatrzymał (tylko alarm).\n' "$(date +%s)" >> "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_rl" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/g51.err"
            _g51=$(python3 - "$hb_dir/bin/sm.eml" <<'PYG51' 2>&1
import sys, email, email.policy
m = email.message_from_binary_file(open(sys.argv[1], "rb"), policy=email.policy.default)
print("SUBJECT:", m["Subject"])
for p in m.walk():
    if p.get_content_type() == "text/plain":
        print(p.get_content())
PYG51
)
            if printf '%s' "$_g51" | grep -q 'SUBJECT: *\[ZFS\]\[ALERT\].*: ALARM: PODEJRZANY PRZYROST danych na źródle hdd/data/vm-105-disk-0, 2 z 3 relacji wymaga uwagi' \
               && printf '%s' "$_g51" | grep -q '^1\. ALARM [0-9.]* [0-9:]* -- PODEJRZANY PRZYROST danych na źródle hdd/data/vm-105-disk-0$' \
               && printf '%s' "$_g51" | grep -q '^   Strażnik niczego nie zatrzymał (tylko alarm)\.$' \
               && printf '%s' "$_g51" | grep -q '^2\. beta -- 1 zadanie kończy się błędem'; then
                ok "digest #51: a guard's ALARM is item 1 of DO ZROBIENIA and the subject says [ALERT]; the job failure stays with its relation"
            else
                bad "digest #51: guard alarm in the body and subject" "$_g51" "stderr: $(head -5 "$hb_dir/g51.err")"
            fi

            # #50 (2026-11-30): alfa's run is good (rc=0) but named datasets it did not copy:
            # alfa needs attention, DO ZROBIENIA names them once, the latest event of the job
            # counts. beta's failure keeps its own state. Control: the same queue without it.
            _nc50() {   # <queue lines on stdin> -> subject and body
                rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; _relq; cat >> "$hb_dir/q"
                PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_rl" ZFS_DIGEST_LAYOUT=relacje \
                ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/n50.err"
                python3 -c 'import sys, email, email.policy
m = email.message_from_binary_file(open(sys.argv[1], "rb"), policy=email.policy.default)
print("SUBJECT:", m["Subject"])
for p in m.walk():
    if p.get_content_type() == "text/plain":
        print(p.get_content())' "$hb_dir/bin/sm.eml" 2>&1
            }
            _ncj='h profile__relacja-alfa__hourly snapshot (vm-1) -- datasets not copied'
            _n50=$({ printf '%s\tWARN\t%s\tNOT COPIED: tank/old -- it holds only snapshots of skipped families (-E)\n' "$(( $(date +%s) - 60 ))" "$_ncj"
                     printf '%s\tWARN\t%s\tNOT COPIED: tank/vm-8 -- it holds only snapshots of skipped families (-E)\001NOT COPIED: tank/vm-9 -- it holds only snapshots of skipped families (-E)\n' "$(date +%s)" "$_ncj"
                     printf '%s\tWARN\th profile__relacja-alfa__hourly backup (vm-1) -- datasets not copied\tNOT COPIED: tank/vm-8 -- it holds only snapshots of skipped families (-E)\n' "$(date +%s)"
                   } | _nc50)
            # repaired: the job's last good run (yesterday 10:00) is later than the event.
            _n50r=$(printf '%s\tWARN\t%s\tNOT COPIED: tank/vm-8 -- it holds only snapshots of skipped families (-E)\n' "$(date -d "$_yd 08:00" +%s)" "$_ncj" | _nc50)
            _n50m=$(printf '%s\tWARN\t%s\tNOT COPIED: tank/vm-8 -- it holds no snapshot of the family '"'"'weekly_'"'"'\n' "$(date +%s)" "$_ncj" | _nc50)
            if printf '%s' "$_n50m" | grep -q "^   nie ma żadnej migawki rodziny 'weekly_'; reszta się skopiowała\$" \
               && printf '%s' "$_n50m" | grep -q '^   tank/vm-8 (weekly_)$' && printf '%s' "$_n50" | grep -q '^   ma tylko migawki pomijanych rodzin; reszta się skopiowała$'; then
                ok "digest: a dataset without the job's family is named with the family, one with skipped families only as before"
            else
                bad "digest: NOT COPIED under -m" "$_n50m"
            fi
            _n50c=$(_nc50 </dev/null)
            if printf '%s' "$_n50" | grep -q 'SUBJECT: *\[ZFS\]\[REPORT\].*: 3 z 3 relacji wymaga uwagi' \
               && printf '%s' "$_n50" | grep -qE '^alfa +.*dataset bez kopii$' \
               && printf '%s' "$_n50" | grep -qE '^beta +.*błąd biegu' \
               && printf '%s' "$_n50" | grep -qE '^[0-9]\. alfa -- dataset bez kopii, kopia godzinowa, migawka godzinowa \([0-9.]+ [0-9:]+\)$' \
               && printf '%s' "$_n50" | grep -q '^   tank/vm-8, tank/vm-9$' \
               && ! printf '%s' "$_n50" | grep -q 'tank/old' \
               && [ "$(printf '%s' "$_n50" | grep -c 'tank/vm-8')" = 1 ] \
               && printf '%s' "$_n50r" | grep -q '2 z 3 relacji wymaga uwagi' && ! printf '%s' "$_n50r" | grep -q 'bez kopii' \
               && printf '%s' "$_n50c" | grep -q '2 z 3 relacji wymaga uwagi' \
               && ! printf '%s' "$_n50c" | grep -q 'bez kopii'; then
                ok "digest #50: a good run that named datasets it did not copy -- the relation needs attention, DO ZROBIENIA names them, the latest event of the job counts"
            else
                bad "digest #50: datasets not copied" "$_n50" "repaired: $_n50r" "control: $_n50c" "stderr: $(head -5 "$hb_dir/n50.err")"
            fi

            # U158: a single alert in the admin's words. notify-fail.sh in immediate mode:
            # the subject names the relation and what happened; a monitor counting from the
            # dataset's creation (no relation start) says so. Control: a real age -> no note.
            cp "$HS/notify-fail.sh" "$hb_dir/notify-fail.sh"
            _u158() { rm -rf "$hb_dir/nst" "$hb_dir/bin/sm.eml"
                PATH="$hb_dir/bin:$PATH" ZFS_ALERT_MODE=immediate ZFS_ALERT_QUEUE="$hb_dir/iq" ZFS_ALERT_STATE_DIR="$hb_dir/nst" ZFS_SENDMAIL="$hb_dir/bin/sm" \
                bash "$hb_dir/notify-fail.sh" "h profile__relacja-migawki-x__lsrc_yearly stale (local-subvol-102-disk-0)" "$1" >/dev/null 2>&1
                cat "$hb_dir/bin/sm.eml" 2>/dev/null; }
            _na=$(_u158 "CRITICAL dataset=d pattern=automated_yearly -- no snapshot found matching this pattern; age measured from dataset creation age=900h")
            _nb=$(_u158 "CRITICAL dataset=d pattern=automated_yearly newest=automated_yearly_2025-01-01_00-00-01 age=9000h")
            if printf '%s' "$_na" | grep -q '^Subject: \[ZFS\]\[ALERT\] [^ ]*: migawki-x -- brak jakiejkolwiek migawki rocznej (' \
               && printf '%s' "$_na" | grep -q '^From: "zfs-backup ' && printf '%s' "$_na" | grep -q 'liczy wiek od utworzenia datasetu' \
               && printf '%s' "$_nb" | grep -q '^Subject: \[ZFS\]\[ALERT\] [^ ]*: migawki-x -- brak swiezej migawki rocznej (najnowsza sprzed 9000h)' \
               && ! printf '%s' "$_nb" | grep -q 'liczy wiek od utworzenia datasetu'; then
                ok "notify-fail U158: subject = relation -- what happened; a monitor without a relation start says so; a real age does not"
            else
                bad "notify-fail U158: alert in the admin's words" "$_na" "control: $_nb"
            fi

            # #D12 (a production host 2026-12-15): errors = immediate mailed the CRITICAL at once and
            # queued nothing, so the run statistics ("Zdarzenia z okresu") showed only the warnings
            # before it. Now the mode decides only WHEN the mail goes: the event is queued in both
            # modes, also inside the repeat cooldown (no second mail). The same for notify-warn.sh.
            cp "$HS/notify-warn.sh" "$hb_dir/notify-warn.sh"
            rm -rf "$hb_dir/nst" "$hb_dir/bin/sm.eml" "$hb_dir/iq"
            _d12m=""
            for _i in 1 2; do
                rm -f "$hb_dir/bin/sm.eml"
                PATH="$hb_dir/bin:$PATH" ZFS_ALERT_MODE=immediate ZFS_ALERT_QUEUE="$hb_dir/iq" ZFS_ALERT_STATE_DIR="$hb_dir/nst" ZFS_SENDMAIL="$hb_dir/bin/sm" \
                bash "$hb_dir/notify-fail.sh" "h profile__relacja-d12__monthly stale (d)" "CRITICAL dataset=d pattern=automated_monthly age=988h" >/dev/null 2>&1
                grep -q '^Subject: \[ZFS\]\[ALERT\]' "$hb_dir/bin/sm.eml" 2>/dev/null && _d12m="${_d12m}m$_i"
            done
            _d12q=$(grep -c "	ALERT	h profile__relacja-d12__monthly stale (d)	CRITICAL dataset=d" "$hb_dir/iq" 2>/dev/null)
            rm -f "$hb_dir/bin/sm.eml"
            PATH="$hb_dir/bin:$PATH" ZFS_WARN_MODE=immediate ZFS_ALERT_QUEUE="$hb_dir/iq" ZFS_SENDMAIL="$hb_dir/bin/sm" \
            bash "$hb_dir/notify-warn.sh" "h profile__relacja-d12__monthly getting stale (d)" "WARNING dataset=d age=900h" >/dev/null 2>&1
            _d12w=$(grep -c "	WARN	h profile__relacja-d12__monthly getting stale (d)	WARNING" "$hb_dir/iq" 2>/dev/null)
            _d12wm=$(grep -c '^Subject: \[ZFS\]\[WARNING\]' "$hb_dir/bin/sm.eml" 2>/dev/null)
            if [ "$_d12m|${_d12q:-0}|${_d12w:-0}|${_d12wm:-0}" = "m1|2|1|1" ]; then
                ok "#D12 immediate: one mail (the repeat is in the cooldown), the alert queued on both runs; a warning mailed and queued"
            else
                bad "#D12 immediate: mail and queue" "want [m1|2|1|1] got [$_d12m|${_d12q:-0}|${_d12w:-0}|${_d12wm:-0}]" "queue: $(head -4 "$hb_dir/iq" 2>/dev/null)"
            fi

            # ALERTS.SITE (owner 2026-11-07): "pve2" exists in several firms, so the subject
            # names the installation. With site = Site-A: "[ZFS] Site-A <FULL host>"
            # in the digest and in a single alert, and the same text in the sender's name
            # (schema 2026-11-25). Control: no site -> the host's FULL name in both.
            printf '[alerts]\nsite = Site-A\n' > "$hb_dir/site.ini"
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; _relq
            PATH="$hb_dir/bin:$PATH" SETTINGS_FILE="$hb_dir/site.ini" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_rl" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _sd=$(python3 -c 'import sys,email,email.policy;m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default);print("SUBJECT:",m["Subject"]);print("FROM:",m["From"]);print("SITENOTE:",any("Bez nazwy instalacji" in p.get_content() for p in m.walk() if p.get_content_type()=="text/plain"))' "$hb_dir/bin/sm.eml" 2>&1)
            rm -rf "$hb_dir/nst" "$hb_dir/bin/sm.eml"
            PATH="$hb_dir/bin:$PATH" SETTINGS_FILE="$hb_dir/site.ini" ZFS_ALERT_MODE=immediate ZFS_ALERT_QUEUE="$hb_dir/iq" ZFS_ALERT_STATE_DIR="$hb_dir/nst" ZFS_SENDMAIL="$hb_dir/bin/sm" \
            bash "$hb_dir/notify-fail.sh" "h profile__relacja-migawki-x__lsrc_yearly stale (d)" "CRITICAL dataset=d pattern=automated_yearly newest=automated_yearly_2025-01-01_00-00-01 age=9000h" >/dev/null 2>&1
            _sn=$(cat "$hb_dir/bin/sm.eml" 2>/dev/null)
            _fq=$(hostname -f 2>/dev/null || hostname)
            # these runs read the REAL host name (the stub is gone): its full form, dots escaped
            _fqre=$(printf '%s' "$_fq" | sed 's/[.]/[.]/g')
            if printf '%s' "$_sd" | grep -qE "^SUBJECT: \[ZFS\]\[REPORT\] Site-A $_fqre [^ ]+: 2 z 3 relacji wymaga uwagi" \
               && printf '%s' "$_sd" | grep -qE "^FROM: \"?zfs-backup Site-A $_fqre\"? <" \
               && printf '%s' "$_sd" | grep -qF 'SITENOTE: False' && printf '%s' "$_rm" | grep -qF 'Bez nazwy instalacji (firmy)' \
               && printf '%s' "$_sn" | grep -qE "^Subject: \[ZFS\]\[ALERT\] Site-A $_fqre: migawki-x -- " \
               && printf '%s' "$_sn" | grep -qE "^From: \"zfs-backup Site-A $_fqre\" <" \
               && printf '%s' "$_rm" | grep -qE "SUBJECT: +\[ZFS\]\[REPORT\] pve1\.site-a\.test " \
               && printf '%s' "$_na" | grep -qF "Subject: [ZFS][ALERT] $_fq: " \
               && printf '%s' "$_na" | grep -qF "From: \"zfs-backup $_fq\" <"; then
                ok "alerts.site: digest and single alert say '[ZFS] Site-A <full host>' and so does the sender; without it, the full host name alone in both (#64)"
            else
                bad "alerts.site in the subject" "digest: $_sd" "alert: $(printf '%s' "$_sn" | head -3)" "no site: $(printf '%s' "$_rm" | head -1) / $(printf '%s' "$_na" | grep '^Subject')" "hostname -f: $_fq"
            fi

            # RC 75 AND RC 8 (owner rule 2026-11-25; chello page the same day). A run skipped
            # because a copy still holds the medium is information: no "needs attention", a
            # grey row, the cause in Polish naming the medium and since when, "-" for a time
            # it never took (it printed "-1s"). rc 8 is a warning with its own count: the
            # table said "errors 7" on a yellow row. Discriminator: the replica usb1's last run
            # is the skip (the long copy has no END yet); gamma ran rc 1 then rc 8 -> "1 / 1",
            # where the old count said 2. Control: the subject counts only gamma. The replica
            # label "replica copy (usb1)" is ONE row "usb1" (#6/#20: it was "copy (usb1)").
            cp "$hb_dir/bin/crontab" "$hb_dir/crontab.k75"
            cat > "$hb_dir/bin/crontab" <<'CT75'
#!/bin/sh
echo '0 22 * * * /x/zfs-job.sh "h replica copy (usb1)" -- /x/y'
echo '0 2 * * * /x/zfs-job.sh "h profile__relacja-gamma__daily snapshot (vm-3)" -- /x/y'
CT75
            _l75="$hb_dir/r75.log"
            {   printf '%sT09:00:00+00:00 ZFS-JOB BEGIN h replica copy (usb1)\n' "$_yd"
                printf '%sT22:00:00+00:00 ZFS-JOB BEGIN h replica copy (usb1)\n' "$_yd"
                printf "%s 22:00:01 - a copy onto 'usb1' is already running since 2026-11-24 18:05 (pid 4242) -- this run is skipped, the medium is not touched\n" "$_yd"
                printf '%sT22:00:01+00:00 ZFS-JOB END h replica copy (usb1) rc=75\n' "$_yd"
                printf '%sT02:00:00+00:00 ZFS-JOB BEGIN h profile__relacja-gamma__daily snapshot (vm-3)\n%s 02:00:01 - padlo\n' "$_yd" "$_yd"
                printf '%sT02:00:02+00:00 ZFS-JOB END h profile__relacja-gamma__daily snapshot (vm-3) rc=1\n' "$_yd"
                printf '%sT03:00:00+00:00 ZFS-JOB BEGIN h profile__relacja-gamma__daily snapshot (vm-3)\n' "$_yd"
                printf '%s 03:00:01 - Quiesce[pve1]: guest agent not running\n' "$_yd"
                printf '%sT03:00:02+00:00 ZFS-JOB END h profile__relacja-gamma__daily snapshot (vm-3) rc=8\n' "$_yd"
            } > "$_l75"
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; : > "$hb_dir/q"
            # The long copy is RUNNING: its zfs-job.sh is in the process list (#161 counts a start
            # with no END and no live process as an interrupted run).
            mkdir -p "$hb_dir/proc75/1" "$hb_dir/proc75/4242"; printf 'init\0' > "$hb_dir/proc75/1/cmdline"
            printf '/bin/bash\0/x/zfs-job.sh\0h replica copy (usb1)\0--\0/x/zfs-backup.sh\0' > "$hb_dir/proc75/4242/cmdline"
            JOB_PROC_ROOT="$hb_dir/proc75" \
            PATH="$hb_dir/bin:$PATH" ZFS_DIGEST_QUIET=daily ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_l75" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/r75.err"
            _r75=$(python3 -c 'import sys,email,email.policy,re
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
print("SUBJECT:",m["Subject"])
for p in m.walk():
    print("PART:",p.get_content_type(),p.get_filename())
    if p.get_content_type()=="text/plain": print(p.get_content())
    if p.get_content_type()=="text/html":
        for r in re.findall(r"<tr class=.[a-z]*.>.*?</tr>",p.get_content()): print("ROW:",re.sub(r"<[^>]+>","|",r))
        for r in re.findall(r"<tr class=.(?:skip|warn).",p.get_content()): print("CLS:",r)' "$hb_dir/bin/sm.eml" 2>&1)
            cp "$hb_dir/crontab.k75" "$hb_dir/bin/crontab"
            # (a long subject is folded as "Subject:" CRLF " [ZFS]..." -- the parser keeps the space)
            if printf '%s' "$_r75" | grep -qE 'SUBJECT: +\[ZFS\]\[REPORT\] .*: 1 z 4 \(3 relacje, 1 replika\) wymaga uwagi' \
               && printf '%s' "$_r75" | grep -qE '^usb1 +.*trwa poprzedni bieg \(pominięty: trwa kopia na nośnik usb1 od 2026-11-24 18:05 \(pid 4242\)\)' \
               && printf '%s' "$_r75" | grep -qE '^usb1 +trwa od 24[.]11 18:05 +trwa poprzedni bieg' \
               && printf '%s' "$_r75" | grep -qF "CLS: <tr class='skip'" \
               && printf '%s' "$_r75" | grep -qE '^ROW: .*\|1\|\|0\|\|.*\|-\|\|-\|\|pominięty: trwa kopia na nośnik usb1' \
               && printf '%s' "$_r75" | grep -qE '^ROW: .*rc=8\|\|2\|\|1 / 1\|' \
               && printf '%s' "$_r75" | grep -qF 'zamrożenie gościa na pve1 nie powiodło się: guest agent not' \
               && ! printf '%s' "$_r75" | grep -qF 'copy (usb1)' \
               && ! printf '%s' "$_r75" | grep -q -- '-1s'; then
                ok "digest rc 75 / rc 8: a skip is grey, says what runs since when, '-' for no time, not 'needs attention'; rc 8 is a warning count ('1 / 1'), its cause the Quiesce[host] line"
            else
                bad "digest rc 75 / rc 8" "$_r75" "stderr: $(head -5 "$hb_dir/r75.err")"
            fi

            # #Z20261229-1 (d) (owner 2026-12-29): a replica run whose disk was not in the server ends
            # rc 0 and the report said "0 errors, aktualne" on a night without a copy. The log is read
            # by the real job-stats. Last: the disk away -> said, the newest copy is the older real
            # one, counted, not "needs attention". Control: a later real copy -> "aktualne", the
            # skipped run still counted. REV-20261229-B48 F1: job-stats fails, answers garbage, or
            # without the last run -> that run is "niesprawdzony", its time is not NAJNOWSZA (the
            # monitor's is, when there is one), and still no "needs attention".
            cp "$hb_dir/bin/crontab" "$hb_dir/crontab.knd"; cp "$hb_dir/bin/zb" "$hb_dir/bin/zbnd"
            printf '#!/bin/sh\necho %s\n' "'0 22 * * * /x/zfs-job.sh \"h replica copy (usb1)\" -- /x/y'" > "$hb_dir/bin/crontab"
            sed -i "2i [ \"\$1\" = job-stats ] \&\& { case \"\$ND_DEAD\" in dead) exit 1 ;; junk) echo '{\"runs\": [{\"la'; exit 0 ;; old) echo '{\"runs\": []}'; exit 0 ;; esac; exec bash \"$REPO/zfs-backup.sh\" \"\$@\"; }" "$hb_dir/bin/zbnd"
            _lnd="$hb_dir/nd.log"; mkdir -p "$hb_dir/procnd/1"; printf 'init\0' > "$hb_dir/procnd/1/cmdline"
            _ndrep() { rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; : > "$hb_dir/q"
                ND_DEAD="${1:-}" JOB_PROC_ROOT="$hb_dir/procnd" PATH="$hb_dir/bin:$PATH" ZFS_DIGEST_QUIET=daily ZFS_ALERT_QUEUE="$hb_dir/q" \
                ZFS_CRON_LOGS="$_lnd" ZFS_DIGEST_LAYOUT=relacje ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zbnd" \
                    bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/nd.err"
                python3 -c 'import sys,email,email.policy,re
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
print("SUBJECT:",m["Subject"])
for p in m.walk():
    if p.get_content_type()=="text/plain": print(p.get_content())
    if p.get_content_type()=="text/html":
        for r in re.findall(r"<tr class=.[a-z]*.>.*?</tr>",p.get_content()): print("ROW:",re.sub(r"<[^>]+>","|",r))' "$hb_dir/bin/sm.eml" 2>&1; }
            _d2=$(date -d '-2 days' '+%Y-%m-%d'); _ndd=$(date -d "$_yd" '+%d[.]%m'); _nd2=$(date -d "$_d2" '+%d[.]%m')
            {   printf '%sT22:00:00+00:00 ZFS-JOB BEGIN h replica copy (usb1)\n%sT22:10:00+00:00 ZFS-JOB END h replica copy (usb1) rc=0\n' "$_d2" "$_d2"
                printf '%sT12:00:00+00:00 ZFS-JOB BEGIN h replica copy (usb1)\n' "$_yd"
                printf "%s 12:00:01 - SKIPPED: medium 'usb1' for 'usb1' is not here (last seen: never). Nothing was run and nothing is wrong -- plug it in and the next run catches up.\n" "$_yd"
                printf '%sT12:00:02+00:00 ZFS-JOB END h replica copy (usb1) rc=0\n' "$_yd"; } > "$_lnd"
            _nda=$(_ndrep); _ndx=$(_ndrep dead); _ndj=$(_ndrep junk); _ndo=$(_ndrep old)
            cp "$hb_dir/bin/zbnd" "$hb_dir/zbnd.k"
            sed -i "2i [ \"\$1\" = monitor ] \&\& { echo '{\"monitors\":[{\"label\":\"usb1\",\"pattern\":\"replica\",\"verdict\":\"OK\",\"reason\":\"OK replica=usb1 pool=usb1 last_current=$_d2 22:10 age=1d14h (warn=2d crit=4d)\"}]}'; exit 0; }" "$hb_dir/bin/zbnd"
            _ndm=$(_ndrep dead); cp "$hb_dir/zbnd.k" "$hb_dir/bin/zbnd"; _ndn=0
            for _ndv in "$_ndx" "$_ndj" "$_ndo"; do
                printf '%s' "$_ndv" | grep -qE "^usb1 +- +bieg $_ndd 12:00 niesprawdzony: nie wiadomo, czy był dysk\$" \
                    && ! printf '%s' "$_ndv" | grep -qE '^usb1 .*aktualne|wymaga uwagi|DO ZROBIENIA' && _ndn=$((_ndn + 1))
            done
            printf '%sT13:00:00+00:00 ZFS-JOB BEGIN h replica copy (usb1)\n%sT13:10:00+00:00 ZFS-JOB END h replica copy (usb1) rc=0\n' "$_yd" "$_yd" >> "$_lnd"
            _ndb=$(_ndrep)
            cp "$hb_dir/crontab.knd" "$hb_dir/bin/crontab"
            if printf '%s' "$_nda" | grep -qE "^usb1 +$_nd2 22:10 +kopia pominięta $_ndd 12:00: brak dysku w serwerze\$" \
               && printf '%s' "$_nda" | grep -qE ': 2 biegi, 0 błędów, 1 bez dysku repliki' \
               && printf '%s' "$_nda" | grep -qE "^ROW: .*bez dysku w serwerze: 1 z 2 biegów, ostatnio $_ndd 12:00" \
               && ! printf '%s' "$_nda" | grep -qE 'wymaga uwagi|DO ZROBIENIA' \
               && printf '%s' "$_ndb" | grep -qE "^usb1 +$_ndd 13:10 +aktualne" && printf '%s' "$_ndb" | grep -qF ', 1 bez dysku repliki' \
               && [ "$_ndn" = 3 ] && printf '%s' "$_ndm" | grep -qE "^usb1 +$_nd2 22:10 +bieg $_ndd 12:00 niesprawdzony"; then
                ok "digest #Z20261229-1: a replica run without its disk is said ('kopia pominięta ...: brak dysku'), counted, not an alarm; a later copy is 'aktualne'; with no usable job-stats answer the run is 'niesprawdzony' and NAJNOWSZA is the monitor's (B48 F1)"
            else
                bad "digest #Z20261229-1: a run without its disk" "away: $_nda" "copied later: $_ndb" "no job-stats ($_ndn of 3): $_ndx" "junk: $_ndj" "without the run: $_ndo" "with a monitor: $_ndm" "stderr: $(head -5 "$hb_dir/nd.err")"
            fi

            # #2 (kancelaria 2026-11-25): "Zdarzenia z okresu" -- the last line of a queued event
            # is the engine's English; the page says it in Polish. Discriminator: the old page
            # printed the line as the engine wrote it ("this run was DEGRADED").
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"
            printf '%s\tALERT\th profile__relacja-gamma__daily snapshot (vm-3)\tpierwsza linia\001%s\n' "$(date +%s)" \
                "Quiesce: the transfer completed, but this run was DEGRADED -- the snapshots it pulled are crash-consistent, not application-consistent, and are named 'daily_x_crash_'. Exiting 8 so this is reported rather than filed as a clean backup." > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_rl" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/pl2.err"
            _pl2=$(python3 -c 'import sys,email,email.policy
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
for p in m.walk():
    if p.get_content_type()=="text/html": print(p.get_content())' "$hb_dir/bin/sm.eml" 2>&1)
            if printf '%s' "$_pl2" | grep -qF 'kopia przeszła, ale BEZ zamrożenia gościa' \
               && printf '%s' "$_pl2" | grep -qF '(nazwa daily_x_crash_)' \
               && ! printf '%s' "$_pl2" | grep -qF 'this run was DEGRADED'; then
                ok "digest #2: an event's last line (Quiesce: ... DEGRADED) is said in Polish on the page"
            else
                bad "digest #2: Zdarzenia po polsku" "$(printf '%s' "$_pl2" | grep -iE 'DEGRADED|zamro' | head -5)" "stderr: $(head -5 "$hb_dir/pl2.err")"
            fi

            # #103 (Site-X 2026-12-04, 68 identical rows): one monitor state queued every 15 min
            # is ONE row with the count and the first/last time; a different line stays its own
            # row. Discriminator: the old page printed 5 'no copy' rows.
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; : > "$hb_dir/q"
            _t0=$(( $(date +%s) - 7200 ))
            for _i in 0 1 2 3 4; do
                printf '%s	WARNING	h monitor replica (usb1)	WARNING replica=usb1 pool=usb1 -- no copy has ever been recorded for this medium; watched since 2026-12-03 13:00 age=2d%dh (warn=2d crit=4d)
' "$(( _t0 + _i * 900 ))" "$_i" >> "$hb_dir/q"
            done
            printf '%s	ALERT	h replica copy (usb1)	something else broke
' "$(( _t0 + 600 ))" >> "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_rl" ZFS_DIGEST_LAYOUT=relacje             ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/c103.err"
            _c103=$(python3 -c 'import sys,email,email.policy,re
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
for p in m.walk():
    if p.get_content_type()=="text/html":
        for r in re.findall(r"<tr class=.(?:warn|err).>.*?</tr>",p.get_content()): print("ROW:",re.sub(r"<[^>]+>","|",r))' "$hb_dir/bin/sm.eml" 2>&1)
            if [ "$(printf '%s
' "$_c103" | grep -c 'no copy has ever been recorded\|nie zapisano')" -eq 1 ]                && printf '%s' "$_c103" | grep -qE '5× -- ostatnio: .*age=2d4h'                && printf '%s' "$_c103" | grep -qE '[0-9]{2}:[0-9]{2} – [0-9.]+ [0-9]{2}:[0-9]{2}'                && printf '%s' "$_c103" | grep -qF 'something else broke'; then
                ok "digest #103: five identical monitor events are one row (5×, first – last, last line), another event keeps its own row"
            else
                bad "digest #103: powtorzenia sklejone" "$_c103" "stderr: $(head -5 "$hb_dir/c103.err")"
            fi

            # S&M-2 (audit 2026-12-04, owner 2026-12-05 "Tak, dzielić"): a state that went away
            # and came back is TWO rows. Three warnings 15 min apart, a 4 h gap, three more:
            # two rows of 3x. A steady stream stays one row (the #103 case above).
            # Discriminator: before, one row "6x" spanned the gap.
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; : > "$hb_dir/q"
            _t0=$(( $(date +%s) - 6 * 3600 ))
            for _o in 0 900 1800 16200 17100 18000; do
                printf '%s	WARNING	h monitor replica (usb1)	WARNING replica=usb1 pool=usb1 -- no copy has ever been recorded for this medium; age=%ds (warn=2d crit=4d)
' "$(( _t0 + _o ))" "$_o" >> "$hb_dir/q"
            done
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_rl" ZFS_DIGEST_LAYOUT=relacje             ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/sm2.err"
            _sm2=$(python3 -c 'import sys,email,email.policy,re
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
for p in m.walk():
    if p.get_content_type()=="text/html":
        for r in re.findall(r"<tr class=.(?:warn|err).>.*?</tr>",p.get_content()): print("ROW:",re.sub(r"<[^>]+>","|",r))' "$hb_dir/bin/sm.eml" 2>&1)
            if [ "$(printf '%s
' "$_sm2" | grep -c '3× -- ostatnio:')" -eq 2 ] && ! printf '%s' "$_sm2" | grep -q '6×'; then
                ok "digest S&M-2: a warning that stopped for 4 h and came back is two rows (3× and 3×), not one 6× row across the gap"
            else
                bad "digest S&M-2: przerwa dzieli wiersz" "$_sm2" "stderr: $(head -5 "$hb_dir/sm2.err")"
            fi

            # S&M-1 (audit 2026-12-04): the key masks every number, so two DIFFERENT failures of
            # one job (vm-101-disk-0 / vm-106-disk-0) were one row showing only the last. Now the
            # row shows the first line too -- the row's FIRST (age=1d), not the one just before
            # the difference (age=2d differs from it only in the age). Every line carries an age, so
            # the masked key is one; the events come every 450 s, so the S&M-2 rhythm keeps one row.
            # The control is the S&M-2 case above: lines that differ only in the age keep a single
            # "ostatnio" (no "pierwszy").
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; : > "$hb_dir/q"
            _t0=$(( $(date +%s) - 3600 ))
            printf '%s\tALERT\th profile__r__daily backup (r-vm)\tcannot send hdd/vm-101-disk-0@s: I/O error age=1d\n' "$_t0" >> "$hb_dir/q"
            printf '%s\tALERT\th profile__r__daily backup (r-vm)\tcannot send hdd/vm-101-disk-0@s: I/O error age=2d\n' "$(( _t0 + 450 ))" >> "$hb_dir/q"
            printf '%s\tALERT\th profile__r__daily backup (r-vm)\tcannot send hdd/vm-106-disk-0@s: I/O error age=3d\n' "$(( _t0 + 900 ))" >> "$hb_dir/q"
            printf '%s\tALERT\th profile__r__daily backup (r-vm)\tcannot send hdd/vm-106-disk-0@s: I/O error age=4d\n' "$(( _t0 + 1350 ))" >> "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_rl" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/sm1.err"
            _sm1=$(python3 -c 'import sys,email,email.policy,re
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
for p in m.walk():
    if p.get_content_type()=="text/html":
        for r in re.findall(r"<tr class=.(?:warn|err).>.*?</tr>",p.get_content()): print("ROW:",re.sub(r"<[^>]+>","|",r))' "$hb_dir/bin/sm.eml" 2>&1)
            if printf '%s' "$_sm1" | grep -qE '4× -- ostatnio: .*vm-106-disk-0.*; pierwszy: .*vm-101-disk-0.*age=1d' \
               && ! printf '%s' "$_sm2" | grep -q 'pierwszy:'; then
                ok "digest S&M-1: two different failures of one job (disk 101, disk 106) -- the row shows both lines; a changing age alone shows one"
            else
                bad "digest S&M-1: rozne awarie jednego zadania" "$_sm1" "S&M-2 rows: $_sm2" "stderr: $(head -5 "$hb_dir/sm1.err")"
            fi

            # #21: rc 75 from the media gate's other wording -- "holds '<pool>' -- this run leaves
            # it alone" -- is a skip with the cause in Polish: the medium, since when, the pool.
            # Discriminator: before, only "is already running since" was translated, and this line
            # left the cause as the generic "poprzedni bieg jeszcze trwa" (or the English).
            cat > "$hb_dir/bin/crontab" <<'CT75H'
#!/bin/sh
echo '0 22 * * * /x/zfs-job.sh "h replica copy (usb1)" -- /x/y'
CT75H
            _l75h="$hb_dir/r75h.log"
            {   printf '%sT22:00:00+00:00 ZFS-JOB BEGIN h replica copy (usb1)\n' "$_yd"
                printf "%s 22:00:01 - the copy onto 'usb1' running since 2026-11-25 22:00 (pid 4242) holds 'usb1pool' -- this run leaves it alone\n" "$_yd"
                printf '%sT22:00:01+00:00 ZFS-JOB END h replica copy (usb1) rc=75\n' "$_yd"
            } > "$_l75h"
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; : > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_DIGEST_QUIET=daily ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_l75h" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/r75h.err"
            _r75h=$(python3 -c 'import sys,email,email.policy
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
for p in m.walk():
    if p.get_content_type() in ("text/plain","text/html"): print(p.get_content())' "$hb_dir/bin/sm.eml" 2>&1)
            cp "$hb_dir/crontab.k75" "$hb_dir/bin/crontab"
            if printf '%s' "$_r75h" | grep -qF 'pominięty: kopia na nośnik usb1 trwa od 2026-11-25 22:00 (pid 4242) i trzyma pulę usb1pool' \
               && ! printf '%s' "$_r75h" | grep -qF 'leaves it alone'; then
                ok "digest #21: rc 75 'holds <pool> -- leaves it alone' -> the cause in Polish (medium, since when, pool)"
            else
                bad "digest #21: rc 75 holds" "$(printf '%s' "$_r75h" | grep -iE 'usb1|alone|pominięty' | head -6)" "stderr: $(head -5 "$hb_dir/r75h.err")"
            fi

            # #4 (kancelaria 2026-11-25): "dopisane" from the ENGINE'S records. A passive replica
            # that copied OLDER snapshots read 0B, because the figure counted snapshots created in
            # the window. The stats log names the cron job ("job" = the label WITH its host) and the
            # bytes it moved; the digest keys it without the host, like the BEGIN line. Here: an
            # rc=0 run, no snapshot of the target (no zfs data), one record of 1610612736 B =
            # exactly 1.5 GiB, which the job-table row prints as "1.50G" (human_bytes_in, %.2fG).
            # Control, same case: an EMPTY stats file -> no such figure on the row.
            # Live report on pve10 (2026-11-25): records exist only from the engine update on, so
            # a week's window summed one day. The figure is used only for a job with a record
            # OLDER than the window (every run of the window measured): s4.stats carries one from
            # 30 days ago (777 B, outside the sum); s4.recent has only the record in the window
            # -> the old measurement, no 1.50G.
            cat > "$hb_dir/bin/crontab" <<'CT4S'
#!/bin/sh
echo '0 22 * * * /x/zfs-job.sh "h replica copy (usb1)" -- /x/snapsend.sh -m "automated_daily_" "rpool/data" "hdd/copy"'
CT4S
            _l4s="$hb_dir/r4s.log"
            {   printf '%sT10:00:00+00:00 ZFS-JOB BEGIN h replica copy (usb1)\n' "$_yd"
                printf '%sT10:43:00+00:00 ZFS-JOB END h replica copy (usb1) rc=0\n' "$_yd"
            } > "$_l4s"
            printf '{"time":"%s","script":"snapsend.sh","label":"rel1","dataset":"rpool/data","target":"hdd/copy","status":"success","duration_s":2580,"resumed":false,"bytes":1610612736,"job":"h replica copy (usb1)"}\n' \
                "$(date -u +%FT%TZ)" > "$hb_dir/s4.recent"
            { printf '{"time":"%s","script":"snapsend.sh","label":"rel1","dataset":"rpool/data","target":"hdd/copy","status":"success","duration_s":60,"resumed":false,"bytes":777,"job":"h replica copy (usb1)"}\n' \
                "$(date -u -d '-30 days' +%FT%TZ)"; cat "$hb_dir/s4.recent"; } > "$hb_dir/s4.stats"
            : > "$hb_dir/s4.empty"
            for _v4 in s4.stats s4.recent s4.empty; do
                rm -f "$hb_dir/q.processing" "$hb_dir/bin/mail.out"; _relq
                PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_l4s" ZFS_STATS_LOGS="$hb_dir/$_v4" ZFS_DIGEST_LAYOUT=jobs \
                ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/r4s.err"
                cp "$hb_dir/bin/mail.out" "$hb_dir/$_v4.out" 2>/dev/null || : > "$hb_dir/$_v4.out"
            done
            cp "$hb_dir/crontab.k75" "$hb_dir/bin/crontab"
            if grep -E 'replica copy \(usb1\)' "$hb_dir/s4.stats.out" | grep -qF '1.50G' \
               && ! grep -E 'replica copy \(usb1\)' "$hb_dir/s4.empty.out" | grep -qF '1.50G' \
               && ! grep -E 'replica copy \(usb1\)' "$hb_dir/s4.recent.out" | grep -qF '1.50G' \
               && grep -qE 'replica copy \(usb1\)' "$hb_dir/s4.empty.out" \
               && grep -qE 'replica copy \(usb1\)' "$hb_dir/s4.recent.out"; then
                ok "digest #4: 'dopisane' of a job comes from the engine's stats records (1610612736 B -> 1.50G on its row, host dropped from the key) once the job was recorded since before the window; only records inside the window, or none -> the old measurement"
            else
                bad "digest #4: dopisane z rekordow silnika" "recent only: $(grep -E 'replica copy' "$hb_dir/s4.recent.out" | head -3)" "with records: $(grep -E 'replica copy' "$hb_dir/s4.stats.out" | head -3)" "empty: $(grep -E 'replica copy' "$hb_dir/s4.empty.out" | head -3)" "stderr: $(head -5 "$hb_dir/r4s.err")"
            fi

            # 2026-12-01 (a firm's report): a passive replica to a medium, pool exported at report
            # time, read "dopisane 0B" after 52 GiB, and its run over the midnight rotation read
            # "czas ost. -". zfs lists, per case: nothing of the medium's pool; an OLD snapshot on
            # it (copied now, created before the window); a NEW one of 1.5 GiB (a measured figure);
            # plus an active copy whose pool answers and whose sum is a true 0B. The logs go
            # through the digest's own discovery (no ZFS_CRON_LOGS), which orders them.
            cp "$hb_dir/bin/crontab" "$hb_dir/crontab.keep"; cp "$hb_dir/bin/zb" "$hb_dir/zb.keep"
            cp "$hb_dir/bin/zfs" "$hb_dir/zfs.keep" 2>/dev/null
            mkdir -p "$hb_dir/rot"
            sed "s#/root/scripts/cron.log /home/\*/cron.log#$hb_dir/rot/cron.log#" "$hb_dir/digest.sh" > "$hb_dir/digest.rot.sh"
            cat > "$hb_dir/bin/crontab" <<'CT0B'
#!/bin/sh
echo '0 23 * * * /x/zfs-job.sh "h replica copy (med0)" -- /x/snapget.sh -e -R "hdd/data" "med0/copy"'
echo '0 22 * * * /x/zfs-job.sh "h active copy (act0)" -- /x/snapsend.sh -m "automated_daily_" "hdd/src" "hdd/act"'
CT0B
            printf '#!/bin/sh\necho %s\n' "'{\"relations\":[],\"monitors\":[]}'" > "$hb_dir/bin/zb"
            _d2=$(date -d '-2 days' '+%Y-%m-%d')
            {   printf '%sT23:00:00+00:00 ZFS-JOB BEGIN h replica copy (med0)\n' "$_d2"
                printf '%sT22:00:00+00:00 ZFS-JOB BEGIN h active copy (act0)\n%sT22:00:05+00:00 ZFS-JOB END h active copy (act0) rc=0\n' "$_d2" "$_d2"
            } > "$hb_dir/rot/cron.log.1"
            printf '%sT00:30:00+00:00 ZFS-JOB END h replica copy (med0) rc=0\n' "$_yd" > "$hb_dir/rot/cron.log"
            : > "$hb_dir/s0.empty"
            for _v0 in away old new; do
                {   printf '#!/bin/sh\ncase "$*" in *"-t snapshot"*) ;; *) exit 0 ;; esac\n'
                    printf 'printf "hdd/act/hdd/src@x\\t5\\t1000\\n"\n'
                    [ "$_v0" = old ] && printf 'printf "med0/copy/hdd/data@s\\t1610612736\\t1000\\n"\n'
                    [ "$_v0" = new ] && printf 'printf "med0/copy/hdd/data@s\\t1610612736\\t%s\\n"\n' "$(date +%s)"
                } > "$hb_dir/bin/zfs"; chmod +x "$hb_dir/bin/zfs"
                for _y0 in jobs relacje; do
                    rm -f "$hb_dir/q.processing" "$hb_dir/bin/mail.out" "$hb_dir/bin/sm.eml"; _relq
                    PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_STATS_LOGS="$hb_dir/s0.empty" ZFS_DIGEST_LAYOUT=$_y0 \
                    ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.rot.sh" >/dev/null 2>"$hb_dir/r0.err"
                    if [ "$_y0" = jobs ]; then cp "$hb_dir/bin/mail.out" "$hb_dir/r0.$_v0" 2>/dev/null || : > "$hb_dir/r0.$_v0"
                    else python3 -c 'import sys,email,email.policy;m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default);print("".join(p.get_content() for p in m.walk() if p.get_content_type()=="text/plain"))' "$hb_dir/bin/sm.eml" > "$hb_dir/r0.$_v0.rel" 2>&1; fi
                done
            done
            rm -f "$hb_dir/bin/zfs"; [ ! -e "$hb_dir/zfs.keep" ] || mv "$hb_dir/zfs.keep" "$hb_dir/bin/zfs"
            mv "$hb_dir/crontab.keep" "$hb_dir/bin/crontab"; mv "$hb_dir/zb.keep" "$hb_dir/bin/zb"
            # columns from the end: added, rate, last, avg, max
            _c0() { grep -E "$1" "$hb_dir/r0.$2" | head -1 | awk '{ print $(NF-4) "|" $(NF-3) "|" $(NF-2) }'; }
            _g0="$(_c0 'replica copy' away) $(_c0 'replica copy' old) $(_c0 'replica copy' new) $(_c0 'active copy' away)"
            if [ "$_g0" = '?|-|1h30m ?|-|1h30m 1.50G|291K/s|1h30m 0B|-|5s' ]; then
                ok "digest: a copy nobody measured reads '?', not 0B (pool away, or only older snapshots on it); a measured one and a true zero keep their figure; a run over the log rotation has its duration"
            else
                bad "digest: '?' instead of a false 0B, duration over a rotation" "got: $_g0" "$(grep -hE 'copy' "$hb_dir"/r0.away | head -4)" "stderr: $(head -5 "$hb_dir/r0.err")"
            fi
            if grep -q 'dopisane co najmniej 0B\.' "$hb_dir/r0.away.rel" && grep -q 'dopisane 1.50G\.\|dopisane 1G\.\|dopisane 1.5G\.' "$hb_dir/r0.new.rel"; then
                ok "digest: the mail's total says 'co najmniej' when a copy was not measured, and a plain sum when all were"
            else
                bad "digest: the mail's total with an unmeasured copy" "away: $(grep dopisane "$hb_dir/r0.away.rel")" "new: $(grep dopisane "$hb_dir/r0.new.rel")" "$(tail -3 "$hb_dir/r0.away.rel")"
            fi

            # #65, #6, #68 (owner, 2026-12-01). One log: a replica of 4d11h53m over a change of the UTC
            # offset; a prune that failed once, then succeeded twice; a FIRST copy running now (BEGIN,
            # no END, a live zfs-job.sh with its label) and one that only looks so (no process).
            cp "$hb_dir/bin/crontab" "$hb_dir/crontab.keep"; cp "$hb_dir/bin/zb" "$hb_dir/zb.keep"
            cat > "$hb_dir/bin/crontab" <<'CT65'
#!/bin/sh
echo '0 23 * * * /x/zfs-job.sh "h replica copy (long1)" -- /x/snapget.sh -e -R "hdd/data" "long1/copy"'
echo '0 22 * * * /x/zfs-job.sh "h replica copy (first1)" -- /x/snapget.sh -e -R "hdd/data" "first1/copy"'
echo '0 22 * * * /x/zfs-job.sh "h replica copy (dead1)" -- /x/snapget.sh -e -R "hdd/data" "dead1/copy"'
echo '0 21 * * * /x/zfs-job.sh "h daily prune (pr1)" -- /x/delsnaps.sh "hdd/pr" "automated_daily" -D7'
CT65
            printf '#!/bin/sh\necho %s\n' "'{\"relations\":[],\"monitors\":[]}'" > "$hb_dir/bin/zb"
            _d6=$(date -d '-6 days' '+%Y-%m-%d'); _d2=$(date -d '-2 days' '+%Y-%m-%d'); _d3=$(date -d '-3 days' '+%Y-%m-%d')
            {   printf '%sT18:05:00+02:00 ZFS-JOB BEGIN h replica copy (long1)\n' "$_d6"
                printf '%sT02:22:00+00:00 ZFS-JOB BEGIN h daily prune (pr1)\n' "$_d3"
                printf '%s 02:22:01 - cannot destroy hdd/pr@automated_daily_1: dataset is busy\n%s 02:22:01 - 1 snapshot(s) could not be removed\n' "$_d3" "$_d3"
                printf '%sT02:22:02+00:00 ZFS-JOB END h daily prune (pr1) rc=1\n' "$_d3"
                printf '%sT05:00:00+00:00 ZFS-JOB BEGIN h daily prune (pr1)\n%sT05:00:01+00:00 ZFS-JOB END h daily prune (pr1) rc=0\n' "$_d2" "$_d2"
                printf '%sT04:58:00+01:00 ZFS-JOB END h replica copy (long1) rc=0\n' "$_yd"
                printf '%sT22:00:00+00:00 ZFS-JOB BEGIN h replica copy (first1)\n%sT22:00:00+00:00 ZFS-JOB BEGIN h replica copy (dead1)\n' "$_yd" "$_yd"
            } > "$hb_dir/r65.log"
            rm -rf "$hb_dir/proc65"; mkdir -p "$hb_dir/proc65/77"
            printf '/bin/bash\0/x/zfs-job.sh\0h replica copy (first1)\0--\0/x/snapget.sh\0' > "$hb_dir/proc65/77/cmdline"
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; _relq
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$hb_dir/r65.log" ZFS_STATS_LOGS="$hb_dir/s0.empty" ZFS_DIGEST_LAYOUT=relacje \
            JOB_PROC_ROOT="$hb_dir/proc65" ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/r65.err"
            mv "$hb_dir/crontab.keep" "$hb_dir/bin/crontab"; mv "$hb_dir/zb.keep" "$hb_dir/bin/zb"
            _r65=$(python3 -c 'import sys,email,email.policy,re,html
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
for p in m.walk():
    if p.get_content_type()=="text/plain": print(p.get_content())
    if p.get_content_type()=="text/html":
        t=p.get_content()
        for r in re.findall(r"<tr class=.*?</tr>",t): print("ROW:",html.unescape(re.sub(r"<[^>]+>","|",r)))
        for r in re.findall(r"bez biegu w oknie[^<]*",t): print("IDLE:",r)' "$hb_dir/bin/sm.eml" 2>&1)
            _dmy=$(date -d "$_d3" '+%d.%m'); _ydm=$(date -d "$_yd" '+%d.%m')
            if printf '%s' "$_r65" | grep -qE '^ROW: .*long1/copy.*\|4d11h53m\|\|4d11h53m\|\|4d11h53m\|'; then
                ok "digest #65: a run of 4d11h53m over an offset change reads 4d11h53m, not 11h53m"
            else
                bad "digest #65: a run longer than a day" "$_r65" "stderr: $(head -5 "$hb_dir/r65.err")"
            fi
            if printf '%s' "$_r65" | grep -qF "$_dmy 02:22: cannot destroy hdd/pr@automated_daily_1: dataset is busy"; then
                ok "digest #68: a failure the job has recovered from keeps its date and line in 'ostatni błąd'"
            else
                bad "digest #68: 'ostatni błąd' of a recovered job" "$(printf '%s' "$_r65" | grep -E '^ROW.*hdd/pr')" "stderr: $(head -5 "$hb_dir/r65.err")"
            fi
            if printf '%s' "$_r65" | grep -qE "^first1 +trwa od $_ydm 22:00 +trwa pierwszy bieg w oknie" \
               && ! printf '%s' "$_r65" | grep -qE '^dead1 .*trwa' \
               && [ "$(printf '%s' "$_r65" | grep -c '^IDLE:')" = 1 ]; then
                ok "digest #6: a first copy running now is said so with its start; a start no process carries is not"
            else
                bad "digest #6: a copy running now" "$_r65" "stderr: $(head -5 "$hb_dir/r65.err")"
            fi

            # #102, #105, #106 (owner, 2026-12-04, a firm's first report of a host set up the day
            # before): "ostatni błąd" read "exported '<pool>' -- the disk can be unplugged." -- the
            # media gate's report after the failed copy, not the cause above it; a weekly tier the
            # host had no week for was "bez biegu w oknie"; the footer said "(7 dni)" over a day of
            # logs. Controls: rep2 fails NOW the same way (the current error), daily1 ran.
            cp "$hb_dir/bin/crontab" "$hb_dir/crontab.keep"; cp "$hb_dir/bin/zb" "$hb_dir/zb.keep"
            cat > "$hb_dir/bin/crontab" <<'CT102'
#!/bin/sh
echo '4 22 * * * /x/zfs-job.sh "h replica copy (rep1)" -- /x/snapget.sh -e -R "hdd/data" "rep1/copy"'
echo '4 23 * * * /x/zfs-job.sh "h replica copy (rep2)" -- /x/snapget.sh -e -R "hdd/data" "rep2/copy"'
echo '30 1 * * * /x/zfs-job.sh "h daily snapshot (daily1)" -- /x/snapget.sh -s -m "h_automated_daily_" "hdd/data"'
echo '30 2 * * 0 /x/zfs-job.sh "h weekly snapshot (daily1)" -- /x/snapget.sh -s -m "h_automated_weekly_" "hdd/data"'
CT102
            printf '#!/bin/sh\necho %s\n' "'{\"relations\":[],\"monitors\":[]}'" > "$hb_dir/bin/zb"
            # #R1 (2026-12-10): the gate's two "medium in" lines are reports too. rep2's cause
            # matches no FAIL_LINE word, so the LAST line is taken -- it must not be the gate's
            # "exporting the medium in ..." line.
            {   for _j in "replica copy (rep1)" "replica copy (rep2)"; do
                    printf '%sT13:00:00+00:00 ZFS-JOB BEGIN h %s\n' "$_yd" "$_j"
                    printf "%s 13:00:00 - medium in 'rp': guid 11111111, disk KINGSTON SXS1000 5002 (/dev/sdz1)\n" "$_yd"
                    case "$_j" in
                        *rep1*) printf '%s 13:00:01 - No matching family anywhere under the requested root(s) -- nothing was adopted (-e -R found only scaffolding)\n' "$_yd" ;;
                        *) printf '%s 13:00:01 - the copy of hdd/data stopped after 3 GB: ssh closed the connection\n' "$_yd" ;;
                    esac
                    printf "%s 13:00:02 - exporting the medium in 'rp': guid 11111111, disk KINGSTON SXS1000 5002 (/dev/sdz1)\n" "$_yd"
                    printf "%s 13:00:02 - exported 'rp' -- the disk can be unplugged.\n" "$_yd"
                    printf '%sT13:00:03+00:00 ZFS-JOB END h %s rc=1\n' "$_yd" "$_j"
                done
                printf '%sT22:04:00+00:00 ZFS-JOB BEGIN h replica copy (rep1)\n%sT22:04:08+00:00 ZFS-JOB END h replica copy (rep1) rc=0\n' "$_yd" "$_yd"
                printf '%sT01:30:00+00:00 ZFS-JOB BEGIN h daily snapshot (daily1)\n%sT01:30:01+00:00 ZFS-JOB END h daily snapshot (daily1) rc=0\n' "$_yd" "$_yd"
            } > "$hb_dir/r102.log"
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; _relq
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$hb_dir/r102.log" ZFS_STATS_LOGS="$hb_dir/s0.empty" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/r102.err"
            mv "$hb_dir/crontab.keep" "$hb_dir/bin/crontab"; mv "$hb_dir/zb.keep" "$hb_dir/bin/zb"
            _r102=$(python3 -c 'import sys,email,email.policy,re,html
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
for p in m.walk():
    if p.get_content_type()=="text/html":
        t=p.get_content()
        for r in re.findall(r"<tr class=.*?</tr>",t): print("ROW:",html.unescape(re.sub(r"<[^>]+>","|",r)))
        for r in re.findall(r"bez biegu w oknie[^<]*",t): print("IDLE:",r)
        for r in re.findall(r"okno: [^<]*",t): print("FOOT:",html.unescape(r))' "$hb_dir/bin/sm.eml" 2>&1)
            if printf '%s' "$_r102" | grep -E '^ROW: .*rep1/copy' | grep -q 'No matching family anywhere' \
               && printf '%s' "$_r102" | grep -E '^ROW: .*rep2/copy' | grep -q 'stopped after 3 GB' \
               && ! printf '%s' "$_r102" | grep -q 'disk can be unplugged' \
               && ! printf '%s' "$_r102" | grep -q 'medium in'; then
                ok "digest #102, #R1: 'ostatni błąd' of a replica is the engine's cause, not the gate's 'exported ... can be unplugged' or 'medium in' lines around it (a past and a current failure; the current one matched by position)"
            else
                bad "digest #102: the cause of a failed replica" "$(printf '%s' "$_r102" | grep -E '^ROW.*rep[12]/copy')" "stderr: $(head -5 "$hb_dir/r102.err")"
            fi
            if ! printf '%s' "$_r102" | grep -q '^IDLE:.*tygodniowa' \
               && printf '%s' "$_r102" | grep -qE '^ROW: .*migawka dobowa'; then
                ok "digest #105: a weekly tier of a host with less than a week of logs is not 'bez biegu w oknie'"
            else
                bad "digest #105: weekly tier on a young host" "$_r102" "stderr: $(head -5 "$hb_dir/r102.err")"
            fi
            _f102=$(printf '%s' "$_r102" | grep '^FOOT:')
            if printf '%s' "$_f102" | grep -qE "\(([0-9]+ h|[0-9]+ dni); logi od $(date -d "$_yd" '+%d\.%m') 01:30\)" \
               && ! printf '%s' "$_f102" | grep -q '(7 dni)'; then
                ok "digest #106: the footer of a host with a day of logs says how long they are and where they begin, not '(7 dni)'"
            else
                bad "digest #106: the footer's span" "$_f102" "stderr: $(head -5 "$hb_dir/r102.err")"
            fi

            # REV-20261207-B01 #154, #162 (lab-pve9 2026-12-07, a host with two hours of logs):
            # #154 "bez biegu w oknie" named a daily snapshot, a daily prune and a daily replica the
            # logs had no day for, and an hourly prune of a relation with no copy as "(źródło)".
            # #162 a replica's row read "-" for "dopisane" and "transfer": its cron line
            # (run-replicas --name=N) names no dataset, and the engine's bytes were used only for a
            # job recorded since before the window -- none is, on a host set up inside it.
            # Controls: an hourly job of loc2 with no run IS listed (two hours cover its period);
            # loc1's hourly prune is listed, without "(źródło)".
            cp "$hb_dir/bin/crontab" "$hb_dir/crontab.keep"; cp "$hb_dir/bin/zb" "$hb_dir/zb.keep"
            cat > "$hb_dir/bin/crontab" <<'CTB01'
#!/bin/sh
echo '0 * * * * /x/zfs-job.sh "h hourly snapshot (loc1)" -- /x/snapget.sh -s -m "h_automated_hourly_" "hdd/loc1"'
echo '30 3 * * * /x/zfs-job.sh "h daily snapshot (loc1)" -- /x/snapget.sh -s -m "h_automated_daily_" "hdd/loc1"'
echo '5 * * * * /x/zfs-job.sh "h lsrc_hourly prune (loc1)" -- /x/prune.sh -m "h_automated_hourly_" "hdd/loc1"'
echo '40 3 * * * /x/zfs-job.sh "h lsrc_daily prune (loc1)" -- /x/prune.sh -m "h_automated_daily_" "hdd/loc1"'
echo '0 * * * * /x/zfs-job.sh "h hourly snapshot (loc2)" -- /x/snapget.sh -s -m "h_automated_hourly_" "hdd/loc2"'
echo '0 4 * * * /x/zfs-job.sh "h replica copy (vac9)" -- /x/zfs-backup.sh run-replicas --name=vac9 --inner'
CTB01
            cat > "$hb_dir/bin/zb" <<'ZBB01'
#!/bin/sh
case "$1" in
  list-replicas) echo '{"replicas":[{"name":"vac9","source":"rpool/data","sources":["rpool/data"],"dst":"vac9pool/replica"}]}' ;;
  *) echo '{"relations":[],"monitors":[]}' ;;
esac
ZBB01
            chmod +x "$hb_dir/bin/zb"
            _tb=$(date +%s)
            _at() { date -d "@$(( _tb - $1 ))" '+%FT%T%:z'; }
            {   printf '%s ZFS-JOB BEGIN h hourly snapshot (loc1)\n%s ZFS-JOB END h hourly snapshot (loc1) rc=0\n' "$(_at 7200)" "$(_at 7199)"
                printf '%s ZFS-JOB BEGIN h replica copy (vac9)\n%s ZFS-JOB END h replica copy (vac9) rc=0\n' "$(_at 5400)" "$(_at 5340)"
                printf '%s ZFS-JOB BEGIN h hourly snapshot (loc1)\n%s ZFS-JOB END h hourly snapshot (loc1) rc=0\n' "$(_at 3600)" "$(_at 3599)"
            } > "$hb_dir/rb01.log"
            printf '{"time":"%s","script":"snapget.sh","label":"","dataset":"vac9pool/replica/rpool/data","target":"rpool/data","status":"success","duration_s":55,"resumed":false,"bytes":1610612736,"job":"h replica copy (vac9)"}\n' \
                "$(date -u -d "@$(( _tb - 5345 ))" +%FT%TZ)" > "$hb_dir/sb01.stats"
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; _relq
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$hb_dir/rb01.log" ZFS_STATS_LOGS="$hb_dir/sb01.stats" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/rb01.err"
            mv "$hb_dir/crontab.keep" "$hb_dir/bin/crontab"; mv "$hb_dir/zb.keep" "$hb_dir/bin/zb"
            _rb01=$(python3 -c 'import sys,email,email.policy,re,html
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
for p in m.walk():
    if p.get_content_type()=="text/html":
        t=p.get_content()
        for r in re.findall(r"<tr class=.*?</tr>",t): print("ROW:",html.unescape(re.sub(r"<[^>]+>","|",r)))
        for r in re.findall(r"bez biegu w oknie[^<]*",t): print("IDLE:",html.unescape(r))' "$hb_dir/bin/sm.eml" 2>&1)
            _ib01=$(printf '%s' "$_rb01" | grep '^IDLE:')
            if printf '%s' "$_ib01" | grep -q 'migawka godzinowa (loc2)\|migawka godzinowa$\|migawka godzinowa,' \
               && printf '%s' "$_ib01" | grep -q 'czyszczenie, szczebel godzinowy' \
               && ! printf '%s' "$_ib01" | grep -qE 'dobow|kopia na no' \
               && ! printf '%s' "$_ib01" | grep -q 'źródło'; then
                ok "digest #154: 'bez biegu w oknie' lists only jobs whose cron period the logs cover (hourly yes, daily no), and no '(źródło)' on a relation with no copy"
            else
                bad "digest #154: no-run list on a host with two hours of logs" "$_ib01" "stderr: $(head -5 "$hb_dir/rb01.err")"
            fi
            _vb01=$(printf '%s' "$_rb01" | grep -E '^ROW: .*kopia na no' | head -1)
            if printf '%s' "$_vb01" | grep -qF '1.50G' && printf '%s' "$_vb01" | grep -qE '[0-9][KMG]?/s'; then
                ok "digest #162: a replica's row (run-replicas --name=) has its sources and medium, the engine's 1.50G and a rate, on a host set up inside the window"
            else
                bad "digest #162: replica row volume" "$_vb01" "$(printf '%s' "$_rb01" | grep '^ROW:' | head -6)" "stderr: $(head -5 "$hb_dir/rb01.err")"
            fi

            # REV-20261207-B02 #161 (lab 2026-12-06): kill -9 of a run -- the report said "4 biegi,
            # 0 błędów" for five starts. A start with no END and no live zfs-job.sh of its line is an
            # interrupted run: counted, a failure, and as the newest run "PRZERWANY". Control: with
            # the process list unreadable (hidepid), nothing is judged, as before.
            cp "$hb_dir/bin/crontab" "$hb_dir/crontab.keep"
            cat > "$hb_dir/bin/crontab" <<'CTB02'
#!/bin/sh
echo '0 * * * * /x/zfs-job.sh "h hourly snapshot (k161)" -- /x/snapget.sh -s -m "h_automated_hourly_" "hdd/k161"'
CTB02
            _tk=$(date +%s)
            _atk() { date -d "@$(( _tk - $1 ))" '+%FT%T%:z'; }
            {   printf '%s ZFS-JOB BEGIN h hourly snapshot (k161)\n%s ZFS-JOB END h hourly snapshot (k161) rc=0\n' "$(_atk 7200)" "$(_atk 7199)"
                printf '%s ZFS-JOB BEGIN h hourly snapshot (k161)\n' "$(_atk 3600)"
            } > "$hb_dir/rk161.log"
            : > "$hb_dir/sk161.stats"
            mkdir -p "$hb_dir/proc161/1"
            # B03 (lab-pve9 2026-12-07): a process that ends while the list is read -- its cmdline
            # gone -- printed "/proc/N/cmdline: No such file or directory" into cron.log: the
            # 2>/dev/null stood after the failing input redirection. A dangling link stands for it.
            mkdir -p "$hb_dir/proc161/2"; ln -sf "$hb_dir/proc161/gone" "$hb_dir/proc161/2/cmdline"
            _k161() {   # <pid-1 cmdline> -> the k161 row's cells: when+rc;runs;failures
                printf '%s' "$1" > "$hb_dir/proc161/1/cmdline"
                rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; _relq
                PATH="$hb_dir/bin:$PATH" JOB_PROC_ROOT="$hb_dir/proc161" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$hb_dir/rk161.log" \
                ZFS_STATS_LOGS="$hb_dir/sk161.stats" ZFS_DIGEST_LAYOUT=relacje ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" \
                    bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/rk161.err"
                python3 -c 'import sys,email,email.policy,re,html
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
for p in m.walk():
    if p.get_content_type()=="text/html":
        for r in re.findall(r"<tr class=.*?</tr>",p.get_content()):
            c=[html.unescape(re.sub(r"<[^>]+>","",x)).strip() for x in re.findall(r"<td[^>]*>(.*?)</td>",r)]
            if "k161" in r and len(c)>4: print(";".join(c[2:5]))' "$hb_dir/bin/sm.eml" 2>&1; }
            _k1=$(_k161 'init'); cp "$hb_dir/rk161.err" "$hb_dir/rk161a.err"; _k2=$(_k161 '')
            mv "$hb_dir/crontab.keep" "$hb_dir/bin/crontab"
            if printf '%s' "$_k1" | grep -qE 'PRZERWANY;2;1$' && printf '%s' "$_k2" | grep -qE ';1;0$' && ! printf '%s' "$_k2" | grep -q PRZERWANY; then
                ok "digest #161: a start with no END and no live process is an interrupted run (2 runs, 1 failure, PRZERWANY); unreadable process list -> as before"
            else
                bad "digest #161: interrupted run" "process list read: $_k1" "unreadable: $_k2" "stderr: $(head -5 "$hb_dir/rk161.err")"
            fi
            if ! grep -q 'cmdline' "$hb_dir/rk161a.err"; then
                ok "digest B03: a process gone while the list is read says nothing on stderr (cron.log)"
            else
                bad "digest B03: stderr of the process list" "$(head -3 "$hb_dir/rk161a.err")"
            fi

            # REV-20261207-B03 #188 (a field host, 2026-12-07): two cron lines under one label ("pve0-data"
            # for hdd/data and rpool/data) are one row, and the row named only the first line's dataset
            # beside both lines' runs (14/302 against 7/151 each). The object names both datasets now.
            # #164 (lab 2026-12-06): the subject "OK, 2 relacje" counted a replica as a relation.
            cp "$hb_dir/bin/crontab" "$hb_dir/crontab.keep"; cp "$hb_dir/bin/zb" "$hb_dir/zb.keep"
            cat > "$hb_dir/bin/crontab" <<'CTB03'
#!/bin/sh
echo '0 3 * * * /x/zfs-job.sh "h daily snapshot (d188)" -- /x/snapget.sh -s -m "h_automated_daily_" "hdd/a188"'
echo '0 3 * * * /x/zfs-job.sh "h daily snapshot (d188)" -- /x/snapget.sh -s -m "h_automated_daily_" "rpool/b188"'
echo '0 4 * * * /x/zfs-job.sh "h replica copy (vac9)" -- /x/zfs-backup.sh run-replicas --name=vac9 --inner'
CTB03
            cat > "$hb_dir/bin/zb" <<'ZBB03'
#!/bin/sh
case "$1" in
  list-replicas) echo '{"replicas":[{"name":"vac9","source":"rpool/data","sources":["rpool/data"],"dst":"vac9pool/replica"}]}' ;;
  *) echo '{"relations":[],"monitors":[]}' ;;
esac
ZBB03
            chmod +x "$hb_dir/bin/zb"
            _t3=$(date +%s)
            _at3() { date -d "@$(( _t3 - $1 ))" '+%FT%T%:z'; }
            {   printf '%s ZFS-JOB BEGIN h daily snapshot (d188)\n%s ZFS-JOB END h daily snapshot (d188) rc=0\n' "$(_at3 7200)" "$(_at3 7199)"
                printf '%s ZFS-JOB BEGIN h daily snapshot (d188)\n%s ZFS-JOB END h daily snapshot (d188) rc=0\n' "$(_at3 7190)" "$(_at3 7189)"
                printf '%s ZFS-JOB BEGIN h replica copy (vac9)\n%s ZFS-JOB END h replica copy (vac9) rc=0\n' "$(_at3 5400)" "$(_at3 5340)"
            } > "$hb_dir/rb03.log"
            : > "$hb_dir/sb03.stats"
            rm -f "$hb_dir/q" "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; _relq
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$hb_dir/rb03.log" ZFS_STATS_LOGS="$hb_dir/sb03.stats" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/rb03.err"
            _rb03=$(python3 -c 'import sys,email,email.policy,re,html
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
print("SUBJ:",m["Subject"])
for p in m.walk():
    if p.get_content_type()=="text/html":
        for r in re.findall(r"<tr class=.*?</tr>",p.get_content()):
            c=[html.unescape(re.sub(r"<[^>]+>","",x)).strip() for x in re.findall(r"<td[^>]*>(.*?)</td>",r)]
            if ("d188" in r or "a188" in r) and len(c)>4: print("D188:",";".join(c[0:4]))' "$hb_dir/bin/sm.eml" 2>&1)
            _d188=$(printf '%s' "$_rb03" | grep '^D188:' | head -1)
            if printf '%s' "$_d188" | grep -q 'hdd/a188' && printf '%s' "$_d188" | grep -q 'rpool/b188'; then
                ok "digest #188: two cron lines under one label -- the row's object names both lines' datasets"
            else
                bad "digest #188: same-label row object" "$_d188" "$(printf '%s' "$_rb03" | head -8)" "stderr: $(head -5 "$hb_dir/rb03.err")"
            fi
            # Quiet run (no queue): the subject counts the replica apart, and the cadence line says
            # where the value came from -- the environment here, settings.ini in the second run.
            printf '[alerts]\nall_ok_mail = daily\n' > "$hb_dir/q164.ini"
            _q164() {   # <env|ini> -> subject + the Kadencja line
                rm -f "$hb_dir/q" "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"
                if [ "$1" = env ]; then
                    PATH="$hb_dir/bin:$PATH" SETTINGS_FILE=/dev/null ZFS_DIGEST_QUIET=daily ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$hb_dir/rb03.log" \
                    ZFS_STATS_LOGS="$hb_dir/sb03.stats" ZFS_DIGEST_LAYOUT=relacje ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" \
                        bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/q164.err"
                else
                    PATH="$hb_dir/bin:$PATH" SETTINGS_FILE="$hb_dir/q164.ini" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$hb_dir/rb03.log" \
                    ZFS_STATS_LOGS="$hb_dir/sb03.stats" ZFS_DIGEST_LAYOUT=relacje ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" \
                        bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/q164.err"
                fi
                python3 -c 'import sys,email,email.policy
m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default)
print("SUBJ:",m["Subject"])
for p in m.walk():
    if p.get_content_type()=="text/plain":
        for l in p.get_content().splitlines():
            if l.startswith("Kadencja"): print("KAD:",l)' "$hb_dir/bin/sm.eml" 2>&1; }
            _qe=$(_q164 env); _qi=$(_q164 ini)
            mv "$hb_dir/crontab.keep" "$hb_dir/bin/crontab"; mv "$hb_dir/zb.keep" "$hb_dir/bin/zb"
            if printf '%s' "$_qe" | grep -q '^SUBJ:.* 1 replika' && ! printf '%s' "$_qe" | grep -q '^SUBJ:.* 2 relacje' \
               && printf '%s' "$_qe" | grep -qF 'KAD: Kadencja: ZFS_DIGEST_QUIET=daily -- ze zmiennej srodowiska' \
               && printf '%s' "$_qi" | grep -qF "KAD: Kadencja: ZFS_DIGEST_QUIET=daily -- z $hb_dir/q164.ini ([alerts] all_ok_mail)"; then
                ok "digest #164: the subject counts a replica apart from the relations; the cadence line names its source (environment, settings.ini)"
            else
                bad "digest #164: subject count / cadence source" "env: $_qe" "ini: $_qi" "stderr: $(head -5 "$hb_dir/q164.err")"
            fi

            # #66: a stale alert of a guest whose pvesr replica lands on this node says so, and that
            # the job is disabled. Controls: another target node, another guest, a remote dataset.
            printf 'local: 100-0\n\ttarget %s\n\tdisable 1\n\nlocal: 106-0\n\ttarget othernode\n\nlocal: 107-1\n\tschedule 21:00\n\ttarget %s\n' \
                "$(hostname -s)" "$(hostname -s)" > "$hb_dir/repl.cfg"
            _p66() { ( ZFS_PVE_REPLICATION="$hb_dir/repl.cfg"; . "$HS/alert-env.sh"; alert_words "h profile__relacja-x__daily stale (s)" "CRITICAL dataset=$1 pattern=p newest=n age=60h"; printf '%s' "$AW_SAY" ) 2>&1; }
            _a66=$(_p66 hdd/backups/rpool/data/vm-100-disk-0); _b66=$(_p66 hdd/backups/rpool/data/subvol-107-disk-1)
            _c66="$(_p66 hdd/backups/rpool/data/vm-106-disk-0)$(_p66 hdd/backups/vm-10-disk-0)$(_p66 u@h:hdd/vm-100-disk-0)$(_p66 hdd/x)"
            if printf '%s' "$_a66" | grep -qF 'Gosc 100 ma replike pvesr na ten wezel (zadanie 100-0, WYLACZONE)' \
               && printf '%s' "$_b66" | grep -qF '(zadanie 107-1)' && ! printf '%s' "$_c66" | grep -q 'pvesr'; then
                ok "alert #66: a stale copy of a guest with a pvesr replica on this node names the job and that it is disabled"
            else
                bad "alert #66: pvesr note" "a: $_a66" "b: $_b66" "controls: $_c66"
            fi

            # #2, live report on pve10 (2026-11-25): an event's last line was the media gate's
            # "leaving 'replab' imported: this run did not import it, ..." in English. pl_line is
            # cut out of the digest and run on it (and on a line it must leave alone).
            _plx=$(sed -n '/^PL_STAMP = /,/^    return s$/p' "$hb_dir/digest.sh" | python3 -c '
import re, sys
exec(sys.stdin.read())
print(pl_line("2026-11-25 14:32:56 - leaving '"'"'replab'"'"' imported: this run did not import it, so putting it away is not this run'"'"'s call."))
print(pl_line("cannot receive: out of space"))' 2>&1)
            if [ "$(printf '%s\n' "$_plx" | sed -n 1p)" = "pula replab zostaje zaimportowana: ten bieg jej nie importował, więc nie on ją odkłada" ] \
               && [ "$(printf '%s\n' "$_plx" | sed -n 2p)" = "cannot receive: out of space" ]; then
                ok "digest #2: the media gate's 'leaving <pool> imported' line is said in Polish; an unknown engine line stays verbatim"
            else
                bad "digest #2: leaving imported" "$_plx"
            fi

            # THE STATISTICS PAGE ON A COLLECTOR (owner, 2026-11-16, pve0 / pve2 pages): a
            # snaponly relation's prune is snaponly_src__<rel>__<tier>, its snapshot only
            # "<tier> snapshot (<label>)". Both rendered as the raw name, every tier the
            # same row, "bez biegu w oknie: snapshot (x), snapshot (x)", and the relation
            # itself "0 biegów". A passive copy took the newest snapshot whatever its tier,
            # so the daily row got the daily family's bytes in 0 s ("22G/s"). A host with
            # no job of its own sent a page reading only "okno: -".
            cp "$hb_dir/bin/crontab" "$hb_dir/crontab.keep"; cp "$hb_dir/bin/zb" "$hb_dir/zb.keep"
            cat > "$hb_dir/bin/crontab" <<'CTSO'
#!/bin/sh
echo '4 * * * * /x/zfs-job.sh "h snaponly_src__so1__hourly prune (so1-src-data)" -- /x/delsnaps.sh -L so1 "u@10.0.0.9:rpool/data" "h_automated_hourly" -H24'
echo '24 * * * * /x/zfs-job.sh "h hourly snapshot (so1-data)" -- /x/snapget.sh -s -m "h_automated_hourly_" -R "u@10.0.0.9:rpool/data"'
echo '34 3 1 * * /x/zfs-job.sh "h monthly snapshot (so1-data)" -- /x/snapget.sh -s -m "h_automated_monthly_" -R "u@10.0.0.9:rpool/data"'
echo '44 3 * * 0 /x/zfs-job.sh "h weekly snapshot (so1-data)" -- /x/snapget.sh -s -m "h_automated_weekly_" -R "u@10.0.0.9:rpool/data"'
echo '7 2 * * * /x/zfs-job.sh "h profile__relacja-pas__lsrc_daily snapshot (local-vm-1)" -- /x/snapget.sh -m "h_automated_daily_" -e "rpool/data/vm-1" "hdd/b"'
CTSO
            printf '#!/bin/sh\ncase "$1" in\n status) echo %s ;;\n monitor) echo %s ;;\nesac\n' \
                "'{\"relations\":[{\"name\":\"so1\",\"state\":\"active\",\"mode\":\"snaponly\",\"sources\":[\"u@10.0.0.9:rpool/data\"]},{\"name\":\"pas\",\"state\":\"active\",\"mode\":\"local\",\"client_target\":\"hdd/b\",\"passive\":\"yes\",\"sources\":[\"rpool/data/vm-1\"]}]}'" \
                "'{\"monitors\":[]}'" > "$hb_dir/bin/zb"
            _sl="$hb_dir/so.log"
            for _r in "snaponly_src__so1__hourly prune (so1-src-data)" "hourly snapshot (so1-data)" \
                      "profile__relacja-pas__lsrc_daily snapshot (local-vm-1)"; do
                printf '%sT10:00:00+00:00 ZFS-JOB BEGIN h %s\n%sT10:00:00+00:00 ZFS-JOB END h %s rc=0\n' "$_yd" "$_r" "$_yd" "$_r"
            done > "$_sl"
            # a week of history (#105): without it a weekly tier is not owed a run
            printf '%sT10:00:00+00:00 ZFS-JOB BEGIN h old job (gone)\n' "$(date -d '-10 days' '+%Y-%m-%d')" >> "$_sl"
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; _relq
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_sl" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>"$hb_dir/so.err"
            _so=$(python3 - "$hb_dir/bin/sm.eml" <<'PYSO' 2>&1
import sys, re, html, email, email.policy
m = email.message_from_binary_file(open(sys.argv[1], "rb"), policy=email.policy.default)
for p in m.walk():
    if p.get_content_type() == "text/html":
        t = p.get_content()
        t = re.sub(r"<h2>", "\nH2 ", t); t = re.sub(r"<tr[^>]*>", "\nTR ", t); t = re.sub(r"<p[^>]*>", "\nP ", t)
        t = re.sub(r"</td><td[^>]*>", " | ", t)
        print(html.unescape(re.sub(r"<[^>]+>", "", t)))
PYSO
)
            # the host with no job of its own: an empty crontab and no relation
            printf '#!/bin/sh\nexit 0\n' > "$hb_dir/bin/crontab"
            printf '#!/bin/sh\necho %s\n' "'{\"relations\":[],\"monitors\":[]}'" > "$hb_dir/bin/zb"
            : > "$hb_dir/empty.log"
            rm -f "$hb_dir/q.processing" "$hb_dir/bin/sm.eml"; _relq
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$hb_dir/empty.log" ZFS_DIGEST_LAYOUT=relacje \
            ZFS_SENDMAIL="$hb_dir/bin/sm" ZFS_DIGEST_ZB="$hb_dir/bin/zb" bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _em=$(python3 -c 'import sys,email,email.policy;m=email.message_from_binary_file(open(sys.argv[1],"rb"),policy=email.policy.default);print("".join(p.get_content() for p in m.walk() if p.get_content_type()=="text/html"))' "$hb_dir/bin/sm.eml" 2>&1)
            mv "$hb_dir/crontab.keep" "$hb_dir/bin/crontab"; mv "$hb_dir/zb.keep" "$hb_dir/bin/zb"
            if printf '%s' "$_so" | grep -q '^H2 ▸ so1 (migawki zdalne)2 biegi, 0 błędów' \
               && printf '%s' "$_so" | grep -q '^TR czyszczenie, szczebel godzinowy | rpool/data na 10.0.0.9' \
               && printf '%s' "$_so" | grep -q '^TR migawka godzinowa | rpool/data na 10.0.0.9' \
               && printf '%s' "$_so" | grep -q '^P bez biegu w oknie: migawka tygodniowa (so1-data)$' \
               && ! printf '%s' "$_so" | grep -q 'H2 ▸ \(snapshot\|prune\|so1-data\|hourly\)' \
               && printf '%s' "$_so" | grep -q '^TR migawka dobowa | rpool/data/vm-1 -> hdd/b | [^|]* | 1 | 0 | - | - |' \
               && printf '%s' "$_so" | grep -q '^P kopia pasywna: każdy bieg bierze najnowszą migawkę' \
               && printf '%s' "$_em" | grep -q 'Brak relacji i zadań na tym hoście'; then
                ok "statistics page: a snaponly relation's prune and tier-only snapshot rows sit under the relation with their tier, the idle line names the tier; a passive copy shows no per-tier volume; an empty host says why it is empty"
            else
                bad "statistics page on a collector" "$_so" "empty host: $(printf '%s' "$_em" | tail -c 400)" "stderr: $(head -5 "$hb_dir/so.err")"
            fi

            # THE OTHER CRON FORMAT, and this one shipped broken.
            #
            # v11 looked for zfs-job.sh "<label>", which is what a host
            # generated by current main runs. Production hosts still carry the
            # older INLINE form, where the label lives inside the job's own
            # echo. On those NOTHING matched and every job was reported as
            # gone -- the owner saw it on pve0.biuro.example minutes after
            # v11 merged. A format read off ONE host is not the estate's.
            cat > "$hb_dir/bin/crontab" <<'CTINLINE'
#!/bin/sh
echo '1 * * * * echo "$(date -Is) ZFS-JOB BEGIN h zombie job (gone)" >>/var/log/x; /opt/snapsend.sh -m "a_" "hdd/data/vm-9-disk-0,hdd/data/vm-9-disk-1"'
CTINLINE
            chmod +x "$hb_dir/bin/crontab"
            rm -f "$hb_dir/q" "$hb_dir/q.processing" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _inline=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            if ! printf '%s' "$_inline" | grep -q 'juz nie w cronie'; then
                ok "digest: the INLINE cron format is recognised as scheduled"
            else
                bad "digest: the INLINE cron format is recognised as scheduled" "$_inline"
            fi

            # ...and the datasets come off that same line. The label carries
            # only the notify word, so the row alone cannot say which dataset
            # a job touched.
            if printf '%s' "$_inline" | grep -q 'hdd/data/vm-9-disk-0' \
               && printf '%s' "$_inline" | grep -q 'hdd/data/vm-9-disk-1'; then
                ok "digest: the state block lists the datasets the job touches"
            else
                bad "digest: the state block lists the datasets the job touches" "$_inline"
            fi

            # THE CONTROL for the dataset filter: the job's own echo text and
            # the script paths on the same line must NOT be listed. On pve0 the
            # notify label is literally "hdd/lxc", so the echo string held a
            # slash and passed every filter but the no-spaces one.
            if ! printf '%s' "$_inline" | grep -qE '^ +(/opt/|.*ZFS-JOB BEGIN)'; then
                ok "digest: echo text and script paths are not mistaken for datasets"
            else
                bad "digest: echo text and script paths are not mistaken for datasets" "$_inline"
            fi

            # THE '+' JOIN IS RENDERED AS COMMAS. gen-cron joins several
            # datasets' notify words with "+" when it merges them onto one
            # cron line (IFS=+ at gen-cron.sh:3263). The owner asked for
            # commas. Done in the digest and not in gen-cron on purpose:
            # changing the join rewrites the label in every generated cron
            # line, so every host's crontab differs at the next regeneration.
            cat > "$hb_dir/bin/crontab" <<'CTPLUS'
#!/bin/sh
echo '1 * * * * echo "$(date -Is) ZFS-JOB BEGIN h hourly backup (a+b)" >>/var/log/x; /opt/s.sh "hdd/d/a,hdd/d/b"'
CTPLUS
            chmod +x "$hb_dir/bin/crontab"
            {   printf '%sT11:00:00+00:00 ZFS-JOB BEGIN h hourly backup (a+b)\n' "$_yd"
                printf '%sT11:00:04+00:00 ZFS-JOB END h hourly backup (a+b) rc=0\n' "$_yd"
            } > "$_fakelog"
            rm -f "$hb_dir/q" "$hb_dir/q.processing" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _plus=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            # A MULTI-DATASET JOB DROPS ITS PARENTHETICAL AND LISTS THE
            # DATASETS UNDERNEATH, EACH WITH ITS OWN FIGURES.
            #
            # Owner, 2026-09-02. The parenthetical was what pushed the columns
            # out of line: a five-dataset job rendered as "daily backup
            # (vm-103-disk-0,vm-104-disk..." and every later column on that row
            # sat four characters right of its heading. The separate
            # "Co obejmuja" section went away with the move.
            #
            # The "+" gen-cron uses to merge notify words must not survive
            # anywhere in the mail; it is still translated for the UWAGA line,
            # which names the full label.
            #
            # The names print BARE here: this job is not a send job, so it has
            # no per-dataset figures, and a column of dashes would be the noise
            # the indentation exists to remove. The names still have to appear,
            # because dropping the parenthetical took away the only other place
            # the job states its scope.
            if ! printf '%s' "$_plus" | grep -q 'hourly backup (a+b)' \
               && ! printf '%s' "$_plus" | grep -q 'hourly backup (a,b)' \
               && printf '%s' "$_plus" | grep -qE '^ +hourly backup +[0-9]' \
               && printf '%s' "$_plus" | grep -qE '^ {6}hdd/d/a$' \
               && printf '%s' "$_plus" | grep -qE '^ {6}hdd/d/b$'; then
                ok "digest: a multi-dataset job summarises on its row and lists its datasets underneath"
            else
                bad "digest: a multi-dataset job summarises on its row and lists its datasets underneath" "$_plus"
            fi

            # ...and the datasets are listed ONCE. Both blocks name the same
            # jobs, so repeating them added ~50 duplicated lines to a 149-line
            # mail on pve0 -- measured, and the reason they live in the state
            # block alone.
            _cnt=$(printf '%s\n' "$_plus" | grep -c 'hdd/d/a')
            if [ "$_cnt" = "1" ]; then
                ok "digest: a dataset is listed once, not in both blocks"
            else
                bad "digest: a dataset is listed once, not in both blocks" "count=$_cnt" "$_plus"
            fi

            # THE RUN WINDOW IS A REAL FROM-TO, MEASURED.
            #
            # It used to read "PRZEBIEGI ZADAN (2026-09-01, 2026-09-02)" --
            # two dates and a comma, which states neither a range nor a list.
            # It also hid an asymmetry: the digest runs at 07:00, so "today"
            # is a PARTIAL day and an hourly job's count is yesterday's 24
            # plus this morning's few. Printing the first and last run
            # actually counted makes that arithmetic self-evident.
            if printf '%s' "$_plus" | grep -qE 'Liczby przebiegow z okresu [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}' \
               && ! printf '%s' "$_plus" | grep -q 'PRZEBIEGI ZADAN' \
               && [ "$(printf '%s' "$_plus" | grep -n 'Liczby przebiegow' | cut -d: -f1)" \
                  -lt "$(printf '%s' "$_plus" | grep -n 'ostatni przebieg' | cut -d: -f1)" ]; then
                ok "digest: the measured window is stated ABOVE the columns it describes"
            else
                bad "digest: the measured window is stated ABOVE the columns it describes" "$_plus"
            fi

            # THE TIME COLUMNS DESCRIBE ONE RUN: last, average, worst.
            #
            # An earlier round put the WINDOW TOTAL next to the rate so the
            # division could be checked on the row. The owner replaced that:
            # "Naglowek czas laczny jest bez sensu. Ma byc czas ostatni, sredni
            # i maksymalny." Twenty-seven runs summed is not a quantity anyone
            # reads, and last/average/worst is the profile an operator wants.
            #
            # The rate keeps its window basis -- przyrost is a window figure
            # too, so anything else would divide one span by another. What the
            # column no longer shows, the caption now says outright; pinning
            # both is the point, because dropping the sentence would leave a
            # rate with no stated basis, which is where this started.
            #
            # And the caption must name a divisor the READER CAN SEE. It said
            # "LACZNY czas przebiegow" for a day after the column carrying that
            # total was removed -- a basis stated in terms of a number no longer
            # on the page. Owner, 2026-09-03, reading a real digest off pve9:
            # "mail w nieaktualnym formacie". avg x count IS that total, and
            # both factors are on the row, so the arithmetic stays checkable.
            _hdr=$(printf '%s' "$_plus" | grep -m1 'czas max')
            if printf '%s' "$_hdr" | grep -qE 'przyrost +transfer +czas ostatni +czas sr\. +czas max' \
               && printf '%s' "$_plus" | grep -qF 'Transfer = przyrost / (czas sr. x przebiegow)'; then
                ok "digest: the time columns are last/average/worst, and the rate says what it divided by"
            else
                bad "digest: the time columns are last/average/worst, and the rate says what it divided by" "$_hdr"
            fi

            # AND THE FIRST COLUMN IS THE LAST RUN, not the sum.
            #
            # Every other fixture here runs its job ONCE, where the sum and the
            # last run are the same number -- so none of them can tell the two
            # apart, and a control that reverted to the total passed. Two runs
            # of different length is the smallest thing that discriminates:
            # 2s then 9s gives last=9s, average=5s, worst=9s, and a total of
            # 11s that must appear nowhere.
            cat > "$hb_dir/bin/crontab" <<'CTLAST'
#!/bin/sh
echo '0 * * * * echo "$(date -Is) ZFS-JOB BEGIN h twice job (t)" >>/var/log/x; /opt/snapsend.sh "tank/t"'
CTLAST
            chmod +x "$hb_dir/bin/crontab"
            {   printf '%sT08:00:00+00:00 ZFS-JOB BEGIN h twice job (t)\n' "$_yd"
                printf '%sT08:00:02+00:00 ZFS-JOB END h twice job (t) rc=0\n' "$_yd"
                printf '%sT09:00:00+00:00 ZFS-JOB BEGIN h twice job (t)\n' "$_yd"
                printf '%sT09:00:09+00:00 ZFS-JOB END h twice job (t) rc=0\n' "$_yd"
            } > "$_fakelog"
            rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _lst=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            if printf '%s' "$_lst" | grep -qE 'twice job [(]t[)].* 9s +5s +9s *$' \
               && ! printf '%s' "$_lst" | grep -qE 'twice job [(]t[)].* 11s'; then
                ok "digest: the first time column is the LAST run, not the window sum"
            else
                bad "digest: the first time column is the LAST run, not the window sum" \
                    "$(printf '%s' "$_lst" | grep -E 'twice job')"
            fi


            # THE WINDOW IS SEVEN DAYS BY DEFAULT AND SETTABLE.
            #
            # The first cut hardcoded two calendar days and said so nowhere;
            # the owner had to ask what the window was. Seven is his answer,
            # ZFS_DIGEST_DAYS is the knob. A run five days old must be counted
            # by default and must vanish when the window is narrowed to two --
            # the pair is what proves the parameter is read, not merely present.
            _old5=$(date -d '-5 days' '+%Y-%m-%d' 2>/dev/null)
            {   printf '%sT08:00:00+00:00 ZFS-JOB BEGIN h weekly job (x)\n' "$_old5"
                printf '%sT08:00:06+00:00 ZFS-JOB END h weekly job (x) rc=0\n' "$_old5"
            } > "$_fakelog"
            rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _w7=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)

            rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                ZFS_DIGEST_DAYS=2 bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _w2=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)

            if printf '%s' "$_w7" | grep -q 'weekly job (x)' \
               && ! printf '%s' "$_w2" | grep -q 'weekly job (x)'; then
                ok "digest: the window is 7 days by default and ZFS_DIGEST_DAYS narrows it"
            else
                bad "digest: the window is 7 days by default and ZFS_DIGEST_DAYS narrows it" \
                    "7d: $_w7" "2d: $_w2"
            fi

            # GZIPPED ROTATED LOGS ARE READABLE. logrotate here runs monthly
            # with compress + delaycompress, so .1 is plain and .2+ are .gz.
            # Reading only the live file under-reports silently -- measured on
            # pve0: 35 runs over two days against 155 over seven, because the
            # month had rotated the day before.
            _gz="$hb_dir/rot.log"
            {   printf '%sT09:00:00+00:00 ZFS-JOB BEGIN h gz job (y)\n' "$_old5"
                printf '%sT09:00:03+00:00 ZFS-JOB END h gz job (y) rc=0\n' "$_old5"
            } > "$_gz"
            if gzip -f "$_gz" 2>/dev/null && [ -r "$_gz.gz" ]; then
                rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
                printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
                PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_gz.gz" \
                    bash "$hb_dir/digest.sh" >/dev/null 2>&1
                _wgz=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
                if printf '%s' "$_wgz" | grep -q 'gz job (y)'; then
                    ok "digest: a gzipped rotated log is read"
                else
                    bad "digest: a gzipped rotated log is read" "$_wgz"
                fi
            else
                bad "digest: a gzipped rotated log is read" "gzip unavailable in this environment"
            fi

            # A SCHEDULED JOB WITH NO RUN IN THE WINDOW IS STILL LISTED.
            #
            # Both halves of the old mail were built from the LOG, so a job
            # that is in cron but has not run inside the window appeared in
            # neither -- absent from a report that claims to state the current
            # state, and absence is the one thing an operator cannot notice.
            # Measured on pve0 2026-09-02: 26 jobs in cron, 24 with a run in a
            # 7-day window; the two missing were annual backups, which cannot
            # appear in a week.
            #
            # It is listed and NOT judged: a yearly job absent from seven days
            # is correct, and the digest does not know each job's cadence.
            cat > "$hb_dir/bin/crontab" <<'CTIDLE'
#!/bin/sh
echo '0 4 1 1 * echo "$(date -Is) ZFS-JOB BEGIN h annual backup (z)" >>/var/log/x; /opt/s.sh "hdd/d/z"'
CTIDLE
            chmod +x "$hb_dir/bin/crontab"
            : > "$_fakelog"
            rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _idle=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            if printf '%s' "$_idle" | grep -q 'annual backup (z)' \
               && printf '%s' "$_idle" | grep -q 'brak przebiegu w oknie' \
               && printf '%s' "$_idle" | grep -q 'STAN: OK'; then
                ok "digest: a scheduled job with no run in the window is listed, and not judged"
            else
                bad "digest: a scheduled job with no run in the window is listed, and not judged" "$_idle"
            fi

            # VOLUME PER JOB, and the two ways it went wrong.
            #
            # Owner asked for transfer figures 2026-09-02 and chose the target
            # side. They are not in the logs at all, so they come from ZFS:
            # a snapshot's `written` summed over the window.
            #
            # (1) mawk clamps an integer conversion at INT_MAX, so every sum
            # above ~2.1 GB printed as exactly 2147483647 -- on pve0 three
            # unrelated jobs all showed "1G" because all three were clamped.
            # This fixture is 3 GiB in one snapshot: anything that says 1G or
            # 2G is the clamp coming back.
            #
            # (2) a PRUNE job adds nothing, so summing what grew under its
            # scope credits it with another job's data.
            # The received dataset is <target>/<source>, which is what
            # snapsend.sh actually writes (snapsend.sh:2570 -- only -t makes
            # the base the target). The stub used to put the snapshot on the
            # target ROOT, which passed only while the digest summed the whole
            # root and would have hidden the pve2 defect.
            cat > "$hb_dir/bin/zfs" <<'ZFSSTUB'
#!/bin/sh
case "$*" in
  *"-t snapshot"*)
    printf 'tank/dst/tank/src@a	3221225472	9999999999
'
    printf 'tank/src@a	111	9999999999
'
    ;;
esac
exit 0
ZFSSTUB
            chmod +x "$hb_dir/bin/zfs"
            cat > "$hb_dir/bin/crontab" <<'CTVOL'
#!/bin/sh
echo '0 * * * * echo "$(date -Is) ZFS-JOB BEGIN h vol backup (v)" >>/var/log/x; /opt/snapsend.sh "tank/src" "tank/dst"'
echo '5 * * * * echo "$(date -Is) ZFS-JOB BEGIN h vol prune (v)" >>/var/log/x; /opt/delsnaps.sh "tank/dst" "a_"'
CTVOL
            chmod +x "$hb_dir/bin/crontab"
            {   printf '%sT10:00:00+00:00 ZFS-JOB BEGIN h vol backup (v)\n' "$_yd"
                printf '%sT10:00:02+00:00 ZFS-JOB END h vol backup (v) rc=0\n' "$_yd"
                printf '%sT10:05:00+00:00 ZFS-JOB BEGIN h vol prune (v)\n' "$_yd"
                printf '%sT10:05:01+00:00 ZFS-JOB END h vol prune (v) rc=0\n' "$_yd"
            } > "$_fakelog"
            rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _vol=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            if printf '%s' "$_vol" | grep -qE 'vol backup [(]v[)].* 3\.00G'; then
                ok "digest: a 3 GiB volume reports as 3G (mawk INT_MAX clamp)"
            else
                bad "digest: a 3 GiB volume reports as 3G (mawk INT_MAX clamp)" "$_vol"
            fi
            if printf '%s' "$_vol" | grep -qE 'vol prune [(]v[)].*  -( |$)'; then
                ok "digest: a prune job is credited with no volume"
            else
                bad "digest: a prune job is credited with no volume" "$_vol"
            fi

            # PER-DATASET TIMES COME FROM THE ENGINE LOG, OR NOT AT ALL.
            #
            # The job markers carry ONE BEGIN/END for the whole job, so a
            # per-dataset duration looks impossible -- but the engines log each
            # transfer separately, and RECV CMD names the TARGET dataset, which
            # is the side "written" is measured on. Both halves therefore key on
            # the same name.
            #
            # This is the discriminating pair. Only send jobs have those blocks:
            # measured on pve0, 139 job runs and 18 transfers, because snapshot
            # and prune jobs transfer nothing. Their dataset rows must show a
            # volume and a DASH for time -- splitting the job's duration evenly
            # across its datasets would look measured and be invented.
            cat > "$hb_dir/bin/zfs" <<'ZFSDS'
#!/bin/sh
# 1.06 M each, chosen so the roundings DISAGREE: 1.1 + 1.1 = 2.2 while the
# exact sum (2.12 M) prints as 2.1. Round numbers close either way and would
# make the control below prove nothing.
case "$*" in
  *"-t snapshot"*)
    printf 'tgt/pool/hdd/d/a@s	1111491	9999999999
'
    printf 'tgt/pool/hdd/d/b@s	1111491	9999999999
'
    ;;
esac
exit 0
ZFSDS
            chmod +x "$hb_dir/bin/zfs"
            cat > "$hb_dir/bin/crontab" <<'CTDS'
#!/bin/sh
echo '0 * * * * echo "$(date -Is) ZFS-JOB BEGIN h ds backup (a+b)" >>/var/log/x; /opt/snapsend.sh "hdd/d/a,hdd/d/b" "tgt/pool"'
CTDS
            chmod +x "$hb_dir/bin/crontab"
            # Only dataset a has a transfer block; b was up to date that run.
            {   printf '%sT10:00:00+00:00 ZFS-JOB BEGIN h ds backup (a+b)\n' "$_yd"
                printf '%s 10:00:01 - EXECUTING TRANSFER:\n' "$_yd"
                printf '%s 10:00:01 - RECV CMD: zfs recv -F -s -u tgt/pool/hdd/d/a\n' "$_yd"
                printf '%s 10:00:09 - Transfer completed successfully\n' "$_yd"
                printf '%sT10:00:20+00:00 ZFS-JOB END h ds backup (a+b) rc=0\n' "$_yd"
            } > "$_fakelog"
            rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _dsr=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            # 8 s of transfer for a, and it must NOT be the job's 20 s.
            if printf '%s' "$_dsr" | grep -qE '^ {6}hdd/d/a .* 1\.06M .* 8s +8s +8s *$'; then
                ok "digest: a dataset with a transfer block carries its OWN time, not the job's"
            else
                bad "digest: a dataset with a transfer block carries its OWN time, not the job's" \
                    "$(printf '%s' "$_dsr" | grep -E 'hdd/d/[ab]')"
            fi
            if printf '%s' "$_dsr" | grep -qE '^ {6}hdd/d/b .* 1\.06M .* - +- +- *$'; then
                ok "digest: a dataset the engine never transferred gets a volume and NO invented time"
            else
                bad "digest: a dataset the engine never transferred gets a volume and NO invented time" \
                    "$(printf '%s' "$_dsr" | grep -E 'hdd/d/[ab]')"
            fi

            # ONE UNIT PER JOB, TWO DECIMALS.
            #
            # The bytes always summed exactly -- measured on pve0, the job total
            # and the sum of its datasets were the same 260980736 -- but each
            # value was rounded to its OWN unit before printing, so 211M + 37M
            # read as 248 under a total of 249, and a large job mixed units (42G
            # beside 467M) which no precision makes addable at all.
            #
            # Owner chose one unit per job. A round with ONE decimal derived the
            # job figure from the sum of the PRINTED rows so the column closed to
            # the last digit; he then asked for two decimals and the measurement
            # back -- "To nie apteka tylko raport". At two decimals the residue
            # is under 0.01 of a unit, so what is pinned here is the SHAPE:
            # shared unit, two decimals, total within a hundredth of the rows.
            # Digit-exact equality is deliberately NOT the contract any more.
            _sum=$(printf '%s
' "$_dsr" | awk '
                /^      [a-z]/ { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9.]+[BKMGT]$/) { v = $i; sub(/[BKMGT]$/, "", v); s += v; break } }
                END { printf "%.2f", s }')
            _job=$(printf '%s
' "$_dsr" | awk '/^  ds backup / { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9.]+[BKMGT]$/) { v = $i; sub(/[BKMGT]$/, "", v); printf "%.2f", v; exit } }')
            _close=$(awk -v a="$_sum" -v b="$_job" 'BEGIN { d = a - b; if (d < 0) d = -d; print (d <= 0.011) ? "ok" : "off" }')
            if [ -n "$_job" ] && [ "$_close" = "ok" ] \
               && printf '%s' "$_dsr" | grep -qE '^ {6}hdd/d/a .* [0-9]+\.[0-9]{2}M '; then
                ok "digest: dataset rows share the job unit and carry two decimals"
            else
                bad "digest: dataset rows share the job unit and carry two decimals" \
                    "zadanie=$_job suma wierszy=$_sum" "$(printf '%s' "$_dsr" | grep -E 'ds backup|hdd/d/[ab]')"
            fi


            # TWO JOBS IN ONE LOG, OVERLAPPING. THE DISCRIMINATING CASE.
            #
            # Measured on pve0, 2026-09-02: jobs owned by the same account write
            # to the SAME cron.log and overlap, so that log holds two consecutive
            # ZFS-JOB BEGIN lines with no END between them. The engine's transfer
            # lines carry no job identity, so the first cut -- which bracketed
            # them between BEGIN and END -- credited them to whichever BEGIN it
            # had seen last. In a delivered mail that read as 17 transfers per
            # dataset instead of 27, three of the missing ones attributed to a
            # job that never writes to that target, and a "pozostale" remainder
            # inflated from 48s to 14m42s so the column would still close.
            #
            # Here the interloper's BEGIN sits BETWEEN the real job's BEGIN and
            # its transfer. Bracketing gives the transfer to the interloper;
            # keying on the dataset gives it to the job that owns the target.
            cat > "$hb_dir/bin/crontab" <<'CTLAP'
#!/bin/sh
echo '0 * * * * echo "$(date -Is) ZFS-JOB BEGIN h lap send (a)" >>/var/log/x; /opt/snapsend.sh "hdd/d/a,hdd/d/b" "tgt/pool"'
echo '1 * * * * echo "$(date -Is) ZFS-JOB BEGIN h lap other (z)" >>/var/log/x; /opt/snapsend.sh "hdd/d/z" "other/pool"'
CTLAP
            chmod +x "$hb_dir/bin/crontab"
            cat > "$hb_dir/bin/zfs" <<'ZFSLAP'
#!/bin/sh
case "$*" in
  *"-t snapshot"*)
    printf 'tgt/pool/hdd/d/a@s	4194304	9999999999
'
    printf 'tgt/pool/hdd/d/b@s	1048576	9999999999
'
    ;;
esac
exit 0
ZFSLAP
            chmod +x "$hb_dir/bin/zfs"
            {   printf '%sT10:00:00+00:00 ZFS-JOB BEGIN h lap send (a)\n' "$_yd"
                printf '%sT10:00:01+00:00 ZFS-JOB BEGIN h lap other (z)\n' "$_yd"
                printf '%s 10:00:02 - EXECUTING TRANSFER:\n' "$_yd"
                printf '%s 10:00:02 - RECV CMD: zfs recv -F -s -u tgt/pool/hdd/d/a\n' "$_yd"
                printf '%s 10:00:07 - Transfer completed successfully\n' "$_yd"
                printf '%sT10:00:08+00:00 ZFS-JOB END h lap other (z) rc=0\n' "$_yd"
                printf '%sT10:00:30+00:00 ZFS-JOB END h lap send (a) rc=0\n' "$_yd"
            } > "$_fakelog"
            rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _lap=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            # 5 s of transfer, on the job that owns tgt/pool -- not on the one
            # whose BEGIN happens to be the most recent.
            if printf '%s' "$_lap" | grep -qE '^ {6}hdd/d/a .* 4\.00M .* 5s +5s +5s *$'; then
                ok "digest: an overlapping job's BEGIN does not steal another job's transfer"
            else
                bad "digest: an overlapping job's BEGIN does not steal another job's transfer" \
                    "$(printf '%s' "$_lap" | grep -E 'lap (send|other)')"
            fi


            # The separate scope section is gone: its datasets are now rows of
            # the table itself, which is what made it redundant.
            if ! printf '%s' "$_dsr" | grep -q 'Co obejmuja'; then
                ok "digest: the separate scope section is gone -- the datasets are rows now"
            else
                bad "digest: the separate scope section is gone -- the datasets are rows now" "$_dsr"
            fi

            # A RUN THAT SKIPPED IS NOT A RUN THAT WORKED.
            #
            # snapsend.sh locks per DATASET, not per snapshot family, and the
            # loser exits ZERO. For the same job overlapping itself that is
            # right. For two DIFFERENT families it silently drops a snapshot
            # while still reporting rc=0, so the run table counts it as a
            # success.
            #
            # Measured on pve0, 2026-09-01 22:00: the daily and monthly jobs
            # fire in the same minute on hdd/lxc, the daily one lost the lock on
            # TWO datasets, and the only trace was a stats line nobody reads.
            # It surfaced 33 hours later as 57 queued "getting stale" warnings.
            #
            # The pair matters: a block that never appears would pass the first
            # assertion for the wrong reason.
            _stats="$hb_dir/stats.log"
            printf '{"time":"%sT20:00:02Z","script":"snapsend.sh","dataset":"hdd/lxc/subvol-105-disk-0","status":"skipped_lock","duration_s":0}\n' "$_yd" > "$_stats"
            printf '{"time":"%sT20:00:03Z","script":"snapsend.sh","dataset":"hdd/lxc/other","status":"success","duration_s":2}\n' "$_yd" >> "$_stats"
            rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
            ZFS_STATS_LOGS="$_stats" bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _skp=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            if printf '%s' "$_skp" | grep -q 'POMINIETE PRZEZ BLOKADE' \
               && printf '%s' "$_skp" | grep -q 'hdd/lxc/subvol-105-disk-0' \
               && ! printf '%s' "$_skp" | grep -q 'hdd/lxc/other'; then
                ok "digest: a run skipped on the lock is named, and only that run"
            else
                bad "digest: a run skipped on the lock is named, and only that run" \
                    "$(printf '%s' "$_skp" | grep -A3 'POMINIETE' || echo '<bloku nie ma>')"
            fi

            # ...and it stays out of the way when nothing was skipped.
            printf '{"time":"%sT20:00:03Z","script":"snapsend.sh","dataset":"hdd/lxc/other","status":"success","duration_s":2}\n' "$_yd" > "$_stats"
            rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
            ZFS_STATS_LOGS="$_stats" bash "$hb_dir/digest.sh" >/dev/null 2>&1
            if ! grep -q 'POMINIETE PRZEZ BLOKADE' "$hb_dir/bin/mail.out" 2>/dev/null; then
                ok "digest: no skipped run, no block about skipped runs"
            else
                bad "digest: no skipped run, no block about skipped runs" \
                    "$(grep -A3 'POMINIETE' "$hb_dir/bin/mail.out")"
            fi


            # A TIER IS NOT ITS WHOLE SCOPE.
            #
            # Rendered on pve1, 2026-09-02: five snapshot jobs over rpool/data,
            # and EVERY ONE of them reported 494G -- the volume summed every
            # snapshot under the scope regardless of which job had made it. Same
            # family of defect as the prune credited with 525 GB. The job's own
            # snapshot family comes off its cron line (-m "automated_hourly_"),
            # so the tiers stop overlapping.
            #
            # Two jobs, one dataset, one snapshot each: 1M and 2M. Either job
            # reporting 3M is the bug.
            cat > "$hb_dir/bin/zfs" <<'ZFSFAM'
#!/bin/sh
case "$*" in
  *"-t snapshot"*)
    printf 'tank/d@automated_hourly_1	1048576	9999999999
'
    printf 'tank/d@automated_daily_1	2097152	9999999999
'
    ;;
esac
exit 0
ZFSFAM
            chmod +x "$hb_dir/bin/zfs"
            cat > "$hb_dir/bin/crontab" <<'CTFAM'
#!/bin/sh
echo '0 * * * * echo "$(date -Is) ZFS-JOB BEGIN h hh snap (d)" >>/var/log/x; /opt/snapsend.sh -m "automated_hourly_" -r "tank/d"'
echo '9 0 * * * echo "$(date -Is) ZFS-JOB BEGIN h dd snap (d)" >>/var/log/x; /opt/snapsend.sh -m "automated_daily_" -r "tank/d"'
CTFAM
            chmod +x "$hb_dir/bin/crontab"
            {   printf '%sT10:00:00+00:00 ZFS-JOB BEGIN h hh snap (d)\n' "$_yd"
                printf '%sT10:00:02+00:00 ZFS-JOB END h hh snap (d) rc=0\n' "$_yd"
                printf '%sT10:09:00+00:00 ZFS-JOB BEGIN h dd snap (d)\n' "$_yd"
                printf '%sT10:09:02+00:00 ZFS-JOB END h dd snap (d) rc=0\n' "$_yd"
            } > "$_fakelog"
            rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _fam=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            if printf '%s' "$_fam" | grep -qE 'hh snap [(]d[)].* 1\.00M ' \
               && printf '%s' "$_fam" | grep -qE 'dd snap [(]d[)].* 2\.00M ' \
               && ! printf '%s' "$_fam" | grep -q ' 3\.00M '; then
                ok "digest: each snapshot tier counts only its OWN family, not the whole scope"
            else
                bad "digest: each snapshot tier counts only its OWN family, not the whole scope" \
                    "$(printf '%s' "$_fam" | grep -E 'snap [(]d[)]')"
            fi

            # AND TWO JOBS SHARING A TARGET DO NOT SHARE THEIR BYTES.
            #
            # The family filter separates TIERS. It does not separate two jobs
            # that write the same family into the same target root -- and that
            # is the ordinary shape of a collector. Measured on pve2, where four
            # jobs land in hdd/backups/pve2: "daily backup (BIM server)" and
            # "daily backup (root)" both reported 732.77M, each credited with the
            # other's bytes, and "hourly backup (nextcloud)" -- whose prefix is
            # the broad "automated_" -- was credited with 259.32G, the entire
            # backup pool for a week.
            #
            # A job owns <target>/<source> for each of its sources, and nothing
            # else. 2M and 1M must stay 2M and 1M; 3M anywhere is the bug.
            cat > "$hb_dir/bin/zfs" <<'ZFSSHARE'
#!/bin/sh
case "$*" in
  *"-t snapshot"*)
    printf 'tgt/pool/hdd/d/a@automated_daily_1	2097152	9999999999
'
    printf 'tgt/pool/hdd/d/b@automated_daily_1	1048576	9999999999
'
    ;;
esac
exit 0
ZFSSHARE
            chmod +x "$hb_dir/bin/zfs"
            cat > "$hb_dir/bin/crontab" <<'CTSHARE'
#!/bin/sh
echo '0 1 * * * echo "$(date -Is) ZFS-JOB BEGIN h aa job (a)" >>/var/log/x; /opt/snapsend.sh -m "automated_daily_" "hdd/d/a" "tgt/pool"'
echo '0 2 * * * echo "$(date -Is) ZFS-JOB BEGIN h bb job (b)" >>/var/log/x; /opt/snapsend.sh -m "automated_daily_" "hdd/d/b" "tgt/pool"'
CTSHARE
            chmod +x "$hb_dir/bin/crontab"
            {   printf '%sT01:00:00+00:00 ZFS-JOB BEGIN h aa job (a)\n' "$_yd"
                printf '%sT01:00:02+00:00 ZFS-JOB END h aa job (a) rc=0\n' "$_yd"
                printf '%sT02:00:00+00:00 ZFS-JOB BEGIN h bb job (b)\n' "$_yd"
                printf '%sT02:00:02+00:00 ZFS-JOB END h bb job (b) rc=0\n' "$_yd"
            } > "$_fakelog"
            rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _shr=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            if printf '%s' "$_shr" | grep -qE 'aa job [(]a[)].* 2\.00M ' \
               && printf '%s' "$_shr" | grep -qE 'bb job [(]b[)].* 1\.00M ' \
               && ! printf '%s' "$_shr" | grep -q ' 3\.00M '; then
                ok "digest: two jobs sharing a target are not credited with each other's bytes"
            else
                bad "digest: two jobs sharing a target are not credited with each other's bytes" \
                    "$(printf '%s' "$_shr" | grep -E '(aa|bb) job')"
            fi

            # A PRUNE IS NOT A CLAIMANT.
            #
            # The ambiguity guard refuses per-dataset times when two jobs could
            # have written the same dataset. It counted PRUNE jobs too, and a
            # prune over the receive root claims every dataset under it: on pve2
            # "gfs prune (backups)" covers hdd/backups, so every dataset row on
            # that host lost its times to a guard with nothing to guard against.
            # A prune lands no bytes and cannot be the author of a transfer.
            cat > "$hb_dir/bin/crontab" <<'CTPRUNE'
#!/bin/sh
echo '0 1 * * * echo "$(date -Is) ZFS-JOB BEGIN h pp send (a)" >>/var/log/x; /opt/snapsend.sh -m "automated_daily_" "hdd/d/a" "tgt/pool"'
echo '0 5 * * * /opt/zfs-job.sh "h pp prune (all)" -- /opt/delsnaps.sh "tgt/pool" "automated_daily" -D7'
CTPRUNE
            chmod +x "$hb_dir/bin/crontab"
            cat > "$hb_dir/bin/zfs" <<'ZFSPRUNE'
#!/bin/sh
case "$*" in
  *"-t snapshot"*)
    printf 'tgt/pool/hdd/d/a@automated_daily_1	2097152	9999999999
'
    ;;
esac
exit 0
ZFSPRUNE
            chmod +x "$hb_dir/bin/zfs"
            {   printf '%sT01:00:00+00:00 ZFS-JOB BEGIN h pp send (a)\n' "$_yd"
                printf '%s 01:00:01 - EXECUTING TRANSFER:\n' "$_yd"
                printf '%s 01:00:01 - RECV CMD: zfs recv -F -s -u tgt/pool/hdd/d/a\n' "$_yd"
                printf '%s 01:00:07 - Transfer completed successfully\n' "$_yd"
                printf '%sT01:00:20+00:00 ZFS-JOB END h pp send (a) rc=0\n' "$_yd"
            } > "$_fakelog"
            rm -f "$hb_dir/q" "$hb_dir/bin/mail.out"
            printf '%s\tWARN\tcos\tszczegol\n' "$(date +%s)" > "$hb_dir/q"
            PATH="$hb_dir/bin:$PATH" ZFS_ALERT_QUEUE="$hb_dir/q" ZFS_CRON_LOGS="$_fakelog" \
                bash "$hb_dir/digest.sh" >/dev/null 2>&1
            _prn=$(cat "$hb_dir/bin/mail.out" 2>/dev/null)
            if printf '%s' "$_prn" | grep -qE '^ {6}hdd/d/a .* 6s +6s +6s *$'; then
                ok "digest: a prune over the receive root does not suppress a dataset's times"
            else
                bad "digest: a prune over the receive root does not suppress a dataset's times" \
                    "$(printf '%s' "$_prn" | grep -E 'pp send|hdd/d/a')"
            fi


            # AND A RATE NEEDS SOMETHING TO HAVE MOVED. A local snapshot job
            # carries nothing across a link and its duration is the second the
            # snapshot took, not the hour the data was written over. Dividing
            # one by the other produced "494G/s" on pve1 -- not so much wrong as
            # meaningless.
            if printf '%s' "$_fam" | grep -qE 'hh snap [(]d[)].* 1\.00M +- ' ; then
                ok "digest: a job with no target gets no transfer rate"
            else
                bad "digest: a job with no target gets no transfer rate" \
                    "$(printf '%s' "$_fam" | grep -E 'snap [(]d[)]')"
            fi

            # THE CAPTION TRACKS THE ROWS, whichever way that falls.
            #
            # It used to be pinned as a pair -- present here, absent there --
            # and the "absent" half stopped being reachable when the owner chose
            # to expand EVERY job rather than only multi-dataset ones. A test
            # that pins an unreachable state is a test that fails for being
            # right, so what is pinned now is the invariant surviving both
            # rules: the caption is there exactly when an indented row is.
            _ind=$(printf '%s\n' "$_fam" | grep -c '^      ' || true)
            _cap=$(printf '%s\n' "$_fam" | grep -c 'Wiersze wciete' || true)
            if { [ "$_ind" -gt 0 ] && [ "$_cap" -gt 0 ]; } || { [ "$_ind" -eq 0 ] && [ "$_cap" -eq 0 ]; }; then
                ok "digest: the indented-rows caption is present exactly when rows are indented"
            else
                bad "digest: the indented-rows caption is present exactly when rows are indented" \
                    "wierszy wcietych=$_ind podpisow=$_cap"
            fi

            # ...and the table still stands off from the prose above it. The
            # blank line used to hang off the LAST caption line, so on a host
            # with nothing indented it vanished with the caption and the header
            # sat flush against the sentence before it. It belongs to the table.
            if printf '%s' "$_fam" | grep -B1 'zadanie  *ostatni przebieg' | head -1 | grep -qE '^[[:space:]]*$'; then
                ok "digest: a blank line separates the caption from the table, caption or not"
            else
                bad "digest: a blank line separates the caption from the table, caption or not" \
                    "$(printf '%s' "$_fam" | grep -B2 'zadanie  *ostatni przebieg')"
            fi


            # ...and the negative control: the multi-dataset render DOES carry
            # it. Without this pair, deleting the caption outright would pass.
            if printf '%s' "$_dsr" | grep -q 'Wiersze wciete'; then
                ok "digest: the caption IS present when the table has indented rows"
            else
                bad "digest: the caption IS present when the table has indented rows" "$_dsr"
            fi



            rm -f "$hb_dir/bin/zfs"
        fi
    fi
    rm -rf "$hb_dir"
fi


# ---------------------------------------------------------------------------
# HOST HEALTH v4: pool state and stalled transfers.
#
# Same file, same finding class as everything above -- a claim of health the
# evidence does not support, in two shapes this estate has ALREADY paid for:
#   * pve1's rpool sat DEGRADED for weeks with zero alerts, because capacity
#     was checked daily and health was checked nowhere;
#   * a hung transfer never exits, so the job-level alert (which fires on a
#     non-zero EXIT) is structurally silent about it. The progress data layer
#     exists precisely so something can notice; this is the something.
#
# Runs the REAL shipped script (hostscripts/check-pool-capacity.sh, zpool/zfs
# stubbed, notify captured). The negative controls matter as much as the
# positives: an ONLINE pool, a live transfer and a FINISHED old record must
# stay silent -- an alert that fires either way teaches people to filter it.
# ---------------------------------------------------------------------------
if [ ! -r "$HS/check-pool-capacity.sh" ]; then
    bad "the capacity script ships as a file in hostscripts/" "missing under $HS"
else
    hv_dir=$(mktemp -d)
    cp "$HS/check-pool-capacity.sh" "$hv_dir/check.sh"
    cp "$HS/alert-env.sh"           "$hv_dir/alert-env.sh"
    mkdir -p "$hv_dir/bin" "$hv_dir/prog"
    export MEDIA_STATE_DIR="$hv_dir/media"     # never the disks of the host this runs on
    cat > "$hv_dir/bin/zpool" <<'ST'
#!/bin/bash
case "$*" in
  "list -H o name"*|"list -H -o name") echo rpool; echo hdd ;;
  *"-o capacity"*) echo "42%" ;;
  *"-o health rpool") echo "$HV_RPOOL_HEALTH" ;;
  *"-o health hdd") echo ONLINE ;;
  "status rpool") echo "  state: $HV_RPOOL_HEALTH"; echo "  scan: resilver in progress" ;;
esac
ST
    printf '#!/bin/bash\nexit 0\n' > "$hv_dir/bin/zfs"
    printf '#!/bin/bash\nprintf "%%s\n" "$1" >> "$NLOG"\n' > "$hv_dir/bin/notify.sh"
    chmod +x "$hv_dir/bin/"*
    hv_now=$(date +%s)
    printf '{"dataset":"hdd/x@s","label":"pve2","state":"running","updated_epoch":%s}\n' $((hv_now-3600)) > "$hv_dir/prog/dead.json"
    printf '{"dataset":"hdd/y@s","label":"pve2","state":"running","updated_epoch":%s}\n' $((hv_now-10))   > "$hv_dir/prog/live.json"
    printf '{"dataset":"hdd/z@s","label":"pve2","state":"ok","updated_epoch":%s}\n'      $((hv_now-9000)) > "$hv_dir/prog/done.json"

    : > "$hv_dir/alerts"
    HV_RPOOL_HEALTH=DEGRADED NLOG="$hv_dir/alerts" PATH="$hv_dir/bin:$PATH" \
        ZFS_NOTIFY_SCRIPT="$hv_dir/bin/notify.sh" ZFS_PROGRESS_DIR="$hv_dir/prog" \
        bash "$hv_dir/check.sh" >/dev/null 2>&1
    if grep -q "rpool.*DEGRADED" "$hv_dir/alerts"; then
        ok "health: a DEGRADED pool is a finding"
    else
        bad "health: a DEGRADED pool is a finding" "alerty: $(cat "$hv_dir/alerts")"
    fi
    if grep -q "hdd/x@s.*bez pulsu" "$hv_dir/alerts"; then
        ok "health: a running record with no heartbeat for 30+ min is a finding"
    else
        bad "health: a running record with no heartbeat for 30+ min is a finding" "alerty: $(cat "$hv_dir/alerts")"
    fi
    if ! grep -qE "hdd/y@s|hdd/z@s|'hdd'" "$hv_dir/alerts"; then
        ok "health: a live transfer, a finished record and an ONLINE pool stay silent"
    else
        bad "health: a live transfer, a finished record and an ONLINE pool stay silent" "alerty: $(cat "$hv_dir/alerts")"
    fi

    # A19 (Site-B 2026-11-06): a silent record whose engine pid no longer exists is
    # an ORPHAN -- said so, and closed as "dead" so it does not alarm every day. A
    # silent record whose pid is alive (this shell) is still "bez pulsu" (control).
    true & hv_gone=$!; wait "$hv_gone" 2>/dev/null
    mkdir -p "$hv_dir/prog19"
    printf '{"dataset":"hdd/o@s","label":"pve2","state":"running","updated_epoch":%s,"pid":%s}\n' $((hv_now-3600)) "$hv_gone" > "$hv_dir/prog19/orphan.json"
    printf '{"dataset":"hdd/h@s","label":"pve2","state":"running","updated_epoch":%s,"pid":%s}\n' $((hv_now-3600)) "$$" > "$hv_dir/prog19/hung.json"
    : > "$hv_dir/alerts"
    HV_RPOOL_HEALTH=ONLINE NLOG="$hv_dir/alerts" PATH="$hv_dir/bin:$PATH" \
        ZFS_NOTIFY_SCRIPT="$hv_dir/bin/notify.sh" ZFS_PROGRESS_DIR="$hv_dir/prog19" \
        bash "$hv_dir/check.sh" >/dev/null 2>&1
    if [ -d "/proc/$$" ] && grep -q "hdd/o@s.*osierocony" "$hv_dir/alerts" && grep -q '"state":"dead"' "$hv_dir/prog19/orphan.json" \
       && grep -q "hdd/h@s.*bez pulsu" "$hv_dir/alerts" && grep -q '"state":"running"' "$hv_dir/prog19/hung.json"; then
        ok "health: a silent record with a dead pid is an orphan, closed as dead; with a live pid it is still 'bez pulsu' (A19)"
    elif [ ! -d "/proc/$$" ]; then
        echo "SKIP health A19: no /proc on this host"
    else
        bad "health: orphan record (A19)" "alerty: $(cat "$hv_dir/alerts") orphan: $(cat "$hv_dir/prog19/orphan.json")"
    fi

    : > "$hv_dir/alerts"
    HV_RPOOL_HEALTH=ONLINE NLOG="$hv_dir/alerts" PATH="$hv_dir/bin:$PATH" \
        ZFS_NOTIFY_SCRIPT="$hv_dir/bin/notify.sh" ZFS_PROGRESS_DIR="$hv_dir/empty" \
        bash "$hv_dir/check.sh" >/dev/null 2>&1
    if [ ! -s "$hv_dir/alerts" ]; then
        ok "health: a fully healthy host emits nothing at all"
    else
        bad "health: a fully healthy host emits nothing at all" "alerty: $(cat "$hv_dir/alerts")"
    fi

    # ---- #Z20261230-1: the disks of a removable replica, exported when this check runs ----
    # The records are the media gate's; the pool list of the host never holds these pools.
    hv_disk() { printf 'seen=1798000000\nmodel=Elements 25A3\nsize=%s\nalloc=%s\n' "$3" "$4" > "$hv_dir/media/$1.disk.$2"; }
    hv_run() {   # [threshold] -> the alerts, title and text
        : > "$hv_dir/alerts"
        NLOG="$hv_dir/alerts" PATH="$hv_dir/bin:$PATH" ZFS_CAPACITY_THRESHOLD="${1:-90}" \
            ZFS_NOTIFY_SCRIPT="$hv_dir/bin/notify2.sh" ZFS_PROGRESS_DIR="$hv_dir/empty" bash "$hv_dir/check.sh" 2>&1
        cat "$hv_dir/alerts"
    }
    printf '#!/bin/bash\nprintf "%%s\\n%%s\\n" "$1" "$2" >> "$NLOG"\n' > "$hv_dir/bin/notify2.sh"
    cat > "$hv_dir/bin/zpool" <<'ST'
#!/bin/bash
case "$*" in
  *"-o name") echo rpool; [ -z "$HV_USB" ] || echo usb ;;
  *"-o guid") echo 77; echo 555 ;;     # a disk attached after the names were listed
  *"-o capacity,guid rpool") printf "42%%\t77\n" ;;
  *"-o capacity,guid usb") printf "%b" "$HV_USB"; [ "$HV_USB" != FAIL ] ;;
  *"-o capacity "*) echo "42%" ;;      # the question of the rejected c97dc442, for the old-code control
  *"-o health"*) echo ONLINE ;;
esac
ST
    chmod +x "$hv_dir/bin/zpool" "$hv_dir/bin/notify2.sh"; mkdir -p "$hv_dir/media"
    hv_disk repl.a 111 996432412672 949565648896      # the numbers of the field report: 95%
    hv_disk repl.a 222 1000 899                       # the other disk of the same replica: 89%
    a="$(hv_run)"
    if [ "$(printf '%s\n' "$a" | grep -c "^dysk repliki 'repl.a'")" = 1 ] && [[ "$a" == *"'repl.a' na "*": 95%"* ]] \
       && [[ "$a" == *"Elements 25A3, ID 111"* ]] && [[ "$a" != *222* ]]; then
        ok "replica disk: one that is over the threshold is a finding though its pool is exported; its half-empty twin is not"
    else bad "replica disk: over the threshold" "alerty: ${a:-<cisza>}"; fi
    a="$(hv_run 89)"
    [ "$(printf '%s\n' "$a" | grep -c '^dysk repliki')" = 2 ] \
        && ok "replica disk: the threshold is the host's own, and reaching it counts" \
        || bad "replica disk: the host's threshold" "alerty: ${a:-<cisza>}"
    rm -f "$hv_dir/media"/*; hv_disk r 555 1000 990
    a="$(HV_USB="42%\t555\n" hv_run)"
    [ -z "$a" ] && ok "replica disk: one measured as an imported pool is judged by that, not by its old record" \
        || bad "replica disk: imported now" "alerty: $a"
    # B52 F1: attached after the pools were listed, or imported but not measured -- its record speaks.
    a="$(hv_run)"
    [[ "$a" == *"dysk repliki 'r' na "*": 99%"* ]] && ok "replica disk: one attached in the middle of the check is not passed over (B52 F1)" \
        || bad "replica disk: attached in the middle of the check" "alerty: ${a:-<cisza>}"
    a="$(HV_USB=FAIL hv_run)"
    [[ "$a" == *"puli 'usb'"*PADLA* && "$a" == *"dysk repliki 'r' na "*": 99%"* ]] && ok "replica disk: an imported one whose probe failed still has its record (B52 F1)" \
        || bad "replica disk: probe of an imported disk failed" "alerty: ${a:-<cisza>}"
    # Nothing known is nothing said, and never a shell error: no numbers, half of them, zero, text.
    rm -f "$hv_dir/media"/*; printf 'seen=1\n' > "$hv_dir/media/r.disk.1"; printf 'size=1000\n' > "$hv_dir/media/r.disk.2"
    hv_disk r 3 0 0; hv_disk r 4 1000 'x[$(touch pwned)]'; printf 'size=10\nalloc=10\n' > "$hv_dir/media/r.disk.7.new.12"
    a="$(cd "$hv_dir" && hv_run)"
    if [ -z "$a" ] && [ ! -e "$hv_dir/pwned" ]; then ok "replica disk: a record without two numbers says nothing and runs nothing"
    else bad "replica disk: a record without two numbers" "alerty: $a"; fi
    rm -f "$hv_dir/media"/*

    # ---- THE PROBE ITSELF (advisory on PR #131) ---------------------------
    # The assertion directly above is what made these necessary: "a healthy host
    # emits nothing" and "the probe failed" produced the SAME output, so the
    # suite could not tell them apart and neither could the operator. A check
    # whose failure is silence is a check that is not running.
    hv_probe() {   # <zpool stub body> -> alerts produced
        cat > "$hv_dir/bin/zpool" <<ST
#!/bin/bash
$1
ST
        chmod +x "$hv_dir/bin/zpool"
        : > "$hv_dir/alerts"
        HV_RPOOL_HEALTH=ONLINE NLOG="$hv_dir/alerts" PATH="$hv_dir/bin:$PATH" \
            ZFS_NOTIFY_SCRIPT="$hv_dir/bin/notify.sh" ZFS_PROGRESS_DIR="$hv_dir/empty" \
            bash "$hv_dir/check.sh" >/dev/null 2>&1
        cat "$hv_dir/alerts"
    }

    # 1. enumeration fails outright
    a="$(hv_probe 'echo "cannot open ZFS" >&2; exit 1')"
    printf '%s' "$a" | grep -q 'sonda pul.*PADLA' \
        && ok "probe: a FAILED pool enumeration is a finding, not silence" \
        || bad "probe: a failed pool enumeration is a finding" "alerty: ${a:-<cisza>}"

    # 2. enumeration succeeds and reports no pools at all
    a="$(hv_probe 'case "$*" in *"-o name") exit 0 ;; *) exit 0 ;; esac')"
    printf '%s' "$a" | grep -q 'ZERO pul' \
        && ok "probe: ZERO imported pools is a finding of its own, not 'nothing to check'" \
        || bad "probe: zero imported pools is a finding" "alerty: ${a:-<cisza>}"

    # 3. enumeration works, the probe SUCCEEDS but answers nothing for one pool.
    #    Distinct from case 5 below, where the probe fails outright: an empty
    #    answer and a non-zero status are two different silences, and the
    #    operator is told which one happened.
    a="$(hv_probe 'case "$*" in
  *"-o name") echo rpool; echo hdd ;;
  *"-o capacity"*) echo "42%" ;;
  *"-o health rpool") exit 0 ;;
  *"-o health hdd") echo ONLINE ;;
esac')"
    { printf '%s' "$a" | grep -q "nie odczytano stanu puli 'rpool'" \
      && ! printf '%s' "$a" | grep -q "puli 'hdd'"; } \
        && ok "probe: an unreadable HEALTH is a finding for THAT pool, and the readable one stays silent" \
        || bad "probe: an unreadable health is a finding for that pool" "alerty: ${a:-<cisza>}"

    # 4. same for capacity: rc=0 with nothing to parse
    a="$(hv_probe 'case "$*" in
  *"-o name") echo rpool ;;
  *"-o capacity"*) exit 0 ;;
  *"-o health"*) echo ONLINE ;;
esac')"
    printf '%s' "$a" | grep -q "nie odczytano pojemnosci puli 'rpool'" \
        && ok "probe: an unreadable CAPACITY is a finding, not a shell error and no alert" \
        || bad "probe: an unreadable capacity is a finding" "alerty: ${a:-<cisza>}"

    # 5. THE PROBE SUCCEEDED is a different question from THE OUTPUT LOOKS
    #    RIGHT. A command that prints the single most reassuring word on the
    #    host and then exits non-zero has established nothing.
    a="$(hv_probe 'case "$*" in
  *"-o name") echo rpool ;;
  *"-o capacity"*) echo "42%" ;;
  *"-o health"*) echo ONLINE; exit 1 ;;
esac')"
    printf '%s' "$a" | grep -q "sonda stanu puli 'rpool'.*PADLA" \
        && ok "probe: health printing ONLINE and then FAILING is a probe failure, not ONLINE" \
        || bad "probe: health printing ONLINE and then failing is a probe failure" "alerty: ${a:-<cisza>}"

    # 6. ...and the same for capacity, where the status used to be lost to a
    #    pipe: `zpool ... | tr -d '%'` reports tr's status, never zpool's.
    a="$(hv_probe 'case "$*" in
  *"-o name") echo rpool ;;
  *"-o capacity"*) echo "42%"; exit 1 ;;
  *"-o health"*) echo ONLINE ;;
esac')"
    printf '%s' "$a" | grep -q "sonda pojemnosci puli 'rpool'.*PADLA" \
        && ok "probe: capacity printing 42% and then FAILING is a probe failure, not a reading" \
        || bad "probe: capacity printing 42% and then failing is a probe failure" "alerty: ${a:-<cisza>}"

    # 7. CONTROL: with every probe answering, the healthy host is still silent.
    #    Without this the four above would pass just as well against a script
    #    that alerts unconditionally -- which is the other way to be useless.
    a="$(hv_probe 'case "$*" in
  *"-o name") echo rpool ;;
  *"-o capacity"*) echo "42%" ;;
  *"-o health"*) echo ONLINE ;;
esac')"
    [ -z "$a" ] \
        && ok "probe control: when every probe answers and all is well, still nothing is emitted" \
        || bad "probe control: a healthy host stays silent" "alerty: $a"

    rm -rf "$hv_dir"; unset MEDIA_STATE_DIR
fi

# ---------------------------------------------------------------------------
# host-scripts: deploy.sh INSTALLS the files it ships, and "current" is the
# file (2026-09-03). host_script_ensure replaced four heredoc installers whose
# "already current" was a version marker somebody had to remember to bump --
# and on 2026-09-02 did not, so both live hosts kept alert-digest.sh v9 through
# thirteen merged revisions. Now current means byte-identical to the checkout
# and executable when it should be; anything else is upgraded on a plain run
# and only REPORTED under --check-only. Lifted from the real deploy.sh, run
# against a throwaway target; the discriminating control is main, where the
# function does not exist (product_fn ends the suite) and four heredoc
# openers remain (the count above).
# ---------------------------------------------------------------------------
. "$SCRIPT_DIR/../harness.sh"
hs_run() {   # <CHECK_ONLY> <target> [args of host_script_ensure after the target...]
    ( set -u
      _DEPLOY_DIR="$(dirname "$DEPLOY_SRC")"; CHECK_ONLY="$1"; PROBLEMS=0
      die() { echo "FATAL: $*" >&2; exit 1; }
      log() { echo ">>> $*"; }; warn() { echo "!!! $*" >&2; PROBLEMS=$((PROBLEMS+1)); }
      HOST_SCRIPTS_DIR="$_DEPLOY_DIR/hostscripts"
      NOCHECK_HINT="without --check-only"   # deploy.sh's global (#86); only the function is cut out
      eval "$(product_fn "$DEPLOY_SRC" host_script_ensure)"
      host_script_ensure notify-warn.sh "$2" 0755 "lost" "wrong" ) 2>&1
}
hs_dir=$(mktemp -d); hs_t="$hs_dir/notify-warn.sh"
out=$(hs_run 0 "$hs_t"); rc=$?
if [ "$rc" -eq 0 ] && cmp -s "$HS/notify-warn.sh" "$hs_t" && [ -x "$hs_t" ] \
   && printf '%s' "$out" | grep -q "installed $hs_t from hostscripts/notify-warn.sh"; then
    ok "host-scripts: a missing target is installed byte-identical to hostscripts/ and executable"
else
    bad "host-scripts: a missing target is installed byte-identical to hostscripts/ and executable" "rc=$rc" "$out"
fi
out=$(hs_run 0 "$hs_t"); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "already current, leaving it alone" \
   && ! printf '%s' "$out" | grep -q "installed"; then
    ok "host-scripts: an identical, executable target is left alone"
else
    bad "host-scripts: an identical, executable target is left alone" "rc=$rc" "$out"
fi
printf '#!/bin/bash\n# notify-warn.sh v7 -- the marker an old install carried\necho old\n' > "$hs_t"; chmod 755 "$hs_t"
out=$(hs_run 1 "$hs_t"); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "present but not the checkout's copy (wrong)" \
   && grep -q '^echo old$' "$hs_t"; then
    ok "host-scripts: --check-only reports an old copy and writes nothing"
else
    bad "host-scripts: --check-only reports an old copy and writes nothing" "rc=$rc" "$out" "$(head -3 "$hs_t")"
fi
out=$(hs_run 0 "$hs_t"); rc=$?
if [ "$rc" -eq 0 ] && cmp -s "$HS/notify-warn.sh" "$hs_t" \
   && printf '%s' "$out" | grep -q "is not the checkout's copy -- upgrading (wrong)"; then
    ok "host-scripts: a plain run upgrades an old copy to the shipped file (no marker to bump)"
else
    bad "host-scripts: a plain run upgrades an old copy to the shipped file (no marker to bump)" "rc=$rc" "$out"
fi
chmod 644 "$hs_t"
out=$(hs_run 1 "$hs_t"); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "present but not the checkout's copy"; then
    ok "host-scripts: identical content that is not executable is not current (the file must RUN)"
else
    bad "host-scripts: identical content that is not executable is not current (the file must RUN)" "rc=$rc" "$out"
fi
out=$(hs_run 0 "$hs_t"); rc=$?
if [ "$rc" -eq 0 ] && [ -x "$hs_t" ] && printf '%s' "$out" | grep -q "installed $hs_t"; then
    ok "host-scripts: ...and a plain run reinstalls it executable"
else
    bad "host-scripts: ...and a plain run reinstalls it executable" "rc=$rc" "$out"
fi
rm -f "$hs_t"
out=$(hs_run 1 "$hs_t"); rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "$hs_t missing -- lost" && [ ! -e "$hs_t" ]; then
    ok "host-scripts: --check-only names a missing script and what is lost without it"
else
    bad "host-scripts: --check-only names a missing script and what is lost without it" "rc=$rc" "$out"
fi
out=$( ( set -u
      _DEPLOY_DIR="$hs_dir/nowhere"; CHECK_ONLY=0
      die() { echo "FATAL: $*" >&2; exit 1; }
      log() { echo ">>> $*"; }; warn() { echo "!!! $*" >&2; }
      HOST_SCRIPTS_DIR="$_DEPLOY_DIR/hostscripts"
      NOCHECK_HINT="without --check-only"   # deploy.sh's global (#86); only the function is cut out
      eval "$(product_fn "$DEPLOY_SRC" host_script_ensure)"
      host_script_ensure notify-warn.sh "$hs_t" 0755 "lost" "wrong"; echo REACHED ) 2>&1 ); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "this checkout is incomplete" && ! printf '%s' "$out" | grep -q REACHED && [ ! -e "$hs_t" ]; then
    ok "host-scripts: a checkout without hostscripts/ is refused before anything is written"
else
    bad "host-scripts: a checkout without hostscripts/ is refused before anything is written" "rc=$rc" "$out"
fi
# The shipped scripts source alert-env.sh from beside themselves, loudly.
mkdir -p "$hs_dir/alone"; cp "$HS/notify-fail.sh" "$hs_dir/alone/notify-fail.sh"
out=$(ZFS_ALERT_QUEUE="$hs_dir/q" bash "$hs_dir/alone/notify-fail.sh" job detail 2>&1); rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "cannot source alert-env.sh next to this script" && [ ! -e "$hs_dir/q" ]; then
    ok "host-scripts: notify-fail.sh without its alert-env.sh refuses by name instead of guessing its config"
else
    bad "host-scripts: notify-fail.sh without its alert-env.sh refuses by name instead of guessing its config" "rc=$rc" "$out"
fi
cp "$HS/alert-env.sh" "$hs_dir/alone/alert-env.sh"
out=$(ZFS_ALERT_CONF=/dev/null ZFS_ALERT_MODE=daily ZFS_ALERT_QUEUE="$hs_dir/q" ZFS_ALERT_STATE_DIR="$hs_dir/st" \
      bash "$hs_dir/alone/notify-fail.sh" job detail 2>&1); rc=$?
if [ "$rc" -eq 0 ] && [ -s "$hs_dir/q" ] && grep -q 'job' "$hs_dir/q"; then
    ok "host-scripts: ...and with it beside, the same file queues the finding (env wins over the conf)"
else
    bad "host-scripts: ...and with it beside, the same file queues the finding (env wins over the conf)" "rc=$rc" "$out" "$(cat "$hs_dir/q" 2>/dev/null)"
fi
rm -rf "$hs_dir"

# ---------------------------------------------------------------------------
# U35 BEZPIECZNIK POJEMNOSCI (hostscripts/capacity-guard.sh, wlasciciel 2026-10-20;
# fail-closed po GitHub #655, 2026-10-20).
# Prawdziwy skrypt, zpool/zfs zastapione: kazde zfs destroy obniza zajetosc o GS_STEP.
# Wlasnosc z ZARZADZANYCH linii crona (katalog crontabow podstawiony), nie z nazwy.
# Sprawdza: wylaczony domyslnie; tylko rodziny z jawnego wzorca lokalnej linii
# delsnaps (nie __replicate_, vzdump, reczne, outsider_automated_*, nie dataset bez
# linii, nie wzorzec ""); nie pod hold; najnowsza w datasecie zostaje; baza z zakladki
# #tgt- zostaje; zrodlo transferu bez zakladki -> zablokowane; N najnowszych w
# rodzinie; od najdrobniejszego szczebla i najstarszej, stop ponizej celu; KAZDY blad
# odczytu (crontaby, zfs list migawek/zakladek, zly wiersz, nieznana linia transferu,
# brak wlasnosci) -> 0 usuniec, rc 1, alert; kolejnosc ustawien env > settings > conf.
# ---------------------------------------------------------------------------
gs_dir=$(mktemp -d); mkdir -p "$gs_dir/bin" "$gs_dir/cron" "$gs_dir/peers" "$gs_dir/conf"
: > "$gs_dir/conf/jobs.h.conf"; : > "$gs_dir/bin/lib-cron.sh"
# Atrapa gen-cron (REV-20261021-158): "renderuje" config hosta h -- linie, ktore gs_cron
# kladzie do cron/root. Nowy skrypt czyta juz tylko to, nie crontaby (stary czytal cron/).
cat > "$gs_dir/bin/gencron" <<'GC'
#!/bin/bash
# jak gen-cron -c: tylko blok zarzadzany (linia poza blokiem w cron/root to cudza linia crona)
[ "$1" = -c ] && [ "${2##*/}" = jobs.h.conf ] || exit 2
awk '/^# BEGIN zfs-backup-managed/ { on = 1 } on { print } /^# END zfs-backup-managed/ { on = 0 }' "$GS_DIR/cron/root"
GC
cp "$HS/capacity-guard.sh" "$gs_dir/guard.sh"; cp "$HS/alert-env.sh" "$gs_dir/alert-env.sh"
cat > "$gs_dir/bin/zpool" <<'ST'
#!/bin/bash
echo "zpool $*" >> "$GS_DIR/calls"
gs_capmode() {   # <tryb> <wartosc dobra>
    case "$1" in
      fail)  echo "95%"; exit 1 ;;     # czesciowe wyjscie i kod bledu
      nan)   echo "NaN"; exit 0 ;;
      empty) echo ""; exit 0 ;;
      *)     echo "$2" ;;
    esac
}
case "$*" in
  "list -H -o name")
      [ -n "${GS_POOLS_FAIL:-}" ] && { echo tank; exit 1; }
      [ -n "${GS_POOLS_EMPTY:-}" ] && exit 0
      echo tank; [ -n "${GS_TWO:-}" ] && echo zbad; exit 0 ;;
  "list -H -o capacity zbad") gs_capmode "${GS_ZBAD_MODE:-fail}" "95%" ;;
  "list -H -o capacity tank")
      if [ -n "${GS_TANK_MODE:-}" ]; then gs_capmode "$GS_TANK_MODE" "$(cat "$GS_DIR/cap")%"
      elif [ -n "${GS_BADCAP:-}" ] && [ -s "$GS_DIR/destroyed" ]; then echo "-"; else echo "$(cat "$GS_DIR/cap")%"; fi ;;
  "sync tank") [ -n "${GS_FAIL_SYNC:-}" ] && exit 1; : ;;
esac
ST
cat > "$gs_dir/bin/zfs" <<'ST'
#!/bin/bash
echo "zfs $*" >> "$GS_DIR/calls"
case "$*" in
  *"-t snapshot"*) [ -n "${GS_FAIL_SNAPS:-}" ] && { echo "cannot iterate" >&2; cat "$GS_DIR/snaps" | head -2; exit 1; }; cat "$GS_DIR/snaps" ;;
  *"-t bookmark"*) [ -n "${GS_FAIL_MARKS:-}" ] && { echo "cannot iterate" >&2; exit 1; }; cat "$GS_DIR/marks" 2>/dev/null ;;
  destroy*) echo "$2" >> "$GS_DIR/destroyed"; echo $(( $(cat "$GS_DIR/cap") - GS_STEP )) > "$GS_DIR/cap" ;;
esac
ST
printf '#!/bin/bash\nprintf "%%s\n%%s\n" "$1" "$2" >> "$GS_DIR/mail"\n' > "$gs_dir/bin/notify"
chmod +x "$gs_dir/bin/"* "$gs_dir/guard.sh"
gs_snaps() {   # name creation userrefs guid
    printf 'tank/a@automated_hourly_0\t50\t1\t1000\n'
    printf 'tank/a@automated_hourly_1\t100\t0\t1001\ntank/a@automated_hourly_2\t200\t0\t1002\ntank/a@automated_hourly_3\t300\t0\t1003\ntank/a@automated_hourly_4\t400\t0\t1004\n'
    printf 'tank/a@automated_daily_1\t150\t0\t1011\ntank/a@automated_daily_2\t250\t0\t1012\ntank/a@automated_daily_3\t350\t0\t1013\n'
    printf 'tank/a@__replicate_101_0_1\t10\t0\t1021\ntank/a@vzdump\t20\t0\t1022\ntank/a@reczna\t5\t0\t1023\n'
    printf 'tank/a@outsider_automated_hourly_001\t1\t0\t1031\ntank/a@outsider_automated_hourly_002\t2\t0\t1032\ntank/a@outsider_automated_hourly_003\t3\t0\t1033\n'
    printf 'tank/b@pve9_automated_hourly_1\t60\t0\t2001\ntank/b@pve9_automated_hourly_2\t70\t0\t2002\ntank/b@pve9_automated_hourly_3\t80\t0\t2003\n'
    printf 'tank/c@automated_hourly_1\t30\t0\t3001\ntank/c@automated_hourly_2\t31\t0\t3002\ntank/c@automated_hourly_3\t32\t0\t3003\ntank/c@automated_hourly_4\t33\t0\t3004\n'
}
GS_J='/r/zfs-job.sh "h prune" --log=/l --notify=/n --detail=8 --'
gs_cron() {   # [extra managed lines...] -> crontab "root" with the standard ownership lines
    {
        echo "# BEGIN zfs-backup-managed (generated by gen-cron.sh -- do not hand-edit, re-run gen-cron.sh instead)"
        echo "21 * * * * $GS_J /r/delsnaps.sh -L x \"tank/a\" \"automated_hourly\" -H24"
        echo "22 1 * * * $GS_J /r/delsnaps.sh -L x -P \"vzdump:2\" \"tank/a\" \"automated_daily\" -D30"
        echo "23 * * * * $GS_J /r/delsnaps.sh \"tank/b\" \"pve9_automated_hourly\" -H24"
        echo "24 * * * * $GS_J /r/delsnaps.sh -R -L y \"tank/c\" \"\" -H24"
        echo "25 * * * * $GS_J /r/delsnaps.sh -L z -K /k \"root@far:tank/c\" \"automated_hourly\" -H24"
        for l in "$@"; do echo "$l"; done
        echo "# END zfs-backup-managed"
        echo "26 * * * * /r/delsnaps.sh \"tank/c\" \"automated_hourly\" -H1"   # poza blokiem: nie nasza
    } > "$gs_dir/cron/root"
}
gs_run() {   # <cap> <step> <settings guard> [args] -> rc; destroyed/mail/out in $gs_dir
    rm -f "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/calls"; echo "$1" > "$gs_dir/cap"
    [ -s "$gs_dir/snaps" ] || gs_snaps > "$gs_dir/snaps"
    printf '[capacity]\nguard = %s\nguard_at = 89\nguard_target = 85\nguard_min_keep = %s\n' "$3" "${GS_KEEP:-2}" > "$gs_dir/settings.ini"
    local cap="$1" step="$2"; shift 3
    ( [ -n "${GS_ENV_KEEP:-}" ] || unset ZFS_GUARD ZFS_GUARD_AT ZFS_GUARD_TARGET ZFS_GUARD_MIN_KEEP
      PATH="$gs_dir/bin:$PATH" GS_DIR="$gs_dir" GS_STEP="$step" SETTINGS_FILE="$gs_dir/settings.ini" \
      ZFS_ALERT_CONF="${GS_CONF:-/dev/null}" ZFS_GUARD_CRONTABS="$gs_dir/cron" ZFS_GUARD_PEERS="$gs_dir/peers" \
      ZFS_GUARD_CONFDIR="${GS_CONFDIR:-$gs_dir/conf}" ZFS_GUARD_CONFHOST=h ZFS_GUARD_GENCRON="${GS_GENCRON:-$gs_dir/bin/gencron}" ZFS_GUARD_TRUST_UID="$(id -u)" \
      ZFS_NOTIFY_SCRIPT="$gs_dir/bin/notify" ZFS_GUARD_LOCK="${GS_LOCK:-$gs_dir/lock}" TMPDIR="${GS_TMP:-${TMPDIR:-/tmp}}" \
      bash "$gs_dir/guard.sh" "$@" ) > "$gs_dir/out" 2>&1
}
gs_none() { [ ! -s "$gs_dir/destroyed" ]; }
gs_tag() { printf '%s\0%s' "$1" "${2:-}" | md5sum | cut -c1-8; }   # jak bookmark_target_tag silnika
gs_cron
gs_snaps > "$gs_dir/snaps"; : > "$gs_dir/marks"

gs_run 95 3 off; gs_rc=$?
if [ "$gs_rc" -eq 0 ] && gs_none && [ ! -s "$gs_dir/mail" ]; then
    ok "capacity-guard: guard = off (domyslnie) -- przy 95% nic nie usuwa i nie wysyla"
else
    bad "capacity-guard: off" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/out" 2>/dev/null)"
fi
gs_run 92 3 on; gs_rc=$?
gs_got="$(tr '\n' ' ' < "$gs_dir/destroyed" 2>/dev/null)"
if [ "$gs_rc" -eq 0 ] && [ "$gs_got" = 'tank/b@pve9_automated_hourly_1 tank/a@automated_hourly_1 tank/a@automated_hourly_2 ' ] \
   && grep -q 'wyczyścił pulę tank (83%)' "$gs_dir/mail"; then
    ok "capacity-guard: od najdrobniejszego szczebla i najstarszej, stop ponizej celu (92 -> 83%), mail z lista; hold, __replicate_, vzdump, reczne i 2 najnowsze nietkniete"
else
    bad "capacity-guard: kolejnosc i stop" "rc=$gs_rc" "got: $gs_got" "$(cat "$gs_dir/out" "$gs_dir/mail" 2>/dev/null)"
fi
gs_run 99 1 on; gs_rc=$?
gs_got="$(tr '\n' ' ' < "$gs_dir/destroyed" 2>/dev/null)"
if [ "$gs_rc" -eq 1 ] && [ "$gs_got" = 'tank/b@pve9_automated_hourly_1 tank/a@automated_hourly_1 tank/a@automated_hourly_2 tank/a@automated_daily_1 ' ] \
   && grep -q 'NIE zwolnił puli tank' "$gs_dir/mail" && ! grep -qE '__replicate_|vzdump|reczna|outsider|tank/c@|@automated_hourly_[034]$|@automated_daily_[23]$|pve9_automated_hourly_[23]$' "$gs_dir/destroyed"; then
    ok "capacity-guard: wyczerpanie -- 4 kandydatow, alert 'NIE zwolnil', rc 1; outsider_automated_*, dataset bez jawnego wzorca (tank/c: \"\", zdalna linia, linia poza blokiem) nietkniete"
else
    bad "capacity-guard: wyczerpanie kandydatow" "rc=$gs_rc" "got: $gs_got" "$(cat "$gs_dir/out" "$gs_dir/mail" 2>/dev/null)"
fi
gs_run 92 3 off --plan; gs_rc=$?
if [ "$gs_rc" -eq 0 ] && gs_none && grep -q 'usuwałby' "$gs_dir/out" && grep -q 'tank/a@automated_daily_1' "$gs_dir/out" && ! grep -qE 'outsider|tank/c@' "$gs_dir/out"; then
    ok "capacity-guard: --plan pokazuje kolejnosc i nic nie usuwa (takze przy guard = off); obcych nie ma na liscie"
else
    bad "capacity-guard: --plan" "rc=$gs_rc" "$(cat "$gs_dir/out" "$gs_dir/destroyed" 2>/dev/null)"
fi

# ---- najnowsza w datasecie i baza transferu ----
# tank/a: najnowsza w datasecie to reczna (500) -- hourly_4 nie jest najnowsza;
# keep=1. Bez zrodla transferu: hourly_1..3 i daily_1..2 do usuniecia.
gs_snaps > "$gs_dir/snaps"; printf 'tank/a@reczna_nowa\t500\t0\t1099\n' >> "$gs_dir/snaps"
GS_KEEP=1 gs_run 99 1 on; gs_rc=$?
if ! grep -q 'reczna_nowa' "$gs_dir/destroyed" 2>/dev/null && grep -q 'tank/a@automated_hourly_3' "$gs_dir/destroyed" \
   && ! grep -q 'tank/a@automated_hourly_4' "$gs_dir/destroyed"; then
    ok "capacity-guard: keep=1 -- najnowsza w rodzinie zostaje, starsze ida; obca nowsza migawka w datasecie nietknieta"
else
    bad "capacity-guard: keep=1 / najnowsza w datasecie" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/out" 2>/dev/null)"
fi
# tank/a jest lokalnym ZRODLEM kopii (dwa szczeble, jeden cel) -> jedna zakladka
# o DOKLADNEJ nazwie celu (tank/back/tank/a). Baza = hourly_3 (creation 300):
# wszystko od niej w gore zostaje, starsze ida (keep=1).
gs_snaps > "$gs_dir/snaps"
gs_cron "31 * * * * $GS_J /r/snapget.sh -m \"automated_hourly_\" -L x \"tank/a\" \"tank/back\"" \
        "32 1 * * * $GS_J /r/snapget.sh -m \"automated_daily_\" -q auto,degrade -L x \"tank/a\" \"tank/back\" 2>>/l"
printf 'tank/a#tgt-%s\t1003\t300\n' "$(gs_tag tank/back/tank/a)" > "$gs_dir/marks"
GS_KEEP=1 gs_run 99 1 on; gs_rc=$?
if ! grep -qE 'tank/a@automated_(hourly_3|daily_3)$' "$gs_dir/destroyed" && grep -q 'tank/a@automated_hourly_2$' "$gs_dir/destroyed" \
   && grep -q 'tank/a@automated_daily_2$' "$gs_dir/destroyed"; then
    ok "capacity-guard: zrodlo kopii -- zakladka o nazwie celu; baza (hourly_3) i nowsze zostaja, starsze ida; dwa szczeble do tego samego celu = jedna zakladka"
else
    bad "capacity-guard: baza z zakladki" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/out" 2>/dev/null)"
fi
# #Z20261222-1: kotwice dyskow wymiennych med-<GUID puli>-<tag>, jedna na dysk. Sama kotwica
# jednego dysku liczy sie jak #tgt- tego celu; dwie -- podloga to najstarsza (dysk dluzej w szafie).
printf 'tank/a#med-111-%s\t1003\t300\n' "$(gs_tag tank/back/tank/a)" > "$gs_dir/marks"
GS_KEEP=1 gs_run 99 1 on; gs_rc=$?
if ! grep -qE 'tank/a@automated_(hourly_3|daily_3)$' "$gs_dir/destroyed" && grep -q 'tank/a@automated_hourly_2$' "$gs_dir/destroyed"; then
    ok "capacity-guard: #Z20261222-1 kotwica dysku med-<guid>-<tag> celu = baza jak #tgt-; baza i nowsze zostaja"
else
    bad "capacity-guard: #Z20261222-1 kotwica med-" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/out" 2>/dev/null)"
fi
printf 'tank/a#med-111-%s\t1003\t300\ntank/a#med-222-%s\t1002\t200\n' "$(gs_tag tank/back/tank/a)" "$(gs_tag tank/back/tank/a)" > "$gs_dir/marks"
GS_KEEP=1 gs_run 99 1 on; gs_rc=$?
if ! grep -qE 'tank/a@automated_hourly_[234]$' "$gs_dir/destroyed" && grep -q 'tank/a@automated_hourly_1$' "$gs_dir/destroyed"; then
    ok "capacity-guard: #Z20261222-1 dwa dyski -- podloga z najstarszej kotwicy (hourly_2 zostaje, hourly_1 idzie)"
else
    bad "capacity-guard: #Z20261222-1 dwa dyski" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/out" 2>/dev/null)"
fi
printf 'tank/a#med-111-deadbeef\t1003\t300\n' > "$gs_dir/marks"
gs_run 99 1 on; gs_rc=$?
if [ "$gs_rc" -eq 1 ] && ! grep -q '^tank/a@' "$gs_dir/destroyed" && grep -q "ani #med-\*-$(gs_tag tank/back/tank/a)" "$gs_dir/mail"; then
    ok "capacity-guard: #Z20261222-1 kotwica med- innego celu nie zastepuje -- zablokowany"
else
    bad "capacity-guard: #Z20261222-1 med- innego celu" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
fi
# #Z20261222-2 (F3): linie replik z PRAWDZIWEGO gen-cron.sh, nie pisane reka. Kazdy dysk z
# media_guids musi miec SWOJA kotwice; ksztalty: jedno zrodlo, kilka zrodel ("$s" w petli),
# keep (delsnaps po kopii w tej samej linii), linia ponad limit crona, nosnik staly, ":" w nazwie.
cat > "$gs_dir/bin/gencron-real" <<GC
#!/bin/bash
bash "$REPO/gen-cron.sh" "\$@" || exit \$?
cat "\$GS_DIR/cron/root"
GC
chmod 755 "$gs_dir/bin/gencron-real"; mkdir -p "$gs_dir/conf-real"
gs_repl() {   # <zrodla> <cel> <linie sekcji...> -> config z jedna replika
    local src="$1" dst="$2"; shift 2
    { printf '[defaults]\nhost_label = h\n\n[replica:r1]\nsource = %s\ndst = %s\nschedule = 0 3 * * *\nprefix = replica_\n' "$src" "$dst"
      [ $# -eq 0 ] || printf '%s\n' "$@"; } > "$gs_dir/conf-real/jobs.h.conf"
    chmod 644 "$gs_dir/conf-real/jobs.h.conf"
}
gs_rrun() { GS_KEEP=1 GS_GENCRON="$gs_dir/bin/gencron-real" GS_CONFDIR="$gs_dir/conf-real" gs_run 99 1 on; gs_rc=$?; }
gs_med() { printf '%s#med-%s-%s\t%s\t%s\n' "$1" "$3" "$(gs_tag "$2/$1")" "$4" "$5"; }   # <ds> <cel> <guid puli> <guid migawki> <creation>
gs_long="tank/a"; for gs_i in 1 2 3 4 5 6 7 8 9 10 11 12; do gs_long="$gs_long,tank/zrodlo-wypelniajace-numer-$gs_i"; done
gs_cron; gs_snaps > "$gs_dir/snaps"
for gs_shape in jedno kilka keep dluga dwukropek wyjatek; do
    case "$gs_shape" in
        # -X z GUI ("nie kopiuj dziecka"): gen-cron pisze "^tank/zz\$", cudzyslow z odwrotnym ukosnikiem
        wyjatek)   gs_repl tank/a usb/replica "media = removable" "media_guids = 111,222" "recursive = yes" "keep = 5" 'flags = -X ^tank/zz$' ;;
        jedno)     gs_repl tank/a usb/replica "media = removable" "media_guids = 111,222" ;;
        kilka)     gs_repl tank/zz,tank/a usb/replica "media = removable" "media_guids = 111,222" "recursive = yes" ;;
        keep)      gs_repl tank/a usb/replica "media = removable" "media_guids = 111,222" "keep = 5" ;;
        dluga)     gs_repl "$gs_long" usb/replica "media = removable" "media_guids = 111,222"
                   bash "$REPO/gen-cron.sh" -c "$gs_dir/conf-real/jobs.h.conf" 2>/dev/null | grep -q 'run-replicas --name=r1 --inner' \
                       || bad "capacity-guard: F3 przeslanka -- linia miala przekroczyc limit crona" ;;
        dwukropek) gs_repl "tank/a,tank/x:y" usb/replica "media = removable" "media_guids = 111,222" ;;
    esac
    # Dysk 111 ma kotwice, 222 nie -- takze gdy zostala stara wspolna #tgt- (nie wiadomo czyja).
    for gs_old in "" tgt; do
        gs_med tank/a usb/replica 111 1003 300 > "$gs_dir/marks"
        [ -z "$gs_old" ] || printf 'tank/a#tgt-%s\t1002\t200\n' "$(gs_tag usb/replica/tank/a)" >> "$gs_dir/marks"
        gs_rrun
        if [ "$gs_rc" -eq 1 ] && ! grep -q '^tank/a@' "$gs_dir/destroyed" && grep -q '^tank/b@pve9_automated_hourly_1$' "$gs_dir/destroyed" \
           && grep -q 'tank/a: dysk 222 repliki usb/replica nie ma zakładki' "$gs_dir/mail"; then
            ok "capacity-guard: #Z20261222-2 replika '$gs_shape'${gs_old:+ ze stara #tgt-}: dysk 222 bez kotwicy -- dataset zablokowany, GUID w alercie"
        else
            bad "capacity-guard: #Z20261222-2 replika '$gs_shape'${gs_old:+ ze stara #tgt-}: dysk bez kotwicy" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
        fi
    done
    # Oba dyski maja kotwice: podloga = starsza (200), nizej czysci, od niej w gore nic
    # (daily_2 @250 nie ma zakladki, chroni ja tylko podloga).
    { gs_med tank/a usb/replica 111 1003 300; gs_med tank/a usb/replica 222 1002 200; } > "$gs_dir/marks"
    gs_rrun
    if grep -q '^tank/a@automated_hourly_1$' "$gs_dir/destroyed" && ! grep -qE '^tank/a@automated_(hourly_[234]|daily_[23])$' "$gs_dir/destroyed"; then
        ok "capacity-guard: #Z20261222-2 replika '$gs_shape': oba dyski maja kotwice -- podloga ze starszej, nizej czysci"
    else
        bad "capacity-guard: #Z20261222-2 replika '$gs_shape': podloga z dwoch dyskow" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
    fi
done
# Nosnik staly: cel to jedna pula, wiec jedna #tgt-; kilka zrodel i keep tez sa transferem.
for gs_shape in kilka keep; do
    case "$gs_shape" in
        kilka) gs_repl tank/zz,tank/a tank2/replica ;;
        keep)  gs_repl tank/a tank2/replica "keep = 5" ;;
    esac
    : > "$gs_dir/marks"; gs_rrun
    gs_blk=0; ! grep -q '^tank/a@' "$gs_dir/destroyed" && grep -q "tank/a: brak zakładki #tgt-$(gs_tag tank2/replica/tank/a)" "$gs_dir/mail" && gs_blk=1
    printf 'tank/a#tgt-%s\t1002\t200\n' "$(gs_tag tank2/replica/tank/a)" > "$gs_dir/marks"; gs_rrun
    if [ "$gs_blk" = 1 ] && grep -q '^tank/a@automated_hourly_1$' "$gs_dir/destroyed" && ! grep -q '^tank/a@automated_daily_2$' "$gs_dir/destroyed"; then
        ok "capacity-guard: #Z20261222-2 replika na stale '$gs_shape': bez zakladki zablokowany, z zakladka podloga"
    else
        bad "capacity-guard: #Z20261222-2 replika na stale '$gs_shape'" "blk=$gs_blk rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
    fi
done
# Linia, z ktorej nie da sie odczytac transferu repliki: nic nie usuwa, rc 1, alert.
gs_n=0
for gs_l in "0 3 * * * $GS_J /r/zfs-backup.sh run-replicas --name=r1 --inner" \
            "0 3 * * * $GS_J /bin/sh -c '( m=0; /r/snapget.sh -m \"replica_\" -M \"\$s\" \"usb/replica\"; exit \$m )'" \
            "0 3 * * * $GS_J /bin/sh -c '( /r/zfs-media-gate.sh attach usb r1 --dataset usb/replica --guids 11x; /r/snapget.sh -m \"replica_\" -M \"tank/a\" \"usb/replica\"; m=\$? )'"; do
    gs_cron "$gs_l"; : > "$gs_dir/marks"; gs_run 99 1 on; gs_rc=$?
    [ "$gs_rc" -eq 1 ] && gs_none && grep -q 'NIE zadziałał' "$gs_dir/mail" && gs_n=$((gs_n + 1))
done
if [ "$gs_n" = 3 ]; then
    ok "capacity-guard: #Z20261222-2 linia repliki bez silnika, bez listy zrodel albo z nieczytelnymi --guids -- nic nie usuwa, alert"
else
    bad "capacity-guard: #Z20261222-2 nieczytelna linia repliki" "$gs_n z 3" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
fi
gs_cron "31 * * * * $GS_J /r/snapget.sh -m \"automated_hourly_\" -L x \"tank/a\" \"tank/back\"" \
        "32 1 * * * $GS_J /r/snapget.sh -m \"automated_daily_\" -q auto,degrade -L x \"tank/a\" \"tank/back\" 2>>/l"
# Brak zakladki TEGO celu, za to osierocona zakladka innego -- nie zastepuje jej:
# baza nieznana -> tank/a zablokowany, tank/b dalej czyszczony.
printf 'tank/a#tgt-deadbeef\t1001\t100\n' > "$gs_dir/marks"
gs_run 99 1 on; gs_rc=$?
if [ "$gs_rc" -eq 1 ] && ! grep -q '^tank/a@' "$gs_dir/destroyed" && grep -q 'tank/b@pve9_automated_hourly_1' "$gs_dir/destroyed" \
   && grep -q 'Zablokowane datasety' "$gs_dir/mail" && grep -q "tank/a: brak zakładki #tgt-$(gs_tag tank/back/tank/a) (ani #med-\*-$(gs_tag tank/back/tank/a)) dla celu tank/back" "$gs_dir/mail"; then
    ok "capacity-guard: zrodlo kopii bez SWOJEJ zakladki (osierocona innego celu nie liczy sie) -- zablokowany, powod w alercie"
else
    bad "capacity-guard: zrodlo bez zakladki" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
fi
# Dwa rozne cele, zakladka tylko jednego -> zablokowany (cel push: pool/x/tank/a).
gs_cron "31 * * * * $GS_J /r/snapget.sh -m \"automated_hourly_\" \"tank/a\" \"tank/back\"" \
        "33 * * * * $GS_J /r/snapsend.sh -m \"automated_hourly_\" -K /k \"tank/a\" \"u@far:pool/x\""
printf 'tank/a#tgt-%s\t1003\t300\n' "$(gs_tag tank/back/tank/a)" > "$gs_dir/marks"
gs_run 99 1 on; gs_rc=$?
if ! grep -q '^tank/a@' "$gs_dir/destroyed" && grep -q 'dla celu u@far:pool/x' "$gs_dir/mail"; then
    ok "capacity-guard: dwa cele, zakladka tylko jednego -- zablokowany"
else
    bad "capacity-guard: dwa cele" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" 2>/dev/null)"
fi
# ...z obiema zakladkami (push skladany jako pool/x/tank/a, -j w nazwie) -- czysci.
gs_cron "31 * * * * $GS_J /r/snapget.sh -m \"automated_hourly_\" \"tank/a\" \"tank/back\"" \
        "33 * * * * $GS_J /r/snapsend.sh -m \"automated_hourly_\" -j drugi -K /k \"tank/a\" \"u@far:pool/x\""
printf 'tank/a#tgt-%s\t1003\t300\ntank/a#tgt-%s\t1003\t300\n' "$(gs_tag tank/back/tank/a)" "$(gs_tag pool/x/tank/a drugi)" > "$gs_dir/marks"
GS_KEEP=1 gs_run 99 1 on; gs_rc=$?
if grep -q 'tank/a@automated_hourly_2$' "$gs_dir/destroyed" && ! grep -q 'tank/a@automated_hourly_3$' "$gs_dir/destroyed"; then
    ok "capacity-guard: dwa cele z dwiema zakladkami (nazwa z celu i -j) -- czysci ponizej bazy"
else
    bad "capacity-guard: dwa cele z zakladkami" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
fi
# Transfer atomowy (-r): silnik nie zapisuje zakladki -> zablokowany.
gs_cron "31 * * * * $GS_J /r/snapget.sh -m \"automated_hourly_\" -r \"tank/a\" \"tank/back\""
gs_run 99 1 on; gs_rc=$?
if ! grep -q '^tank/a@' "$gs_dir/destroyed" && grep -q 'tank/a: transfer atomowy' "$gs_dir/mail"; then
    ok "capacity-guard: zrodlo transferu atomowego (-r) -- zablokowany"
else
    bad "capacity-guard: -r" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" 2>/dev/null)"
fi

# Zrodlo PULL dla zdalnego kolektora: brak linii transferu, jest zakres peera.
gs_cron; : > "$gs_dir/marks"
printf '[dataset:tank/a]\ninclude_parent = yes\ninclude_children = yes\n' > "$gs_dir/peers/pve10.scope"
gs_run 99 1 on; gs_rc=$?
if ! grep -q '^tank/a@' "$gs_dir/destroyed" && grep -q 'tank/a: udostępniony peerowi pve10 bez zakładki' "$gs_dir/mail"; then
    ok "capacity-guard: zakres peera (zdalny kolektor ciagnie tank/a) bez zakladki -- zablokowany"
else
    bad "capacity-guard: zakres peera bez zakladki" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" 2>/dev/null)"
fi
printf 'tank/a#tgt-feedbeef\t1002\t200\n' > "$gs_dir/marks"
GS_KEEP=1 gs_run 99 1 on; gs_rc=$?
if grep -q 'tank/a@automated_hourly_1$' "$gs_dir/destroyed" && ! grep -q 'tank/a@automated_hourly_2$' "$gs_dir/destroyed"; then
    ok "capacity-guard: zakres peera z zakladka -- czysci, baza peera (hourly_2) zostaje"
else
    bad "capacity-guard: zakres peera z zakladka" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" 2>/dev/null)"
fi
rm -f "$gs_dir/peers/pve10.scope"
# Zakladka #tgt- chroni swoja migawke zawsze, takze bez wykrytego zrodla.
printf 'tank/b#tgt-12345678\t2001\t60\n' > "$gs_dir/marks"
gs_run 99 1 on; gs_rc=$?
if ! grep -q 'tank/b@pve9_automated_hourly_1' "$gs_dir/destroyed" && grep -q 'tank/a@automated_hourly_1' "$gs_dir/destroyed"; then
    ok "capacity-guard: migawka wskazana przez zakladke #tgt- zostaje nawet bez linii transferu"
else
    bad "capacity-guard: zakladka bez zrodla" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" 2>/dev/null)"
fi

# ---- fail-closed: kazdy blad odczytu = 0 usuniec, rc 1, alert ----
gs_failclosed() {   # <name> <expected text in mail>
    if [ "$gs_rc" -eq 1 ] && gs_none && ! grep -q '^zfs destroy' "$gs_dir/calls" 2>/dev/null && grep -q 'NIE zadziałał' "$gs_dir/mail" && grep -qF "$2" "$gs_dir/mail"; then
        ok "capacity-guard: fail-closed -- $1"
    else
        bad "capacity-guard: fail-closed -- $1" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
    fi
}
gs_cron; gs_snaps > "$gs_dir/snaps"; : > "$gs_dir/marks"
GS_FAIL_SNAPS=1 gs_run 99 1 on; gs_rc=$?;            gs_failclosed "zfs list migawek zawodzi (czesciowy wynik)" "zfs list migawek"
GS_FAIL_MARKS=1 gs_run 99 1 on; gs_rc=$?;            gs_failclosed "zfs list zakladek zawodzi" "zfs list zakładek"
printf 'tank/a@automated_hourly_9\tjutro\t0\t1\n' >> "$gs_dir/snaps"
gs_run 99 1 on; gs_rc=$?;                            gs_failclosed "zly format creation" "zły wiersz migawki"
gs_snaps > "$gs_dir/snaps"; printf 'tank/a@automated_hourly_9\t900\t\t1\n' >> "$gs_dir/snaps"
gs_run 99 1 on; gs_rc=$?;                            gs_failclosed "brak userrefs" "zły wiersz migawki"
gs_snaps > "$gs_dir/snaps"
GS_CONFDIR="$gs_dir/nie-ma" gs_run 99 1 on; gs_rc=$?; gs_failclosed "brak katalogu configow" "nie da się czytać"
gs_cron "31 * * * * $GS_J /r/snapget.sh -Y \"tank/a\" \"tank/back\""
gs_run 99 1 on; gs_rc=$?;                            gs_failclosed "niezrozumiana linia transferu" "nieznana opcja"
{ echo "# BEGIN zfs-backup-managed"; echo "24 * * * * $GS_J /r/delsnaps.sh -R \"tank/a\" \"\" -H24"; echo "# END zfs-backup-managed"; } > "$gs_dir/cron/root"
gs_run 99 1 on; gs_rc=$?;                            gs_failclosed "brak wlasnosci (tylko wzorzec \"\")" "nie wiem, które migawki są nasze"
gs_cron

# ---- kolejnosc ustawien: env > settings.ini > zfs-alert.conf > domyslne ----
printf 'ZFS_GUARD=on\nZFS_GUARD_AT=50\nZFS_GUARD_TARGET=40\nZFS_GUARD_MIN_KEEP=7\n' > "$gs_dir/legacy-on.conf"
printf 'ZFS_GUARD=off\n' > "$gs_dir/legacy-off.conf"
GS_CONF="$gs_dir/legacy-on.conf" gs_run 95 3 off; gs_rc=$?
if gs_none && [ ! -s "$gs_dir/mail" ]; then
    ok "capacity-guard: legacy conf ZFS_GUARD=on + F10 guard = off -- NIE kasuje (settings.ini wygrywa z conf)"
else
    bad "capacity-guard: legacy on + F10 off" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/out" 2>/dev/null)"
fi
GS_CONF="$gs_dir/legacy-off.conf" gs_run 92 3 on; gs_rc=$?
if [ -s "$gs_dir/destroyed" ]; then
    ok "capacity-guard: legacy conf off + F10 on -- dziala (settings.ini wygrywa z conf)"
else
    bad "capacity-guard: legacy off + F10 on" "rc=$gs_rc" "$(cat "$gs_dir/out" 2>/dev/null)"
fi
GS_ENV_KEEP=1 ZFS_GUARD=off GS_CONF="$gs_dir/legacy-on.conf" gs_run 95 3 on; gs_rc=$?
if gs_none; then ok "capacity-guard: env ZFS_GUARD=off wygrywa z F10 on i conf on"
else bad "capacity-guard: env off" "$(cat "$gs_dir/destroyed" 2>/dev/null)"; fi
GS_ENV_KEEP=1 ZFS_GUARD=on gs_run 92 3 off; gs_rc=$?
if [ -s "$gs_dir/destroyed" ]; then ok "capacity-guard: env ZFS_GUARD=on wygrywa z F10 off"
else bad "capacity-guard: env on" "$(cat "$gs_dir/out" 2>/dev/null)"; fi
GS_CONF="$gs_dir/legacy-on.conf" gs_run 60 3 off --plan
if grep -q 'czyści od 89% do 85%, zostaje 2 ' "$gs_dir/out"; then
    ok "capacity-guard: guard_at/guard_target/guard_min_keep z F10 wygrywaja z conf (50/40/7)"
else
    bad "capacity-guard: progi settings > conf" "$(head -2 "$gs_dir/out")"
fi
GS_ENV_KEEP=1 ZFS_GUARD_AT=70 ZFS_GUARD_TARGET=60 ZFS_GUARD_MIN_KEEP=3 GS_CONF="$gs_dir/legacy-on.conf" gs_run 60 3 off --plan
if grep -q 'czyści od 70% do 60%, zostaje 3 ' "$gs_dir/out"; then
    ok "capacity-guard: env wygrywa z F10 i conf dla guard_at/guard_target/guard_min_keep"
else
    bad "capacity-guard: progi env > settings" "$(head -2 "$gs_dir/out")"
fi
# ---- REV-20261021-155 F1: progi spoza zakresu = 0 usuniec, rc 1, alert z nazwa ----
gs_badcfg() {   # <nazwa> <oczekiwany tekst> -- po gs_run
    if [ "$gs_rc" -eq 1 ] && gs_none && ! grep -q '^zfs ' "$gs_dir/calls" 2>/dev/null && grep -qF "$2" "$gs_dir/mail" 2>/dev/null; then
        ok "capacity-guard: zle ustawienie -- $1: nic nie usuwa, nie wylicza puli, alert z nazwa"
    else
        bad "capacity-guard: zle ustawienie -- $1" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/calls" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
    fi
}
gs_cron; gs_snaps > "$gs_dir/snaps"; : > "$gs_dir/marks"
GS_ENV_KEEP=1 ZFS_GUARD_AT=0 ZFS_GUARD_TARGET=0 gs_run 99 1 on; gs_rc=$?;    gs_badcfg "env 0/0" "guard_at='0' (50-99)"
GS_ENV_KEEP=1 ZFS_GUARD_AT=49 gs_run 99 1 on; gs_rc=$?;                     gs_badcfg "env guard_at=49 (dolna granica-1)" "guard_at='49'"
GS_ENV_KEEP=1 ZFS_GUARD_AT=100 gs_run 99 1 on; gs_rc=$?;                    gs_badcfg "env guard_at=100 (gorna granica+1)" "guard_at='100'"
GS_ENV_KEEP=1 ZFS_GUARD_TARGET=39 gs_run 99 1 on; gs_rc=$?;                 gs_badcfg "env guard_target=39" "guard_target='39'"
GS_ENV_KEEP=1 ZFS_GUARD_AT=85 ZFS_GUARD_TARGET=85 gs_run 99 1 on; gs_rc=$?; gs_badcfg "guard_target == guard_at" "nie jest poniżej guard_at='85'"
GS_KEEP=0 gs_run 99 1 on; gs_rc=$?;                                         gs_badcfg "settings guard_min_keep=0" "guard_min_keep='0' (1-100)"
GS_KEEP=101 gs_run 99 1 on; gs_rc=$?;                                       gs_badcfg "settings guard_min_keep=101" "guard_min_keep='101'"
GS_KEEP=x gs_run 99 1 on; gs_rc=$?;                                         gs_badcfg "settings guard_min_keep nie-liczba" "guard_min_keep='x'"
printf 'ZFS_GUARD_TARGET=0\n' > "$gs_dir/legacy-bad.conf"
printf '[capacity]\nguard = on\n' > "$gs_dir/settings-on.ini"
( unset ZFS_GUARD ZFS_GUARD_AT ZFS_GUARD_TARGET ZFS_GUARD_MIN_KEEP; rm -f "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/calls"; echo 99 > "$gs_dir/cap"
  PATH="$gs_dir/bin:$PATH" GS_DIR="$gs_dir" GS_STEP=1 SETTINGS_FILE="$gs_dir/settings-on.ini" ZFS_ALERT_CONF="$gs_dir/legacy-bad.conf" \
  ZFS_GUARD_CRONTABS="$gs_dir/cron" ZFS_GUARD_PEERS="$gs_dir/peers" ZFS_GUARD_CONFDIR="${GS_CONFDIR:-$gs_dir/conf}" ZFS_GUARD_CONFHOST=h ZFS_GUARD_GENCRON="$gs_dir/bin/gencron" ZFS_GUARD_TRUST_UID="$(id -u)" ZFS_NOTIFY_SCRIPT="$gs_dir/bin/notify" ZFS_GUARD_LOCK="$gs_dir/lock" \
  bash "$gs_dir/guard.sh" ) > "$gs_dir/out" 2>&1; gs_rc=$?;                   gs_badcfg "zfs-alert.conf guard_target=0" "guard_target='0'"
GS_ENV_KEEP=1 ZFS_GUARD_AT=abc gs_run 99 1 on; gs_rc=$?;                    gs_badcfg "env guard_at nie-liczba (nie wraca do 89)" "guard_at='abc'"
GS_ENV_KEEP=1 ZFS_GUARD=ON gs_run 99 1 on; gs_rc=$?;                        gs_badcfg "guard='ON' (tylko on/off)" "guard = 'ON'"
# Zla wartosc z env NIE jest zastepowana poprawna z settings.ini (89).
GS_ENV_KEEP=1 ZFS_GUARD_AT=0 gs_run 99 1 on; gs_rc=$?;                      gs_badcfg "env 0 przy poprawnym settings 89 -- env wygrywa i odmawia" "guard_at='0'"
# Granice poprawne: 50/40/1 i 99/98/100 -- przyjete (--plan liczy).
GS_ENV_KEEP=1 ZFS_GUARD_AT=50 ZFS_GUARD_TARGET=40 ZFS_GUARD_MIN_KEEP=1 gs_run 60 1 on --plan; gs_rc=$?
gs_lo=$gs_rc; grep -q 'czyści od 50% do 40%, zostaje 1 ' "$gs_dir/out"; gs_lo2=$?
GS_ENV_KEEP=1 ZFS_GUARD_AT=99 ZFS_GUARD_TARGET=98 ZFS_GUARD_MIN_KEEP=100 gs_run 60 1 on --plan; gs_rc=$?
if [ "$gs_lo" -eq 0 ] && [ "$gs_lo2" -eq 0 ] && [ "$gs_rc" -eq 0 ] && grep -q 'czyści od 99% do 98%, zostaje 100 ' "$gs_dir/out"; then
    ok "capacity-guard: granice poprawne (50/40/1 i 99/98/100) przyjete"
else
    bad "capacity-guard: granice poprawne" "lo=$gs_lo/$gs_lo2 hi=$gs_rc" "$(head -3 "$gs_dir/out")"
fi

# ---- REV-20261021-155 F2: nieudany zpool sync / nieczytelna zajetosc = twardy stop ----
GS_FAIL_SYNC=1 gs_run 99 1 on; gs_rc=$?
if [ "$gs_rc" -eq 1 ] && [ "$(grep -c . "$gs_dir/destroyed")" -eq 1 ] && grep -q 'ZATRZYMANY' "$gs_dir/mail" && grep -q 'zpool sync tank zawiódł' "$gs_dir/mail" \
   && grep -q "$(cat "$gs_dir/destroyed")" "$gs_dir/mail"; then
    ok "capacity-guard: zpool sync zawodzi po pierwszym usunieciu -- drugi kandydat nietkniety, rc 1, alert z usunieta"
else
    bad "capacity-guard: zpool sync zawodzi" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
fi
GS_BADCAP=1 gs_run 99 1 on; gs_rc=$?
if [ "$gs_rc" -eq 1 ] && [ "$(grep -c . "$gs_dir/destroyed")" -eq 1 ] && grep -q 'nieczytelna' "$gs_dir/mail"; then
    ok "capacity-guard: zajetosc po usunieciu nieczytelna -- stop po pierwszym, rc 1, alert"
else
    bad "capacity-guard: nieczytelna zajetosc" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
fi
gs_run 92 3 on; gs_rc=$?
if [ "$gs_rc" -eq 0 ] && [ "$(grep -c . "$gs_dir/destroyed")" -eq 3 ] && grep -q 'wyczyścił pulę tank (83%)' "$gs_dir/mail"; then
    ok "capacity-guard: kontrola zdrowa -- sync dziala, stop ponizej celu (3 usuniecia, 83%)"
else
    bad "capacity-guard: kontrola zdrowa" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/out" 2>/dev/null)"
fi

# ---- REV-20261021-156: odczyt zajetosci i wykrycie pul ----
gs_cron; gs_snaps > "$gs_dir/snaps"; : > "$gs_dir/marks"
for gs_m in fail nan empty; do
    GS_TANK_MODE=$gs_m gs_run 95 1 on; gs_rc=$?
    if [ "$gs_rc" -eq 1 ] && gs_none && ! grep -q '^zfs ' "$gs_dir/calls" 2>/dev/null && grep -q 'nie widzi puli tank' "$gs_dir/mail"; then
        ok "capacity-guard: zajetosc puli nieczytelna ($gs_m) -- nie 'ponizej progu': rc 1, 0 wywolan zfs, alert dla tej puli"
    else
        bad "capacity-guard: zajetosc nieczytelna ($gs_m)" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/calls" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
    fi
done
GS_TANK_MODE=fail gs_run 95 1 off --plan; gs_rc=$?
if [ "$gs_rc" -eq 1 ] && grep -q 'Pula tank: NIE da się odczytać zajętości' "$gs_dir/out" && [ ! -s "$gs_dir/mail" ]; then
    ok "capacity-guard: --plan przy nieczytelnej zajetosci -- rc 1, wpis, bez alertu"
else
    bad "capacity-guard: --plan nieczytelna zajetosc" "rc=$gs_rc" "$(cat "$gs_dir/out" "$gs_dir/mail" 2>/dev/null)"
fi
GS_TWO=1 gs_run 92 3 on; gs_rc=$?
if [ "$gs_rc" -eq 1 ] && [ -s "$gs_dir/destroyed" ] && ! grep -qv '^tank/' "$gs_dir/destroyed" && ! grep -q '^zfs .*zbad' "$gs_dir/calls" \
   && grep -q 'nie widzi puli zbad' "$gs_dir/mail" && grep -q 'wyczyścił pulę tank' "$gs_dir/mail"; then
    ok "capacity-guard: dwie pule, druga nieczytelna -- pierwsza czyszczona, w drugiej 0 wywolan zfs, rc 1, alert dla drugiej"
else
    bad "capacity-guard: dwie pule" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/calls" "$gs_dir/mail" 2>/dev/null)"
fi
gs_run 80 3 on; gs_rc=$?
if [ "$gs_rc" -eq 0 ] && gs_none && [ ! -s "$gs_dir/mail" ]; then
    ok "capacity-guard: zajetosc czytelna ponizej guard_at (80 < 89) -- nic, rc 0, bez alertu"
else
    bad "capacity-guard: ponizej progu" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" 2>/dev/null)"
fi
GS_POOLS_FAIL=1 gs_run 95 1 on; gs_rc=$?
if [ "$gs_rc" -eq 1 ] && ! grep -q '^zfs ' "$gs_dir/calls" 2>/dev/null && grep -q 'zpool list zawodzi' "$gs_dir/mail"; then
    ok "capacity-guard: wykrycie pul zawodzi (czesciowe wyjscie) -- rc 1, 0 wywolan zfs, alert"
else
    bad "capacity-guard: wykrycie pul zawodzi" "rc=$gs_rc" "$(cat "$gs_dir/calls" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
fi
GS_POOLS_FAIL=1 gs_run 95 1 off --plan; gs_rc=$?
if [ "$gs_rc" -eq 1 ] && [ ! -s "$gs_dir/mail" ] && grep -q 'zpool list nie działa' "$gs_dir/out"; then
    ok "capacity-guard: --plan przy bledzie wykrycia pul -- rc 1, wpis, bez alertu"
else
    bad "capacity-guard: --plan wykrycie pul" "rc=$gs_rc" "$(cat "$gs_dir/out" "$gs_dir/mail" 2>/dev/null)"
fi
GS_POOLS_EMPTY=1 gs_run 95 1 on; gs_rc=$?
if [ "$gs_rc" -eq 0 ] && ! grep -q '^zfs ' "$gs_dir/calls" 2>/dev/null && [ ! -s "$gs_dir/mail" ] && grep -q 'brak pul ZFS' "$gs_dir/out"; then
    ok "capacity-guard: pusta lista pul przy kodzie 0 -- host bez pul: rc 0, bez alertu, wpis"
else
    bad "capacity-guard: pusta lista pul" "rc=$gs_rc" "$(cat "$gs_dir/out" "$gs_dir/mail" 2>/dev/null)"
fi

# ---- REV-20261021-157: start bezpiecznika -- blokada i katalog roboczy ----
gs_cron; gs_snaps > "$gs_dir/snaps"; : > "$gs_dir/marks"
GS_LOCK="$gs_dir/nie-ma/guard.lock" gs_run 99 1 on; gs_rc=$?
if [ "$gs_rc" -eq 1 ] && [ ! -s "$gs_dir/calls" ] && grep -q 'NIE działa -- blokada' "$gs_dir/mail" && grep -q "$gs_dir/nie-ma/guard.lock" "$gs_dir/mail"; then
    ok "capacity-guard: pliku blokady nie da sie otworzyc -- rc 1, zero wywolan zpool/zfs, alert ze sciezka"
else
    bad "capacity-guard: blokada nie do otwarcia" "rc=$gs_rc" "$(cat "$gs_dir/calls" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
fi
GS_LOCK="$gs_dir/nie-ma/guard.lock" gs_run 99 1 on --plan; gs_rc=$?
if [ "$gs_rc" -eq 1 ] && [ ! -s "$gs_dir/mail" ] && grep -q 'nie da się otworzyć pliku blokady' "$gs_dir/out"; then
    ok "capacity-guard: --plan przy blokadzie nie do otwarcia -- rc 1, wpis, bez alertu"
else
    bad "capacity-guard: --plan blokada" "rc=$gs_rc" "$(cat "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
fi
if command -v flock >/dev/null 2>&1; then
    ( flock "$gs_dir/held.lock" sleep 4 ) & gs_hold=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do flock -n "$gs_dir/held.lock" true 2>/dev/null || break; sleep 0.2; done
    GS_LOCK="$gs_dir/held.lock" gs_run 99 1 on; gs_rc=$?
    wait "$gs_hold" 2>/dev/null
    if [ "$gs_rc" -eq 0 ] && [ ! -s "$gs_dir/destroyed" ] && [ ! -s "$gs_dir/mail" ] && grep -q 'trzyma blokadę -- pomijam' "$gs_dir/out" \
       && ! grep -q '^zpool' "$gs_dir/calls" 2>/dev/null; then
        ok "capacity-guard: blokade trzyma inny bieg -- pominiecie, rc 0, bez alertu, bez drugiego biegu"
    else
        bad "capacity-guard: blokada zajeta" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
    fi
fi
GS_TMP="$gs_dir/nie-ma-tmp" gs_run 99 1 on; gs_rc=$?
if [ "$gs_rc" -eq 1 ] && [ ! -s "$gs_dir/calls" ] && grep -q 'NIE działa -- katalog tymczasowy' "$gs_dir/mail" && grep -q 'nie-ma-tmp' "$gs_dir/mail"; then
    ok "capacity-guard: mktemp -d zawodzi (TMPDIR nie istnieje) -- rc 1, zero wywolan zpool/zfs, alert z TMPDIR"
else
    bad "capacity-guard: mktemp zawodzi" "rc=$gs_rc" "$(cat "$gs_dir/calls" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
fi
gs_run 92 3 on; gs_rc=$?
if [ "$gs_rc" -eq 0 ] && [ "$(grep -c . "$gs_dir/destroyed")" -eq 3 ]; then
    ok "capacity-guard: kontrola zdrowa -- dobra blokada i TMPDIR, zwykly bieg (3 usuniecia)"
else
    bad "capacity-guard: kontrola zdrowa REV-157" "rc=$gs_rc" "$(cat "$gs_dir/out" 2>/dev/null)"
fi

# ---- REV-20261021-158: zaufanie i brak wykonywania danych z linii crona ----
gs_cron; gs_snaps > "$gs_dir/snaps"; : > "$gs_dir/marks"; rm -f "$gs_dir/PWNED"
# F1: cel i -j z apostrofem i separatorami powloki -- nigdy nie wykonane (znacznik PWNED).
gs_cron "31 * * * * $GS_J /r/snapget.sh -m \"automated_hourly_\" -j \"x'; touch $gs_dir/PWNED; echo '\" \"tank/a\" \"tank/back'; touch $gs_dir/PWNED; echo '\""
gs_run 99 1 off --plan; gs_rc_plan=$?
gs_run 99 1 on; gs_rc=$?
if [ ! -e "$gs_dir/PWNED" ] && ! grep -q '^tank/a@' "$gs_dir/destroyed" 2>/dev/null && grep -q 'tank/a: brak zakładki' "$gs_dir/mail"; then
    ok "capacity-guard: cel/-j z apostrofem i '; touch' (--plan i bieg) -- nic nie wykonane, tank/a zablokowany (zakladki brak)"
else
    bad "capacity-guard: wstrzykniecie przez cel/-j" "PWNED=$([ -e "$gs_dir/PWNED" ] && echo TAK || echo nie) rc=$gs_rc_plan/$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" 2>/dev/null)"
fi
rm -f "$gs_dir/PWNED"
# F1.4: dopasowanie bajt w bajt przy znakach powloki w -j (apostrof, spacja, $).
gs_cron "31 * * * * $GS_J /r/snapget.sh -m \"automated_hourly_\" -j \"o'k \$x\" \"tank/a\" \"tank/back\""
printf 'tank/a#tgt-%s\t1003\t300\n' "$(gs_tag tank/back/tank/a "o'k \$x")" > "$gs_dir/marks"
GS_KEEP=1 gs_run 99 1 on; gs_rc=$?
if grep -q 'tank/a@automated_hourly_2$' "$gs_dir/destroyed" && ! grep -q 'tank/a@automated_hourly_3$' "$gs_dir/destroyed"; then
    ok "capacity-guard: -j ze znakami powloki -- nazwa zakladki zgodna z silnikiem bajt w bajt, czysci ponizej bazy"
else
    bad "capacity-guard: -j ze znakami powloki" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" "$gs_dir/mail" "$gs_dir/out" 2>/dev/null)"
fi
: > "$gs_dir/marks"
# F2: sfalszowany blok w crontabie innego konta (mallory) -- nie daje zadnej wlasnosci.
gs_cron
{ echo "# BEGIN zfs-backup-managed (generated by gen-cron.sh -- do not hand-edit, re-run gen-cron.sh instead)"
  echo "21 * * * * $GS_J /r/delsnaps.sh \"tank/c\" \"automated_hourly\" -H1"
  echo "# END zfs-backup-managed"; } > "$gs_dir/cron/mallory"
gs_run 99 1 on; gs_rc=$?
rm -f "$gs_dir/cron/mallory"
if ! grep -q '^tank/c@' "$gs_dir/destroyed" 2>/dev/null && grep -q '^tank/a@' "$gs_dir/destroyed"; then
    ok "capacity-guard: blok-znacznik w crontabie innego konta -- zero usuniec w tank/c, zwykle relacje dalej dzialaja"
else
    bad "capacity-guard: sfalszowany crontab" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" 2>/dev/null)"
fi
# F2.4: config albo gen-cron zapisywalny dla grupy/innych -- nic, rc 1, alert.
chmod g+w "$gs_dir/conf/jobs.h.conf"
gs_run 99 1 on; gs_rc=$?; chmod g-w "$gs_dir/conf/jobs.h.conf"
gs_failclosed "config zapisywalny dla grupy" "nie ufam $gs_dir/conf/jobs.h.conf"
chmod o+w "$gs_dir/bin/gencron"
gs_run 99 1 on; gs_rc=$?; chmod o-w "$gs_dir/bin/gencron"
gs_failclosed "gen-cron zapisywalny dla innych" "nie ufam $gs_dir/bin/gencron"
chmod g+w "$gs_dir/bin/lib-cron.sh"
gs_run 99 1 on; gs_rc=$?; chmod g-w "$gs_dir/bin/lib-cron.sh"
gs_failclosed "lib-cron.sh (dolaczany przez gen-cron) zapisywalny dla grupy" "nie ufam $gs_dir/bin/lib-cron.sh"
# Nazwy zakladek z testow == prawdziwa funkcja silnika (lib-zfs-snap.sh bookmark_target_tag).
gs_eng="$( . "$REPO/lib-zfs-snap.sh" >/dev/null 2>&1
           for a in "tank/back/tank/a|" "pool/x/tank/a|drugi" "tank/back/tank/a|o'k \$x"; do
               printf '%s ' "$(bookmark_target_tag "${a%%|*}" "${a#*|}")"; done )"
gs_mine="$(for a in "tank/back/tank/a|" "pool/x/tank/a|drugi" "tank/back/tank/a|o'k \$x"; do printf '%s ' "$(gs_tag "${a%%|*}" "${a#*|}")"; done)"
if [ -n "$gs_eng" ] && [ "$gs_eng" = "$gs_mine" ]; then
    ok "capacity-guard: nazwy zakladek w testach == bookmark_target_tag silnika (cel lokalny, push z -j, -j ze znakami powloki)"
else
    bad "capacity-guard: zgodnosc z silnikiem" "silnik=[$gs_eng]" "test=[$gs_mine]"
fi
mkdir -p "$gs_dir/conf-pusty"
GS_CONFDIR="$gs_dir/conf-pusty" gs_run 99 1 on; gs_rc=$?
gs_failclosed "brak configu hosta" "brak configu"
# F2.3: rodziny Proxmoxa nawet przy wzorcu, ktory je obejmuje.
gs_snaps > "$gs_dir/snaps"
for i in 2 3 4 5; do printf 'tank/a@__replicate_101_0_%s\t%s\t0\t40%s\ntank/a@vzdump_%s\t%s\t0\t41%s\ntank/a@__migration___%s\t%s\t0\t42%s\n' "$i" "$((10 + i))" "$i" "$i" "$((20 + i))" "$i" "$i" "$((30 + i))" "$i" >> "$gs_dir/snaps"; done
gs_cron "41 * * * * $GS_J /r/delsnaps.sh \"tank/a\" \"__replicate_\" -H1" "42 * * * * $GS_J /r/delsnaps.sh \"tank/a\" \"vzdump\" -H1" \
        "43 * * * * $GS_J /r/delsnaps.sh \"tank/a\" \"__migration__\" -H1"
GS_KEEP=1 gs_run 99 1 on; gs_rc=$?
if ! grep -qE '@(__replicate_|vzdump|__migration__)' "$gs_dir/destroyed" 2>/dev/null && grep -q 'tank/a@automated_hourly' "$gs_dir/destroyed"; then
    ok "capacity-guard: __replicate_, vzdump, __migration__ nietkniete nawet przy jawnym wzorcu retencji"
else
    bad "capacity-guard: rodziny Proxmoxa" "rc=$gs_rc" "$(cat "$gs_dir/destroyed" 2>/dev/null)"
fi
gs_cron; gs_snaps > "$gs_dir/snaps"; : > "$gs_dir/marks"

printf '[capacity]\n' > "$gs_dir/settings-empty.ini"
( unset ZFS_GUARD ZFS_GUARD_AT ZFS_GUARD_TARGET ZFS_GUARD_MIN_KEEP
  PATH="$gs_dir/bin:$PATH" GS_DIR="$gs_dir" SETTINGS_FILE="$gs_dir/settings-empty.ini" ZFS_ALERT_CONF="$gs_dir/legacy-on.conf" \
  ZFS_GUARD_CRONTABS="$gs_dir/cron" ZFS_GUARD_PEERS="$gs_dir/peers" ZFS_GUARD_CONFDIR="${GS_CONFDIR:-$gs_dir/conf}" ZFS_GUARD_CONFHOST=h ZFS_GUARD_GENCRON="$gs_dir/bin/gencron" ZFS_GUARD_TRUST_UID="$(id -u)" ZFS_GUARD_LOCK="$gs_dir/lock" bash "$gs_dir/guard.sh" --plan ) > "$gs_dir/out" 2>&1
if grep -q 'bezpiecznik on (czyści od 50% do 40%, zostaje 7 ' "$gs_dir/out"; then
    ok "capacity-guard: bez wartosci w F10 obowiazuje conf (on, 50/40/7) -- conf > domyslne"
else
    bad "capacity-guard: conf > domyslne" "$(head -2 "$gs_dir/out")"
fi
rm -rf "$gs_dir"

# ---------------------------------------------------------------------------
# U50 STRAZNIK PODEJRZANEGO PRZYROSTU (hostscripts/growth-guard.sh, wlasciciel 2026-10-21).
# Prawdziwy skrypt, zfs zastapiony: listy datasetow i migawek z plikow, oszacowania
# `zfs send -nP` / `-nPc` z tabeli rozmiarow. Norma: 100 MiB/h; najnowszy przyrost zmieniany
# per przypadek. Tylko alarm -- skrypt nigdy nie wola zfs destroy.
# ---------------------------------------------------------------------------
gw_dir=$(mktemp -d); mkdir -p "$gw_dir/bin" "$gw_dir/cron" "$gw_dir/state" "$gw_dir/conf"
cp "$HS/growth-guard.sh" "$gw_dir/guard.sh"; cp "$HS/alert-env.sh" "$gw_dir/alert-env.sh"
cp "$REPO/lib-joblist.sh" "$REPO/test/growth-lines.awk" "$gw_dir/bin/"; chmod 644 "$gw_dir/bin/lib-joblist.sh"
: > "$gw_dir/conf/jobs.h.conf"; : > "$gw_dir/bin/lib-cron.sh"
# Atrapa gen-cron: lista zadań (--job-list) z linii retencji bloku z cron/root, czytanych przez
# growth-lines.awk. GW_MUT psuje gotową listę, GW_REAL to prawdziwy generator.
# Inne pliki w cron/ to crontaby innych kont -- strażnik ich nie czyta (REV-20261021-158 F2).
cat > "$gw_dir/bin/gencron" <<'GC'
#!/bin/bash
[ -n "${GW_GENCRON_FAIL:-}" ] && { echo "config zepsuty" >&2; exit 2; }
l="${3#--job-list=}"; [ "$3" != "$l" ] || { echo "no --job-list" >&2; exit 2; }
[ -z "${GW_REAL:-}" ] || exec bash "$GW_REAL" "$@"
[ "$1" = -c ] && [ "${2##*/}" = jobs.h.conf ] || { echo "config zepsuty" >&2; exit 2; }
awk '/^# BEGIN zfs-backup-managed/ { on = 1 } on { print } /^# END zfs-backup-managed/ { on = 0 }' "$GW_DIR/cron/root" \
    | awk -v list=1 -v config="$2" -v account="$(id -un)" -f "${0%/*}/growth-lines.awk" > "$l" || exit 2
[ -z "${GW_MUT:-}" ] || sed -i "$GW_MUT" "$l"
GC
cat > "$gw_dir/bin/zfs" <<'ST'
#!/bin/bash
echo "zfs $*" >> "$GW_DIR/calls"
case "$1 $2" in
  "list -H")
    last="${*: -1}"
    case "$*" in
      *"-o name,compression"*)
        [ -n "${GW_FAIL_DS:-}" ] && { echo "cannot open" >&2; exit 1; }
        if [[ "$*" == *" -r "* ]]; then awk -F'\t' -v r="$last" '$1 == r || index($1, r "/") == 1' "$GW_DIR/ds"
        else awk -F'\t' -v r="$last" '$1 == r' "$GW_DIR/ds"; fi ;;
      *"-o type,mounted,mountpoint "*)   # A7: a vm-* name is a zvol, any other a mounted filesystem
        case "$last" in */vm-*) printf 'volume\t-\t-\n' ;; *) printf 'filesystem\t%s\t/mp/%s\n' "${GW_MOUNTED:-yes}" "$last" ;; esac ;;
      *"-o name -t volume"*) printf '%s\n' ${GW_ZVOLS:-} ;;   # B30: the source's zvols
      "list -H -o name "[!-]*) awk -F'\t' -v d="$last" '$1 == d { print $1 }' "$GW_DIR/ds" ;;   # B31: add --dataset checks it exists
      *"-o name,creation,logicalreferenced "*)   # --diagnose (#A5): "-" when snaps has no 4th column
        awk -F'\t' -v d="$last" -v OFS='\t' 'index($1, d "@") == 1 { print $1, $3, (NF >= 4 ? $4 : "-") }' "$GW_DIR/snaps" ;;
      *"-t snapshot"*)
        [ -n "${GW_FAIL_SNAPS:-}" ] && { echo "cannot iterate" >&2; exit 1; }
        awk -F'\t' -v d="$last" 'index($1, d "@") == 1' "$GW_DIR/snaps" ;;
    esac ;;
  "send -nP")
    shift 2; c=0; [ "$1" = "-c" ] && { c=1; shift; }
    [ -n "${GW_FAIL_SEND:-}" ] && { echo "cannot estimate" >&2; exit 1; }
    a="$2"; b="$3"
    v=$(awk -v a="$a" -v b="$b" -v c="$c" '$1 == a && $2 == b { print (c ? $4 : $3); exit }' "$GW_DIR/sizes")
    printf 'incremental\t%s\t%s\t%s\nsize\t%s\n' "$a" "$b" "$v" "$v" ;;
  "send -i")   # A8: the pair's blocks; GW_STREAM = a kind of test/ntfs-fixture.py, or fail | hang
    case "${GW_STREAM:-}" in
      "") ;;
      fail) echo "cannot send: dataset is busy" >&2; exit 1 ;;
      silent) python3 "$GW_DIR/fixture.py" stream 16000 ok; exit 1 ;;   # B47 F1: all the data, no word, rc 1
      loud) head -c 1048576 /dev/zero >&2; sleep 0.5; cat "$TMPDIR"/*/ce | wc -c > "$GW_DIR/cesize"; exit 1 ;;
      hang) python3 "$GW_DIR/fixture.py" stream 16000 cut; exec sleep 30 ;;
      *) python3 "$GW_DIR/fixture.py" stream 16000 "$GW_STREAM" ;;
    esac ;;
  "diff -H")   # A7: $GW_DIR/diff is the answer; GW_DIFF says how it goes wrong, GW_DIFF_AT for which dataset only
    m="${GW_DIFF:-}"; [ -z "${GW_DIFF_AT:-}" ] || case "$4" in "$GW_DIFF_AT@"*) ;; *) m="" ;; esac
    case "$m" in
      fail)  echo "Unable to obtain diffs: No such file or directory" >&2; exit 1 ;;
      hang)  trap '' TERM; cat "$GW_DIR/diff"; exec sleep 30 ;;   # one process, as the real zfs diff
      stuck) setsid sleep 25 & sleep 25 ;;   # outlives the kill and keeps the pipe open
      many)  seq 200100 | awk '{ printf "+\tF\t/mp/tank/d/a/f%d.x\n", $1 }' ;;
    esac
    [ ! -r "$GW_DIR/diff" ] || cat "$GW_DIR/diff"
    [ "$m" != partial ] || { echo "Connection lost" >&2; exit 1; } ;;
  destroy*) echo "DESTROY $*" >> "$GW_DIR/destroyed" ;;
esac
exit 0
ST
printf '#!/bin/bash\n[ -n "${GW_NOTIFY_FAIL:-}" ] && exit 1\nprintf "%%s\n%%s\n" "$1" "$2" >> "$GW_DIR/mail"\n' > "$gw_dir/bin/notify"
# B30: zfs-backup.sh growth-verdicts on a collector -- prints the source's file ($GW_DIR/vsrc).
cat > "$gw_dir/bin/zb" <<'ZB'
#!/bin/bash
echo "zb $*" >> "$GW_DIR/zbcalls"
[ -n "${GW_ZB_FAIL:-}" ] && { echo "growth-verdicts: no active relationship manages $2" >&2; exit 1; }
[ -r "$GW_DIR/vsrc" ] || { echo "cat: /var/lib/zfs-growth-verdicts/verdicts.tsv: No such file or directory" >&2; exit 1; }
cat "$GW_DIR/vsrc"
ZB
printf '#!/bin/bash\nexit 1\n' > "$gw_dir/bin/mail"   # zapasowy mail tez zawodzi -- zadnej prawdziwej poczty z testu
chmod +x "$gw_dir/bin/"* "$gw_dir/guard.sh"
GW_J='/r/zfs-job.sh "h prune" --log=/l --notify=/n --detail=8 --'
{
    echo "# BEGIN zfs-backup-managed"
    echo "21 * * * * $GW_J /r/delsnaps.sh -L x \"tank/d\" \"automated_hourly\" -H24"
    echo "22 * * * * $GW_J /r/delsnaps.sh -R -L y \"tank/off\" \"automated_hourly\" -H24"
    echo "# END zfs-backup-managed"
} > "$gw_dir/cron/root"
printf 'tank/d\tlz4\ntank/off\toff\ntank/x\tlz4\n' > "$gw_dir/ds"
GW_M=1048576
gw_data() {   # <L ostatniego MiB> <C ostatniego MiB> [liczba przyrostow, domyslnie 5]
    local n="${3:-5}" i
    : > "$gw_dir/snaps"; : > "$gw_dir/sizes"
    for ds in ${GW_DSS:-tank/d tank/off tank/x}; do
        for i in $(seq 0 "$n"); do printf '%s@s%s\t%s\t%s\n' "$ds" "$i" "$((7000 + i))" "$((${GW_TOFF:-0} + i * 3600))" >> "$gw_dir/snaps"; done
        for i in $(seq 1 "$n"); do
            if [ "$i" -eq "$n" ]; then L=$(($1 * GW_M)); C=$(($2 * GW_M)); else L=$((100 * GW_M)); C=$((50 * GW_M)); fi
            printf '%s@s%s %s@s%s %s %s\n' "$ds" "$((i - 1))" "$ds" "$i" "$L" "$C" >> "$gw_dir/sizes"
        done
    done
}
gw_run() {   # <settings alert> [args] -> rc; mail/out/calls in $gw_dir
    rm -f "$gw_dir/mail" "$gw_dir/calls" "$gw_dir/destroyed"
    printf '[growth]\nalert = %s\n' "$1" > "$gw_dir/settings.ini"; shift
    [ -n "${GW_KEEP_STATE:-}" ] || rm -rf "$gw_dir/state"
    ( [ -n "${GW_ENV_KEEP:-}" ] || unset ZFS_GROWTH_ALERT ZFS_GROWTH_FACTOR ZFS_GROWTH_MIN_MIB ZFS_GROWTH_MAX_RATIO_PCT ZFS_GROWTH_DAYS
      PATH="${GW_PATH_PRE:+$GW_PATH_PRE:}$gw_dir/bin:${GW_PATH:-$PATH}" GW_DIR="$gw_dir" SETTINGS_FILE="$gw_dir/settings.ini" ZFS_ALERT_CONF="${GW_CONF:-/dev/null}" \
      ZFS_GUARD_CONFDIR="${GW_CONFDIR:-$gw_dir/conf}" ZFS_GUARD_CONFHOST=h ZFS_GUARD_GENCRON="$gw_dir/bin/gencron" ZFS_GUARD_TRUST_UID="$(id -u)" \
      ZFS_GROWTH_STATE="$gw_dir/state" ZFS_NOTIFY_SCRIPT="$gw_dir/bin/notify" \
      ZFS_GROWTH_VERDICTS="$gw_dir/v/verdicts.tsv" ZFS_GUARD_BACKUP="$gw_dir/bin/zb" \
      ZFS_GROWTH_LOCK="${GW_LOCK:-$gw_dir/lock}" TMPDIR="${GW_TMP:-${TMPDIR:-/tmp}}" bash "$gw_dir/guard.sh" "$@" ) > "$gw_dir/out" 2>&1
}
gw_nosend() { ! grep -q '^zfs send' "$gw_dir/calls" 2>/dev/null; }

gw_data 2000 2000
gw_run off; gw_rc=$?
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/calls" ] && [ ! -s "$gw_dir/mail" ]; then
    ok "growth-guard: alert = off (domyslnie) -- nic nie liczy, nic nie wysyla"
else
    bad "growth-guard: off" "rc=$gw_rc" "$(cat "$gw_dir/calls" "$gw_dir/out" 2>/dev/null)"
fi
gw_data 110 110
gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] && grep -q '^zfs send' "$gw_dir/calls"; then
    ok "growth-guard: zwykly przyrost (110 MiB/h przy normie 100, niekompresowalny) -- bez alarmu (rozstrzyga tempo)"
else
    bad "growth-guard: zwykly przyrost" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
gw_data 2000 2000
gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 1 ] && grep -q 'PODEJRZANY PRZYROST' "$gw_dir/mail" && grep -q 'tank/d: przyrost 2000 MiB (do tank/d@s5), tempo 20.0x normy, kompresja przyrostu 1.00' "$gw_dir/mail" \
   && [ ! -s "$gw_dir/destroyed" ]; then
    ok "growth-guard: skok x20, niekompresowalny, ponad min_mib -- ALARM z datasetem, rozmiarem, tempem, kompresja; nic nie usuniete"
else
    bad "growth-guard: skok niekompresowalny" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
GW_KEEP_STATE=1 gw_run on; gw_rc=$?
if [ ! -s "$gw_dir/mail" ]; then
    ok "growth-guard: ten sam alarm drugi raz (ta sama migawka) -- bez drugiego maila"
else
    bad "growth-guard: powtorka alarmu" "$(cat "$gw_dir/mail")"
fi
# #52 etap 5 (field report 2026-11-27): a 4th column, logicalreferenced -- +1000 MiB on the last pair
# (50 % of its 2000 MiB) is NEW data, as an install. Shown in the alarm; the rule unchanged
# (rc 1, the same ALARM). On main the 4-column listing was "zły wiersz" and nothing was judged.
gw_data 2000 2000
awk -F'\t' -v OFS='\t' '{ n = $1; sub(/.*@s/, "", n); printf "%s\t%.0f\n", $0, (n + 0 < 5 ? 10000 : 11000) * 1048576 }' "$gw_dir/snaps" > "$gw_dir/snaps4" && mv "$gw_dir/snaps4" "$gw_dir/snaps"
gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 1 ] && grep -q 'tank/d: przyrost 2000 MiB (do tank/d@s5), tempo 20.0x normy, kompresja przyrostu 1.00, dane logiczne +1000 MiB (50% przyrostu) -- w większości NOWE dane' "$gw_dir/mail"; then
    ok "growth-guard #52: the alarm says the logical-data change of the pair (+1000 MiB, 50%) and that it is mostly new data; the rule is unchanged"
else
    bad "growth-guard #52: logicalreferenced in the alarm" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
awk -F'\t' -v OFS='\t' '{ $4 = sprintf("%.0f", 10000 * 1048576); print }' "$gw_dir/snaps" > "$gw_dir/snaps4" && mv "$gw_dir/snaps4" "$gw_dir/snaps"
gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 1 ] && grep -q 'kompresja przyrostu 1.00, dane logiczne +0 MiB (0% przyrostu) -- dane nadpisane w miejscu' "$gw_dir/mail"; then
    ok "growth-guard #52: control -- logical data unchanged over the pair: 'nadpisane w miejscu', still the ALARM"
else
    bad "growth-guard #52: control, rewritten in place" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
gw_data 2000 800
gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ]; then
    ok "growth-guard: skok x20, ale kompresja 2.50 (konwersja baz) -- bez alarmu"
else
    bad "growth-guard: skok kompresowalny" "rc=$gw_rc" "$(cat "$gw_dir/mail" 2>/dev/null)"
fi
gw_data 900 900
gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ]; then
    ok "growth-guard: skok x9 niekompresowalny, ale ponizej min_mib (900 < 1024) -- bez alarmu"
else
    bad "growth-guard: ponizej min_mib" "rc=$gw_rc" "$(cat "$gw_dir/mail" 2>/dev/null)"
fi
gw_data 2000 2000 3
gw_run on --plan; gw_rc=$?
if [ "$gw_rc" -eq 0 ] && grep -q 'tank/d: brak normy -- 3 przyrost' "$gw_dir/out" && ! grep -q 'ALARM' "$gw_dir/out"; then
    ok "growth-guard: za malo historii (3 przyrosty) -- brak normy, bez alarmu, powod w --plan"
else
    bad "growth-guard: za malo historii" "rc=$gw_rc" "$(cat "$gw_dir/out" 2>/dev/null)"
fi
gw_data 2000 2000
gw_run off --plan; gw_rc=$?
if grep -q 'tank/off: pominięty -- compression=off' "$gw_dir/out" && ! grep -q 'tank/x' "$gw_dir/out" && ! grep -q 'tank/x' "$gw_dir/calls" \
   && grep -q 'tank/d: .* -- ALARM' "$gw_dir/out" && [ ! -s "$gw_dir/mail" ]; then
    ok "growth-guard: --plan (takze przy off) -- compression=off pominiety z powodem, dataset bez linii retencji nie badany, bez maila"
else
    bad "growth-guard: --plan / zakres" "rc=$gw_rc" "$(cat "$gw_dir/out" "$gw_dir/calls" 2>/dev/null)"
fi
for gw_f in SEND SNAPS DS; do
    ( export "GW_FAIL_$gw_f=1"; gw_run on ); gw_rc=$?
    if [ "$gw_rc" -eq 1 ] && grep -q 'NIE działa w całości' "$gw_dir/mail" && ! grep -q 'w porządku' "$gw_dir/out"; then
        ok "growth-guard: blad zfs ($gw_f) -- rc 1, alert 'strażnik nie działa', bez cichego 'w porzadku'"
    else
        bad "growth-guard: blad zfs ($gw_f)" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
    fi
done
gw_data 2000 2000; printf 'tank/d@zle\tabc\t99999\n' >> "$gw_dir/snaps"
gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 1 ] && grep -q 'zły wiersz migawki w tank/d' "$gw_dir/mail"; then
    ok "growth-guard: zly wiersz migawki -- rc 1, alert"
else
    bad "growth-guard: zly wiersz" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
gw_data 2000 2000
for gw_b in "ZFS_GROWTH_FACTOR=1:factor='1'" "ZFS_GROWTH_MIN_MIB=0:min_mib='0'" "ZFS_GROWTH_MAX_RATIO_PCT=99:max_ratio_pct='99'" \
            "ZFS_GROWTH_DAYS=1:days='1'" "ZFS_GROWTH_FACTOR=x:factor='x'" "ZFS_GROWTH_ALERT=ON:alert = 'ON'" \
            "ZFS_GROWTH_MIN_MIB=0900:min_mib='0900'" "ZFS_GROWTH_FACTOR=05:factor='05'"; do   # B43 F1: a leading zero
    gw_v="${gw_b%%:*}"; gw_t="${gw_b#*:}"
    ( export GW_ENV_KEEP=1 "$gw_v"; gw_run on ); gw_rc=$?
    if [ "$gw_rc" -eq 1 ] && [ ! -s "$gw_dir/calls" ] && grep -qF "$gw_t" "$gw_dir/mail"; then
        ok "growth-guard: zle ustawienie ${gw_v} -- nic, rc 1, alert z nazwa"
    else
        bad "growth-guard: zle ustawienie ${gw_v}" "rc=$gw_rc" "$(cat "$gw_dir/calls" "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
    fi
done
printf 'ZFS_GROWTH_ALERT=on\n' > "$gw_dir/legacy-on.conf"
GW_CONF="$gw_dir/legacy-on.conf" gw_run off; gw_rc=$?
if [ ! -s "$gw_dir/calls" ]; then ok "growth-guard: zfs-alert.conf on + F10 off -- nic (settings.ini wygrywa)"
else bad "growth-guard: conf on + F10 off" "$(cat "$gw_dir/calls")"; fi
( export GW_ENV_KEEP=1 ZFS_GROWTH_ALERT=on; gw_run off ); gw_rc=$?
if grep -q 'PODEJRZANY PRZYROST' "$gw_dir/mail" 2>/dev/null; then ok "growth-guard: env on wygrywa z F10 off"
else bad "growth-guard: env on" "$(cat "$gw_dir/out" 2>/dev/null)"; fi
# Godzinowe i dobowe razem: dobowa 600 s po kazdej godzinowej -- pary 600 s i 3000 s,
# przyrost proporcjonalny do czasu (100 MiB/h) i NIEKOMPRESOWALNY (wynik zalezy tylko od
# tempa). Tempo rowne mimo roznych odstepow: bez alarmu.
gw_mixed() {   # <L ostatniej pary MiB> <C ostatniej pary MiB> -- ostatnia para to krotka (dobowa)
    : > "$gw_dir/snaps"; : > "$gw_dir/sizes"
    local t=0 k=0 prevn="" n Lm Cm i
    for i in 0 1 2 3 4 5; do
        for n in "h$i:$((i * 3600))" "d$i:$((i * 3600 + 600))"; do
            nm="${n%%:*}"; tt="${n#*:}"; k=$((k + 1))
            printf 'tank/d@%s\t%s\t%s\n' "$nm" "$((8000 + k))" "$tt" >> "$gw_dir/snaps"
            if [ -n "$prevn" ]; then
                Lm=$(( (tt - t) * 100 / 3600 )); Cm=$Lm
                [ "$nm" = d5 ] && { Lm=$1; Cm=$2; }
                printf 'tank/d@%s tank/d@%s %s %s\n' "$prevn" "$nm" "$((Lm * GW_M))" "$((Cm * GW_M))" >> "$gw_dir/sizes"
            fi
            prevn="$nm"; t="$tt"
        done
    done
}
gw_mixed 16 16
gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ]; then
    ok "growth-guard: godzinowe + dobowe (pary 600 s i 3000 s, niekompresowalne, ten sam przyrost na godzine) -- bez alarmu"
else
    bad "growth-guard: godzinowe + dobowe" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
gw_mixed 1500 1500
gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 1 ] && grep -q 'tank/d: przyrost 1500 MiB (do tank/d@d5)' "$gw_dir/mail" && grep -q 'kompresja przyrostu 1.00' "$gw_dir/mail"; then
    ok "growth-guard: skok w krotkiej parze (godzinowa -> dobowa, 600 s) -- ALARM"
else
    bad "growth-guard: skok w parze dobowej" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
# Skok w parze, ktora przestala byc najnowsza: pierwszy bieg zapamietuje 5 par, potem
# przybywaja dwie migawki -- s6 (skok) i s7 (zwykla). Alarm musi byc za s6.
gw_data 100 50
gw_run on; gw_rc=$?
printf 'tank/d@s6\t7006\t21600\ntank/d@s7\t7007\t25200\n' >> "$gw_dir/snaps"
printf 'tank/d@s5 tank/d@s6 %s %s\ntank/d@s6 tank/d@s7 %s %s\n' $((2000 * GW_M)) $((2000 * GW_M)) $((100 * GW_M)) $((50 * GW_M)) >> "$gw_dir/sizes"
GW_KEEP_STATE=1 gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 1 ] && grep -q 'tank/d: przyrost 2000 MiB (do tank/d@s6)' "$gw_dir/mail" && ! grep -q 'do tank/d@s7' "$gw_dir/mail"; then
    ok "growth-guard: dwie nowe migawki, skok w nie-najnowszej parze (s5->s6) -- ALARM za s6, s7 w porzadku"
else
    bad "growth-guard: skok w nie-najnowszej parze" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
# Powiadomienie zawodzi -> para z alarmem NIE jest zapisana jako oceniona; nastepny bieg
# (powiadomienie dziala) wysyla alarm.
gw_data 2000 2000
GW_NOTIFY_FAIL=1 gw_run on; gw_rc=$?
gw_first="$(cat "$gw_dir/mail" 2>/dev/null)"
GW_KEEP_STATE=1 gw_run on; gw_rc2=$?
if [ "$gw_rc" -eq 1 ] && [ -z "$gw_first" ] && [ "$gw_rc2" -eq 1 ] && grep -q 'tank/d: przyrost 2000 MiB (do tank/d@s5)' "$gw_dir/mail"; then
    ok "growth-guard: powiadomienie zawodzi -- alarm nie przepada, nastepny bieg go wysyla"
else
    bad "growth-guard: ponowienie alarmu" "rc=$gw_rc/$gw_rc2" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
# Config, ktorego gen-cron nie wyrenderuje -- blad, nie ciche pominiecie.
GW_GENCRON_FAIL=1 gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 1 ] && grep -q 'NIE działa w całości' "$gw_dir/mail" && grep -q 'jobs.h.conf' "$gw_dir/mail" && gw_nosend; then
    ok "growth-guard: config nie do wyrenderowania -- rc 1, alert z nazwa configu, zadnych oszacowan"
else
    bad "growth-guard: config nie do wyrenderowania" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
# REV-20261021-158 F2 (zrodlo zaufania): blok "zfs-backup-managed" w crontabie innego konta nie
# czyni datasetu "naszym" -- tank/x jest tylko tam i nie moze byc oceniany.
gw_data 2000 2000
{ echo "# BEGIN zfs-backup-managed"; echo "21 * * * * $GW_J /r/delsnaps.sh -L z \"tank/x\" \"automated_hourly\" -H24"; echo "# END zfs-backup-managed"; } > "$gw_dir/cron/intruz"
gw_run on; gw_rc=$?
rm -f "$gw_dir/cron/intruz"
if grep -q 'tank/d: przyrost 2000 MiB' "$gw_dir/mail" && ! grep -q 'tank/x' "$gw_dir/mail" "$gw_dir/out" && ! grep -q 'tank/x@' "$gw_dir/calls"; then
    ok "growth-guard: datasety tylko z configow hosta -- blok w crontabie innego konta pominiety"
else
    bad "growth-guard: zrodlo zaufania" "rc=$gw_rc" "$(cat "$gw_dir/mail" 2>/dev/null)" "$(grep 'tank/x' "$gw_dir/calls" | head -2)"
fi
chmod o+w "$gw_dir/bin/gencron"
gw_run on; gw_rc=$?; chmod o-w "$gw_dir/bin/gencron"
if [ "$gw_rc" -eq 1 ] && grep -q "nie ufam $gw_dir/bin/gencron" "$gw_dir/mail" && gw_nosend; then
    ok "growth-guard: gen-cron zapisywalny dla innych -- nie ufam, rc 1, alert, zadnych oszacowan"
else
    bad "growth-guard: zaufanie gen-cron" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
# A9 (2027-01-01): the guard works from the job list. What cannot be read is said and alarms; the
# rest is still watched, and nothing is guessed.
gw_list() {   # <case> <ERE in the fault mail> <tank/d still judged: yes|no> [env...]
    local c="$1" p="$2" j="$3" s=no; shift 3
    gw_data 2000 2000; ( [ "$#" -eq 0 ] || export "$@"; gw_run on ); gw_rc=$?
    grep -q 'tank/d: przyrost 2000 MiB' "$gw_dir/mail" 2>/dev/null && s=yes
    if [ "$gw_rc" -eq 1 ] && grep -q 'NIE działa w całości' "$gw_dir/mail" && grep -qE -- "$p" "$gw_dir/mail" && [ "$s" = "$j" ]; then ok "growth-guard A9: $c"
    else bad "growth-guard A9: $c" "rc=$gw_rc judged=$s" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -12)"; fi
}
gw_list "a list cut before its end is not used" 'jobs.h.conf: lista zadań .*ucięta' no GW_MUT='$d'
gw_list "a list with a retention line lost is not used" 'linia R2 bez rekordu' no GW_MUT='/^prune\tline=R2/d; s/records=2/records=1/'
gw_list "a list of another config is not used" 'innego configu' no GW_MUT='1s,config=,config=/other,'
gw_list "a retention job the generator cannot describe is named, the others are judged" 'linia R2: option -Y .*nie jest pilnowany' yes \
    GW_MUT='s/^prune\tline=R2.*/unknown\tline=R2\tord=1\/1\treason=option -Y/'
if ! grep -q 'tank/off' "$gw_dir/calls"; then ok "growth-guard A9: ...and no zfs is asked about it"; else bad "growth-guard A9: unknown job" "$(grep tank/off "$gw_dir/calls")"; fi
gw_data 2000 2000; GW_MUT='s/^#end\tjobs=0/#end\tjobs=1/; s/records=2/records=3/; 1s/$/\nunknown\tline=J1\tord=1\/1\treason=a copy/' gw_run on; gw_rc=$?
if grep -q 'tank/d: przyrost 2000 MiB' "$gw_dir/mail" && ! grep -q 'NIE działa' "$gw_dir/mail"; then ok "growth-guard A9: a copy the generator cannot describe is not this guard's matter"
else bad "growth-guard A9: unknown copy" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out")"; fi
: > "$gw_dir/conf/jobs.h.zly.conf"
gw_list "one config that does not render does not stop the other" 'gen-cron .*jobs.h.zly.conf' yes GW_X=1
rm -f "$gw_dir/conf/jobs.h.zly.conf"
chmod o+w "$gw_dir/bin/lib-joblist.sh"
gw_list "the list reader writable for others is not trusted" "nie ufam .*lib-joblist.sh" no GW_X=1
mv "$gw_dir/bin/lib-joblist.sh" "$gw_dir/bin/x"
gw_list "no list reader beside the generator: said" "nie ufam .*lib-joblist.sh" no GW_X=1
mv "$gw_dir/bin/x" "$gw_dir/bin/lib-joblist.sh"; chmod o-w "$gw_dir/bin/lib-joblist.sh"
# The real generator and a real config.
printf '[defaults]\nhost_label = h\n[template:t]\nprune_schedule = 5 1 * * *\npattern = automated_daily\nretain = -D7\n[prune:tank/d]\nuse_template = t\n' > "$gw_dir/conf/jobs.h.conf"
gw_data 2000 2000; GW_REAL="$REPO/gen-cron.sh" gw_run on; gw_rc=$?; : > "$gw_dir/conf/jobs.h.conf"
if [ "$gw_rc" -eq 1 ] && grep -q 'tank/d: przyrost 2000 MiB' "$gw_dir/mail" && ! grep -q 'NIE działa' "$gw_dir/mail" && ! grep -q 'tank/off' "$gw_dir/calls"; then ok "growth-guard A9: with the real generator, the config's dataset is judged and no other"
else bad "growth-guard A9: real generator" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -12)"; fi
# U173 (2026-11-09): zrodlo bez configu (migawki i retencje robi mu kolektor) -- strażnik nie
# ma tu nic do pilnowania: kod 0, bez maila (wczesniej co godzine "strażnik nie dziala").
mkdir -p "$gw_dir/pusty"
GW_CONFDIR="$gw_dir/pusty" gw_run on; gw_rc=$?
GW_CONFDIR="$gw_dir/pusty" gw_run on --plan; gw_prc=$?
if [ "$gw_rc" -eq 0 ] && [ "$gw_prc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] && gw_nosend && grep -q 'Brak naszych datasetów' "$gw_dir/out"; then
    ok "growth-guard U173: brak configu hosta -- rc 0, bez alertu, --plan: brak naszych datasetow"
else
    bad "growth-guard U173: brak configu" "rc=$gw_rc plan=$gw_prc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
# U172 (wlasciciel 2026-11-09, wariant A): relacja "tylko migawki na zrodle" -- linia retencji
# kolektora ma zdalny wpis. Strażnik liczy przyrost zrodla przez ssh z OPCJAMI TEJ LINII
# (-K, -k, -p), tymi samymi progami; temat alarmu: zrodlo, dataset, relacja.
cp "$gw_dir/cron/root" "$gw_dir/cron/root.u172"
{
    echo "# BEGIN zfs-backup-managed"
    echo "21 * * * * $GW_J /r/delsnaps.sh -p 2222 -k /k/kh -K /k/id -L rel1 \"zfsbackup-pve1@pve0:rp/v\" \"automated_hourly\" -H24"
    echo "# END zfs-backup-managed"
} > "$gw_dir/cron/root"
cat > "$gw_dir/bin/ssh" <<'SS'
#!/bin/bash
printf '%s\n' "$*" >> "$GW_DIR/ssh"
uh="${@: -2:1}"; c="${@: -1}"
echo "REMOTE $uh $c" >> "$GW_DIR/calls"
eval "$c"
SS
chmod +x "$gw_dir/bin/ssh"
printf 'tank/d\tlz4\ntank/off\toff\ntank/x\tlz4\nrp/v\tlz4\n' > "$gw_dir/ds"
rm -f "$gw_dir/ssh"
GW_DSS="rp/v" gw_data 2000 2000
gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 1 ] && grep -q 'PODEJRZANY PRZYROST danych na źródle zfsbackup-pve1@pve0:rp/v (relacja rel1)' "$gw_dir/mail" \
   && grep -q 'zfsbackup-pve1@pve0:rp/v (relacja rel1): przyrost 2000 MiB (do rp/v@s5)' "$gw_dir/mail" \
   && grep -q -- "-o IdentitiesOnly=yes -i /k/id -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/k/kh -p 2222 .*BatchMode=yes.* zfsbackup-pve1@pve0 zfs 'send' '-nP' '-c' '-i' 'rp/v@s4' 'rp/v@s5'" "$gw_dir/ssh" \
   && [ ! -s "$gw_dir/destroyed" ]; then
    ok "growth-guard U172: zdalny wpis linii retencji -- przyrost zrodla liczony przez ssh z -K/-k/-p linii, alarm z temat: zrodlo, dataset, relacja"
else
    bad "growth-guard U172: zdalne zrodlo" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -8)" "$(head -3 "$gw_dir/ssh" 2>/dev/null)"
fi
# #M2 (owner 2026-12-21): an hours entry for a remote source's dataset, named as pairs.tsv
# names it (ACCOUNT@HOST:DATASET); add and diagnose reach the source only through the
# relation of this host's configs, with its ssh options.
gw_m2l="$gw_dir/conf/m2.local.tsv"; gw_m2x="$(date -d '+5 days' +%F)"
gw_m2() {   # [env...] -- one guard run with the local file $gw_m2l
    rm -f "$gw_dir/ssh"
    ( [ "$#" -eq 0 ] || export "$@"; export ZFS_GROWTH_KNOWN="$gw_dir/m2-none.tsv" ZFS_GROWTH_KNOWN_LOCAL="$gw_m2l"; gw_run on ${GW_M2_ARGS:-} ); gw_rc=$?
}
printf 'm2-bim\tdataset-hours\tzfsbackup-pve1@pve0:rp/v|00-24\t4096\tkopie BIM\t-\t%s\n' "$gw_m2x" > "$gw_m2l"; chmod 644 "$gw_m2l"
gw_m2
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] \
   && grep -q 'znana przyczyna, bez alarmu: zfsbackup-pve1@pve0:rp/v (relacja rel1): przyrost 2000 MiB.*m2-bim -- kopie BIM, para w godzinach 00-24, przyrost poniżej pułapu 4096 MiB, wpis lokalny' "$gw_dir/out" \
   && grep -q 'zfsbackup-pve1@pve0:rp/v.*m2-bim' "$gw_dir/state/known"; then
    ok "growth-guard #M2: an hours entry named zfsbackup-pve1@pve0:rp/v proves the remote source's pair under its cap -- no mail, log line, state/known"
else
    bad "growth-guard #M2: remote hours entry" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -8)"
fi
printf 'm2-bim\tdataset-hours\tzfsbackup-pve1@pve0:rp/v|00-24\t1000\tkopie BIM\t-\t%s\n' "$gw_m2x" > "$gw_m2l"
gw_m2
if [ "$gw_rc" -eq 1 ] && grep -q 'zfsbackup-pve1@pve0:rp/v (relacja rel1): przyrost 2000 MiB.*m2-bim: para w godzinach 00-24 (kopie BIM), ale przyrost ponad pułap 1000 MiB' "$gw_dir/mail"; then
    ok "growth-guard #M2: the remote pair over the entry's cap -- the alarm goes out and says so"
else
    bad "growth-guard #M2: remote over cap" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -8)"
fi
printf 'm2-bim\tdataset-hours\trp/v|00-24\t4096\tkopie BIM\t-\t%s\n' "$gw_m2x" > "$gw_m2l"
gw_m2
if [ "$gw_rc" -eq 1 ] && grep -q 'PODEJRZANY PRZYROST danych na źródle zfsbackup-pve1@pve0:rp/v' "$gw_dir/mail" && ! grep -q 'znana przyczyna' "$gw_dir/out"; then
    ok "growth-guard #M2: an entry for the bare name rp/v (this host's) does not cover the source's rp/v -- alarm"
else
    bad "growth-guard #M2: bare name" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -8)"
fi
rm -f "$gw_m2l"
GW_M2_ARGS="--known-add m2-add --dataset=zfsbackup-pve1@pve0:rp/v --hours=00-24 --cap=3000 --why=BIM" gw_m2
if [ "$gw_rc" -eq 0 ] && grep -q "^m2-add	dataset-hours	zfsbackup-pve1@pve0:rp/v|00-24	3000	BIM	-	" "$gw_m2l" \
   && grep -q -- "-o IdentitiesOnly=yes -i /k/id -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/k/kh -p 2222 .*BatchMode=yes.* zfsbackup-pve1@pve0 zfs 'list' '-H' '-o' 'name' 'rp/v'" "$gw_dir/ssh" \
   && grep -q 'wpis tylko lokalny' "$gw_dir/out"; then
    ok "growth-guard #M2: add --dataset=zfsbackup-pve1@pve0:rp/v checks the dataset on the source through the relation's ssh options (key, known_hosts, port) and writes the local entry"
else
    bad "growth-guard #M2: add remote" "rc=$gw_rc" "$(cat "$gw_dir/out" "$gw_m2l" "$gw_dir/ssh" 2>/dev/null | head -8)"
fi
GW_M2_ARGS="--diagnose zfsbackup-pve1@pve0:rp/v@s5" gw_m2
if [ "$gw_rc" -eq 0 ] && grep -qxF 'para: zfsbackup-pve1@pve0:rp/v@s4 -> zfsbackup-pve1@pve0:rp/v@s5' "$gw_dir/out" \
   && grep -q 'przyrost: 2000 MiB' "$gw_dir/out" && grep -q 'm2-add (lokalny, BIM, ważny do .*): POTWIERDZONA, para w godzinach 00-24, przyrost poniżej pułapu 3000 MiB -- bez alarmu' "$gw_dir/out" \
   && grep -q 'dataset źródła zdalnego' "$gw_dir/out" && grep -q "zfsbackup-pve1@pve0 zfs 'send' '-nP' '-i' 'rp/v@s4' 'rp/v@s5'" "$gw_dir/ssh" \
   && ! grep -q 'trailing slash' "$gw_dir/out"; then
    ok "growth-guard #M2: diagnose zfsbackup-pve1@pve0:rp/v@s5 reads the pair on the source through the relation and judges the hours entry (proved, under the cap)"
else
    bad "growth-guard #M2: diagnose remote" "rc=$gw_rc" "$(cat "$gw_dir/out" "$gw_dir/ssh" 2>/dev/null | head -12)"
fi
cp "$gw_m2l" "$gw_dir/m2.before"
gw_m2n=0
for gw_p in "zfsbackup-pve1@other:rp/v" "zfsbackup-pve1@pve0:rp/w" "-oProxyCommand=x@pve0:rp/v" "zfsbackup-pve1@pve0:rp/v'x"; do
    gw_m2n=$((gw_m2n + 1))
    GW_M2_ARGS="--known-add m2-bad$gw_m2n --dataset=$gw_p --hours=02-06 --cap=3000 --why=BIM" gw_m2
    if [ "$gw_rc" -eq 2 ] && grep -q '^ODMOWA' "$gw_dir/out" && cmp -s "$gw_m2l" "$gw_dir/m2.before" \
       && ! grep -q -e 'other' -e 'ProxyCommand' -e "rp/v'x" "$gw_dir/ssh" 2>/dev/null; then
        ok "growth-guard #M2: add --dataset=$gw_p refused (no relation, outside its root, or a bad name) -- no ssh to it, local file unchanged"
    else
        bad "growth-guard #M2: add $gw_p" "rc=$gw_rc" "$(cat "$gw_dir/out" "$gw_dir/ssh" 2>/dev/null | head -6)"
    fi
done
for gw_p in "zfsbackup-pve1@other:rp/v@s5" "zfsbackup-pve1@pve0:rp/v@s5'x"; do
    GW_M2_ARGS="--diagnose $gw_p" gw_m2
    if [ "$gw_rc" -eq 2 ] && ! grep -q -e 'other' -e "s5'x" "$gw_dir/ssh" 2>/dev/null; then
        ok "growth-guard #M2: diagnose $gw_p refused before any ssh"
    else
        bad "growth-guard #M2: diagnose $gw_p" "rc=$gw_rc" "$(cat "$gw_dir/out" "$gw_dir/ssh" 2>/dev/null | head -6)"
    fi
done
rm -f "$gw_m2l"
mv "$gw_dir/cron/root.u172" "$gw_dir/cron/root"; rm -f "$gw_dir/bin/ssh"
gw_data 2000 2000
GW_LOCK="$gw_dir/nie-ma/g.lock" gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 1 ] && [ ! -s "$gw_dir/calls" ] && grep -q 'strażnik przyrostu NIE działa' "$gw_dir/mail" && grep -q 'nie-ma/g.lock' "$gw_dir/mail"; then
    ok "growth-guard: pliku blokady nie da sie otworzyc -- rc 1, zero wywolan zfs, alert ze sciezka"
else
    bad "growth-guard: blokada" "rc=$gw_rc" "$(cat "$gw_dir/calls" "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
GW_TMP="$gw_dir/nie-ma-tmp" gw_run on; gw_rc=$?
if [ "$gw_rc" -eq 1 ] && [ ! -s "$gw_dir/calls" ] && grep -q 'nie-ma-tmp' "$gw_dir/mail"; then
    ok "growth-guard: mktemp zawodzi -- rc 1, zero wywolan zfs, alert z TMPDIR"
else
    bad "growth-guard: mktemp" "rc=$gw_rc" "$(cat "$gw_dir/calls" "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
# #A5 (owner 2026-12-16): known causes. A hot pair on the zvol of a running Windows VM is
# checked in the guest (qm guest exec, the event log in the pair's window). Proved and under
# the cap: no mail (D2), a log line and $STATE/known. Over the cap, no answer, zero events,
# a Linux VM, an untrusted or bad file: the alarm as before, with what was checked. qm is a
# stub; its JSON is the shape measured on PVE (exitcode, exited, out-data).
cat > "$gw_dir/bin/qm" <<'QM'
#!/bin/bash
# The defragmentation note (A6) asks a fixed question beside any alarm: kept apart from the causes' queries.
case "$*" in *ScheduledDefrag*) echo "qm $*" >> "$GW_DIR/dfcalls" ;; *) echo "qm $*" >> "$GW_DIR/qmcalls" ;; esac
case "$1" in
    status) echo "status: ${GW_QM_STATUS:-running}" ;;
    config) echo "ostype: ${GW_QM_OS:-win10}"; echo "ide2: none,media=cdrom"
            echo "scsi0: ${GW_QM_STORE:-local-zfs}:vm-105-disk-0,size=32G" ;;
    guest)  [ -n "${GW_QM_NOAGENT:-}" ] && { echo "QEMU guest agent is not running" >&2; exit 255; }
            case "$*" in *ScheduledDefrag*)
                printf '{\n   "exitcode" : 0,\n   "exited" : 1,\n   "out-data" : "%s"\n}\n' "${GW_QM_DEFRAG:-Z}"; exit 0 ;; esac
            case "$*" in *Group-Object*)
                printf '{\n   "exitcode" : 0,\n   "exited" : 1,\n   "out-data" : "EV|System|Microsoft-Windows-WindowsUpdateClient, 19|4\\r\\nEV|Application|Foo, 1|2\\r\\n"\n}\n'; exit 0 ;; esac
            # B28 F1: GW_QM_RAW replaces the whole answer; GW_QM_EXIT the guest's exitcode;
            # GW_QM_RC qm's own exit status.
            # GW_QM_TOERR: the answer goes to stderr, stdout stays empty.
            [ -z "${GW_QM_TOERR:-}" ] || exec 3>&1 1>&2
            if [ -n "${GW_QM_RAW:-}" ]; then printf '%b\n' "$GW_QM_RAW"
            else printf '{\n   "exitcode" : %s,\n   "exited" : 1,\n   "out-data" : "KNOWN=%s\\r\\n"\n}\n' "${GW_QM_EXIT:-0}" "${GW_QM_N:-3}"; fi
            exit "${GW_QM_RC:-0}" ;;
esac
QM
cat > "$gw_dir/bin/pvesm" <<'PV'
#!/bin/bash
echo "pvesm $*" >> "$GW_DIR/qmcalls"
case "$1 $2" in
    "path local-zfs:vm-105-disk-0") echo /dev/zvol/tank/vm-105-disk-0 ;;
    "path other:vm-105-disk-0")     echo /dev/zvol/other/vm-105-disk-0 ;;
    *) exit 1 ;;
esac
PV
chmod +x "$gw_dir/bin/qm" "$gw_dir/bin/pvesm"
cp "$gw_dir/cron/root" "$gw_dir/cron/root.a5"; cp "$gw_dir/ds" "$gw_dir/ds.a5"
{
    echo "# BEGIN zfs-backup-managed"
    echo "21 * * * * $GW_J /r/delsnaps.sh -L v \"tank/vm-105-disk-0\" \"automated_hourly\" -H24"
    echo "22 * * * * $GW_J /r/delsnaps.sh -L x \"tank/d\" \"automated_hourly\" -H24"
    echo "# END zfs-backup-managed"
} > "$gw_dir/cron/root"
printf 'tank/vm-105-disk-0\tlz4\ntank/d\tlz4\n' > "$gw_dir/ds"
printf '# c\nwin-update\twin-event\tSystem|Microsoft-Windows-WindowsUpdateClient|19,43,44\t4096\taktualizacja Windows\n' > "$gw_dir/known.tsv"
gw_a5() {   # [env...] -- one guard run on both datasets; qmcalls fresh
    rm -f "$gw_dir/qmcalls" "$gw_dir/dfcalls"
    ( [ "$#" -eq 0 ] || export "$@"; export ZFS_GROWTH_KNOWN="${GW_KNOWN:-$gw_dir/known.tsv}"; GW_DSS="tank/vm-105-disk-0 tank/d"; gw_data 2000 2000
      # GW_LR=<MiB>: a 4th column, logicalreferenced 10000 MiB, +GW_LR on the last snapshot (#52)
      if [ -n "${GW_LR:-}" ]; then
          awk -F'\t' -v OFS='\t' -v a="$GW_LR" '{ n = $1; sub(/.*@s/, "", n); printf "%s\t%.0f\n", $0, (n + 0 < 5 ? 10000 : 10000 + a) * 1048576 }' "$gw_dir/snaps" > "$gw_dir/snaps4" && mv "$gw_dir/snaps4" "$gw_dir/snaps"
      fi
      gw_run on ${GW_A5_ARGS:-} ); gw_rc=$?
}
gw_a5
if [ "$gw_rc" -eq 1 ] && ! grep -q 'vm-105' "$gw_dir/mail" && grep -q 'tank/d: przyrost 2000 MiB' "$gw_dir/mail" \
   && grep -q 'znana przyczyna, bez alarmu: tank/vm-105-disk-0: przyrost 2000 MiB.*win-update -- aktualizacja Windows, VM 105, 3 zdarzeń' "$gw_dir/out" \
   && grep -q 'tank/vm-105-disk-0.*win-update' "$gw_dir/state/known" \
   && grep -q "qm guest exec 105 --timeout 120 -- powershell.exe .*FromUnixTimeSeconds(14400).*FromUnixTimeSeconds(18000).*Id=19,43,44.*Write-Output ('KNOWN='" "$gw_dir/qmcalls" \
   && ! grep 'guest exec' "$gw_dir/qmcalls" | grep -q '"' \
   && [ "$(grep -c 'guest exec' "$gw_dir/qmcalls")" -eq 1 ]; then
    ok "growth-guard #A5: Windows Update proved in VM 105 within the pair (14400..18000), 2000 MiB under the 4096 cap -- no mail for it, a log line and state/known; tank/d (no VM) still alarms, unchecked"
else
    bad "growth-guard #A5: proved cause" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" "$gw_dir/qmcalls" 2>/dev/null)"
fi
# Owner 2026-12-16: the features of each judged pair of >= MIN MiB go to state/pairs.tsv
# (12 columns), one run sharing one RUN0; the 100 MiB history pairs are under MIN, not logged.
gw_pv="$(awk -F'\t' 'NF == 12 && $2 == "tank/vm-105-disk-0" && $3 == "tank/vm-105-disk-0@s5" && $4 == 14400 && $5 == 18000 && $6 == 2000 * 1048576 && $11 == "znana:win-update" { a = $1 }
    NF == 12 && $2 == "tank/d" && $3 == "tank/d@s5" && $11 == "alarm" && $10 == "-" { b = $1 } END { if (a != "" && a == b && NR == 2) print "ok" }' "$gw_dir/state/pairs.tsv" 2>/dev/null)"
if [ "$gw_pv" = ok ]; then
    ok "growth-guard features: state/pairs.tsv has one line per judged pair >= MIN (the proved one 'znana:win-update', the other 'alarm'), one run id"
else
    bad "growth-guard features: pairs.tsv" "$(cat "$gw_dir/state/pairs.tsv" 2>/dev/null)"
fi
gw_a5_alarm() {   # <case> <text expected in the vm-105 alarm line> [env...]
    local c="$1" t="$2"; shift 2
    gw_a5 "$@"
    if [ "$gw_rc" -eq 1 ] && grep -q "tank/vm-105-disk-0: przyrost 2000 MiB.*\[.*$t" "$gw_dir/mail" && [ ! -s "$gw_dir/state/known" ]; then
        ok "growth-guard #A5: $c -- the alarm goes out, saying: $t"
    else
        bad "growth-guard #A5: $c" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" "$gw_dir/qmcalls" 2>/dev/null)"
    fi
}
printf 'win-update\twin-event\tSystem|Microsoft-Windows-WindowsUpdateClient|19,43,44\t1000\taktualizacja Windows\n' > "$gw_dir/known-cap.tsv"
gw_a5_alarm "proved but over the cap (2000 > 1000 MiB)" 'win-update: TAK (aktualizacja Windows, 3 zdarzeń), ale przyrost ponad pułap 1000 MiB' GW_KNOWN="$gw_dir/known-cap.tsv"
gw_a5_alarm "no event in the window" 'win-update: nie (aktualizacja Windows)' GW_QM_N=0
gw_a5_alarm "agent off (qm rc 255)" 'win-update: brak odpowiedzi z VM 105 (QEMU guest agent is not running' GW_QM_NOAGENT=1
# REV-20261216-B28 F1 (Reviewer): only a completed, successful guest command counts. Each of
# these carries KNOWN=3 somewhere, under the cap -- and each must still alarm.
gw_a5_alarm "guest exitcode 3 with KNOWN=3 in out-data" 'win-update: brak odpowiedzi z VM 105' GW_QM_EXIT=3
gw_a5_alarm "qm exit 1 with a well-formed KNOWN=3 answer" 'win-update: brak odpowiedzi z VM 105' GW_QM_RC=1
gw_a5_alarm "command still running (exited 0)" 'win-update: brak odpowiedzi z VM 105' \
    GW_QM_RAW='{\n   "exitcode" : 0,\n   "exited" : 0,\n   "out-data" : "KNOWN=3\\r\\n"\n}'
gw_a5_alarm "out-data truncated" 'win-update: brak odpowiedzi z VM 105' \
    GW_QM_RAW='{\n   "exitcode" : 0,\n   "exited" : 1,\n   "out-data" : "KNOWN=3\\r\\n",\n   "out-truncated" : 1\n}'
gw_a5_alarm "KNOWN=3 only in err-data" 'win-update: brak odpowiedzi z VM 105' \
    GW_QM_RAW='{\n   "err-data" : "KNOWN=3",\n   "exitcode" : 0,\n   "exited" : 1,\n   "out-data" : "nic\\r\\n"\n}'
gw_a5_alarm "KNOWN=3 behind other output" 'win-update: brak odpowiedzi z VM 105' \
    GW_QM_RAW='{\n   "exitcode" : 0,\n   "exited" : 1,\n   "out-data" : "x KNOWN=3\\r\\n"\n}'
gw_a5_alarm "no JSON at all, KNOWN=3 in a message" 'win-update: brak odpowiedzi z VM 105' GW_QM_RAW='error: KNOWN=3'
# REV-20261216-B28 round 3 (class repeated; design item 9, ruling ACCEPTED 4091f8f4): the
# answer is one complete JSON document read by python3. Each case carries KNOWN=3 and alarms.
gw_nr='win-update: brak odpowiedzi z VM 105'
gw_ok='"exited" : 1,\n   "out-data" : "KNOWN=3\\r\\n"'
gw_a5_alarm "cut-off object, no closing brace (Reviewer's reproduction)" "$gw_nr" \
    GW_QM_RAW='{\n   "exitcode" : 0,\n   "exited" : 1,\n   "out-data" : "KNOWN=3"'
gw_a5_alarm "duplicate exitcode, 3 then 0" "$gw_nr" GW_QM_RAW="{\n   \"exitcode\" : 3,\n   \"exitcode\" : 0,\n   $gw_ok\n}"
gw_a5_alarm "duplicate exited, 0 then 1" "$gw_nr" GW_QM_RAW="{\n   \"exitcode\" : 0,\n   \"exited\" : 0,\n   $gw_ok\n}"
gw_a5_alarm "duplicate key one level down" "$gw_nr" GW_QM_RAW="{\n   \"x\" : {\"a\" : 1, \"a\" : 2},\n   \"exitcode\" : 0,\n   $gw_ok\n}"
gw_a5_alarm "exited true (a bool, not the integer 1)" "$gw_nr" \
    GW_QM_RAW='{\n   "exitcode" : 0,\n   "exited" : true,\n   "out-data" : "KNOWN=3\\r\\n"\n}'
gw_a5_alarm "exitcode the string \"0\"" "$gw_nr" GW_QM_RAW="{\n   \"exitcode\" : \"0\",\n   $gw_ok\n}"
gw_a5_alarm "exitcode 0.0 (a float)" "$gw_nr" GW_QM_RAW="{\n   \"exitcode\" : 0.0,\n   $gw_ok\n}"
gw_a5_alarm "trailing data after the object" "$gw_nr" GW_QM_RAW="{\n   \"exitcode\" : 0,\n   $gw_ok\n}\nx"
gw_a5_alarm "out-truncated true" "$gw_nr" GW_QM_RAW="{\n   \"exitcode\" : 0,\n   \"out-truncated\" : true,\n   $gw_ok\n}"
gw_a5_alarm "a signal field" "$gw_nr" GW_QM_RAW="{\n   \"exitcode\" : 0,\n   \"signal\" : 9,\n   $gw_ok\n}"
gw_a5_alarm "a NUL after the count in out-data" "$gw_nr" \
    GW_QM_RAW='{\n   "exitcode" : 0,\n   "exited" : 1,\n   "out-data" : "KNOWN=3\\u0000"\n}'
gw_a5_alarm "the whole answer on stderr only" "$gw_nr" GW_QM_TOERR=1
mkdir -p "$gw_dir/pybad"
printf '#!/bin/sh\necho 3\nexit 1\n' > "$gw_dir/pybad/python3"; chmod +x "$gw_dir/pybad/python3"
gw_a5_alarm "the parser exits non-zero (after printing 3)" "$gw_nr" GW_PATH_PRE="$gw_dir/pybad"
gw_nopy="$gw_dir/nopy"; mkdir -p "$gw_nopy"
for gw_d in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do
    for gw_f in "$gw_d"/*; do
        case "${gw_f##*/}" in python3*) continue ;; esac
        [ -e "$gw_nopy/${gw_f##*/}" ] || ln -s "$gw_f" "$gw_nopy/${gw_f##*/}" 2>/dev/null
    done
done
if PATH="$gw_nopy" command -v python3 >/dev/null 2>&1; then
    bad "growth-guard #A5: no python3" "setup: python3 still on the reduced PATH"
else
    gw_a5_alarm "no python3 on the host" "$gw_nr" GW_PATH="$gw_nopy"
fi
# Control: *-truncated false and the integer 0 are allowed (the ruling's typed values).
gw_a5 GW_QM_RAW='{\n   "err-truncated" : false,\n   "exitcode" : 0,\n   "exited" : 1,\n   "out-data" : "KNOWN=7\\r\\n",\n   "out-truncated" : 0\n}'
if [ "$gw_rc" -eq 1 ] && ! grep -q 'vm-105' "$gw_dir/mail" && grep -q 'win-update -- aktualizacja Windows, VM 105, 7 zdarzeń' "$gw_dir/out"; then
    ok "growth-guard #A5: control -- out-truncated 0 and err-truncated false still prove the cause"
else
    bad "growth-guard #A5: truncated-false control" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
# Control: the same raw path with the shape measured on a Windows 11 guest proves the cause.
gw_a5 GW_QM_RAW='{\n   "exitcode" : 0,\n   "exited" : 1,\n   "out-data" : "KNOWN=615\\r\\n"\n}'
if [ "$gw_rc" -eq 1 ] && ! grep -q 'vm-105' "$gw_dir/mail" && grep -q 'win-update -- aktualizacja Windows, VM 105, 615 zdarzeń' "$gw_dir/out"; then
    ok "growth-guard #A5: control -- the measured answer shape (KNOWN=615) still proves the cause"
else
    bad "growth-guard #A5: raw control" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
gw_a5_alarm "a Linux VM" 'VM 105 to nie Windows (ostype l26)' GW_QM_OS=l26
gw_a5_alarm "the VM is not running here" 'VM 105 nie działa na tym hoście' GW_QM_STATUS=stopped
gw_a5_alarm "no file" 'brak pliku' GW_KNOWN="$gw_dir/nie-ma.tsv"
# A namesake: VM 105 here has its own vm-105-disk-0 on another storage (a collector holding
# the replica of a source's VM 105) -- nothing is asked of that VM.
gw_a5_alarm "a namesake zvol, not this VM's disk" 'tank/vm-105-disk-0 to nie dysk VM 105 na tym hoście' GW_QM_STORE=other
if ! grep -q 'guest exec' "$gw_dir/qmcalls" 2>/dev/null && [ ! -e "$gw_dir/dfcalls" ]; then ok "growth-guard #A5: a namesake runs nothing in that VM"
else bad "growth-guard #A5: namesake ran in the guest" "$(cat "$gw_dir/qmcalls")"; fi
printf 'win-update\twin-event\tSystem|x;rm -rf /|19\t4096\tx\n' > "$gw_dir/known-bad.tsv"
gw_a5_alarm "a line with a shell character" "zła linia 'win-update'" GW_KNOWN="$gw_dir/known-bad.tsv"
if ! grep -q 'guest exec' "$gw_dir/qmcalls" 2>/dev/null; then ok "growth-guard #A5: a bad line runs nothing in the guest"
else bad "growth-guard #A5: bad line ran" "$(cat "$gw_dir/qmcalls")"; fi
# REV-20261223-B43 F1: a cap or a share with a leading zero is a bad line. $(( )) broke off the loop
# over the datasets on 0900 (this pair's alarm lost) and read 0100 as 64.
for gw_n in "0900|-" "4096|040"; do
    printf 'win-update\twin-event\tSystem|P|19\t%s\tx\t%s\n' "${gw_n%|*}" "${gw_n#*|}" > "$gw_dir/known-zero.tsv"
    gw_a5_alarm "a cap|min-new with a leading zero ($gw_n)" "zła linia 'win-update'" GW_KNOWN="$gw_dir/known-zero.tsv"
done
chmod g+w "$gw_dir/known.tsv"
gw_a5_alarm "a group-writable file" 'nie ufam'
chmod g-w "$gw_dir/known.tsv"
GW_A5_ARGS=--plan gw_a5
if [ ! -s "$gw_dir/mail" ] && grep -q 'tank/vm-105-disk-0: przyrost 2000 MiB.*-- znana przyczyna: win-update' "$gw_dir/out" \
   && grep -q 'tank/d: przyrost 2000 MiB.*-- ALARM' "$gw_dir/out" && [ ! -e "$gw_dir/state/pairs.tsv" ]; then
    ok "growth-guard #A5: --plan shows the proved cause for the VM pair and the ALARM for the other, no mail"
else
    bad "growth-guard #A5: --plan" "$(cat "$gw_dir/out" "$gw_dir/mail" 2>/dev/null)"
fi
# #A5, owner 2026-12-16: "rekord do bazy dopisywany czasownikiem" -- add works at once on this
# host (the local file), prints the line to report for the repository; remove takes a local
# entry only; diagnose changes nothing. GW_LOCAL is the local file (conf dir: trusted).
GW_LOCAL="$gw_dir/conf/growth-known.local.tsv"; rm -f "$GW_LOCAL"
gw_v() {   # <args...> -> rc in gw_rc, output in $gw_dir/out
    rm -f "$gw_dir/qmcalls" "$gw_dir/dfcalls"
    ( export ZFS_GROWTH_KNOWN="${GW_KNOWN:-$gw_dir/known.tsv}" ZFS_GROWTH_KNOWN_LOCAL="$GW_LOCAL"; gw_run on "$@" ); gw_rc=$?
}
gw_v --known-add defender-def --event='Microsoft-Windows-Windows Defender/Operational|Microsoft-Windows-Windows Defender|2000' --cap=2048 --why='definicje Defendera'
gw_dd="$(date -d '+30 days' +%F)"
gw_rep="$(printf 'defender-def\twin-event\tMicrosoft-Windows-Windows Defender/Operational|Microsoft-Windows-Windows Defender|2000\t2048\tdefinicje Defendera\t-')"
if [ "$gw_rc" -eq 0 ] && grep -qxF "$gw_rep	$gw_dd" "$GW_LOCAL" \
   && grep -q "ZGŁOSZENIE do repo" "$gw_dir/out" && grep -q "ważny do $gw_dd" "$gw_dir/out" && grep -qxF "$gw_rep" "$gw_dir/out" \
   && [ "$(stat -c %a "$GW_LOCAL")" = 644 ] && [ ! -s "$gw_dir/mail" ] && [ ! -e "$gw_dir/calls" ]; then
    ok "growth-guard #A5 verb: --known-add writes the local file (0644) with the default expiry (+30 days, owner 2026-12-16) and prints the line to report, without the expiry; no zfs, no mail"
else
    bad "growth-guard #A5 verb: add" "rc=$gw_rc" "$(cat "$gw_dir/out" "$GW_LOCAL" 2>/dev/null)"
fi
cp "$GW_LOCAL" "$gw_dir/local.before"
gw_v --known-add win-update --event='System|X|1' --cap=1 --why=x
gw_rc1=$gw_rc; gw_o1="$(cat "$gw_dir/out")"
gw_v --known-add zly --event='System|x;rm -rf /|19' --cap=1 --why=x
gw_rc2=$gw_rc; gw_o2="$(cat "$gw_dir/out")"
gw_v --known-add bez-pulapu --event='System|X|1' --why=x
gw_rc3=$gw_rc
gw_v --known-add zly-pct --event='System|X|1' --cap=1 --why=x --min-new=101; gw_rc4=$gw_rc
gw_v --known-add stary --event='System|X|1' --cap=1 --why=x --expires=2020-01-01; gw_rc5=$gw_rc; gw_o5="$(cat "$gw_dir/out")"
gw_v --known-add zla-data --event='System|X|1' --cap=1 --why=x --expires=2026-02-30; gw_rc6=$gw_rc
if [ "$gw_rc1" -eq 1 ] && printf '%s' "$gw_o1" | grep -q "wpis 'win-update' już jest" && [ "$gw_rc2" -eq 2 ] && printf '%s' "$gw_o2" | grep -q 'zły wpis' \
   && [ "$gw_rc3" -eq 2 ] && [ "$gw_rc4" -eq 2 ] && [ "$gw_rc5" -eq 2 ] && printf '%s' "$gw_o5" | grep -q 'już minęło' && [ "$gw_rc6" -eq 2 ] \
   && cmp -s "$GW_LOCAL" "$gw_dir/local.before"; then
    ok "growth-guard #A5 verb: an id the repository already has (rc 1), a shell character, a missing cap, --min-new=101, a past or impossible --expires (rc 2) -- refused, the local file unchanged"
else
    bad "growth-guard #A5 verb: refusals" "rc=$gw_rc1/$gw_rc2/$gw_rc3/$gw_rc4/$gw_rc5/$gw_rc6" "$gw_o1" "$gw_o2" "$gw_o5"
fi
gw_v --known-list
if [ "$gw_rc" -eq 0 ] && grep -q "^repo	win-update	win-event	" "$gw_dir/out" && grep -q "^lokalny	defender-def	win-event	" "$gw_dir/out"; then
    ok "growth-guard #A5 verb: --known-list shows both files with their source"
else
    bad "growth-guard #A5 verb: list" "$(cat "$gw_dir/out")"
fi
# The guard uses the local entry at once: the repository cause is over its cap (1000 MiB), the
# local one (2048) is not -- no mail, the log says it was the local entry.
( export GW_KNOWN="$gw_dir/known-cap.tsv"; ZFS_GROWTH_KNOWN_LOCAL="$GW_LOCAL"; export ZFS_GROWTH_KNOWN_LOCAL; gw_a5 )
if ! grep -q 'vm-105' "$gw_dir/mail" 2>/dev/null && grep -q 'znana przyczyna, bez alarmu: tank/vm-105-disk-0.*defender-def -- definicje Defendera, VM 105, 3 zdarzeń.*wpis lokalny' "$gw_dir/out"; then
    ok "growth-guard #A5 verb: a cause added on this host silences the next run at once (repository cause over its cap, local one under)"
else
    bad "growth-guard #A5 verb: local entry used" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
GW_DSS="tank/vm-105-disk-0 tank/d"; gw_data 2000 2000; unset GW_DSS
gw_v --diagnose tank/vm-105-disk-0@s5
if [ "$gw_rc" -eq 0 ] && grep -q '^para: tank/vm-105-disk-0@s4 -> tank/vm-105-disk-0@s5$' "$gw_dir/out" && grep -q 'przyrost: 2000 MiB' "$gw_dir/out" \
   && grep -q '^  win-update (repo, aktualizacja Windows): 3 zdarzeń -- POTWIERDZONA, przyrost poniżej pułapu 4096 MiB' "$gw_dir/out" \
   && grep -q "^  defender-def (lokalny, definicje Defendera, ważny do $gw_dd): 3 zdarzeń -- POTWIERDZONA" "$gw_dir/out" \
   && grep -q 'nowe dane: nie zmierzone' "$gw_dir/out" \
   && grep -qF '  System|Microsoft-Windows-WindowsUpdateClient, 19|4' "$gw_dir/out" && grep -qF '  Application|Foo, 1|2' "$gw_dir/out" \
   && grep -q 'FromUnixTimeSeconds(14400).*FromUnixTimeSeconds(18000).*Group-Object' "$gw_dir/qmcalls" \
   && [ ! -s "$gw_dir/mail" ] && [ ! -e "$gw_dir/state/known" ]; then
    ok "growth-guard #A5 verb: --diagnose -- the pair, its window and size, each cause with its verdict, the guest's events grouped; no mail, no state"
else
    bad "growth-guard #A5 verb: diagnose" "rc=$gw_rc" "$(cat "$gw_dir/out" "$gw_dir/qmcalls" 2>/dev/null)"
fi
gw_v --diagnose tank/d@s5
if [ "$gw_rc" -eq 1 ] && grep -q 'tank/d to nie zvol VM' "$gw_dir/out" && ! grep -q 'guest exec' "$gw_dir/qmcalls" 2>/dev/null; then
    ok "growth-guard #A5 verb: --diagnose on a dataset that is no VM disk says so (rc 1), asks no guest"
else
    bad "growth-guard #A5 verb: diagnose non-VM" "rc=$gw_rc" "$(cat "$gw_dir/out")"
fi
gw_v --known-remove win-update; gw_rc1=$gw_rc; gw_o1="$(cat "$gw_dir/out")"
gw_v --known-remove nie-ma; gw_rc2=$gw_rc
gw_v --known-remove defender-def
if [ "$gw_rc1" -eq 1 ] && printf '%s' "$gw_o1" | grep -q 'usuwa się go wydaniem' && [ "$gw_rc2" -eq 1 ] && [ "$gw_rc" -eq 0 ] \
   && ! grep -q defender-def "$GW_LOCAL" && grep -q '^# growth-known.local.tsv' "$GW_LOCAL"; then
    ok "growth-guard #A5 verb: --known-remove takes a local entry; a repository one is refused (a release removes it), an unknown one too"
else
    bad "growth-guard #A5 verb: remove" "rc=$gw_rc1/$gw_rc2/$gw_rc" "$gw_o1" "$(cat "$gw_dir/out" "$GW_LOCAL" 2>/dev/null)"
fi
# REV-20261217-B31 (owner 2026-12-17) 1: a named SQL Server instance logs as MSSQL$<instance>.
# "$" is allowed in the provider and reaches PowerShell inside single quotes; a quote is not.
printf 'win-update\twin-event\tSystem|Microsoft-Windows-WindowsUpdateClient|19,43,44\t1000\taktualizacja Windows\n' > "$gw_dir/known-b31.tsv"
rm -f "$GW_LOCAL"
GW_KNOWN="$gw_dir/known-b31.tsv" gw_v --known-add sql-insertgt --event='Application|MSSQL$INSERTGT|18264' --cap=8192 --why='kopia SQL'
gw_rc1=$gw_rc
GW_KNOWN="$gw_dir/known-b31.tsv" gw_v --known-add sql-cudzyslow --event="Application|MSSQL'X|18264" --cap=8192 --why='x'
gw_rc2=$gw_rc
gw_a5 GW_KNOWN="$gw_dir/known-b31.tsv"
if [ "$gw_rc1" -eq 0 ] && [ "$gw_rc2" -eq 2 ] && grep -qF "$(printf 'sql-insertgt\twin-event\tApplication|MSSQL$INSERTGT|18264\t8192')" "$GW_LOCAL" \
   && ! grep -q sql-cudzyslow "$GW_LOCAL" && ! grep -q 'vm-105' "$gw_dir/mail" \
   && grep -q 'znana przyczyna, bez alarmu: tank/vm-105-disk-0.*sql-insertgt -- kopia SQL, VM 105, 3 zdarzeń' "$gw_dir/out" \
   && grep -qF "LogName='Application';ProviderName='MSSQL\$INSERTGT';Id=18264;" "$gw_dir/qmcalls" \
   && ! grep 'guest exec' "$gw_dir/qmcalls" | grep -q '"'; then
    ok "growth-guard B31: provider MSSQL\$INSERTGT accepted and passed single-quoted to the guest (proved, no mail); a quote in the provider refused (rc 2)"
else
    bad "growth-guard B31: \$ in the provider" "rc=$gw_rc1/$gw_rc2/$gw_rc" "$(cat "$GW_LOCAL" "$gw_dir/mail" "$gw_dir/out" "$gw_dir/qmcalls" 2>/dev/null)"
fi
# B31 2: dataset-hours, a LOCAL entry for one dataset of this host: a pair lying wholly inside
# the hours (local time) under the cap proves the cause; no guest is asked. The hot pair of
# gw_data is 14400..18000 (epoch): its hours are taken in the suite's own time zone.
gw_h0="$(date -d @14400 +%H)"; gw_h1="$(printf '%02d' $((10#$gw_h0 + 1)))"
if [ "$gw_h0" = 00 ]; then gw_hx="$gw_h1-24"; else gw_hx="00-$gw_h0"; fi
rm -f "$GW_LOCAL"
gw_v --known-add ct-noc --dataset=tank/d --hours="$gw_h0-$gw_h1" --cap=3000 --why='nocne archiwa'
gw_rc1=$gw_rc; gw_o1="$(cat "$gw_dir/out")"
cp "$GW_LOCAL" "$gw_dir/local.before"
gw_v --known-add b31-nie-ma --dataset=tank/nie-ma --hours=02-04 --cap=1 --why=x; gw_rc2=$gw_rc; gw_o2="$(cat "$gw_dir/out")"
gw_v --known-add b31-odwrot --dataset=tank/d --hours=04-02 --cap=1 --why=x; gw_rc3=$gw_rc
gw_v --known-add b31-bez-godzin --dataset=tank/d --cap=1 --why=x; gw_rc4=$gw_rc
gw_v --known-add b31-oba --event='System|X|1' --dataset=tank/d --hours=02-04 --cap=1 --why=x; gw_rc5=$gw_rc
if [ "$gw_rc1" -eq 0 ] && grep -qxF "$(printf 'ct-noc\tdataset-hours\ttank/d|%s\t3000\tnocne archiwa\t-\t%s' "$gw_h0-$gw_h1" "$gw_dd")" "$GW_LOCAL" \
   && printf '%s' "$gw_o1" | grep -q 'wpis tylko lokalny' && ! printf '%s' "$gw_o1" | grep -q 'ZGŁOSZENIE' \
   && [ "$gw_rc2" -eq 2 ] && printf '%s' "$gw_o2" | grep -q 'nie ma datasetu tank/nie-ma' \
   && [ "$gw_rc3" -eq 2 ] && [ "$gw_rc4" -eq 2 ] && [ "$gw_rc5" -eq 2 ] && cmp -s "$GW_LOCAL" "$gw_dir/local.before"; then
    ok "growth-guard B31: --dataset --hours adds a local entry (no line to report); a missing dataset, start >= end, hours missing, --event with --dataset -- refused, file unchanged"
else
    bad "growth-guard B31: dataset-hours add" "rc=$gw_rc1/$gw_rc2/$gw_rc3/$gw_rc4/$gw_rc5" "$gw_o1" "$gw_o2" "$(cat "$GW_LOCAL" 2>/dev/null)"
fi
# gw_data gives every dataset the same GUIDs (7000+i) and tank/d is judged first: its end GUID,
# once proved, is in seen, so the VM pair (same GUID) is skipped -- the stub's, not ZFS's, way.
gw_a5 GW_KNOWN="$gw_dir/known-b31.tsv"
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] \
   && grep -q "znana przyczyna, bez alarmu: tank/d: przyrost 2000 MiB.*ct-noc -- nocne archiwa, para w godzinach $gw_h0-$gw_h1, przyrost poniżej pułapu 3000 MiB, wpis lokalny" "$gw_dir/out" \
   && awk -F'\t' '$2 == "tank/d" && $11 == "znana:ct-noc" { f = 1 } END { exit !f }' "$gw_dir/state/pairs.tsv" \
   && grep -q 'tank/d.*ct-noc' "$gw_dir/state/known"; then
    ok "growth-guard B31: dataset-hours -- tank/d's pair inside $gw_h0-$gw_h1 under 3000 MiB: no mail, a log line, 'znana:ct-noc' in pairs.tsv and state/known"
else
    bad "growth-guard B31: dataset-hours proved" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" "$gw_dir/state/pairs.tsv" 2>/dev/null)"
fi
printf 'ct-noc\tdataset-hours\ttank/d|%s\t1500\tnocne archiwa\t-\t%s\n' "$gw_h0-$gw_h1" "$gw_dd" > "$GW_LOCAL"
gw_a5 GW_KNOWN="$gw_dir/known-b31.tsv"
gw_m1="$(cat "$gw_dir/mail" 2>/dev/null)"
printf 'ct-noc\tdataset-hours\ttank/d|%s\t3000\tnocne archiwa\t-\t%s\n' "$gw_hx" "$gw_dd" > "$GW_LOCAL"
gw_a5 GW_KNOWN="$gw_dir/known-b31.tsv"
gw_m2="$(cat "$gw_dir/mail" 2>/dev/null)"
printf 'ct-noc\tdataset-hours\ttank/d|%s\t3000\tnocne archiwa\n' "$gw_h0-$gw_h1" > "$gw_dir/known-b31r.tsv"
rm -f "$GW_LOCAL"
gw_a5 GW_KNOWN="$gw_dir/known-b31r.tsv"
gw_m3="$(cat "$gw_dir/mail" 2>/dev/null)"
if printf '%s' "$gw_m1" | grep -q "tank/d: przyrost 2000 MiB.*ct-noc: para w godzinach $gw_h0-$gw_h1 (nocne archiwa), ale przyrost ponad pułap 1500 MiB" \
   && printf '%s' "$gw_m2" | grep -q "tank/d: przyrost 2000 MiB.*ct-noc: para [0-9:]*\.\.[0-9:]* poza godzinami $gw_hx" \
   && printf '%s' "$gw_m3" | grep -q 'tank/d: przyrost 2000 MiB' && printf '%s' "$gw_m3" | grep -q "zła linia 'ct-noc'"; then
    ok "growth-guard B31: dataset-hours alarms over its cap, outside its hours, and as a repository line (bad: local only)"
else
    bad "growth-guard B31: dataset-hours alarms" "$gw_m1" "$gw_m2" "$gw_m3"
fi
# B31 round 2, Reviewer F1: seconds count. The pair h0:00:59..h1:00:59 ends past h1 -- alarm.
# An end at exactly 24:00 (next day 00:00:00) is inside "23-24"; 23:30..00:30 crosses midnight.
printf 'ct-noc\tdataset-hours\ttank/d|%s\t3000\tnocne archiwa\t-\t%s\n' "$gw_h0-$gw_h1" "$gw_dd" > "$GW_LOCAL"
gw_a5 GW_KNOWN="$gw_dir/known-b31.tsv" GW_TOFF=59
gw_m1="$(cat "$gw_dir/mail" 2>/dev/null)"
printf 'ct-noc\tdataset-hours\ttank/d|23-24\t3000\tnocne archiwa\t-\t%s\n' "$gw_dd" > "$GW_LOCAL"
gw_a5 GW_KNOWN="$gw_dir/known-b31.tsv" GW_TOFF=$(( $(date -d "$(date -d yesterday +%F) 23:00:00" +%s) - 14400 ))
gw_rc2=$gw_rc; gw_m2="$(cat "$gw_dir/mail" 2>/dev/null)"; gw_o2="$(cat "$gw_dir/out")"
gw_a5 GW_KNOWN="$gw_dir/known-b31.tsv" GW_TOFF=$(( $(date -d "$(date -d yesterday +%F) 23:30:00" +%s) - 14400 ))
gw_m3="$(cat "$gw_dir/mail" 2>/dev/null)"
if printf '%s' "$gw_m1" | grep -q "tank/d: przyrost 2000 MiB.*ct-noc: para $gw_h0:00:59\.\.$gw_h1:00:59 poza godzinami $gw_h0-$gw_h1" \
   && [ "$gw_rc2" -eq 0 ] && ! printf '%s' "$gw_m2" | grep -q 'tank/d:' && printf '%s' "$gw_o2" | grep -q 'znana przyczyna, bez alarmu: tank/d: .*ct-noc' \
   && printf '%s' "$gw_m3" | grep -q 'tank/d: przyrost 2000 MiB.*ct-noc: para 23:30:00\.\.00:30:00 poza godzinami 23-24'; then
    ok "growth-guard B31 F1: an end 59 s past the window alarms; an end at exactly 24:00 is inside 23-24; a pair across midnight alarms"
else
    bad "growth-guard B31 F1: window seconds" "rc2=$gw_rc2" "$gw_m1" "$gw_m2" "$gw_o2" "$gw_m3"
fi
# B31 round 2, Reviewer F2: an hours entry always ends. Without its expiry (6 fields) or with
# "-" it is a bad line on load, not only on add: the pair alarms and the mail names the line.
printf 'ct-noc\tdataset-hours\ttank/d|%s\t3000\tnocne archiwa\t-\n' "$gw_h0-$gw_h1" > "$GW_LOCAL"
gw_a5 GW_KNOWN="$gw_dir/known-b31.tsv"
gw_m1="$(cat "$gw_dir/mail" 2>/dev/null)"
printf 'ct-noc\tdataset-hours\ttank/d|%s\t3000\tnocne archiwa\t-\t-\n' "$gw_h0-$gw_h1" > "$GW_LOCAL"
gw_a5 GW_KNOWN="$gw_dir/known-b31.tsv"
gw_m2="$(cat "$gw_dir/mail" 2>/dev/null)"
if printf '%s' "$gw_m1" | grep -q "tank/d: przyrost 2000 MiB.*zła linia 'ct-noc'" \
   && printf '%s' "$gw_m2" | grep -q "tank/d: przyrost 2000 MiB.*zła linia 'ct-noc'"; then
    ok "growth-guard B31 F2: a local hours entry without an expiry (missing or '-') is a bad line on load -- the pair alarms, the mail names it"
else
    bad "growth-guard B31 F2: hours entry without expiry" "$gw_m1" "$gw_m2"
fi
# B31 3: --diagnose prints each value once ("2000 MiB", not "2000 MiB2097152000"), judges the
# dataset-hours entries of a dataset that is no VM disk (rc 0 with one), and names the largest
# pair of the last 8 days in pairs.tsv.
printf 'ct-noc\tdataset-hours\ttank/d|%s\t3000\tnocne archiwa\t-\t%s\n' "$gw_h0-$gw_h1" "$gw_dd" > "$GW_LOCAL"
GW_DSS="tank/vm-105-disk-0 tank/d"; gw_data 2000 2000; unset GW_DSS
GW_KNOWN="$gw_dir/known-b31.tsv" gw_v --diagnose tank/d@s5
gw_rc1=$gw_rc; gw_o1="$(cat "$gw_dir/out")"
GW_KNOWN="$gw_dir/known-b31.tsv" gw_v --diagnose tank/vm-105-disk-0@s5
gw_o2="$(cat "$gw_dir/out")"
gw_T=$(( $(date +%s) - 20000 ))
gw_a5 GW_KNOWN="$gw_dir/known-b31.tsv" GW_TOFF=$gw_T
GW_KEEP_STATE=1 GW_KNOWN="$gw_dir/known-b31.tsv" gw_v --diagnose tank/d@s5
gw_o3="$(cat "$gw_dir/out")"
if [ "$gw_rc1" -eq 0 ] && printf '%s' "$gw_o1" | grep -q 'przyrost: 2000 MiB; nowe dane: nie zmierzone$' \
   && printf '%s' "$gw_o1" | grep -q "^  ct-noc (lokalny, nocne archiwa, ważny do $gw_dd): POTWIERDZONA, para w godzinach $gw_h0-$gw_h1, przyrost poniżej pułapu 3000 MiB -- bez alarmu" \
   && printf '%s' "$gw_o1" | grep -q 'tank/d to nie zvol VM' && printf '%s' "$gw_o1" | grep -q 'brak par od min_mib' \
   && printf '%s' "$gw_o2" | grep -q 'przyrost: 2000 MiB; nowe dane: nie zmierzone$' && ! printf '%s' "$gw_o2" | grep -q 'ct-noc' \
   && printf '%s' "$gw_o3" | grep -q "największa para z ostatnich 8 dni (pairs.tsv): 2000 MiB, $(date -d "@$((gw_T + 14400))" '+%F %H:%M')\.\.$(date -d "@$((gw_T + 18000))" '+%H:%M')"; then
    ok "growth-guard B31: --diagnose prints each value once, judges the dataset-hours entry of a non-VM dataset (rc 0), and names the largest pair of 8 days"
else
    bad "growth-guard B31: diagnose" "rc=$gw_rc1" "$gw_o1" "$gw_o2" "$gw_o3"
fi
# B32 (#S4, a production host): a pair over 2^31 bytes. mawk printed the largest pair as
# 5.71401e+09, $(( )) failed, and the verb fell through into a --plan run ("Brak naszych
# datasetów"). 6000 MiB = 6291456000 bytes.
gw_T=$(( $(date +%s) - 20000 ))
( export GW_TOFF=$gw_T ZFS_GROWTH_KNOWN="$gw_dir/known-b31.tsv"; GW_DSS="tank/vm-105-disk-0 tank/d"; gw_data 6000 6000; gw_run on ) > /dev/null 2>&1
GW_KEEP_STATE=1 GW_KNOWN="$gw_dir/known-b31.tsv" gw_v --diagnose tank/d@s5
gw_o1="$(cat "$gw_dir/out")"
if [ "$gw_rc" -eq 0 ] && awk -F'\t' '$2 == "tank/d" && $6 == 6291456000 { f = 1 } END { exit !f }' "$gw_dir/state/pairs.tsv" \
   && printf '%s' "$gw_o1" | grep -q 'przyrost: 6000 MiB; nowe dane: nie zmierzone$' \
   && printf '%s' "$gw_o1" | grep -q "największa para z ostatnich 8 dni (pairs.tsv): 6000 MiB, $(date -d "@$((gw_T + 14400))" '+%F %H:%M')" \
   && ! printf '%s' "$gw_o1" | grep -q -e 'syntax error' -e 'e+0' -e 'Brak naszych' -e ' -- w porządku' -e ' -- ALARM'; then
    ok "growth-guard B32: --diagnose of a pair over 2^31 bytes -- 6000 MiB printed whole (printf %.0f), rc 0, no fall-through into a --plan run"
else
    bad "growth-guard B32: diagnose over 2^31" "rc=$gw_rc" "$gw_o1" "$(cat "$gw_dir/state/pairs.tsv" 2>/dev/null)"
fi
rm -f "$GW_LOCAL"
# The shipped file (Owner 2026-12-16, after the measurement on a Windows 11 guest: Store and
# Defender installs several times a day): every line loads, and win-update has a floor of 40 %
# new data, so it never proves a cause on the events alone.
rm -f "$GW_LOCAL"
GW_KNOWN="$HS/growth-known.tsv" gw_v --known-list
if [ "$gw_rc" -eq 0 ] && ! grep -q 'UWAGA' "$gw_dir/out" \
   && grep -qxF "$(printf 'repo\twin-update\twin-update-kb\t855e8a7c-ecb4-4ca3-b045-1dfa50104289|KB2267602,KB890830,KB4052623\t4096\taktualizacja Windows (instalacja KB)\t40\t-')" "$gw_dir/out" \
   && grep -qxF "$(printf 'repo\tedge-update\twin-dir\t%s\t6144\taktualizacja Microsoft Edge (nowy katalog wersji)\t-\t-' 'C:\Program Files (x86)\Microsoft\Edge*\Application\*.*.*.*')" "$gw_dir/out"; then
    ok "growth-known.tsv as shipped: every line valid, win-update is the KB check (Store and three small KBs out) and needs at least 40% new data; edge-update (#260) is the Edge version directory, cap 6144 MiB, no floor"
else
    bad "growth-known.tsv as shipped" "rc=$gw_rc" "$(cat "$gw_dir/out")"
fi
# REV-20261216-B29: win-update-kb asks the guest for event 19 with a KB in its title, minus the
# listed services and KBs; the lists reach PowerShell as single-quoted arrays, "-" as @().
printf 'kb\twin-update-kb\t855e8a7c-ecb4-4ca3-b045-1dfa50104289|KB2267602,KB890830\t4096\taktualizacja KB\n' > "$gw_dir/known-kb.tsv"
gw_a5 GW_KNOWN="$gw_dir/known-kb.tsv"
if [ "$gw_rc" -eq 1 ] && ! grep -q 'vm-105' "$gw_dir/mail" && grep -q 'znana przyczyna, bez alarmu: tank/vm-105-disk-0.*kb -- aktualizacja KB, VM 105, 3 zdarzeń' "$gw_dir/out" \
   && grep -q "\$xs=@('855e8a7c-ecb4-4ca3-b045-1dfa50104289');\$xk=@('KB2267602','KB890830');.*ProviderName='Microsoft-Windows-WindowsUpdateClient';Id=19;.*Properties\[0\].*'KB\[0-9\]+'.*\$xk -notcontains \$k -and \$xs -notcontains (\[string\]\$_.Properties\[3\].Value)" "$gw_dir/qmcalls" \
   && ! grep 'guest exec' "$gw_dir/qmcalls" | grep -q '"'; then
    ok "growth-guard #A5 win-update-kb: event 19 with a KB, Store service and listed KBs out (single-quoted arrays, no double quote) -- proved, no mail"
else
    bad "growth-guard #A5 win-update-kb" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" "$gw_dir/qmcalls" 2>/dev/null)"
fi
printf 'kb\twin-update-kb\t-|-\t4096\taktualizacja KB\n' > "$gw_dir/known-kb0.tsv"
gw_a5 GW_KNOWN="$gw_dir/known-kb0.tsv"
if [ "$gw_rc" -eq 1 ] && grep -q "\$xs=@();\$xk=@();" "$gw_dir/qmcalls"; then
    ok "growth-guard #A5 win-update-kb: '-|-' lists nothing out (@() both)"
else
    bad "growth-guard #A5 win-update-kb -|-" "$(cat "$gw_dir/qmcalls" 2>/dev/null)"
fi
printf "kb\twin-update-kb\t-|KB1');Remove-Item x;('\t4096\taktualizacja KB\n" > "$gw_dir/known-kbbad.tsv"
gw_a5_alarm "win-update-kb with a quote in the KB list" "zła linia 'kb'" GW_KNOWN="$gw_dir/known-kbbad.tsv"
if [ ! -s "$gw_dir/qmcalls" ] || ! grep -q 'Remove-Item' "$gw_dir/qmcalls"; then
    ok "growth-guard #A5 win-update-kb: the bad line never reaches the guest"
else
    bad "growth-guard #A5 win-update-kb: bad line reached the guest" "$(cat "$gw_dir/qmcalls")"
fi
printf 'kb\twin-update-kb\tSystem|Microsoft-Windows-WindowsUpdateClient|19\t4096\taktualizacja KB\n' > "$gw_dir/known-kbx.tsv"
gw_a5_alarm "win-update-kb with a win-event argument" "zła linia 'kb'" GW_KNOWN="$gw_dir/known-kbx.tsv"
# #260 (owner 2026-12-21): win-dir asks the guest for DIRECTORIES the path matches, created in
# the pair's window (an Edge update creates Edge\Application\<version>); the path reaches
# PowerShell as one single-quoted string, wildcards "*" and "?" only.
gw_edge='C:\Program Files (x86)\Microsoft\Edge*\Application\*.*.*.*'
printf '%s\t%s\t%s\t%s\t%s\n' edge win-dir "$gw_edge" 6144 'aktualizacja Edge' > "$gw_dir/known-dir.tsv"
gw_a5 GW_KNOWN="$gw_dir/known-dir.tsv"
if [ "$gw_rc" -eq 1 ] && ! grep -q 'vm-105' "$gw_dir/mail" \
   && grep -q 'znana przyczyna, bez alarmu: tank/vm-105-disk-0.*edge -- aktualizacja Edge, VM 105, 3 nowych katalogów w oknie pary' "$gw_dir/out" \
   && grep -qF "FromUnixTimeSeconds(14400)" "$gw_dir/qmcalls" && grep -qF "FromUnixTimeSeconds(18000)" "$gw_dir/qmcalls" \
   && grep -qF "\$n=@(Get-Item -Path '$gw_edge' -Force -ErrorAction SilentlyContinue | Where-Object { \$_.PSIsContainer -and \$_.CreationTimeUtc -ge \$s.ToUniversalTime() -and \$_.CreationTimeUtc -le \$e.ToUniversalTime() }).Count;Write-Output ('KNOWN='+\$n)" "$gw_dir/qmcalls" \
   && ! grep 'guest exec' "$gw_dir/qmcalls" | grep -q '"'; then
    ok "growth-guard #260 win-dir: a directory matching the Edge path created in the window (single-quoted path, UTC, directories only) -- proved, no mail"
else
    bad "growth-guard #260 win-dir" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" "$gw_dir/qmcalls" 2>/dev/null)"
fi
gw_a5_alarm "win-dir, no new directory in the window" 'edge: nie (aktualizacja Edge)' GW_KNOWN="$gw_dir/known-dir.tsv" GW_QM_N=0
printf '%s\t%s\t%s\t%s\t%s\n' edge win-dir "$gw_edge" 1000 'aktualizacja Edge' > "$gw_dir/known-dircap.tsv"
gw_a5_alarm "win-dir proved but over the cap (2000 > 1000 MiB)" 'edge: TAK (aktualizacja Edge, 3 nowych katalogów), ale przyrost ponad pułap 1000 MiB' GW_KNOWN="$gw_dir/known-dircap.tsv"
gw_n=0
for gw_p in "C:\\x');Remove-Item y;('" 'C:\a$b' 'C:\a[1]' 'Program Files\Microsoft' 'C:\a`b' 'C:\a;b' 'C:/Program Files' 'C:\'; do
    gw_n=$((gw_n + 1))
    printf '%s\t%s\t%s\t%s\t%s\n' edge win-dir "$gw_p" 6144 'aktualizacja Edge' > "$gw_dir/known-dirbad$gw_n.tsv"
    gw_a5_alarm "win-dir with a bad path ($gw_p)" "zła linia 'edge'" GW_KNOWN="$gw_dir/known-dirbad$gw_n.tsv"
    if [ ! -s "$gw_dir/qmcalls" ] || ! grep -q 'guest exec' "$gw_dir/qmcalls"; then
        ok "growth-guard #260 win-dir: the bad path ($gw_p) never reaches the guest"
    else
        bad "growth-guard #260 win-dir: bad path reached the guest ($gw_p)" "$(cat "$gw_dir/qmcalls")"
    fi
done
# A6 (owner 2027-01-01): the alarm of a Windows disk quotes what Windows wrote about defragmentation.
# Information only: whatever the answer, the alarm goes out. The query ran on a real Windows 10 by hand.
gw_df() {   # <case> <ERE expected in the mail> <guest's lines, \n as written> [env...]
    local c="$1" p="$2" d="$3"; shift 3
    gw_a5 GW_QM_N=0 GW_QM_DEFRAG="$d" "$@"
    if [ "$gw_rc" -eq 1 ] && grep -q '^  tank/vm-105-disk-0: przyrost 2000 MiB' "$gw_dir/mail" && grep -qE -- "$p" "$gw_dir/mail" && [ ! -s "$gw_dir/state/known" ]; then ok "growth-guard A6: $c"
    else bad "growth-guard A6: $c" "rc=$gw_rc" "$(head -c 3000 "$gw_dir/mail" 2>/dev/null)" "$(grep -c Defrag "$gw_dir/dfcalls")"; fi
}
gw_dfe="$(printf 'Optymalizator ukończył pracę (defragmentacja): dane (D:)\r\n\001' | base64 | tr -d '\n')"
gw_dfp='  tank/vm-105-disk-0@s5: defragmentacja w Windows \(VM 105; tylko informacja, nie wyklucza szyfrowania\): '
gw_df "a finished run is quoted with its time, and the task's state beside it" \
    "^$gw_dfp$(date -d @1798817369 '+%Y-%m-%d %H:%M') „Optymalizator ukończył pracę \(defragmentacja\): dane \(D:\) ?”; zadanie ScheduledDefrag: włączone, ostatni start $(date -d @1798810000 '+%Y-%m-%d %H:%M')\$" \
    "T|Ready|1798810000\\r\\nE|1798817369|$gw_dfe\\r\\nZ\\r\\n"
if grep 'ScheduledDefrag' "$gw_dir/dfcalls" | grep -q "FromUnixTimeSeconds(14400).*Id=258;StartTime=" && ! grep 'guest exec' "$gw_dir/dfcalls" | grep -q '"'; then ok "growth-guard A6: asked from the start of the pair, no double quote in the query"
else bad "growth-guard A6: query" "$(grep Defrag "$gw_dir/dfcalls")"; fi
gw_df "a run in progress shows in the task's state" "^${gw_dfp}brak zapisu o zakończeniu od początku pary; zadanie ScheduledDefrag: działa teraz, ostatni start" "T|Running|1798810000\\r\\nZ\\r\\n"
gw_df "a switched-off task, never started" "^${gw_dfp}brak zapisu .*; zadanie ScheduledDefrag: wyłączone\$" "T|Disabled|0\\r\\nZ\\r\\n"
gw_df "no task in the guest" "zadanie ScheduledDefrag: stan nieznany\$" "Z\\r\\n"
gw_df "an answer cut before its end is not used" "@s5: defragmentacja: nie sprawdzono \(VM 105: odpowiedź niepełna\)\$" "T|Ready|1798810000\\r\\n"
gw_df "the guest agent does not answer -- said, and the alarm goes out" "@s5: defragmentacja: nie sprawdzono \(VM 105: QEMU guest agent is not running" "Z" GW_QM_NOAGENT=1
gw_dfw='  tank/vm-105-disk-0@s5: praca Windows \(VM 105; tylko informacja, nie wyklucza szyfrowania\): '
gw_df "#P13: the last start of Windows, each page file and Defender's definitions in a line of their own" \
    "^${gw_dfw}ostatni start $(date -d @1798816750 '+%Y-%m-%d %H:%M'); plik stronicowania C:.pagefile.sys 3584 MB, zajęte 75 MB; plik stronicowania D:.pagefile.sys 100 MB, zajęte 0 MB; definicje Defendera z $(date -d @1798804896 '+%Y-%m-%d %H:%M')\$" \
    'B|1798816750\r\nP|3584|75|C:\\pagefile.sys\r\nP|100|0|D:\\pagefile.sys\r\nD|1798804896\r\nZ\r\n'
if grep -q "^$(printf '%s' "${gw_dfp%% \\(*}") " "$gw_dir/mail"; then ok "growth-guard #P13: the defragmentation line stands beside it"; else bad "growth-guard #P13: defragmentation line" "$(head -c 2000 "$gw_dir/mail")"; fi
gw_df "#P13: a guest without page file and Defender -- only the start" "^${gw_dfw}ostatni start [-0-9]* [0-9:]*\$" 'B|1798816750\r\nZ\r\n'
gw_df "#P13: fields of another form are left out" "@s5: defragmentacja w Windows" 'B|x1\r\nP|1e9|75|C:\\p\r\nP|1|2|/etc/x\r\nD|12345678901\r\nZ\r\n'
if ! grep -q 'praca Windows' "$gw_dir/mail"; then ok "growth-guard #P13: with nothing read there is no such line"; else bad "growth-guard #P13: empty line" "$(grep 'praca Windows' "$gw_dir/mail")"; fi
gw_df "#P13: an answer of more lines than the query can give is not used" "@s5: defragmentacja: nie sprawdzono \(VM 105: odpowiedź niepełna\)\$" "$(printf 'P|1|1|C:\\\\p\\r\\n%.0s' {1..25})Z\\r\\n"
gw_df "the list of changed files still follows it" "^  tank/vm-105-disk-0@s5: lista zmian" "Z\\r\\n"
if ! grep -q 'tank/d@s5: defragmentacja' "$gw_dir/mail"; then ok "growth-guard A6: a dataset that is no VM disk gets no such line"; else bad "growth-guard A6: tank/d" "$(grep defrag "$gw_dir/mail")"; fi
# Owner 2026-12-16: the least share of NEW data (6th column). An install writes new data;
# in-place encryption rewrites (#52). 40%: +1000 MiB of 2000 (50%) proves; +0 or unmeasured
# does not, and then the guest is not even asked.
printf 'win-update\twin-event\tSystem|Microsoft-Windows-WindowsUpdateClient|19,43,44\t4096\taktualizacja Windows\t40\n' > "$gw_dir/known-mn.tsv"
gw_a5 GW_KNOWN="$gw_dir/known-mn.tsv" GW_LR=1000
if [ "$gw_rc" -eq 1 ] && ! grep -q 'vm-105' "$gw_dir/mail" && grep -q 'znana przyczyna, bez alarmu: tank/vm-105-disk-0.*win-update' "$gw_dir/out"; then
    ok "growth-guard #A5 min-new: 50% new data >= 40% -- the cause is proved, no mail"
else
    bad "growth-guard #A5 min-new: 50% proved" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null)"
fi
gw_a5_alarm "min-new: rewritten in place (0% < 40%)" 'win-update: nowe dane 0% przyrostu, wymagane co najmniej 40%' GW_KNOWN="$gw_dir/known-mn.tsv" GW_LR=0
if ! grep -q 'guest exec' "$gw_dir/qmcalls" 2>/dev/null; then ok "growth-guard #A5 min-new: data rewritten in place -- the guest is not asked"
else bad "growth-guard #A5 min-new: asked the guest" "$(cat "$gw_dir/qmcalls")"; fi
gw_a5_alarm "min-new: not measured" 'win-update: brak pomiaru nowych danych (logicalreferenced), wymagane co najmniej 40%' GW_KNOWN="$gw_dir/known-mn.tsv"
GW_DSS="tank/vm-105-disk-0 tank/d"; gw_data 2000 2000; unset GW_DSS
awk -F'\t' -v OFS='\t' '{ n = $1; sub(/.*@s/, "", n); printf "%s\t%.0f\n", $0, (n + 0 < 5 ? 10000 : 11000) * 1048576 }' "$gw_dir/snaps" > "$gw_dir/snaps4" && mv "$gw_dir/snaps4" "$gw_dir/snaps"
GW_KNOWN="$gw_dir/known-mn.tsv" gw_v --diagnose tank/vm-105-disk-0@s5
if [ "$gw_rc" -eq 0 ] && grep -q 'nowe dane: 50%' "$gw_dir/out" \
   && grep -q '^  win-update (repo, aktualizacja Windows): 3 zdarzeń -- POTWIERDZONA, przyrost poniżej pułapu 4096 MiB, nowe dane 50% >= 40%' "$gw_dir/out"; then
    ok "growth-guard #A5 min-new: --diagnose shows the share of new data and judges the cause by it"
else
    bad "growth-guard #A5 min-new: diagnose" "rc=$gw_rc" "$(cat "$gw_dir/out")"
fi
# Owner 2026-12-16: a local entry expires (7th column). An expired one proves nothing, the
# alarm and --known-list say so; an expiry in the repository file makes the line bad.
printf 'win-update\twin-event\tSystem|Microsoft-Windows-WindowsUpdateClient|19,43,44\t1000\taktualizacja Windows\n' > "$gw_dir/known-cap.tsv"
printf 'stary-wpis\twin-event\tSystem|Microsoft-Windows-WindowsUpdateClient|19\t4096\tstary\t-\t2020-01-01\n' > "$GW_LOCAL"
gw_a5_alarm "an expired local entry" "wpis 'stary-wpis' wygasł 2020-01-01" GW_KNOWN="$gw_dir/known-cap.tsv" ZFS_GROWTH_KNOWN_LOCAL="$GW_LOCAL"
gw_v --known-list
if grep -q '^lokalny (WYGASŁ)	stary-wpis	' "$gw_dir/out" && grep -q "wygasł 2020-01-01" "$gw_dir/out"; then
    ok "growth-guard #A5 expiry: --known-list marks the expired local entry"
else
    bad "growth-guard #A5 expiry: list" "$(cat "$gw_dir/out")"
fi
gw_v --known-add stary-wpis --event='System|X|1' --cap=1 --why=x; gw_rc1=$gw_rc
if [ "$gw_rc1" -eq 1 ] && grep -q 'także wygasły' "$gw_dir/out"; then ok "growth-guard #A5 expiry: --known-add refuses the id of an expired entry (remove it first)"
else bad "growth-guard #A5 expiry: add over expired" "rc=$gw_rc1" "$(cat "$gw_dir/out")"; fi
rm -f "$GW_LOCAL"
printf 'win-update\twin-event\tSystem|Microsoft-Windows-WindowsUpdateClient|19,43,44\t4096\tx\t-\t2099-01-01\n' > "$gw_dir/known-ex.tsv"
gw_a5_alarm "an expiry in the repository file" "zła linia 'win-update'" GW_KNOWN="$gw_dir/known-ex.tsv"
rm -f "$GW_LOCAL"
# REV-20261216-B30 (#A5 step 2, Owner 2026-12-16 "Droga A", "Tak, 1 bieg").
# SOURCE: no config (a pull source, U173), yet the disks of its running Windows VMs are judged
# and the verdicts written, no mail. COLLECTOR: a hot pair of a replica zvol (no VM disk here)
# asks the source's verdicts (zfs-backup.sh growth-verdicts, stub zb). Known and under the cap:
# no mail. Anything else: the alarm, saying why. No verdict while the source has not run since
# the end snapshot: one run's wait, then the alarm.
gw_now=$(date +%s); mkdir -p "$gw_dir/noconf"
gw_src() {   # [env...] -- one source run: zvol of VM 105 (s0..s5, the last 5 hours, s4->s5 2000 MiB)
    rm -f "$gw_dir/qmcalls" "$gw_dir/dfcalls"
    ( [ "$#" -eq 0 ] || export "$@"; export ZFS_GROWTH_KNOWN="${GW_KNOWN:-$gw_dir/known.tsv}" GW_ZVOLS="tank/vm-105-disk-0 tank/data"
      : > "$gw_dir/snaps"; : > "$gw_dir/sizes"
      for i in 0 1 2 3 4 5; do printf 'tank/vm-105-disk-0@s%s\t%s\t%s\n' "$i" "$((7000 + i))" "$((gw_now - (5 - i) * 3600))" >> "$gw_dir/snaps"; done
      for i in 1 2 3 4 5; do printf 'tank/vm-105-disk-0@s%s tank/vm-105-disk-0@s%s %s %s\n' "$((i - 1))" "$i" "$(( (i == 5 ? 2000 : 100) * GW_M ))" "$((50 * GW_M))" >> "$gw_dir/sizes"; done
      GW_CONFDIR="$gw_dir/noconf" gw_run on ); gw_rc=$?
}
rm -f "$gw_dir/v/verdicts.tsv"
gw_src
gw_vl() { awk -F'\t' -v g="$1" '$1 == g { $1 = $1; print; exit }' OFS='|' "$gw_dir/v/verdicts.tsv"; }
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] && grep -qx "# ran [0-9]*" <(head -1 "$gw_dir/v/verdicts.tsv") \
   && [ "$(gw_vl 7005)" = "7005|7004|tank/vm-105-disk-0|known:win-update|$((2000 * GW_M))|4096|-|$gw_now" ] \
   && [ "$(gw_vl 7002)" = "7002|7001|tank/vm-105-disk-0|small|$((100 * GW_M))|-|-|$((gw_now - 3 * 3600))" ] \
   && [ "$(grep -c . "$gw_dir/v/verdicts.tsv")" -eq 6 ] && [ "$(stat -c %a "$gw_dir/v/verdicts.tsv")" = 644 ] \
   && [ "$(grep -c 'guest exec' "$gw_dir/qmcalls")" -eq 1 ]; then
    ok "growth-guard B30 source: no config, VM 105's zvol -- 5 verdicts (s4->s5 known:win-update cap 4096, the rest small), '# ran', 0644, one guest query, no mail"
else
    bad "growth-guard B30 source: verdicts" "rc=$gw_rc" "$(cat "$gw_dir/v/verdicts.tsv" "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -20)"
fi
gw_src
if [ "$gw_rc" -eq 0 ] && [ "$(grep -c . "$gw_dir/v/verdicts.tsv")" -eq 6 ] && ! grep -q 'guest exec' "$gw_dir/qmcalls" 2>/dev/null; then
    ok "growth-guard B30 source: the next run keeps the verdicts and asks the guest nothing again"
else
    bad "growth-guard B30 source: second run" "$(cat "$gw_dir/v/verdicts.tsv" "$gw_dir/qmcalls" 2>/dev/null)"
fi
rm -f "$gw_dir/v/verdicts.tsv"; gw_src GW_QM_N=0
if [ "$(gw_vl 7005)" = "7005|7004|tank/vm-105-disk-0|none|$((2000 * GW_M))|-|-|$gw_now" ] && [ ! -s "$gw_dir/mail" ]; then
    ok "growth-guard B30 source: no event in the guest -- verdict none, still no mail"
else
    bad "growth-guard B30 source: none" "$(cat "$gw_dir/v/verdicts.tsv" "$gw_dir/mail" 2>/dev/null)"
fi
rm -f "$gw_dir/v/verdicts.tsv"; gw_src GW_QM_OS=l26
if [ "$(grep -c . "$gw_dir/v/verdicts.tsv")" -eq 1 ] && ! grep -q 'guest exec' "$gw_dir/qmcalls" 2>/dev/null; then
    ok "growth-guard B30 source: a Linux VM -- only '# ran', no verdict, no guest query"
else
    bad "growth-guard B30 source: Linux VM" "$(cat "$gw_dir/v/verdicts.tsv" "$gw_dir/qmcalls" 2>/dev/null)"
fi
# The directory must be writable by root only: a group member could otherwise forge a verdict.
rm -f "$gw_dir/v/verdicts.tsv"; chmod 0775 "$gw_dir/v"; gw_src
if [ "$gw_rc" -eq 1 ] && [ ! -e "$gw_dir/v/verdicts.tsv" ] && grep -q "nie ufam katalogowi werdyktów #A5 $gw_dir/v" "$gw_dir/mail" \
   && ! grep -q 'guest exec' "$gw_dir/qmcalls" 2>/dev/null; then
    ok "growth-guard B30 source: a group-writable verdicts directory -- nothing written, nothing asked, the error mail names it"
else
    bad "growth-guard B30 source: untrusted dir" "rc=$gw_rc" "$(ls -la "$gw_dir/v" 2>&1; cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -10)"
fi
chmod 0755 "$gw_dir/v"
# B30 N1 (round 2): earlier lines are kept only from a file root alone may have written.
rm -f "$gw_dir/v/verdicts.tsv"; gw_src; chmod 0664 "$gw_dir/v/verdicts.tsv"; gw_src GW_QM_N=0
if [ "$gw_rc" -eq 1 ] && grep -q "nie ufam $gw_dir/v/verdicts.tsv" "$gw_dir/mail" \
   && [ "$(gw_vl 7005)" = "7005|7004|tank/vm-105-disk-0|none|$((2000 * GW_M))|-|-|$gw_now" ] \
   && [ "$(stat -c %a "$gw_dir/v/verdicts.tsv")" = 644 ] && [ "$(grep -c 'guest exec' "$gw_dir/qmcalls")" -eq 1 ]; then
    ok "growth-guard B30 source: a group-writable verdicts file -- its lines are not kept, the pairs are judged again (guest asked), the error mail names it, the new file 0644"
else
    bad "growth-guard B30 source: untrusted file" "rc=$gw_rc" "$(cat "$gw_dir/v/verdicts.tsv" "$gw_dir/mail" 2>/dev/null | head -12)"
fi
# The collector: the replica rep/tank/vm-105-disk-0 (pvesm path of VM 105's disk is tank/..., so
# it is no VM disk here), s4->s5 hot (2000 MiB, x20). vsrc is the source's file.
{
    echo "# BEGIN zfs-backup-managed"
    echo "21 * * * * $GW_J /r/delsnaps.sh -L v \"rep/tank/vm-105-disk-0\" \"automated_hourly\" -H24"
    echo "# END zfs-backup-managed"
} > "$gw_dir/cron/root"
printf 'rep/tank/vm-105-disk-0\tlz4\n' > "$gw_dir/ds"
gw_vs() {   # <ran> <line>... -- the source's file
    { echo "# ran $1"; shift; for l in "$@"; do printf '%s\n' "$l" | tr '|' '\t'; done; } > "$gw_dir/vsrc"
}
gw_col() {   # [env...] -- one collector run
    rm -f "$gw_dir/zbcalls" "$gw_dir/qmcalls"
    ( [ "$#" -eq 0 ] || export "$@"; export ZFS_GROWTH_KNOWN="$gw_dir/known.tsv"; GW_DSS="rep/tank/vm-105-disk-0"; gw_data 2000 2000
      if [ -n "${GW_LR:-}" ]; then
          awk -F'\t' -v OFS='\t' -v a="$GW_LR" '{ n = $1; sub(/.*@s/, "", n); printf "%s\t%.0f\n", $0, (n + 0 < 5 ? 10000 : 10000 + a) * 1048576 }' "$gw_dir/snaps" > "$gw_dir/snaps4" && mv "$gw_dir/snaps4" "$gw_dir/snaps"
      fi
      gw_run on ${GW_COL_ARGS:-} ); gw_rc=$?
}
GW_VK="7005|7004|tank/vm-105-disk-0|known:win-update|1|4096|-|18000"
GW_VS="7004|7003|tank/vm-105-disk-0|small|1|-|-|14400"
gw_vs 20000 "$GW_VS" "$GW_VK"
gw_col
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] && grep -qx 'zb growth-verdicts rep/tank/vm-105-disk-0' "$gw_dir/zbcalls" \
   && grep -q 'znana przyczyna, bez alarmu: rep/tank/vm-105-disk-0: przyrost 2000 MiB.*win-update -- werdykt źródła' "$gw_dir/out" \
   && grep -q 'rep/tank/vm-105-disk-0.*werdykt źródła' "$gw_dir/state/known" && ! grep -q 'guest exec' "$gw_dir/qmcalls" 2>/dev/null; then
    ok "growth-guard B30 collector: the source proved win-update for the pair, 2000 MiB under 4096 -- no mail, a log line and state/known, the guest here not asked"
else
    bad "growth-guard B30 collector: proved" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" "$gw_dir/zbcalls" 2>/dev/null | head -20)"
fi
gw_col_alarm() {   # <case> <text expected in the alarm line> [env...]
    local c="$1" t="$2"; shift 2
    gw_col "$@"
    if [ "$gw_rc" -eq 1 ] && grep -q "rep/tank/vm-105-disk-0: przyrost 2000 MiB.*\[.*$t" "$gw_dir/mail" && [ ! -s "$gw_dir/state/known" ]; then
        ok "growth-guard B30 collector: $c -- the alarm goes out, saying: $t"
    else
        bad "growth-guard B30 collector: $c" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -20)"
    fi
}
# The chain: a snapshot only the source has (9999) between s4 and s5 -- two links, both judged.
gw_vs 20000 "$GW_VS" "7005|9999|tank/vm-105-disk-0|known:win-update|1|4096|-|18000" "9999|7004|tank/vm-105-disk-0|small|1|-|-|17000"
gw_col
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] && grep -q 'werdykt źródła' "$gw_dir/state/known"; then
    ok "growth-guard B30 collector: a source-only snapshot inside the pair -- the chain 7005<-9999<-7004 is walked, known + small: no mail"
else
    bad "growth-guard B30 collector: chain" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -20)"
fi
gw_vs 20000 "$GW_VS" "7005|9999|tank/vm-105-disk-0|known:win-update|1|4096|-|18000" "9999|7004|tank/vm-105-disk-0|none|1|-|-|17000"
gw_col_alarm "one link of the chain is 'none'" 'werdykt źródła: brak znanej przyczyny w tej parze'
gw_vs 20000 "$GW_VS" "7005|7004|tank/vm-105-disk-0|known:win-update|1|1000|-|18000"
gw_col_alarm "the source's cap 1000 MiB under the 2000 MiB here" 'werdykt źródła: TAK (win-update), ale przyrost tutaj ponad pułap 1000 MiB'
gw_vs 20000 "$GW_VS" "7005|7004|tank/vm-105-disk-0|none|1|-|-|18000"
gw_col_alarm "the source's verdict none" 'werdykt źródła: brak znanej przyczyny w tej parze'
gw_vs 20000 "$GW_VS" "7005|7004|other/vm-105-disk-0|known:win-update|1|4096|-|18000"
gw_col_alarm "a verdict of another dataset (same GUID)" 'brak werdyktu źródła (strażnik źródła sprawdzał po tej migawce)'
gw_vs 20000 "$GW_VS" "7005|7004|tank/vm-105-disk-0|known:win-update|1|4096|18000"
gw_col_alarm "a line with 7 fields" 'brak werdyktu źródła: zły plik werdyktów źródła'
printf '7005\t7004\ttank/vm-105-disk-0\tknown:win-update\t1\t4096\t-\t18000\n' > "$gw_dir/vsrc"
gw_col_alarm "no '# ran' line" 'brak werdyktu źródła: zły plik werdyktów źródła'
gw_vs 20000 "$GW_VS" "7005|7004|tank/vm-105-disk-0|known:win-update|1|4096|40|18000"
gw_col_alarm "min_new 40 and no logicalreferenced here" 'werdykt źródła: TAK (win-update), ale tutaj brak pomiaru nowych danych, wymagane co najmniej 40%'
gw_col_alarm "min_new 40, new data here 10%" 'werdykt źródła: TAK (win-update), ale tutaj nowe dane 10% przyrostu, wymagane co najmniej 40%' GW_LR=200
gw_col_alarm "growth-verdicts fails (no relationship)" 'brak werdyktu źródła: growth-verdicts: no active relationship manages rep/tank/vm-105-disk-0' GW_ZB_FAIL=1
rm -f "$gw_dir/vsrc"
gw_col_alarm "the source has no file (its guard is off)" 'brak werdyktu źródła: cat: /var/lib/zfs-growth-verdicts/verdicts.tsv: No such file'
# A pair whose end snapshot is older than 2 days never waits: no verdict, the source not run since
# (10000 < 18000), no marker -- the alarm at once (B30 F1 round 2: the rule that drops a marker).
gw_vs 10000 "$GW_VS"
gw_col_alarm "no verdict, the end snapshot older than 2 days -- no wait" 'brak werdyktu źródła (migawka starsza niż 2 dni)'
# One run's wait: the snapshots of the last hours (T + 18000 = now - 2000); no verdict for 7005,
# the source last ran at T + 10000, before the end snapshot.
GW_T=$(( $(date +%s) - 20000 ))
gw_vs $((GW_T + 10000)) "$GW_VS"
gw_col GW_TOFF=$GW_T
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] && grep -q 'czeka jeden bieg na werdykt źródła: rep/tank/vm-105-disk-0' "$gw_dir/out" \
   && grep -qx "7005	$((GW_T + 18000))" "$gw_dir/state/defer" && ! grep -qx 7005 "$gw_dir/state/seen" \
   && awk -F'\t' '$3 == "rep/tank/vm-105-disk-0@s5" && $11 == "czeka" { f = 1 } END { exit !f }' "$gw_dir/state/pairs.tsv"; then
    ok "growth-guard B30 collector: no verdict, the source has not run since the snapshot -- no mail, the pair waits (defer, not seen, pairs.tsv 'czeka')"
else
    bad "growth-guard B30 collector: wait" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" "$gw_dir/state/defer" 2>/dev/null | head -20)"
fi
GW_KEEP_STATE=1 gw_col GW_TOFF=$GW_T
if [ "$gw_rc" -eq 1 ] && grep -q 'rep/tank/vm-105-disk-0: przyrost 2000 MiB.*brak werdyktu źródła (czekał jeden bieg)' "$gw_dir/mail" && grep -qx 7005 "$gw_dir/state/seen"; then
    ok "growth-guard B30 collector: the next run still without a verdict -- the alarm 'brak werdyktu źródła (czekał jeden bieg)', the pair seen"
else
    bad "growth-guard B30 collector: after the wait" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -20)"
fi
# B30 F1 (round 2, the Reviewer's reproduction): the pair waits, then 2000 other pairs wait after
# it and a run that judges none of them ends (its end-of-run upkeep of state/defer); the next run
# must alarm the pair, not let it wait again. A marker older than 2 days is dropped.
gw_vs $((GW_T + 10000)) "$GW_VS"
gw_col GW_TOFF=$GW_T
{ printf '424242\t100\n'; seq 900001 902000 | awk -v t="$((GW_T + 18000))" '{ printf "%s\t%s\n", $1, t }'; } >> "$gw_dir/state/defer"
( export GW_KEEP_STATE=1 ZFS_GROWTH_KNOWN="$gw_dir/known.tsv"; GW_DSS="rep/tank/other"; gw_data 2000 2000; gw_run on ) > /dev/null 2>&1
if grep -qx "7005	$((GW_T + 18000))" "$gw_dir/state/defer" && [ "$(grep -c . "$gw_dir/state/defer")" -eq 2001 ] && ! grep -q '^424242	' "$gw_dir/state/defer"; then
    ok "growth-guard B30 collector: 2000 other waiting pairs after it do not evict the pair's marker; only the marker older than 2 days goes"
else
    bad "growth-guard B30 collector: defer upkeep" "$(grep -c . "$gw_dir/state/defer"; head -3 "$gw_dir/state/defer"; grep 7005 "$gw_dir/state/defer")"
fi
GW_KEEP_STATE=1 gw_col GW_TOFF=$GW_T
if [ "$gw_rc" -eq 1 ] && grep -q 'rep/tank/vm-105-disk-0: przyrost 2000 MiB.*brak werdyktu źródła (czekał jeden bieg)' "$gw_dir/mail"; then
    ok "growth-guard B30 collector: after 2000 other waiting pairs the pair alarms on its next run (no second wait)"
else
    bad "growth-guard B30 collector: no second wait" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -20)"
fi
# B30 N1 (round 2): two lines for one end GUID make the whole file bad.
gw_vs 20000 "$GW_VS" "7005|7004|tank/vm-105-disk-0|known:win-update|1|4096|-|18000" "7005|7004|tank/vm-105-disk-0|none|1|-|-|18000"
gw_col_alarm "two verdict lines for one end snapshot" 'brak werdyktu źródła: zły plik werdyktów źródła'
gw_vs $((GW_T + 10000)) "$GW_VS"
gw_col GW_TOFF=$GW_T GW_COL_ARGS=--plan
if [ ! -s "$gw_dir/state/defer" ] && grep -q 'czeka jeden bieg na werdykt źródła' "$gw_dir/out"; then
    ok "growth-guard B30 collector: --plan shows the wait and writes no defer"
else
    bad "growth-guard B30 collector: --plan" "$(cat "$gw_dir/out" "$gw_dir/state/defer" 2>/dev/null | head -20)"
fi
# #A6 (owner 2026-12-23): a relation "snapshots on the source only" (U172). The hot pair of a VM
# disk ON the source asks that source's verdicts over ssh with the options of the relation's line,
# under the B30 rules. The stub ssh answers exactly two kinds of command: zfs (evaluated) and the
# read of the source's file (GW_CAT: fail255, partial, empty); anything else fails. That command runs as
# written, on a copy in $GW_DIR/svd: only the path and root's uid are put to this test's (GW_SVD spoils it).
cat > "$gw_dir/bin/ssh" <<'SS'
#!/bin/bash
printf '%s\n' "$*" >> "$GW_DIR/ssh"
c="${@: -1}"
case "$c" in
    "zfs "*) eval "$c" ;;
    "f=/var/lib/zfs-growth-verdicts/verdicts.tsv; "*)
        rm -rf "$GW_DIR/svd"; mkdir -m 0755 "$GW_DIR/svd"; f="$GW_DIR/svd/verdicts.tsv"; u="$(id -u)"
        [ ! -e "$GW_DIR/vsrc" ] || { cp "$GW_DIR/vsrc" "$f"; chmod 0644 "$f"; }
        case "${GW_SVD:-}" in
            file-group) chmod 0664 "$f" ;;
            dir-others) chmod 0757 "$GW_DIR/svd" ;;
            link)       mv "$f" "$f.real"; ln -s "$f.real" "$f" ;;
            owner)      u=$((u + 1)) ;;
        esac
        c="${c/\/var\/lib\/zfs-growth-verdicts\/verdicts.tsv/$f}"; c="${c/-uid 0/-uid $u}"
        case "${GW_CAT:-}" in
            fail255) echo "ssh: connect to host pve0 port 2222: Connection timed out" >&2; exit 255 ;;
            partial) cat "$GW_DIR/vsrc"; echo "client_loop: send disconnect: Broken pipe" >&2; exit 255 ;;
            empty)   exit 0 ;;
        esac
        bash -c "$c" ;;
    *) echo "stub ssh: unexpected command: $c" >&2; exit 99 ;;
esac
SS
chmod +x "$gw_dir/bin/ssh"
GW_A6=zfsbackup-pve1@pve0:tank/vm-105-disk-0
gw_a6_cron() {   # <delsnaps targets>... -- the first is remote, the others as given
    { echo "# BEGIN zfs-backup-managed"
      for l in "$@"; do echo "21 * * * * $GW_J /r/delsnaps.sh -p 2222 -k /k/kh -K /k/id -L rel1 \"$l\" \"automated_hourly\" -H24"; done
      echo "# END zfs-backup-managed"; } > "$gw_dir/cron/root"
}
gw_a6() {   # [env...] -- one collector run over $GW_A6DS (default: the source's VM disk)
    rm -f "$gw_dir/ssh" "$gw_dir/zbcalls" "$gw_dir/qmcalls"
    ( [ "$#" -eq 0 ] || export "$@"; export ZFS_GROWTH_KNOWN="$gw_dir/known.tsv"
      GW_DSS="${GW_A6DS:-tank/vm-105-disk-0}" gw_data 2000 2000; gw_run on ${GW_COL_ARGS:-} ); gw_rc=$?
}
gw_a6_alarm() {   # <case> <text expected in the alarm line> [env...]
    local c="$1" t="$2"; shift 2
    gw_a6 "$@"
    if [ "$gw_rc" -eq 1 ] && grep -q "$GW_A6 (relacja rel1): przyrost 2000 MiB.*\[.*$t" "$gw_dir/mail" && [ ! -s "$gw_dir/state/known" ]; then
        ok "growth-guard #A6: $c -- the alarm goes out, saying: $t"
    else
        bad "growth-guard #A6: $c" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" "$gw_dir/ssh" 2>/dev/null | head -20)"
    fi
}
gw_a6_cron "$GW_A6"
printf 'tank/vm-105-disk-0\tlz4\nrep/tank/vm-105-disk-0\tlz4\ntank/share\tlz4\n' > "$gw_dir/ds"
gw_vs 20000 "$GW_VS" "$GW_VK"
gw_a6
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] \
   && grep -q "znana przyczyna, bez alarmu: $GW_A6 (relacja rel1): przyrost 2000 MiB.*win-update -- werdykt źródła" "$gw_dir/out" \
   && grep -q "$GW_A6.*werdykt źródła" "$gw_dir/state/known" && grep -qx 7005 "$gw_dir/state/seen" \
   && [ "$(grep -c " zfsbackup-pve1@pve0 f=/var/lib/zfs-growth-verdicts/verdicts.tsv; " "$gw_dir/ssh")" -eq 1 ] \
   && grep -q -- "-o IdentitiesOnly=yes -i /k/id -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/k/kh -p 2222 .*BatchMode=yes.* zfsbackup-pve1@pve0 f=/var/lib/" "$gw_dir/ssh" \
   && [ ! -s "$gw_dir/zbcalls" ] && ! grep -q 'guest exec' "$gw_dir/qmcalls" 2>/dev/null; then
    ok "growth-guard #A6: the source proved win-update for its own VM disk -- no mail, a log line, state/known, seen; one cat with the relation's key, known_hosts and port, no guest here"
else
    bad "growth-guard #A6: proved" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" "$gw_dir/ssh" 2>/dev/null | head -20)"
fi
gw_vs 20000 "$GW_VS" "7005|7004|tank/vm-105-disk-0|none|1|-|-|18000"
gw_a6_alarm "the source's verdict none" 'werdykt źródła: brak znanej przyczyny w tej parze'
gw_vs 20000 "$GW_VS" "7005|7004|tank/vm-105-disk-0|known:win-update|1|1000|-|18000"
gw_a6_alarm "over the source's cap" 'werdykt źródła: TAK (win-update), ale przyrost tutaj ponad pułap 1000 MiB'
gw_vs 20000 "$GW_VS" "7005|7004|tank/vm-105-disk-0|known:win-update|1|4096|40|18000"
gw_a6_alarm "min_new 40, not measured" 'werdykt źródła: TAK (win-update), ale tutaj brak pomiaru nowych danych, wymagane co najmniej 40%'
# On the source itself the name must be equal: the replica's rule (a name ending in /<name>)
# would take another dataset's verdict here.
gw_vs 20000 "$GW_VS" "7005|7004|vm-105-disk-0|known:win-update|1|4096|-|18000"
gw_a6_alarm "a verdict of a dataset whose name is only a tail of this one" 'brak werdyktu źródła (strażnik źródła sprawdzał po tej migawce)'
gw_vs 20000 "$GW_VS" "$GW_VK"
gw_a6_alarm "ssh fails" 'brak werdyktu źródła: ssh: connect to host pve0 port 2222: Connection timed out' GW_CAT=fail255
gw_a6_alarm "the whole file came, but ssh ended with 255" 'brak werdyktu źródła: client_loop: send disconnect: Broken pipe' GW_CAT=partial
gw_a6_alarm "an empty answer with rc 0" 'brak werdyktu źródła: zły plik werdyktów źródła' GW_CAT=empty
rm -f "$gw_dir/vsrc"
gw_a6_alarm "the source has no file" 'brak werdyktu źródła: find: .*No such file'
# B43 N1: a good verdict in a file (or its directory) that not root alone may write proves nothing.
gw_vs 20000 "$GW_VS" "$GW_VK"
gw_a6_alarm "the source's file is writable by its group" 'brak werdyktu źródła: nie ufam .*/svd/verdicts.tsv: prawo zapisu ma tam nie tylko root' GW_SVD=file-group
gw_a6_alarm "the source's directory is writable by others" 'brak werdyktu źródła: nie ufam .*/svd: prawo zapisu ma tam nie tylko root' GW_SVD=dir-others
gw_a6_alarm "the source's file is a link" 'brak werdyktu źródła: nie ufam .*/svd/verdicts.tsv: ' GW_SVD=link
gw_a6_alarm "the source's file is not root's" 'brak werdyktu źródła: nie ufam .*/svd: ' GW_SVD=owner
rm -f "$gw_dir/vsrc"
# REV-20261223-B43 F1: a number outside its form or range makes the file bad: the alarm goes out,
# nothing is known or waits, and the dataset after it (the guard takes them sorted by name, so
# tank/zshare, not tank/share) is still judged. A cap of 23 digits broke off the loop over the
# datasets: both alarms lost, rc 0. A "ran" over 64 bits read as "wait a run".
printf 'tank/zshare\tlz4\n' >> "$gw_dir/ds"
gw_a6_cron "$GW_A6" "zfsbackup-pve1@pve0:tank/zshare"; GW_A6DS="tank/vm-105-disk-0 tank/zshare"
gw_big=99999999999999999999999
while IFS='~' read -r gw_n gw_ran gw_l; do
    [ "$gw_ran" != - ] || gw_ran=$((GW_T + 20000))
    gw_vs "$gw_ran" "$GW_VS" "${gw_l//T1/$((GW_T + 18000))}"
    gw_a6_alarm "$gw_n" 'brak werdyktu źródła: zły plik werdyktów źródła' GW_TOFF=$GW_T
    if grep -q 'zfsbackup-pve1@pve0:tank/zshare (relacja rel1): przyrost 2000 MiB' "$gw_dir/mail" && [ ! -s "$gw_dir/state/defer" ]; then
        ok "growth-guard #A6: $gw_n -- the next dataset alarms too, nothing waits"
    else
        bad "growth-guard #A6: $gw_n, the next dataset" "$(cat "$gw_dir/mail" "$gw_dir/out" "$gw_dir/state/defer" 2>/dev/null | head -20)"
    fi
done <<EOT
a cap of 23 digits~-~7005|7004|tank/vm-105-disk-0|known:win-update|1|$gw_big|-|T1
a cap of 8 digits~-~7005|7004|tank/vm-105-disk-0|known:win-update|1|10000000|-|T1
a cap with a leading zero~-~7005|7004|tank/vm-105-disk-0|known:win-update|1|09000|-|T1
a cap in scientific notation~-~7005|7004|tank/vm-105-disk-0|known:win-update|1|1e+23|-|T1
min_new 101~-~7005|7004|tank/vm-105-disk-0|known:win-update|1|4096|101|T1
min_new of 23 digits~-~7005|7004|tank/vm-105-disk-0|known:win-update|1|4096|$gw_big|T1
a growth of 23 digits~-~7005|7004|tank/vm-105-disk-0|known:win-update|$gw_big|4096|-|T1
an end time of 23 digits~-~7005|7004|tank/vm-105-disk-0|known:win-update|1|4096|-|$gw_big
a 'ran' of 23 digits, no verdict~$gw_big~8005|8004|tank/vm-105-disk-0|small|1|-|-|T1
a 'ran' with a leading zero, no verdict~0$((GW_T + 10000))~8005|8004|tank/vm-105-disk-0|small|1|-|-|T1
EOT
gw_a6_cron "$GW_A6"; unset GW_A6DS
# The limits themselves are good: the largest cap, growth, times and GUID, and a share of 0 and 100.
gw_vs 9999999999 "18446744073709551615|18446744073709551614|tank/vm-1-disk-0|small|9223372036854775807|-|-|9999999999" \
    "$GW_VS" "7005|7004|tank/vm-105-disk-0|known:win-update|9223372036854775807|9999999|-|18000"
gw_a6
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] && grep -q "przyrost tutaj poniżej pułapu 9999999 MiB" "$gw_dir/state/known"; then
    ok "growth-guard #A6: cap 9999999, a growth of 2^63-1, a GUID of 2^64-1 and 10-digit times are read -- no mail"
else
    bad "growth-guard #A6: the largest values" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -20)"
fi
for gw_n in 0 100; do
    gw_vs 20000 "$GW_VS" "7005|7004|tank/vm-105-disk-0|known:win-update|1|4096|$gw_n|18000"
    gw_a6_alarm "min_new $gw_n is a good value" "tutaj brak pomiaru nowych danych, wymagane co najmniej $gw_n%"
done
# One run's wait, then the alarm.
gw_vs $((GW_T + 10000)) "$GW_VS"
gw_a6 GW_TOFF=$GW_T
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] && grep -q "czeka jeden bieg na werdykt źródła: $GW_A6" "$gw_dir/out" \
   && grep -qx "7005	$((GW_T + 18000))" "$gw_dir/state/defer" && ! grep -qx 7005 "$gw_dir/state/seen"; then
    ok "growth-guard #A6: no verdict, the source has not run since the snapshot -- the pair waits (defer, not seen, no mail)"
else
    bad "growth-guard #A6: wait" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" "$gw_dir/state/defer" 2>/dev/null | head -20)"
fi
gw_a6_keep() { GW_KEEP_STATE=1 gw_a6 GW_TOFF=$GW_T; }
gw_a6_keep
if [ "$gw_rc" -eq 1 ] && grep -q "$GW_A6 (relacja rel1): przyrost 2000 MiB.*brak werdyktu źródła (czekał jeden bieg)" "$gw_dir/mail" && grep -qx 7005 "$gw_dir/state/seen"; then
    ok "growth-guard #A6: the next run still without a verdict -- the alarm, the pair seen"
else
    bad "growth-guard #A6: after the wait" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -20)"
fi
# The source's disk and its replica here in one run: the same GUIDs. Both wait; the marker the
# first one leaves must not read as "waited already" for the second. Then the verdict comes.
gw_a6_cron "$GW_A6" "rep/tank/vm-105-disk-0"
GW_A6DS="tank/vm-105-disk-0 rep/tank/vm-105-disk-0"
gw_a6 GW_TOFF=$GW_T
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] && [ "$(grep -c 'czeka jeden bieg na werdykt źródła: ' "$gw_dir/out")" -eq 2 ]; then
    ok "growth-guard #A6: the source's disk and its replica here, no verdict yet -- both wait in the same run, no mail"
else
    bad "growth-guard #A6: disk and replica wait" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -20)"
fi
gw_vs $((GW_T + 20000)) "$GW_VS" "7005|7004|tank/vm-105-disk-0|known:win-update|1|4096|-|$((GW_T + 18000))"
gw_a6_keep
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] && grep -q 'znana przyczyna, bez alarmu: ' "$gw_dir/out" && grep -qx 7005 "$gw_dir/state/seen"; then
    ok "growth-guard #A6: the verdict came for the next run -- no mail for the disk or the replica"
else
    bad "growth-guard #A6: verdict after the wait" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" 2>/dev/null | head -20)"
fi
# A file share on the source never gets a verdict: not asked, and the alarm is not delayed.
gw_a6_cron "zfsbackup-pve1@pve0:tank/share"; GW_A6DS="tank/share"
gw_vs $((GW_T + 10000)) "$GW_VS"
gw_a6 GW_TOFF=$GW_T
if [ "$gw_rc" -eq 1 ] && grep -q 'zfsbackup-pve1@pve0:tank/share (relacja rel1): przyrost 2000 MiB' "$gw_dir/mail" \
   && ! grep -q 'cat -- ' "$gw_dir/ssh" && [ ! -s "$gw_dir/state/defer" ]; then
    ok "growth-guard #A6: a file share on the source -- the alarm at once, no verdict asked, no wait"
else
    bad "growth-guard #A6: file share" "rc=$gw_rc" "$(cat "$gw_dir/mail" "$gw_dir/out" "$gw_dir/ssh" 2>/dev/null | head -20)"
fi
unset GW_A6DS; mv "$gw_dir/bin/ssh" "$gw_dir/bin/ssh.a6" 2>/dev/null || rm -f "$gw_dir/bin/ssh"
mv "$gw_dir/cron/root.a5" "$gw_dir/cron/root"; mv "$gw_dir/ds.a5" "$gw_dir/ds"; rm -f "$gw_dir/bin/qm"
# A7 part 1 (#D14, owner 2026-12-23): the alarm of a file dataset says what changed (zfs diff of the
# pair). Evidence only: whatever zfs diff does, each alarm goes out.
gw_a7() {   # <datasets> [env...] -- one run in which each of them alarms
    local d="$1" x; shift
    { echo "# BEGIN zfs-backup-managed"
      for x in $d; do echo "21 * * * * $GW_J /r/delsnaps.sh -L x \"$x\" \"automated_hourly\" -H24"; done
      echo "# END zfs-backup-managed"; } > "$gw_dir/cron/root"
    printf '%s\tlz4\n' $d > "$gw_dir/ds"
    ( [ "$#" -eq 0 ] || export "$@"; GW_DSS="$d" gw_data "${GW_NEW:-2000}" 2000; gw_run on ); gw_rc=$?
}
gw_a7_ok() {   # <case> <ERE expected in the mail>... -- and the alarm of tank/d itself
    local c="$1" p miss=""; shift
    [ "$gw_rc" -eq 1 ] || miss="rc"
    for p in '^  tank/d: przyrost 2000 MiB' "$@"; do grep -qE -- "$p" "$gw_dir/mail" 2>/dev/null || miss="$miss|$p"; done
    if [ -z "$miss" ]; then ok "growth-guard A7: $c"
    else bad "growth-guard A7: $c" "rc=$gw_rc missing: $miss" "$(head -c 3000 "$gw_dir/mail" 2>/dev/null; head -c 1500 "$gw_dir/out")"; fi
}
# Bytes as zfs diff writes them: \0040 a space, \0304\0205 "ą", \0012 a newline, \0342\0200\0256 RLO.
{ printf '%s\t%s\t%s\n' M / /mp/tank/d/Dzia\\0304\\0205/A + F '/mp/tank/d/Dzia\0304\0205/A\0040b/c/1.LOCKED' + F '/mp/tank/d/Dzia\0304\0205/A\0040b/2.locked' \
      M F /mp/tank/d/inne/x/y.doc - F /mp/tank/d/plik.txt + F '/mp/tank/d/z\0012ALARM\0342\0200\0256/q/r.a' + F '/mp/tank/d/z\0012ALARM\0342\0200\0256/q/s.a' + @ /mp/tank/d/link
  printf 'R\tF\t/mp/tank/d/inne/x/s.doc\t/mp/tank/d/inne/x/s.doc.locked\nM\tF\t/mp/tank/d/inne/x/h.doc\t(+1)\n'; } > "$gw_dir/diff"
gw_a7 tank/d
gw_a7_ok "the counts, the directories and the new extensions, with a space and a Polish letter decoded" \
    '^  tank/d@s5: pliki nowe 4, zmienione 2, usunięte 1, przemianowane 1; inne \(katalogi, dowiązania\) 2; ' \
    'najwięcej w: inne/x \(3\), Dziaą/A b \(2\), z\?ALARM/q \(2\); ' \
    'rozszerzenia nowych i przemianowanych: \.locked \(3\), \.a \(2\)$'
if ! grep -q "$(printf '\342\200\256')" "$gw_dir/mail" && ! grep -q '^ALARM' "$gw_dir/mail" \
   && grep -q '^zfs diff -H -F tank/d@s4 tank/d@s5$' "$gw_dir/calls" && grep -q 'pliki nowe 4' "$gw_dir/out"; then
    ok "growth-guard A7: a newline and a direction mark in a name do not reach the mail; the pair asked is s4..s5; the log has the list too"
else
    bad "growth-guard A7: names" "$(cat -A "$gw_dir/mail" 2>/dev/null | head -20; grep diff "$gw_dir/calls")"
fi
gw_a7 "tank/d tank/x" GW_DIFF=fail GW_DIFF_AT=tank/d
gw_a7_ok "zfs diff fails for one dataset -- both alarm, the reason stands there, the other has its list" \
    'tank/x: przyrost 2000 MiB' '^  tank/d@s5: lista zmian: brak \(zfs diff: Unable to obtain diffs: No such file' '^  tank/x@s5: pliki nowe 4,'
gw_a7 tank/d GW_DIFF=partial
gw_a7_ok "zfs diff breaks off after some lines -- the list is called incomplete" \
    'tank/d@s5: lista zmian NIEPEŁNA \(zfs diff: Connection lost ?\), co najmniej: pliki nowe 4,'
gw_a7 tank/d GW_MOUNTED=no
gw_a7_ok "a dataset not mounted -- named, no zfs diff" 'tank/d@s5: lista zmian: brak \(dataset nie jest zamontowany\)'
if grep -q '^zfs diff' "$gw_dir/calls"; then bad "growth-guard A7: not mounted, yet asked" "$(grep diff "$gw_dir/calls")"; else ok "growth-guard A7: not mounted -- zfs diff not run"; fi
gw_t0=$SECONDS
gw_a7 "tank/d tank/x" GW_DIFF=hang ZFS_GROWTH_DIFF_SECS=1
gw_a7_ok "zfs diff hangs and ignores TERM, limit 1 s for the run -- both alarm, both say why" 'tank/x: przyrost 2000 MiB' \
    'tank/d@s5: lista zmian: brak \(limit czasu\)|tank/d@s5: lista zmian NIEPEŁNA \(limit czasu\)' 'tank/x@s5: lista zmian: brak \(limit czasu biegu\)'
gw_a7 tank/d GW_DIFF=stuck ZFS_GROWTH_DIFF_SECS=1
gw_a7_ok "a zfs that outlives the kill -- the guard gives up on it and the alarm goes out" 'lista zmian: przerwana \(zfs nie odpowiada\)'
if [ $((SECONDS - gw_t0)) -le 28 ] && flock -n "$gw_dir/lock" true; then ok "growth-guard A7: both within the limit, and the stuck one does not hold the run's lock"
else bad "growth-guard A7: limit or lock" "$((SECONDS - gw_t0)) s"; fi
gw_a7 tank/d GW_DIFF=many
gw_a7_ok "more than 200000 changes -- counted up to the limit and called incomplete" 'lista zmian NIEPEŁNA \(ponad 200000 zmian\), co najmniej: pliki nowe 200000,.*\.x \(200000\)'
printf 'M\tF\t/mp/tank/d/a/1\nM\t?\t/mp/tank/d/a/4\nX\tF\t/mp/tank/d/a/2\nR\tF\t/mp/tank/d/a/3\n' > "$gw_dir/diff"
gw_a7 tank/d
gw_a7_ok "a line of an unknown shape or object kind -- the list is called incomplete" 'NIEPEŁNA \(zfs diff podał niezrozumiałe linie\), co najmniej: pliki nowe 0, zmienione 1, usunięte 0, przemianowane 0; inne \(katalogi, dowiązania\) 0;'
rm -f "$gw_dir/diff"
gw_a7 "tank/d $(printf 'tank/n%s ' 1 2 3 4 5 6 7 8 9 10 11)"
gw_a7_ok "12 alarms in one run -- 10 lists, the rest named as left out" 'tank/n9: przyrost 2000 MiB' 'dalsze pary \(2\): lista zmian pominięta \(limit 10 par\)'
gw_a7 "tank/d tank/vm-7-disk-0"
gw_a7_ok "a zvol alarms; a stream without data gives no list" 'tank/vm-7-disk-0: przyrost 2000 MiB' 'tank/vm-7-disk-0@s5: lista zmian: brak'
if grep -q '^zfs diff.*vm-7' "$gw_dir/calls"; then bad "growth-guard A7: zfs diff was asked about a zvol" "$(cat "$gw_dir/mail")"
else ok "growth-guard A7: zfs diff is not asked about a zvol"; fi
GW_NEW=100 gw_a7 tank/d
if [ "$gw_rc" -eq 0 ] && [ ! -s "$gw_dir/mail" ] && ! grep -q '^zfs diff' "$gw_dir/calls"; then ok "growth-guard A7: no alarm -- zfs diff is not run"
else bad "growth-guard A7: no alarm" "rc=$gw_rc" "$(cat "$gw_dir/mail" 2>/dev/null; grep diff "$gw_dir/calls")"; fi
# A8 (owner 2026-12-27): the alarm of a VM disk names changed Windows files, read from the pair's
# own `zfs send -i`. The real reader runs here; the stream is test/ntfs-fixture.py. setpriv is a
# stub (this suite is not root): it records its options and runs the program.
command -v python3 >/dev/null || bad "growth-guard A8: python3 is missing, nothing tested"
cat > "$gw_dir/bin/setpriv" <<'SP'
#!/bin/bash
o=""; while [[ "$1" == --* ]]; do o="$o $1"; shift; done; echo "setpriv$o | $1 $2 $3" >> "$GW_DIR/calls"
[ -z "${GW_READER:-}" ] || exec "$GW_READER"
[ -z "${GW_READER_RC:-}" ] || { "$@"; exit "$GW_READER_RC"; }
exec "$@"
SP
chmod +x "$gw_dir/bin/setpriv"
cp "$HS/growth-ntfs.py" "$gw_dir/ntfs.py"; cp "$(dirname "$DEPLOY_SRC")/test/ntfs-fixture.py" "$gw_dir/fixture.py"
gw_vm='tank/vm-7-disk-0'
gw_a8() { local k="$1"; shift; gw_a7 "tank/d $gw_vm" ZFS_GROWTH_NTFS="$gw_dir/ntfs.py" GW_STREAM="$k" "$@"; }
gw_a8_no() { if grep -qE -- "$2" "$gw_dir/$3" 2>/dev/null; then bad "growth-guard A8: $1" "$(grep -E -- "$2" "$gw_dir/$3" | head -5)"; else ok "growth-guard A8: $1"; fi; }
gw_a8n='\(przybliżenie: zapisy, foldery i rozszerzenia mogą się powtarzać albo brakować; treści i usuniętych nie sprawdzono\)'
gw_a8l='w Windows szacunkowo, według zapisów NTFS z datą z tego czasu: nowe ok\. 1, zmienione lub przemianowane ok\. 5 '"$gw_a8n"'; najwięcej w: /dane/kat \(3\), / \(1\), /dane \(1\); rozszerzenia: \.locked \(2\), \.bak \(1\), \.docx \(1\); największe: baza\.bak \(61440 MiB\), q\?ALARM\?\.x \(2 MiB\)$'
gw_a8 ok
gw_a7_ok "A8: a Windows disk -- counts, folders, extensions, the largest; a neighbour, a freed, a torn and an older copy of one record are not counted" \
    "$gw_vm: przyrost 2000 MiB" "^  $gw_vm@s5: $gw_a8l"
if grep -qx "zfs send -i $gw_vm@s4 $gw_vm@s5" "$gw_dir/calls" && grep -qx 'setpriv --reuid=65534 --regid=65534 --clear-groups --no-new-privs | env -i PATH=/usr/bin:/bin' "$gw_dir/calls"; then
    ok "growth-guard A8: the pair asked is s4..s5, the reader runs as nobody without privileges"
else bad "growth-guard A8: calls" "$(grep -E 'send -i|setpriv' "$gw_dir/calls")"; fi
gw_a8_no "nothing on the pool is set, mounted or cloned" '^zfs (set|inherit|clone|mount|snapshot|destroy)' calls
gw_a8 cut; gw_a7_ok "A8: the stream breaks off -- incomplete" "$gw_vm@s5: lista zmian NIEPEŁNA \(ponad limit plików albo strumień urwany\); w Windows szacunkowo, .*nowe ok\. 1, .*$gw_a8n"
gw_a8 garbage; gw_a7_ok "A8: not a send stream -- none, never zero changes" "$gw_vm@s5: lista zmian: brak \(niezrozumiały strumień zfs send\)"
gw_a8 packed; gw_a7_ok "A8: a compressed block -- none" "$gw_vm@s5: lista zmian: brak \(niezrozumiały strumień zfs send\)"
gw_a8 none; gw_a7_ok "A8: no NTFS record -- none, with the likely reasons" "$gw_vm@s5: lista zmian: brak \(nie znaleziono plików NTFS"
gw_a8 fail; gw_a7_ok "A8: zfs send fails -- its own words" "$gw_vm@s5: lista zmian: brak \(zfs send: cannot send: dataset is busy ?\)"
gw_a8 ok GW_READER=/bin/false; gw_a7_ok "A8: the reader dies -- none" "$gw_vm: przyrost 2000 MiB" "$gw_vm@s5: lista zmian: brak \(program czytający przerwany\)"
# REV-20261227-B47 round 1. F1: a sender or a reader that fails without a word is never a full list.
gw_a8 silent; gw_a7_ok "A8 F1: all the data, then exit 1 without a word -- incomplete, with the code" "$gw_vm@s5: lista zmian NIEPEŁNA \(zfs send: kod 1\); w Windows szacunkowo, .*nowe ok\. 1, .*$gw_a8n"
gw_a8 ok GW_READER_RC=3; gw_a7_ok "A8 F1: a full report, then the reader exits 3 -- incomplete" "$gw_vm@s5: lista zmian NIEPEŁNA \(program czytający przerwany\); .*$gw_a8n"
# F2: one record number twice (another folder, another volume): both signals stay, called estimates.
gw_a8 moved; gw_a7_ok "A8 F2: a record in two folders -- an estimate" "$gw_vm@s5: w Windows szacunkowo, .*zmienione lub przemianowane ok\. 2 $gw_a8n; rozszerzenia: \.docx \(1\), \.locked \(1\)\$"
gw_a8 twovol; gw_a7_ok "A8 F2: two volumes, one record number -- both names seen, an estimate" "$gw_vm@s5: w Windows szacunkowo, .*zmienione lub przemianowane ok\. 2 $gw_a8n; najwięcej w: / \(2\); rozszerzenia: \.docx \(1\), \.locked \(1\)\$"
# F3: 1 MiB of errors: what is stored is at most 400 bytes, and nothing waits for a full pipe.
rm -f "$gw_dir/cesize"; mkdir -p "$gw_dir/tmp"; gw_a8 loud GW_TMP="$gw_dir/tmp"
gw_a7_ok "A8 F3: 1 MiB of errors -- none, with the code" "$gw_vm@s5: lista zmian: brak \(zfs send: kod 1\)"
if [ "$(cat "$gw_dir/cesize" 2>/dev/null)" = 400 ]; then ok "growth-guard A8 F3: 400 bytes of them stored"; else bad "growth-guard A8 F3: stored bytes" "$(cat "$gw_dir/cesize" 2>&1)"; fi
gw_a8 ok ZFS_GROWTH_NTFS=/nonexistent; gw_a7_ok "A8: the program is missing -- said" "$gw_vm@s5: lista zmian: brak \(na tym hoście brak growth-ntfs\.py"
gw_t0=$SECONDS; gw_a8 hang ZFS_GROWTH_DIFF_SECS=2
gw_a7_ok "A8: a send that hangs after the data -- the alarm goes out with what was read" "$gw_vm: przyrost 2000 MiB" "$gw_vm@s5: lista zmian( NIEPEŁNA|: brak|: przerwana)|lista zmian: przerwana"
if [ $((SECONDS - gw_t0)) -le 25 ]; then ok "growth-guard A8: within the limit"; else bad "growth-guard A8: limit" "$((SECONDS - gw_t0)) s"; fi
# A VM disk on a remote source (U172): the same over the relation's ssh; a file share there: no list.
cp "$gw_dir/bin/ssh.a6" "$gw_dir/bin/ssh"; rm -f "$gw_dir/vsrc"
gw_a6_cron "zfsbackup-pve1@pve0:tank/vm-105-disk-0" "zfsbackup-pve1@pve0:tank/share"; GW_A6DS="tank/vm-105-disk-0 tank/share"
printf '%s\tlz4\n' $GW_A6DS > "$gw_dir/ds"
gw_a6 ZFS_GROWTH_NTFS="$gw_dir/ntfs.py" GW_STREAM=ok
if [ "$gw_rc" -eq 1 ] && grep -qE "^  $GW_A6@s5: $gw_a8l" "$gw_dir/mail" && grep -q "pve0:tank/share (relacja rel1): przyrost 2000 MiB" "$gw_dir/mail" && ! grep -q 'tank/share@s5: ' "$gw_dir/mail" \
   && grep -q -- "-i /k/id -o StrictHostKeyChecking=yes .*-p 2222 .* zfsbackup-pve1@pve0 zfs 'send' '-i' 'tank/vm-105-disk-0@s4' 'tank/vm-105-disk-0@s5'\$" "$gw_dir/ssh"; then
    ok "growth-guard A8: a VM disk kept on the source only -- its files are named, over the relation's own ssh"
else bad "growth-guard A8: remote" "rc=$gw_rc" "$(cat "$gw_dir/mail" 2>/dev/null | head -20; grep -E "send' '-i|ntfs" "$gw_dir/ssh")"; fi
unset GW_A6DS; mv "$gw_dir/bin/ssh" "$gw_dir/bin/ssh.a6" 2>/dev/null || rm -f "$gw_dir/bin/ssh"
# The reader's own cell: it can open nothing once it has started.
if python3 - "$gw_dir/ntfs.py" <<'PY'
import subprocess, sys
src = open(sys.argv[1]).read().replace("    out = Files(", "    try:\n        open('/etc/passwd')\n    except OSError:\n        print('closed')\n    out = Files(", 1)
r = subprocess.run([sys.executable, '-I', '-c', src, '0', '1'], input=b'', capture_output=True)
sys.exit(0 if b'closed' in r.stdout and b'end\tbad' in r.stdout else 1)
PY
then ok "growth-guard A8: the reader cannot open a file"; else bad "growth-guard A8: the reader opened a file or died"; fi
rm -rf "$gw_dir"

# U184 (owner 2026-11-10): the subject says the KIND of mail, so a mail rule can sort it
# while the old "[ZFS]" rules still match. Report = digest, WARNING = notify-warn,
# pool capacity and growth, ALERT = a failed run. The digest and notify-fail subjects
# are checked live above; this checks every sender's literal, and that no bare
# "[ZFS] " or the old "[ZFS CAPACITY]"/"[ZFS GROWTH]" subject is left.
u184_bad=""
grep -q 'SUBJ="\[ZFS\]\[REPORT\] ' "$HS/alert-digest.sh" || u184_bad="$u184_bad digest"
# #51: the relations digest picks its tag (an alarm of no job makes it [ALERT]), so the
# Python side carries both tags as values, not a subject literal.
{ grep -q 'u"\[ZFS\]\[REPORT\]"' "$HS/alert-digest.sh" && grep -q 'u"\[ZFS\]\[ALERT\]"' "$HS/alert-digest.sh"; } || u184_bad="$u184_bad digest-py"
grep -q 'alert_mail "\[ZFS\]\[WARNING\] ' "$HS/notify-warn.sh" || u184_bad="$u184_bad notify-warn"
grep -q 'alert_mail "\[ZFS\]\[ALERT\] ' "$HS/notify-fail.sh" || u184_bad="$u184_bad notify-fail"
for f in check-pool-capacity.sh capacity-guard.sh growth-guard.sh; do
    grep -q 'mail -s "\[ZFS\]\[WARNING\] ' "$HS/$f" || u184_bad="$u184_bad $f"
done
u184_old=$(grep -lE '(SUBJ=|subj = u|alert_mail |mail -s )"\[ZFS( CAPACITY| GROWTH)?\] ' "$HS"/*.sh 2>/dev/null | tr '\n' ' ')
if [ -z "$u184_bad" ] && [ -z "$u184_old" ]; then
    ok "U184: subjects say [ZFS][REPORT] / [ZFS][WARNING] / [ZFS][ALERT] in every sender; no bare [ZFS], [ZFS CAPACITY] or [ZFS GROWTH] left"
else
    bad "U184: mail subject tags" "missing:$u184_bad" "old subject in: $u184_old"
fi

# #54 (a firm's host 2026-11-24): `deploy.sh --email=X` next to an existing
# /etc/zfs-alert.conf saved nothing and the test mail went to X. The block in
# deploy.sh now warns when X differs from the saved address, with the command.
# Cut out of deploy.sh and run against a stub zfs-backup.sh; controls: the same
# address, no --email, and an unreadable setting say nothing.
E54D="$(mktemp -d)"
e54_blk=$(sed -n '/^    # #54 (a firm/,/^        unset _saved_to$/p' "$REPO/deploy.sh")
e54() {   # <given> <email> <saved>
    printf '#!/bin/bash\n[ "$1 $2" = "settings get" ] && [ "$3" = alerts.email ] && printf "%%s\n" "%s"\n' "$3" > "$E54D/zfs-backup.sh"
    chmod +x "$E54D/zfs-backup.sh"
    bash -c 'PROBLEMS=0; warn() { echo "!!! $*"; case "$*" in "    "*) ;; *) PROBLEMS=$((PROBLEMS + 1)) ;; esac; }
NOTIFY_EMAIL_GIVEN='"$1"' NOTIFY_EMAIL='"$2"' REPO_DIR='"$E54D"'
'"$e54_blk"'
    fi
echo "problems=$PROBLEMS"' 2>&1
}
e54_diff=$(e54 1 ops@example.org root@example.org)
e54_same=$(e54 1 ops@example.org ops@example.org)
e54_none=$(e54 0 root root@example.org)
e54_bad=$(e54 1 ops@example.org "")
if [ -n "$e54_blk" ] && printf '%s' "$e54_diff" | grep -qF 'NOT saved: alerts go to root@example.org' \
   && printf '%s' "$e54_diff" | grep -qF "settings set alerts.email=ops@example.org --yes" \
   && printf '%s' "$e54_diff" | grep -qx 'problems=1' \
   && [ "$e54_same" = "problems=0" ] && [ "$e54_none" = "problems=0" ] && [ "$e54_bad" = "problems=0" ]; then
    ok "#54: --email=X different from the saved address warns once, names where alerts go and the settings command; same/none/unreadable: silent"
else
    bad "#54: --email next to an existing alert config" "blk=${e54_blk:+found}" "diff=$e54_diff" "same=$e54_same" "none=$e54_none" "bad=$e54_bad"
fi
rm -rf "$E54D"

# #55 (2026-11-24): --smtp-relay went to the wrong `pve0` (two firms, one short name).
# smtp_confirm_host names the host (FQDN, addresses, firm) before the password; without
# a terminal it only prints. Cut out and run with no terminal (setsid, stdin closed).
E55D="$(mktemp -d)"
e55_fn=$(sed -n '/^smtp_confirm_host() {/,/^}$/p' "$MAIL_SRC")
printf '#!/bin/bash\n[ "$1 $2 $3" = "settings get alerts.site" ] && echo Firma-X\n' > "$E55D/zfs-backup.sh"; chmod +x "$E55D/zfs-backup.sh"
e55_out=$(setsid bash -c 'log() { echo "LOG $*"; }; die() { echo "DIE $*"; exit 1; }
SMTP_RELAY=relay.example.org:587 SMTP_PASSWORD_FILE="" REPO_DIR='"$E55D"'
'"$e55_fn"'
smtp_confirm_host; echo "rc=$?"' < /dev/null 2>&1)
if [ -n "$e55_fn" ] && printf '%s' "$e55_out" | grep -qE '^LOG +mail relay relay\.example\.org:587 goes on this host: [^ ]+.*firm: Firma-X$' \
   && printf '%s' "$e55_out" | grep -qx 'rc=0' && ! printf '%s' "$e55_out" | grep -q 'DIE'; then
    ok "#55: --smtp-relay names this host (FQDN, addresses, firm) before the password; no terminal: printed, not asked"
else
    bad "#55: smtp_confirm_host" "fn=${e55_fn:+found}" "$e55_out"
fi
rm -rf "$E55D"

# D2 (audit 2026-12-04): the legacy /etc/zfs-alert.conf is read as DATA. It was sourced
# with `.`, so any line in it ran as root in every alert script. A command in it must not
# run; the ZFS_*=value lines still apply (quotes, export, a trailing comment, last wins).
d2_dir=$(mktemp -d)
printf '%s\n' '# comment' 'ZFS_ALERT_MODE=daily' 'export ZFS_WARN_MODE="weekly"   # c' \
    "ZFS_X=\$(touch $d2_dir/m1)" "touch $d2_dir/m2" 'ZFS_ALERT_COOLDOWN=60 # cool' 'ZFS_ALERT_MODE=immediate' > "$d2_dir/c"
d2_out=$( env -u ZFS_ALERT_MODE -u ZFS_WARN_MODE -u ZFS_ALERT_COOLDOWN ZFS_ALERT_CONF="$d2_dir/c" SETTINGS_FILE="$d2_dir/none" \
          bash -c '. "$1"; printf "%s|%s|%s|%s" "$ZFS_ALERT_MODE" "$ZFS_WARN_MODE" "$ZFS_ALERT_COOLDOWN" "$ZFS_X"' _ "$HS/alert-env.sh" 2>&1 )
if [ ! -e "$d2_dir/m1" ] && [ ! -e "$d2_dir/m2" ]; then
    ok "D2: a command in zfs-alert.conf does not run"
else
    bad "D2: a command in zfs-alert.conf does not run" "marker created: $(ls "$d2_dir")"
fi
if [ "${d2_out%%|\$(touch*}" = "immediate|weekly|60" ]; then
    ok "D2: ZFS_*=value lines still apply (last wins, quotes, export, comment)"
else
    bad "D2: ZFS_*=value lines still apply" "$d2_out"
fi
rm -rf "$d2_dir"
# REV-20261204-B75: an EMPTY value survives -- unquoted, "", exported '', and an empty
# last assignment over an earlier value -- and only `export` lines are exported. The
# tab-split `read` turned `ZFS_X=` into the value 0 (the export flag shifted left).
d2_dir=$(mktemp -d)
printf '%s\n' 'ZFS_T_E1=' 'ZFS_T_E2=""' "export ZFS_T_E3=''" 'ZFS_T_E4=x' 'ZFS_T_E4=' 'export ZFS_T_E5=v' > "$d2_dir/c"
d2_out=$( env ZFS_ALERT_CONF="$d2_dir/c" SETTINGS_FILE="$d2_dir/none" \
          bash -c '. "$1"; printf "<%s>|<%s>|<%s>|<%s>|<%s>|" "$ZFS_T_E1" "$ZFS_T_E2" "$ZFS_T_E3" "$ZFS_T_E4" "$ZFS_T_E5"; env | grep "^ZFS_T_" | sort | tr "\n" " "' _ "$HS/alert-env.sh" 2>&1 )
if [ "$d2_out" = "<>|<>|<>|<>|<v>|ZFS_T_E3= ZFS_T_E5=v " ]; then
    ok "D2/B75: empty values stay empty (unquoted, quoted, exported, last wins); only export lines exported"
else
    bad "D2/B75: empty values stay empty" "$d2_out"
fi
rm -rf "$d2_dir"

# ---------------------------------------------------------------------------
# B12 (REV-20261212-B12): the mail window's functions in lib-mail.sh -- mail_route_read,
# mail_health, the window variant of mail_reason_hint, mail_relay_off, mail_postfix_saved.
# Every stub lives in a ( ... ) subshell, so none leaks into a later case. Fake postfix
# directory: $B12D/pd (recreated per case). PROBLEMS=0 in each subshell: warn() counts.
# ---------------------------------------------------------------------------
B12D="$TMPD/b12"; mkdir -p "$B12D"
b12_pd() { rm -rf "$B12D/pd"; mkdir -p "$B12D/pd"; }

b12_route() {   # RELAYHOST SASL_ENABLE GENERIC_MAPS -- postconf answers fixed, files from $B12D/pd
    (
        PROBLEMS=0
        SMTP_POSTFIX_DIR="$B12D/pd"
        B12_RELAY="$1"; B12_SASL="$2"; B12_GEN="$3"
        postconf() {
            [ "$1" = -h ] || return 0
            case "$2" in
                relayhost)           printf '%s\n' "$B12_RELAY" ;;
                smtp_sasl_auth_enable) printf '%s\n' "$B12_SASL" ;;
                smtp_generic_maps)   printf '%s\n' "$B12_GEN" ;;
            esac
            return 0
        }
        mail_route_read
    )
}

# a: relay, login and sender are read; the password is not
b12_pd
printf '%s\n' '[smtp.x.example]:587 acct@x.example:secretpw' > "$B12D/pd/sasl_passwd"
printf '%s\n' '/@h\.lab$/ zfs@x.example' > "$B12D/pd/smtp_generic"
B12_R=$(b12_route '[smtp.x.example]:587' yes "regexp:$B12D/pd/smtp_generic")
B12_WANT=$'smtp.x.example:587\nacct@x.example\nzfs@x.example'
case "$B12_R" in *secretpw*) B12_LEAK=1 ;; *) B12_LEAK=0 ;; esac
if [ "$B12_R" = "$B12_WANT" ] && [ "$B12_LEAK" = 0 ] && grep -q secretpw "$B12D/pd/sasl_passwd"; then
    ok "B12 mail_route_read: relay, login and sender read; the password never appears in the output"
else
    bad "B12 mail_route_read: relay, login and sender read; the password never appears in the output" "got: $B12_R" "leak=$B12_LEAK"
fi

# b: nothing configured -> three dashes
b12_pd
B12_R=$(b12_route "" no "")
if [ "$B12_R" = $'-\n-\n-' ]; then
    ok "B12 mail_route_read: no relay, no login, no sender rewrite -> three dashes"
else
    bad "B12 mail_route_read: no relay, no login, no sender rewrite -> three dashes" "got: $B12_R"
fi

b12_health() {   # reads $B12D/queue.json (postqueue -j) and $B12D/journal; leaves $B12D/hout, $B12D/hrc
    (
        PROBLEMS=0
        : > "$B12D/empty.log"
        ZFS_MAIL_LOG="$B12D/empty.log"
        postqueue() { case "$1" in -j) cat "$B12D/queue.json" ;; esac; return 0; }
        journalctl() { cat "$B12D/journal"; }
        mail_health > "$B12D/hout" 2>&1
        echo "$?" > "$B12D/hrc"
    )
    B12_H=$(head -1 "$B12D/hout"); B12_RC=$(cat "$B12D/hrc")
}
B12_NOW=$(date +%s)
B12_BOUNCE="Dec 12 10:00:00 pve postfix/smtp[1]: A1: to=<a@b.example>, relay=smtp.x.example[1.2.3.4]:587, delay=1, status=bounced (host x said: 550 5.7.1 rejected by DMARC)"
B12_SENT="Dec 12 10:05:00 pve postfix/smtp[2]: A2: to=<a@b.example>, relay=smtp.x.example[1.2.3.4]:587, delay=1, status=sent (250 ok)"
B12_LOCAL="Dec 12 10:05:00 pve postfix/local[2]: A3: to=<root@pve>, relay=local, delay=1, status=sent (delivered to mailbox)"

# c: two messages in the queue, one over an hour old, nothing in the journal -> WAITING: 1
{ printf '{"queue_name": "deferred", "queue_id": "A1", "arrival_time": %s, "message_size": 100}\n' "$((B12_NOW - 7200))"
  printf '{"queue_name": "deferred", "queue_id": "A2", "arrival_time": %s, "message_size": 100}\n' "$((B12_NOW - 60))"; } > "$B12D/queue.json"
: > "$B12D/journal"
b12_health
case "$B12_H" in "WAITING: 1 mail(s)"*) B12_OKH=1 ;; *) B12_OKH=0 ;; esac
if [ "$B12_RC" = 1 ] && [ "$B12_OKH" = 1 ]; then
    ok "B12 mail_health: one of two queued mails over an hour old -> rc 1, 'WAITING: 1 mail(s)'"
else
    bad "B12 mail_health: one of two queued mails over an hour old -> rc 1, 'WAITING: 1 mail(s)'" "rc=$B12_RC line: $B12_H"
fi

# d: empty queue, one refusal in the journal -> BOUNCED: 1 with the server's words
: > "$B12D/queue.json"
printf '%s\n' "$B12_BOUNCE" > "$B12D/journal"
b12_health
case "$B12_H" in "BOUNCED: 1"*"550 5.7.1"*) B12_OKH=1 ;; *) B12_OKH=0 ;; esac
if [ "$B12_RC" = 1 ] && [ "$B12_OKH" = 1 ]; then
    ok "B12 mail_health: a refusal in the journal -> rc 1, 'BOUNCED: 1' with the server's reason"
else
    bad "B12 mail_health: a refusal in the journal -> rc 1, 'BOUNCED: 1' with the server's reason" "rc=$B12_RC line: $B12_H"
fi

# e: the refusal is followed by a mail that left through the relay -> cleared
printf '%s\n%s\n' "$B12_BOUNCE" "$B12_SENT" > "$B12D/journal"
b12_health
case "$B12_H" in "OK:"*) B12_OKH=1 ;; *) B12_OKH=0 ;; esac
if [ "$B12_RC" = 0 ] && [ "$B12_OKH" = 1 ]; then
    ok "B12 mail_health: a refusal followed by a delivered mail (relay=host) -> rc 0, 'OK:'"
else
    bad "B12 mail_health: a refusal followed by a delivered mail (relay=host) -> rc 0, 'OK:'" "rc=$B12_RC line: $B12_H"
fi

# f: the refusal is followed only by a LOCAL delivery -> still red
printf '%s\n%s\n' "$B12_BOUNCE" "$B12_LOCAL" > "$B12D/journal"
b12_health
case "$B12_H" in "BOUNCED: 1"*) B12_OKH=1 ;; *) B12_OKH=0 ;; esac
if [ "$B12_RC" = 1 ] && [ "$B12_OKH" = 1 ]; then
    ok "B12 mail_health: a refusal followed by a local delivery (relay=local) stays BOUNCED"
else
    bad "B12 mail_health: a refusal followed by a local delivery (relay=local) stays BOUNCED" "rc=$B12_RC line: $B12_H"
fi

# F1 of the B12 review: a queue or a log that cannot be read is "cannot tell" (rc 3), never OK.
b12_h2() {   # <postqueue body> <journalctl body> <mail log path> -> B12_H, B12_RC
    B12_H=$( (
        _pq="$1"; _jr="$2"; postqueue() { eval "$_pq"; }
        journalctl() { eval "$_jr"; }
        ZFS_MAIL_LOG="$3" mail_health; echo "rc=$?"
    ) 2>&1 )
    B12_RC=$(printf '%s\n' "$B12_H" | sed -n 's/^rc=//p' | tail -1); B12_H=$(printf '%s\n' "$B12_H" | head -1)
}
# the reviewer's reproduction: postqueue and journalctl fail, no log
b12_h2 'return 1' 'return 1' /nonexistent
if [ "$B12_RC" = 3 ] && case "$B12_H" in UNKNOWN:*) true ;; *) false ;; esac; then
    ok "B12 F1 mail_health: postqueue fails -> rc 3 'UNKNOWN', not OK"
else
    bad "B12 F1 mail_health: postqueue fails -> rc 3 'UNKNOWN', not OK" "rc=$B12_RC line: $B12_H"
fi
b12_h2 ':' 'return 1' /nonexistent
if [ "$B12_RC" = 3 ] && case "$B12_H" in *"refusals cannot be checked"*) true ;; *) false ;; esac; then
    ok "B12 F1 mail_health: empty queue but neither journal nor log readable -> rc 3"
else
    bad "B12 F1 mail_health: empty queue but neither journal nor log readable -> rc 3" "rc=$B12_RC line: $B12_H"
fi
b12_h2 "echo '{\"queue_name\": \"deferred\", \"queue_id\": \"A1\"}'" ':' /nonexistent
if [ "$B12_RC" = 3 ] && case "$B12_H" in *"not understood"*) true ;; *) false ;; esac; then
    ok "B12 F1 mail_health: a queue line without arrival_time -> rc 3 'not understood'"
else
    bad "B12 F1 mail_health: a queue line without arrival_time -> rc 3 'not understood'" "rc=$B12_RC line: $B12_H"
fi
# controls: a valid empty queue with a readable (empty) journal stays OK; an old mail with no
# log is still WAITING (rc 1), not hidden behind "cannot tell"
b12_h2 ':' ':' /nonexistent
if [ "$B12_RC" = 0 ] && case "$B12_H" in OK:*) true ;; *) false ;; esac; then
    ok "B12 F1 mail_health: control -- an empty queue and a readable journal -> rc 0 OK"
else
    bad "B12 F1 mail_health: control -- an empty queue and a readable journal -> rc 0 OK" "rc=$B12_RC line: $B12_H"
fi
b12_h2 "echo '{\"queue_id\": \"A1\", \"arrival_time\": $((B12_NOW - 7200))}'" 'return 1' /nonexistent
if [ "$B12_RC" = 1 ] && case "$B12_H" in WAITING:*) true ;; *) false ;; esac; then
    ok "B12 F1 mail_health: control -- an old mail with no log readable -> rc 1 WAITING"
else
    bad "B12 F1 mail_health: control -- an old mail with no log readable -> rc 1 WAITING" "rc=$B12_RC line: $B12_H"
fi

# g: the window's wording names F10; the default wording is unchanged
B12_HW=$( unset MAIL_HINT_TOOL; MAIL_HINT_TOOL=window; mail_reason_hint "SASL authentication failed" )
B12_HD=$( unset MAIL_HINT_TOOL; mail_reason_hint "SASL authentication failed" )
case "$B12_HW" in *F10*) B12_G1=1 ;; *) B12_G1=0 ;; esac
case "$B12_HW" in *deploy.sh*) B12_G2=1 ;; *) B12_G2=0 ;; esac
case "$B12_HD" in *deploy.sh*) B12_G3=1 ;; *) B12_G3=0 ;; esac
if [ "$B12_G1" = 1 ] && [ "$B12_G2" = 0 ] && [ "$B12_G3" = 1 ]; then
    ok "B12 mail_reason_hint: MAIL_HINT_TOOL=window names F10 and not deploy.sh; without it deploy.sh as before"
else
    bad "B12 mail_reason_hint: MAIL_HINT_TOOL=window names F10 and not deploy.sh; without it deploy.sh as before" "window: $B12_HW" "default: $B12_HD"
fi

# h: relay off -- postconf -e arguments, and sasl_passwd emptied (it holds a password)
b12_pd
printf '%s\n' '[smtp.x.example]:587 acct@x.example:secretpw' > "$B12D/pd/sasl_passwd"
B12_PRE=0; [ -s "$B12D/pd/sasl_passwd" ] && B12_PRE=1
: > "$B12D/pc.rec"; : > "$B12D/postmap.rec"
(
    PROBLEMS=0
    SMTP_POSTFIX_DIR="$B12D/pd"
    postconf() { if [ "$1" = -e ]; then shift; printf '%s\n' "$@" >> "$B12D/pc.rec"; fi; return 0; }
    postmap() { echo "postmap $1" >> "$B12D/postmap.rec"; return 0; }
    mail_relay_off >/dev/null 2>&1
    echo "$?" > "$B12D/off.rc"
)
B12_WHY=""
[ "$B12_PRE" = 1 ] || B12_WHY="$B12_WHY premise: sasl_passwd was empty before;"
[ "$(cat "$B12D/off.rc" 2>/dev/null)" = 0 ] || B12_WHY="$B12_WHY rc;"
for B12_A in "relayhost =" "smtp_sasl_auth_enable = no" "smtp_tls_security_level = may"; do
    grep -qxF "$B12_A" "$B12D/pc.rec" || B12_WHY="$B12_WHY missing '$B12_A';"
done
{ [ -e "$B12D/pd/sasl_passwd" ] && [ ! -s "$B12D/pd/sasl_passwd" ]; } || B12_WHY="$B12_WHY sasl_passwd not emptied;"
grep -qF "hash:$B12D/pd/sasl_passwd" "$B12D/postmap.rec" || B12_WHY="$B12_WHY postmap not run;"
if [ -z "$B12_WHY" ]; then
    ok "B12 mail_relay_off: relayhost empty, SASL off, TLS back to may; sasl_passwd emptied and re-hashed"
else
    bad "B12 mail_relay_off: relayhost empty, SASL off, TLS back to may; sasl_passwd emptied and re-hashed" "wrong:$B12_WHY" "$(cat "$B12D/pc.rec")"
fi

# i: mail_postfix_saved -- a failing step puts the files back; a succeeding one keeps them
b12_changer() { printf '%s\n' changed > "$SMTP_POSTFIX_DIR/main.cf"; printf '%s\n' pw > "$SMTP_POSTFIX_DIR/sasl_passwd"; return "${1:-0}"; }
b12_fail() { b12_changer 1; }
b12_pass() { b12_changer 0; }
b12_saved() {   # FUNCTION -- postfix tools stubbed to succeed; rc in $B12D/saved.rc
    (
        PROBLEMS=0
        SMTP_POSTFIX_DIR="$B12D/pd"
        postconf() { return 0; }
        postfix() { return 0; }
        systemctl() { return 0; }
        mail_postfix_saved "$1" >/dev/null 2>&1
        echo "$?" > "$B12D/saved.rc"
    )
}
b12_pd; printf '%s\n' orig > "$B12D/pd/main.cf"
b12_saved b12_fail
if [ "$(cat "$B12D/saved.rc")" = 1 ] && [ "$(cat "$B12D/pd/main.cf")" = orig ] && [ ! -e "$B12D/pd/sasl_passwd" ]; then
    ok "B12 mail_postfix_saved: a failing step -> rc 1, main.cf back to its content, a file it created removed"
else
    bad "B12 mail_postfix_saved: a failing step -> rc 1, main.cf back to its content, a file it created removed" "rc=$(cat "$B12D/saved.rc")" "main.cf: $(cat "$B12D/pd/main.cf")" "sasl_passwd exists: $([ -e "$B12D/pd/sasl_passwd" ] && echo yes || echo no)"
fi
# control: the same call with a succeeding step keeps the change (the restore above is not a no-op harness)
b12_pd; printf '%s\n' orig > "$B12D/pd/main.cf"
b12_saved b12_pass
if [ "$(cat "$B12D/saved.rc")" = 0 ] && [ "$(cat "$B12D/pd/main.cf")" = changed ] && [ -e "$B12D/pd/sasl_passwd" ]; then
    ok "B12 mail_postfix_saved: a succeeding step -> rc 0, the change stays (control)"
else
    bad "B12 mail_postfix_saved: a succeeding step -> rc 0, the change stays (control)" "rc=$(cat "$B12D/saved.rc")" "main.cf: $(cat "$B12D/pd/main.cf")"
fi

echo "--------------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
