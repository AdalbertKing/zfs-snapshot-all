#!/bin/bash
# PreToolUse hook (Bash): suites and impact.sh do not run on the Windows box.
# Owner 2026-11-03 ("zero suit na Windowsie") and 2026-11-07 ("Miales nie robic na
# Windows tylko na pve9"): one suite costs 13-25 min here and can lie; impact.sh
# --verify did not finish in 5 min. A rule written down was broken twice; this
# hook is what enforces it. Allowed here: bash -n, impact.sh --help, anything sent
# over plink/ssh.
# Exit 2 = the call is refused and the message goes back to the session.
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) ;; *) exit 0 ;; esac
# Fail closed on the parser: without python the raw JSON is matched (the patterns still hit it).
in=$(cat)
cmd=$(printf '%s' "$in" | python -c 'import sys,json; print(json.load(sys.stdin).get("tool_input",{}).get("command",""))' 2>/dev/null) || cmd=$in
[ -n "$cmd" ] || exit 0
# Owner 2026-11-28 ("Dlaczego wciąż to robisz?", E148): a hand-written suite loop on a lab
# host, sent over plink or as a pscp'd script, replaced test/remote-battery.sh three times and
# cost hours. A suite on a lab host goes through ./test/remote-battery.sh <head> origin/main
# (the battery) or ./test/remote-suite.sh <suite> <ref> (one suite, nonroot handled there).
# Only the manual second-host campaign test/remote/run.sh is run by hand.
SUITE_RE='test/(run\.sh|[A-Za-z0-9_-]+/run\.sh|[A-Za-z0-9_-]+/\$|\$[A-Za-z_]+/)|for[[:space:]]+[a-z_]+[[:space:]]+in[^;]*(alertmail|cron|tui|zfsbackup|snapsend|scenarios|mediagate)'
lab_refuse() {
    echo "REFUSED (owner rule 2026-11-28, .claude/hooks/suites-on-pve9.sh, WORKFLOW W2): $1. A lab suite runs only through ./test/remote-battery.sh <head> origin/main (battery) or ./test/remote-suite.sh <suite> <ref> (one suite); test/remote/run.sh by hand. No hand-written suite loops." >&2
    exit 2
}
if printf '%s' "$cmd" | grep -Eq '(^|[;&|[:space:]])pscp[[:space:]]'; then
    for f in $cmd; do
        [ -f "$f" ] || continue
        sed 's#test/remote/run\.sh##g' "$f" | grep -Eq "$SUITE_RE" && lab_refuse "pscp sends '$f', a script that runs suites itself"
    done
fi
if printf '%s' "$cmd" | grep -Eq '(^|[;&|[:space:]])(plink|ssh)[[:space:]]'; then
    printf '%s' "$cmd" | sed 's#test/remote/run\.sh##g' | grep -Eq "$SUITE_RE" && lab_refuse "a suite started by hand over plink/ssh"
    exit 0
fi
refuse() {
    echo "REFUSED (owner rule, .claude/hooks/suites-on-pve9.sh): $1 does not run on this Windows box. Run it on the pve9 clone (plink root@192.168.28.99 ...) or let CI run it. Here: bash -n, cut-out cases." >&2
    exit 2
}
RUN='(^|[;&|(][[:space:]]*)(timeout[[:space:]]+[0-9]+[[:space:]]+)?(bash[[:space:]]+)?(\./)?'
if printf '%s' "$cmd" | grep -Eq "${RUN}test/impact\.sh" \
   && ! printf '%s' "$cmd" | grep -Eq 'test/impact\.sh[[:space:]]+--help'; then
    refuse "test/impact.sh (suite list / --verify)"
fi
# test/<suite>/run.sh, the top-level gencron suite test/run.sh, and `cd test/<suite> && ./run.sh`.
if printf '%s' "$cmd" | grep -Eq "${RUN}test/([^/[:space:]]+/)?run\.sh"    || printf '%s' "$cmd" | grep -Eq 'cd[[:space:]]+(\./)?test(/[^[:space:];&|]+)?[[:space:]]*(&&|;)[[:space:]]*(bash[[:space:]]+)?\./run\.sh'; then
    refuse "a test suite (test/<suite>/run.sh)"
fi
exit 0
