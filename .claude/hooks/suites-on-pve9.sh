#!/bin/bash
# PreToolUse hook (Bash): suites and impact.sh do not run on the Windows box.
# Owner 2026-11-03 ("zero suit na Windowsie") and 2026-11-07 ("Miales nie robic na
# Windows tylko na pve9"): one suite costs 13-25 min here and can lie; impact.sh
# --verify did not finish in 5 min. A rule written down was broken twice; this
# hook is what enforces it. Allowed here: bash -n, impact.sh --help, anything sent
# over plink/ssh.
# Exit 2 = the call is refused and the message goes back to the session.
# Fail closed on the parser: without python the raw JSON is matched (the patterns still hit it).
in=$(cat)
cmd=$(printf '%s' "$in" | python -c 'import sys,json; print(json.load(sys.stdin).get("tool_input",{}).get("command",""))' 2>/dev/null) || cmd=$in
[ -n "$cmd" ] || exit 0
# ON EVERY PLATFORM: no hand-written loop over suites (E149, 2026-11-28). The rule "suites =
# two commands" was enforced only on Windows and over plink, so a cloud session on Linux
# wrote its own parallel runner the same day the rule was restated: suites read the list
# from its stdin and seven never started, and `join` gave 84/15 in it and 99/0 alone. A loop
# is recognised by a suite path whose NAME is a variable (test/$s/run.sh, test/{}/run.sh),
# in the command itself or in an untracked script the command names. One named suite
# (./test/<suite>/run.sh) stays allowed off Windows: that is the targeted local check.
LOOP_RE='test/(\\?"?\$\{?[A-Za-z_][A-Za-z0-9_]*\}?\\?"?|\{\})/run\.sh'   # \\? = a quote still escaped in raw JSON
loop_refuse() {
    echo "REFUSED (owner rule 2026-11-28, .claude/hooks/suites-on-pve9.sh, CLAUDE.md "SUITES"): $1. Many suites at once run only as the dispatched CI matrix (tests.yml) or ./test/remote-battery.sh <head> origin/main; here run ONE named suite, ./test/<suite>/run.sh. No hand-written suite loops, on any host." >&2
    exit 2
}
printf '%s' "$cmd" | grep -Eq "$LOOP_RE" && loop_refuse "a loop over suites in the command"
for f in $cmd; do
    f=${f%\"}; f=${f#\"}
    [ -f "$f" ] || continue
    case "$f" in *.sh) ;; *) [ "$(head -c 2 "$f" 2>/dev/null)" = '#!' ] || continue ;; esac   # scripts only
    git ls-files --error-unmatch -- "$f" >/dev/null 2>&1 && continue    # tracked code is reviewed code
    grep -Eq "$LOOP_RE" "$f" 2>/dev/null && loop_refuse "'$f' is a script that loops over suites"
done
# ON EVERY PLATFORM: no file rewritten by an inline Python program (R16.4; E141, E146, E150).
# "Code edits through the Edit tool only" stood as text and was broken a third time on
# 2026-11-28, about twenty times in one session. An inline program (python - <<, python -c)
# that opens a file for writing is refused; reading with Python stays allowed.
# E185 (2026-12-20): options before '-' or '-c' (`python -I -`, `python3 -u -I -c`) slipped past
# the first form of this pattern; any run of short options is matched now.
if printf '%s' "$cmd" | grep -Eq '(^|[;&|[:space:]])python3?([[:space:]]+-[A-Za-z]+)*[[:space:]]+(-[[:space:]]|-c[[:space:]])' \
   && printf '%s' "$cmd" | grep -Eq "open\\([^)]*,[[:space:]]*['\"][wa]"; then
    echo "REFUSED (rule R16.4, .claude/hooks/suites-on-pve9.sh): an inline Python program that writes a file. Edit code and text with the Edit tool (one exact replacement at a time); create a file with the Write tool." >&2
    exit 2
fi
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) ;; *) exit 0 ;; esac
# Owner 2026-11-28 ("Dlaczego wciąż to robisz?", E148): a hand-written suite loop on a lab
# host, sent over plink or as a pscp'd script, replaced test/remote-battery.sh three times and
# cost hours. A suite on a lab host goes through ./test/remote-battery.sh <head> origin/main
# (the battery) or ./test/remote-suite.sh <suite> <ref> (one suite, nonroot handled there).
# Only the manual second-host campaign test/remote/run.sh is run by hand.
SUITE_RE='test/(run\.sh|[A-Za-z0-9_-]+/run\.sh|[A-Za-z0-9_-]+/\$|\$[A-Za-z_]+/)|for[[:space:]]+[a-z_]+[[:space:]]+in[^;]*(alertmail|cron|tui|zfsbackup|snapsend|scenarios|mediagate)'
lab_refuse() {
    echo "REFUSED (owner rule 2026-11-28, .claude/hooks/suites-on-pve9.sh, CLAUDE.md "SUITES"): $1. A lab suite runs only through ./test/remote-battery.sh <head> origin/main (battery) or ./test/remote-suite.sh <suite> <ref> (one suite); test/remote/run.sh by hand. No hand-written suite loops." >&2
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
    echo "REFUSED (owner rule, .claude/hooks/suites-on-pve9.sh): $1 does not run on this Windows box. Run it through ./test/remote-suite.sh <suite> <ref> or ./test/remote-battery.sh <head> origin/main, or let CI run it. Here: bash -n, cut-out cases." >&2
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
