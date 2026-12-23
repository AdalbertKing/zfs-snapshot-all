#!/bin/bash
# Tests for test/impact.sh -- the "what do I have to test?" resolver.
#
# No root, no ZFS, no network: this reads config files and prints plans.
#
# Two kinds of case here. Most run against small fixture graphs, so a change in
# the real deps.conf never breaks them. The last block deliberately does the
# opposite and runs --verify against the REAL tree: that assertion is the whole
# anti-drift mechanism, and a fixture cannot stand in for it.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
IMPACT="${IMPACT:-$REPO/test/impact.sh}"
FIX="$SCRIPT_DIR/fixtures"

[ -x "$IMPACT" ] || { echo "cannot find executable impact.sh at $IMPACT" >&2; exit 1; }

PASS=0
FAIL=0

# One place that knows how to strip the ANSI bold: the escape has now been
# mangled twice by edits that reached through another tool.
strip_ansi() { sed 's/\[[0-9;]*m//g'; }

check() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "PASS $label"; PASS=$((PASS + 1))
    else
        echo "FAIL $label"; echo "     expected: [$expected]"; echo "     actual:   [$actual]"
        FAIL=$((FAIL + 1))
    fi
}

# Strip the ANSI bold the headings use, so assertions match plain text.
run_impact() { IMPACT_CONF="$1" "$IMPACT" "${@:2}" 2>&1 | sed 's/\x1b\[[0-9;]*m//g'; }

echo "=== impact.sh tests ==="

# --- resolution --------------------------------------------------------------

OUT="$(run_impact "$FIX/basic.conf" -f snapsend.sh)"
check "a changed file names its own suite" "1" \
      "$(echo "$OUT" | grep -c 'test/snapsend/run.sh')"
check "a changed file names its manual obligation" "1" \
      "$(echo "$OUT" | grep -c 'manual-thing')"
check "a changed file names its contract" "1" \
      "$(echo "$OUT" | grep -c 'a-contract')"

# The transitive edge is the one worth pinning: it is derived from the code
# (snapsend.sh sources lib-zfs-snap.sh), not declared, so a refactor that moves
# the source line silently changes the answer.
OUT="$(run_impact "$FIX/basic.conf" -f lib-zfs-snap.sh)"
check "changing the lib pulls in its consumers' suites" "1" \
      "$(echo "$OUT" | grep -c 'test/snapsend/run.sh')"
check "changing the lib pulls in the consumers' manual obligations" "1" \
      "$(echo "$OUT" | grep -c 'manual-thing')"

OUT="$(run_impact "$FIX/basic.conf" -f README.md)"
check "a non-shell file with no obligations resolves to nothing" "1" \
      "$(echo "$OUT" | grep -c 'Nothing in the graph is affected')"

OUT="$(run_impact "$FIX/basic.conf" -f brand-new.sh)"
check "an undeclared shell file is reported, not silently ignored" "1" \
      "$(echo "$OUT" | grep -c 'NOT IN THE GRAPH')"

# --- --suites: the machine-readable form the CI gate consumes ----------------
# The gate greps this output for its own matrix name, so the contract is: bare
# suite names, one per line, and nothing else. A stray heading would be matched
# by grep -x and run a suite the change never touched; worse, a missing __ALL__
# on an unresolved file would SKIP one it did. Both are pinned here.
OUT="$(run_impact "$FIX/basic.conf" --suites -f snapsend.sh)"
check "--suites prints the bare suite name" "snapsend" "$OUT"
check "--suites emits no human headings (manual/contract excluded too)" "0" \
      "$(echo "$OUT" | grep -cE 'CHANGED|SUITES TO RUN|MANUAL|CONTRACT|manual-thing|a-contract')"

OUT="$(run_impact "$FIX/basic.conf" --suites -f README.md)"
check "--suites prints nothing for a file carrying no suite obligation" "" "$OUT"

OUT="$(run_impact "$FIX/basic.conf" --suites -f brand-new.sh)"
check "--suites falls back to __ALL__ on an undeclared shell file (never a silent skip)" "__ALL__" "$OUT"

# A change to the graph itself is __ALL__ even where deps.conf is declared (Reviewer, PR #1391
# B2): its own mapping (here snapsend) is not every suite a dropped mapping used to select.
GC="$(mktemp)"; { cat "$FIX/basic.conf"; printf '\n[file:test/deps.conf]\nsuites = snapsend\n'; } > "$GC"
OUT="$(run_impact "$GC" --suites -f test/deps.conf)"
check "E: --suites: a change to test/deps.conf is __ALL__, not its own mapping" "__ALL__" "$OUT"
OUT="$(run_impact "$GC" --suites -f snapsend.sh)"
check "E: --suites: ...while another file in the same graph still selects its suite" "snapsend" "$OUT"
rm -f "$GC"

# --- parsing -----------------------------------------------------------------
# A wrapped prose line containing '=' (e.g. "canmount=on") must extend the
# previous field, not start a new one. Getting this wrong truncates exactly the
# explanation an operator needs, and does it silently.
OUT="$(run_impact "$FIX/basic.conf" -f snapsend.sh)"
check "a wrapped line containing '=' continues the field" "1" \
      "$(echo "$OUT" | grep -c 'tail of the sentence survives')"

# A directory section ("test/fixtures/") has to cover files beneath it: the
# golden files ARE the gen-cron test, and enumerating them would go stale.
OUT="$(run_impact "$FIX/prefix.conf" -f some/dir/whatever.conf)"
check "a directory section covers files beneath it" "1"       "$(echo "$OUT" | grep -c 'test/run.sh')"
OUT="$(run_impact "$FIX/prefix.conf" -f other/thing.conf)"
check "a path outside every directory section still resolves to nothing" "1"       "$(echo "$OUT" | grep -c 'Nothing in the graph is affected')"

# --- drift detection ---------------------------------------------------------
# Each fixture below is a graph that is wrong in exactly one way.

verify_rc() { IMPACT_CONF="$1" "$IMPACT" --verify >/dev/null 2>&1; echo $?; }

check "verify rejects a one-sided contract membership" "1" "$(verify_rc "$FIX/asymmetric.conf")"
OUT="$(run_impact "$FIX/asymmetric.conf" --verify)"
check "verify names the asymmetric contract" "1" "$(echo "$OUT" | grep -c 'ASYMMETRIC')"

check "verify rejects a reference to an undeclared suite" "1" "$(verify_rc "$FIX/unknown-suite.conf")"

check "verify rejects a section for a file that does not exist" "1" "$(verify_rc "$FIX/missing-file.conf")"

# --- the real graph ----------------------------------------------------------
# Deliberately not a fixture: this is the assertion that keeps deps.conf honest
# as the tree changes. If it fails, the graph is stale -- that is the finding,
# not a broken test.
check "the REAL deps.conf is consistent with the REAL tree" "0"       "$("$IMPACT" --verify >/dev/null 2>&1; echo $?)"

# REV-20260809-082 F2. A SOURCE edge that exists in the code must exist in the
# graph. B1 made zfs-backup.sh source lib-profile.sh, so a change to the profile
# boundary can now break the runtime -- but the graph routed such a change only
# to `profiles`, and the runtime suite that would have caught it was never
# selected.
#
# Asserted against the RESOLVED PLAN, through the real `-f` interface, never
# against deps.conf text. The first version tried `--for`/`--suites-for`, which
# impact.sh does not have, and fell through a `|| true` to grepping the
# declaration -- so it proved the file had been edited and would have passed even
# if resolution stopped selecting the suite entirely (REV-20260809-082 V2). The
# fallback I added to make the test robust is exactly what made it measure the
# wrong thing.
plan="$("$IMPACT" -f lib-profile.sh 2>&1)"
check "a lib-profile.sh change resolves to the profiles suite" "1"       "$(printf '%s
' "$plan" | grep -c 'test/profiles/run.sh')"
check "a lib-profile.sh change ALSO resolves to the runtime suite that consumes it" "1"       "$(printf '%s
' "$plan" | grep -c 'test/zfsbackup/run.sh')"

# REV-20261223-B44 F1: the guard's list of changed files is proved on real ZFS in test/snapsend
# (section A7); a change to the guard alone has to select it.
check "growth-guard.sh selects its real-ZFS suite too" "alertmail snapsend" \
      "$("$IMPACT" --suites -f hostscripts/growth-guard.sh 2>&1 | tr -s ' \n' '\n\n' | grep -x 'alertmail\|snapsend' | sort | tr '\n' ' ' | sed 's/ $//')"

OUT="$("$IMPACT" --graph)"
check "the graph renders as mermaid" "1" "$(echo "$OUT" | grep -c '^graph LR')"
check "the graph includes contract nodes" "1" \
      "$(echo "$OUT" | grep -c 'contract: recv-side-creation')"

# Mermaid node ids may only hold word characters. A path-derived id like
# "F_test/impact/run_sh" parses as a link and silently breaks the whole
# diagram -- the file still appears in the source, so it is easy to miss.
check "graph node ids are mermaid-safe" "0" \
      "$("$IMPACT" --graph | grep -cE '^  [A-Za-z]_[A-Za-z0-9_]*[/.]')"
# Match the node DECLARATION, not every mention: the same id also appears on
# each edge line, so a bare name count is not a fact about the graph.
check "a path-named file still gets a node" "1" \
      "$("$IMPACT" --graph | grep -c 'F_test_impact_run_sh(\[')"

# Derived from the graph, not hardcoded: a count literal here would have to be
# edited every time a suite is added, and the version that goes stale is the
# assertion, not the code.
OUT="$("$IMPACT" --all 2>&1 | sed 's/\x1b\[[0-9;]*m//g')"
check "--all lists every declared suite" "$(grep -c '^\[suite:' "$REPO/test/deps.conf")" \
      "$(echo "$OUT" | grep -cE '^  (sudo )?\./test/')"

# --- REV-20261116-199: a range git cannot diff fails; never an empty selection -
# A disposable repository: c1 (root) -> c2 edits snapsend.sh -> c3 adds README.md,
# plus an unrelated root commit. The copy of impact.sh lives in it, because impact.sh
# diffs the repository it sits in.
SEL="$(mktemp -d)"
mkdir -p "$SEL/test" && cp "$IMPACT" "$SEL/test/impact.sh"
( cd "$SEL" && git init -q && git config user.email t@example.invalid && git config user.name t \
  && echo a > snapsend.sh && git add . && git commit -qm c1 \
  && echo b >> snapsend.sh && git commit -qam c2 \
  && echo r > README.md && git add README.md && git commit -qm c3 ) >/dev/null 2>&1
SEL_OTHER="$(git -C "$SEL" commit-tree "$(git -C "$SEL" mktree </dev/null)" -m other 2>/dev/null)"
sel() { local o; o=$(IMPACT_CONF="$FIX/basic.conf" "$SEL/test/impact.sh" --suites "$1" 2>/dev/null); echo "${o:+$o }rc=$?"; }
check "199: a code change still selects its suite"              "snapsend rc=0" "$(sel HEAD~2...HEAD~1)"
check "199: a docs-only range is a legitimate empty selection"  "rc=0"          "$(sel HEAD~1...HEAD)"
check "199: an equal range is an empty selection, not an error" "rc=0"          "$(sel HEAD...HEAD)"
check "199: a single ref still falls back to <ref>..HEAD"       "snapsend rc=0" "$(sel HEAD~2)"
check "199: a missing base fails (rc 2), never zero suites"     "rc=2"          "$(sel missing-ref...HEAD)"
check "199: unrelated histories fail (rc 2), never zero suites" "rc=2"          "$(sel "$SEL_OTHER"...HEAD)"
check "199: the failure says why" "1" \
      "$(IMPACT_CONF="$FIX/basic.conf" "$SEL/test/impact.sh" --suites missing-ref...HEAD 2>&1 >/dev/null | grep -c 'refusing an empty selection')"
rm -rf "$SEL"

# remote-battery.sh over a stand-in remote-suite.sh: a selection that fails must not
# end in rc 0, and a suite that only a person can run must not be counted as run.
BATTERY="${BATTERY:-$REPO/test/remote-battery.sh}"
BAT="$(mktemp -d)"; mkdir -p "$BAT/test" && cp "$BATTERY" "$BAT/test/remote-battery.sh"
printf '#!/bin/bash\n[ "$1" = list ] && { echo "impact.sh: git diff failed" >&2; exit 2; }\necho PASS=1 FAIL=0; echo remote-suite: RESULT suite=$1 tree=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa rc=0\n' > "$BAT/test/remote-suite.sh"
chmod +x "$BAT/test/remote-battery.sh" "$BAT/test/remote-suite.sh"
"$BAT/test/remote-battery.sh" somesha >/dev/null 2>&1; rc=$?
check "199: battery: a failed selection is not rc 0" "1" "$(( rc != 0 ))"
printf '#!/bin/bash\n[ "$1" = list ] && { echo tree:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; printf "remote\\nsnapsend\\n"; exit 0; }\necho PASS=1 FAIL=0; echo remote-suite: RESULT suite=$1 tree=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa rc=0\n' > "$BAT/test/remote-suite.sh"
OUT="$("$BAT/test/remote-battery.sh" somesha 2>&1)"; rc=$?
check "199: battery: the manual suite is reported NOT run" "1" \
      "$(printf '%s\n' "$OUT" | tail -n 1 | grep -c '1 suite(s) run at somesha.*rc=3; NOT run (manual): remote')"
check "199: battery: a manual suite still owed is rc 3, not 0" "3" "$rc"
printf '#!/bin/bash\n[ "$1" = list ] && { echo tree:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; echo remote; exit 0; }\necho PASS=1 FAIL=0; echo remote-suite: RESULT suite=$1 tree=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa rc=0\n' > "$BAT/test/remote-suite.sh"
"$BAT/test/remote-battery.sh" somesha >/dev/null 2>&1; rc=$?
check "199: battery: only the manual suite impacted -> rc 3, not 0" "3" "$rc"

# Workflow V6 S6 (owner 2026-11-28, "Testy na lab?"): the lab runs only what CI cannot. The
# battery ran every impacted suite serially (37 suites: 1754 s) and the dispatched matrix
# ran the CI-capable ones again. With a ci-suites.sh beside it, those are left to CI.
printf '#!/bin/bash\n[ "$1" = list ] && { echo tree:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; printf "tui\\nsnapsend\\n"; exit 0; }\necho "ran $1" >> "%s/ran"; echo PASS=1 FAIL=0; echo remote-suite: RESULT suite=$1 tree=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa rc=0\n' "$BAT" > "$BAT/test/remote-suite.sh"
printf '#!/bin/bash\necho tui\necho cron\n' > "$BAT/test/ci-suites.sh"; chmod +x "$BAT/test/ci-suites.sh"
echo '[suite:tui]' > "$BAT/test/deps.conf"
git -C "$BAT" init -q; git -C "$BAT" config user.email t@example.invalid; git -C "$BAT" config user.name t
git -C "$BAT" add test/ci-suites.sh test/deps.conf; git -C "$BAT" commit -qm graph
: > "$BAT/ran"; OUT="$("$BAT/test/remote-battery.sh" HEAD base1 2>&1)"; rc=$?
check "V6: battery: a CI-capable suite is not run on the lab" "ran snapsend" "$(cat "$BAT/ran")"
check "V6: battery: ...it is named as left to CI, and the lab part alone is rc 0" "1:0" \
      "$(printf '%s\n' "$OUT" | grep -c '^CI   tui '):$rc"
check "V6: battery: the summary counts both parts" "1" \
      "$(printf '%s\n' "$OUT" | tail -n 1 | grep -c '1 suite(s) run at HEAD against base1, .*rc=0; left to the CI matrix: 1')"
# The CI list must be the candidate's own (Reviewer, PR #1387): a checkout whose graph
# differs from the ref's, or a ref that does not resolve here, leaves nothing to CI.
echo '[suite:other]' >> "$BAT/test/deps.conf"
: > "$BAT/ran"; "$BAT/test/remote-battery.sh" HEAD >/dev/null 2>&1
check "V6: battery: a graph that is not the ref's -> everything runs here" "ran tui ran snapsend" "$(tr '\n' ' ' < "$BAT/ran" | sed 's/ $//')"
git -C "$BAT" checkout -q -- test/deps.conf
: > "$BAT/ran"; "$BAT/test/remote-battery.sh" nosuchref >/dev/null 2>&1
check "V6: battery: a ref that does not resolve here -> everything runs here" "ran tui ran snapsend" "$(tr '\n' ' ' < "$BAT/ran" | sed 's/ $//')"
: > "$BAT/ran"; "$BAT/test/remote-battery.sh" --all HEAD >/dev/null 2>&1
check "V6: battery: --all runs every impacted suite here" "ran tui ran snapsend" "$(tr '\n' ' ' < "$BAT/ran" | sed 's/ $//')"
# Fail safe: a ci-suites.sh that answers nothing must not shrink the lab run.
printf '#!/bin/bash\nexit 1\n' > "$BAT/test/ci-suites.sh"; git -C "$BAT" commit -qam nolist
: > "$BAT/ran"; "$BAT/test/remote-battery.sh" HEAD >/dev/null 2>&1
check "V6: battery: no CI list -> everything runs here" "ran tui ran snapsend" "$(tr '\n' ' ' < "$BAT/ran" | sed 's/ $//')"
# __ALL__ (an unknown file, or the graph changed) is decided by `list` on the test host, which
# also names the CANDIDATE's suites as all:<suite> (Reviewer, PR #1391 B2). The refs need not
# exist in this checkout, and the suites run are the host's names, not this checkout's
# runners: `oncand` has no runner here and this checkout's own `zz` is not run.
mkdir -p "$BAT/test/zz"; printf '#!/bin/bash\n' > "$BAT/test/zz/run.sh"; chmod +x "$BAT/test/zz/run.sh"
printf '#!/bin/bash\n[ "$1" = list ] && { echo tree:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; printf "__ALL__\\nall:gencron\\nall:oncand\\n"; exit 0; }\necho "ran $1" >> "%s/ran"; echo PASS=1 FAIL=0; echo remote-suite: RESULT suite=$1 tree=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa rc=0\n' "$BAT" > "$BAT/test/remote-suite.sh"
: > "$BAT/ran"; "$BAT/test/remote-battery.sh" --all nosuchref nosuchbase >/dev/null 2>&1; rc=$?
check "E: battery: __ALL__ from the host, refs missing here -> the host's suites run" "ran gencron ran oncand:0" "$(tr '\n' ' ' < "$BAT/ran" | sed 's/ $//'):$rc"
# Fail closed: __ALL__ that names no suite is a failed selection, not an empty run.
printf '#!/bin/bash\n[ "$1" = list ] && { echo tree:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; echo __ALL__; exit 0; }\necho "ran $1" >> "%s/ran"; echo PASS=1 FAIL=0; echo remote-suite: RESULT suite=$1 tree=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa rc=0\n' "$BAT" > "$BAT/test/remote-suite.sh"
: > "$BAT/ran"; "$BAT/test/remote-battery.sh" nosuchref >/dev/null 2>&1; rc=$?
check "E: battery: __ALL__ without suite names -> rc 2, nothing runs" "2:" "$rc:$(cat "$BAT/ran")"
# IN PARALLEL (owner 2026-12-23): REMOTE_BATTERY_SLOTS. The stand-in writes when each suite starts
# and ends, on which host and in which clone; `slowa`/`slowb` can only end once both have started.
bat_par() {   # <slots> <list> [env] -> OUT, rc, $BAT/ev
    : > "$BAT/ev"; rm -f "$BAT"/up.*
    OUT="$(env ${3:-X=1} BAT_LIST="$2" BATD="$BAT" REMOTE_BATTERY_POLL=0.1 REMOTE_BATTERY_SLOTS="$1" "$BAT/test/remote-battery.sh" --all HEAD base1 2>&1)"; rc=$?
}
cat > "$BAT/test/remote-suite.sh" <<'ST'
#!/bin/bash
[ "$1" = list ] && { echo "list $REMOTE_SUITE_HOST" >> "$BATD/ev"; [ "$BAT_LIST" = none ] && exit 0; echo tree:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; printf '%s\n' $BAT_LIST; exit 0; }
echo "start $1 $REMOTE_SUITE_HOST $REMOTE_SUITE_CLONE $(ls "$BATD"/up.* 2>/dev/null | wc -l)" >> "$BATD/ev"; : > "$BATD/up.$1"
case "$1" in
    slowa) o=slowb ;; slowb) o=slowa ;; *) o="" ;;
esac
if [ -n "$o" ]; then : > "$BATD/met.$1"; for _ in $(seq 100); do [ -e "$BATD/met.$o" ] && break; sleep 0.1; done; [ -e "$BATD/met.$o" ] || { echo "FAIL $1 ran alone"; exit 1; }; fi
sleep 0.2; rm -f "$BATD/up.$1"
[ "$1" = badone ] && { echo "FAIL the case"; echo "PASS=1 FAIL=1"; exit 1; }
[ "$1" = skipone ] && { echo "SKIP: no parent dataset hdd -- nothing was tested"; exit 3; }
[ "$1" = mute ] && exit 0
r="suite=$1 tree=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa rc=0"
case "$1" in noreceipt) r="" ;; othertree) r="suite=$1 tree=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab rc=0" ;; othersuite) r="suite=aaa tree=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa rc=0" ;; otherrc) r="${r%0}1" ;; esac
echo "PASS=1 FAIL=0"; [ -z "$r" ] || echo "remote-suite: RESULT $r"
ST
rm -f "$BAT"/met.*; bat_par "h1 h1" "slowa slowb"
check "slots: two suites run at the same time, one host twice, a clone each" "0:2:1" \
      "$rc:$(grep '^start' "$BAT/ev" | cut -d' ' -f4 | sort -u | wc -l):$(grep '^start' "$BAT/ev" | cut -d' ' -f3 | sort -u | wc -l)"
bat_par "h1=aaa,bbb h2" "ccc ddd aaa"
check "slots: a limited slot gets only its suites, the selection is asked on the first host" "list h1|ccc h2|ddd h2" \
      "$(grep '^list' "$BAT/ev")|$(grep '^start \(ccc\|ddd\)' "$BAT/ev" | cut -d' ' -f2,3 | sort | tr '\n' '|' | sed 's/|$//')"
check "slots: every suite reports, with its host" "0:3:1" \
      "$rc:$(printf '%s\n' "$OUT" | grep -c '^PASS .*\[h[12]\]$'):$(printf '%s\n' "$OUT" | tail -n 1 | grep -c '3 suite(s) run')"
bat_par "h1=aaa h2=bbb" "aaa ccc"
check "slots: a suite no slot takes -> rc 2, nothing starts" "2:0" "$rc:$(grep -c '^start' "$BAT/ev")"
bat_par "h1 h2" "aaa badone bbb"
check "slots: a failing suite is rc 1, is not tried on the other host, the others still run" "1:1:3" \
      "$rc:$(grep -c '^start badone' "$BAT/ev"):$(grep -c '^start' "$BAT/ev")"
bat_par "h1 h2" "skipone remote"
check "slots: a suite that tested nothing is a failure and says why; remote stays manual" "1:1:0" \
      "$rc:$(printf '%s\n' "$OUT" | grep -c '^FAIL skipone  SKIP: no parent'):$(grep -c '^start remote' "$BAT/ev")"
bat_par "h1 h2 h2" "alertmail quiesce aaa bbb"
check "slots: tester suites run last, each alone" "0:alertmail 0 quiesce 0" \
      "$rc:$(grep '^start \(alertmail\|quiesce\)' "$BAT/ev" | awk '{ print $2, $5 }' | sort | tr '\n' ' ' | sed 's/ $//')"
bat_par 'h1;id' "aaa"; a=$rc; bat_par "h1=" "aaa"
check "slots: a word that is not HOST or HOST=suites -> rc 2, nothing asked" "2:2:0" "$a:$rc:$(wc -l < "$BAT/ev" | tr -d ' ')"
bat_par "" "aaa badone"
check "slots: unset -> one after another, a failure is rc 1" "1:aaa 0 badone 0" \
      "$rc:$(grep '^start' "$BAT/ev" | awk '{ print $2, $NF }' | tr '\n' ' ' | sed 's/ $//')"
# rc 0 is not a result (Reviewer, PR #1821 F1): silence, no receipt, or a receipt of another tree,
# suite or rc is a failure, with slots and without them; a selection that says nothing is rc 2.
bat_par "h1 h2" "mute noreceipt othertree othersuite otherrc aaa"; a="$rc:$(printf '%s\n' "$OUT" | grep -c '^FAIL .* rc 0 without a result'):$(printf '%s\n' "$OUT" | grep -c '^PASS')"
bat_par "" "mute aaa"
check "battery: rc 0 without this suite's result on this tree is a failure" "1:5:1 1:1:1" "$a $rc:$(printf '%s\n' "$OUT" | grep -c '^FAIL mute'):$(printf '%s\n' "$OUT" | grep -c '^PASS aaa')"
bat_par "h1" "none"; check "battery: a selection with rc 0 and no output is rc 2, not an empty run" "2" "$rc"
rm -rf "$BAT"

# test/wait-gates.sh (owner 2026-12-23): may the lab battery start? Only the gates count, every one
# of them has to be listed and to have succeeded, and what cannot be read is never green.
WG="$(mktemp -d)"; mkdir -p "$WG/test"; cp "$REPO/test/wait-gates.sh" "$WG/test/"
printf '#!/bin/bash\ncat "%s/p${2##*page=}.json"\n' "$WG" > "$WG/test/gh-api.sh"; chmod +x "$WG/test/"*
wg() {   # <name=status:conclusion>... -> "rc"; page 1 holds 30 suites, the gates are on page 2
    local g sep="" st i; rm -f "$WG"/p*.json
    { printf '{"check_runs":['; for i in $(seq 30); do printf '%s{"name":"suite %s","status":"completed","conclusion":"failure"}' "$sep" "$i"; sep=,; done; echo ']}'; } > "$WG/p1.json"
    sep=""; { printf '{"check_runs":['
    while IFS= read -r g; do
        st=completed:success; for i in "$@"; do case "$g" in "${i%%=*}"*) st="${i#*=}" ;; esac; done
        [ "$st" = absent ] && continue
        printf '%s{"name":"%s","status":"%s","conclusion":"%s"}' "$sep" "$g" "${st%%:*}" "${st#*:}"; sep=,
    done <<< "$WGATES"; echo ']}'; } > "$WG/p2.json"
    [ -z "${WG_CUT:-}" ] || echo 'not json' > "$WG/p$WG_CUT.json"
    WAIT_GATES_TRIES=1 WAIT_GATES_POLL=0 "$WG/test/wait-gates.sh" 5a83a5433a4de0a3ec8c2884aa4b4293a2ebc74f > "$WG/out" 2>&1; echo $?
}
WGATES="$(sed -n '/^GATES="/,/"$/p' "$REPO/test/wait-gates.sh" | sed 's/^GATES="//; s/"$//')"
check "wait-gates: its list is every gate job of the workflow, and evalfree" \
      "$( { sed -n '/^jobs:/,$p' "$REPO/.github/workflows/tests.yml" | sed -n 's/^    name: //p' | grep -v 'matrix.suite\|which suites this run owes\|merge a reviewer-only\|what this workflow did NOT run'; echo evalfree; } | tr -d '\r' | sort)" \
      "$(printf '%s\n' "$WGATES" | sort)"
check "wait-gates: gates green on page 2, suites red on page 1 -> rc 0" "0" "$(wg)"
check "wait-gates: a red gate -> rc 1, named" "1:1" "$(wg dependency=completed:failure):$(grep -c 'FAILED: dependency graph' "$WG/out")"
check "wait-gates: a skipped or cancelled gate is not green" "1:1" "$(wg review\ cov=completed:skipped):$(wg evalfree=completed:cancelled)"
check "wait-gates: a gate running, or not listed yet -> rc 2" "2:2" "$(wg release=in_progress:null):$(wg evalfree=absent)"
check "wait-gates: a page that cannot be read -> rc 2, never green" "2:2" "$(WG_CUT=2 wg):$(WG_CUT=1 wg)"
wg > /dev/null; printf '#!/bin/bash\ncat "%s/p${2##*page=}.json"; exit 1\n' "$WG" > "$WG/test/gh-api.sh"
WAIT_GATES_TRIES=1 WAIT_GATES_POLL=0 "$WG/test/wait-gates.sh" 5a83a5433a4de0a3ec8c2884aa4b4293a2ebc74f > /dev/null 2>&1
check "wait-gates: a failed call is not read, whatever it printed -> rc 2" "2" "$?"
"$WG/test/wait-gates.sh" HEAD > /dev/null 2>&1; check "wait-gates: a short or symbolic ref -> rc 3" "3" "$?"
rm -rf "$WG"

# E-R1 (reviewer, #1391): whether a suite exists is asked on the test host, at <ref>. A
# suite that only the candidate has must not be refused by an older local checkout. A
# stand-in plink records the command the host would get; nothing leaves this machine.
RSUITE="${RSUITE:-$REPO/test/remote-suite.sh}"
RS="$(mktemp -d)"; mkdir -p "$RS/test" "$RS/bin" && cp "$RSUITE" "$RS/test/remote-suite.sh"
printf '#!/bin/bash\nprintf "%%s" "$3" > "%s/cmd"\necho PASS=1 FAIL=0\n' "$RS" > "$RS/bin/plink"
chmod +x "$RS/test/remote-suite.sh" "$RS/bin/plink"
PATH="$RS/bin:$PATH" "$RS/test/remote-suite.sh" onlycand somesha >/dev/null 2>&1; rc=$?
check "E-R1: a suite missing locally reaches the host" "0" "$rc"
check "E-R1: the host checks the runner after checking out the ref" "1" \
      "$(grep -A1 'git checkout -q -f -B remotesuite somesha' "$RS/cmd" 2>/dev/null | grep -c 'x ./test/onlycand/run.sh ]')"
rm -f "$RS/cmd"
PATH="$RS/bin:$PATH" "$RS/test/remote-suite.sh" 'only;cand' somesha >/dev/null 2>&1; rc=$?
check "E-R1: a name that is not a bare word is refused here" "1:0" "$rc:$([ -f "$RS/cmd" ] && echo 1 || echo 0)"
rm -rf "$RS"

# remote-suite.sh for real, its host being this machine: the stand-in plink runs the command it is
# given, with the repository, the key and the result store moved into a temporary directory.
RL="$(mktemp -d)"; mkdir -p "$RL/test" "$RL/bin" "$RL/o/test/one" "$RL/cache"; cp "$RSUITE" "$RL/test/remote-suite.sh"
cat > "$RL/bin/plink" <<ST
#!/bin/bash
echo \$\$ > "$RL/plink.pid"
c="\${3//\/var\/tmp\/remote-suite-cache/$RL/cache}"; c="\${c//https:\/\/github.com\/AdalbertKing\/zfs-snapshot-all.git/$RL/o}"
bash -c "\${c//\/root\/.ssh\/zfs-dev-readonly/$RL/nokey}"; exit \$?
ST
cat > "$RL/o/test/one/run.sh" <<'ST'
#!/bin/bash
[ "$(cat tree)" = mute ] && exit 0
echo "ran" >> "$RLD/runs"; a=$(cat tree); [ "$a" = slow ] && { : > "$RLD/started"; sleep 3; }
echo "began $a ended $(cat tree)"; echo "PASS=1 FAIL=0"
ST
chmod +x "$RL/test/remote-suite.sh" "$RL/bin/plink" "$RL/o/test/one/run.sh"
git -C "$RL/o" init -q; git -C "$RL/o" config user.email t@example.invalid; git -C "$RL/o" config user.name t
for i in fast slow mute; do echo "$i" > "$RL/o/tree"; git -C "$RL/o" add -A; git -C "$RL/o" commit -qm "$i"; git -C "$RL/o" branch "$i"; done
rl() { RLD="$RL" PATH="$RL/bin:$PATH" REMOTE_SUITE_CLONE="$RL/${2:-c}/clone" "$RL/test/remote-suite.sh" one "origin/$1" 2>&1; }
OUT="$(rl fast)"; rc=$?; r1="$(printf '%s\n' "$OUT" | grep '^remote-suite: RESULT suite=one tree=[0-9a-f]\{40\} rc=0$')"
OUT="$(rl fast)"; check "remote-suite: a run ends with its receipt, and the stored result with the same one" "0:0:1:1:1" \
      "$rc:$?:$(printf '%s\n' "$OUT" | grep -c CACHED):$(printf '%s\n' "$OUT" | grep -cxF -- "${r1:-none}"):$(wc -l < "$RL/runs" | tr -d ' ')"
for i in "$RL"/cache/one-*.rc; do : > "$i"; done; OUT="$(rl fast)"
check "remote-suite: a stored log without its rc is not a result, the suite runs again" "0:2" "$(printf '%s\n' "$OUT" | grep -c CACHED):$(wc -l < "$RL/runs" | tr -d ' ')"
OUT="$(rl mute)"; rc=$?; OUT="$OUT
$(rl mute)"
check "remote-suite: a suite that exits 0 and prints nothing gives no result, and none is stored" "1:0:2" \
      "$rc:$(printf '%s\n' "$OUT" | grep -c 'RESULT suite\|CACHED'):$(printf '%s\n' "$OUT" | grep -c 'NO RESULT: it printed nothing')"
# Two calls on one clone (Reviewer, PR #1821 F2): the second starts while the first one's suite runs.
# `cut`: the first caller is killed there, as when its connection drops, and the suite lives on.
for how in both cut; do
    rm -rf "$RL"/cache/one-* "$RL/started"; rl slow > "$RL/a" & p=$!
    for _ in $(seq 100); do [ -e "$RL/started" ] && break; sleep 0.1; done
    [ "$how" = both ] || kill -9 "$(cat "$RL/plink.pid")"
    rl fast > "$RL/b"; rcb=$?; wait "$p" 2>/dev/null
    check "remote-suite: a second run on the same clone waits, each tests its own tree ($how)" "0:1:0:1" \
          "$rcb:$(grep -c '^began fast ended fast$' "$RL/b"):$(cat "$RL"/cache/one-*.log | grep -vc '^began slow ended slow$\|^began fast ended fast$\|^PASS='):$(cat "$RL"/cache/one-*.log | grep -c '^began slow ended slow$')"
done
# The same suite in two clones of one host: one runs, the other gets its stored result.
rm -rf "$RL"/cache/one-* "$RL/started" "$RL/runs"; rl slow c > "$RL/a" & p=$!; rl slow d > "$RL/b"; wait "$p"
check "remote-suite: the same suite on two clones runs once, both get the result" "1:2" \
      "$(wc -l < "$RL/runs" | tr -d ' '):$(cat "$RL/a" "$RL/b" | grep -c '^remote-suite: RESULT suite=one .* rc=0$')"
rm -rf "$RL"

# ci-suites.sh --impacted: a dispatched matrix ran all 51 suites for any diff. The list is
# cut to what impact.sh names, and every doubt widens it back to the whole list.
CIS="$(mktemp -d)"; mkdir -p "$CIS/test" && cp "$REPO/test/ci-suites.sh" "$CIS/test/ci-suites.sh"
printf '[suite:a]\nneeds = nothing\n[suite:b]\nneeds = nothing\n[suite:z]\nneeds = root, zfs\n' > "$CIS/test/deps.conf"
git -C "$CIS" init -q; git -C "$CIS" config user.email t@example.invalid; git -C "$CIS" config user.name t
echo 1 > "$CIS/x.sh"; git -C "$CIS" add -A; git -C "$CIS" commit -qm one
echo 2 > "$CIS/x.sh"; git -C "$CIS" commit -qam two
echo 2 > "$CIS/lib-cron.sh"; git -C "$CIS" add -A; git -C "$CIS" commit -qm hub
stub() { printf '#!/bin/bash\n%s\n' "$1" > "$CIS/impact-stub.sh"; chmod +x "$CIS/impact-stub.sh"; }
cis() { IMPACT="$CIS/impact-stub.sh" "$CIS/test/ci-suites.sh" "$@" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }
stub 'printf "a\nz\n"'
check "V6: ci-suites --impacted: only the impacted CI suites" "a" "$(cis --impacted=HEAD~2...HEAD~1)"
check "V6: ci-suites --impacted --json" '["a"]' "$(cis --json --impacted=HEAD~2...HEAD~1)"
stub 'echo z'
check "V6: ci-suites --impacted: nothing CI can run -> an empty matrix" '[]' "$(cis --impacted=HEAD~2...HEAD~1 --json)"
stub 'echo __ALL__'
check "V6: ci-suites --impacted: a file outside the graph -> every CI suite" "a b" "$(cis --impacted=HEAD~2...HEAD~1)"
stub 'exit 2'
check "V6: ci-suites --impacted: impact.sh fails -> every CI suite" "a b" "$(cis --impacted=HEAD~2...HEAD~1)"
stub 'echo a'
check "V6: ci-suites --impacted: a hub library in the range -> every CI suite" "a b" "$(cis --impacted=HEAD~1...HEAD)"
check "V6: ci-suites --impacted: a range git cannot diff -> every CI suite" "a b" "$(cis --impacted=nosuch...HEAD)"
# A reviewer-only Pull Request (owner, #1383 2026-12-05): the impacted suites plus the ones
# branch protection requires, so every required check still posts; other names are ignored.
stub 'echo z'
check "V6.3: --keep: a review-only diff runs only the required CI suites" "b" "$(cis --impacted=HEAD~2...HEAD~1 --keep='bash -n on every tracked shell script,b,impact')"
stub 'echo a'
check "V6.3: --keep: impacted and required together, each once" "a b" "$(cis --impacted=HEAD~2...HEAD~1 --keep=a,b)"
check "V6.3: --keep: a hub in the range still widens to every CI suite" "a b" "$(cis --impacted=HEAD~1...HEAD --keep=a)"
check "V6: ci-suites: without a range the list is whole" "a b" "$(cis)"
# A change to the graph itself runs every CI suite (Reviewer, PR #1391 B1: a union of the old
# and the new graph's answers lost obligations -- impact.sh takes one file per -f, and a
# rename hides the old path). The stub answers "a" only, as the new graph would.
echo 3 > "$CIS/x.sh"; printf '[suite:c]\nneeds = nothing\n' >> "$CIS/test/deps.conf"
git -C "$CIS" add -A; git -C "$CIS" commit -qm graph
stub 'echo a'
check "E: ci-suites --impacted: the graph changed -> every CI suite" "a b c" "$(cis --impacted=HEAD~1...HEAD)"
rm -rf "$CIS"

# code-tree.sh: the fingerprint test evidence is keyed to (Workflow V6 S6). Prose no suite
# reads must not change it; a docs path the graph maps to a suite must (Reviewer, PR #1387:
# the old key left out all of docs/, so a changed example config returned a stored result).
CT="$(mktemp -d)"; mkdir -p "$CT/test" "$CT/docs/examples" "$CT/release" && cp "$REPO/test/code-tree.sh" "$CT/test/code-tree.sh"
printf '[file:docs/examples/]\nsuites = configexamples\n[file:release/README.md]\nsuites    = release\n[file:docs/internal/x.sh]\nnote = no suite\n[suite:release]\nneeds = nothing\n' > "$CT/test/deps.conf"
echo a > "$CT/a.sh"; echo n > "$CT/NOTES.md"; echo d > "$CT/docs/d.md"; echo e > "$CT/docs/examples/e.conf"; echo r > "$CT/release/README.md"
git -C "$CT" init -q; git -C "$CT" config user.email t@example.invalid; git -C "$CT" config user.name t
git -C "$CT" add -A; git -C "$CT" commit -qm one
ct() { "$CT/test/code-tree.sh" "$@" 2>/dev/null; }
K0="$(ct)"
check "V6: code-tree: a fingerprint is 40 hex digits" "1" "$(printf '%s' "$K0" | grep -cE '^[0-9a-f]{40}$')"
echo n2 > "$CT/NOTES.md"; echo d2 > "$CT/docs/d.md"; mkdir -p "$CT/docs/internal"; echo v > "$CT/docs/internal/REV.md"
git -C "$CT" add -A; git -C "$CT" commit -qm prose
check "V6: code-tree: prose no suite reads leaves it unchanged" "$K0" "$(ct)"
check "V6: code-tree: ...and an older commit can be asked for by name" "$K0" "$(ct HEAD~1)"
echo e2 > "$CT/docs/examples/e.conf"; git -C "$CT" commit -qam example; K1="$(ct)"
check "V6: code-tree: a docs path the graph maps to a suite changes it" "1" "$([ -n "$K1" ] && [ "$K1" != "$K0" ] && echo 1)"
echo r2 > "$CT/release/README.md"; git -C "$CT" commit -qam readme; K2="$(ct)"
check "V6: code-tree: a mapped Markdown file changes it" "1" "$([ -n "$K2" ] && [ "$K2" != "$K1" ] && echo 1)"
echo a2 > "$CT/a.sh"; git -C "$CT" commit -qam code
check "V6: code-tree: code changes it" "1" "$([ -n "$(ct)" ] && [ "$(ct)" != "$K2" ] && echo 1)"
"$CT/test/code-tree.sh" nosuch >/dev/null 2>&1
check "V6: code-tree: a commit that does not exist is rc 2, no fingerprint" "2" "$?"
rm -rf "$CT"

# .claude/hooks/suites-on-pve9.sh: no hand-written loop over suites, on any platform. The
# rule was enforced only on Windows and over plink; on 2026-11-28 a session on Linux wrote
# its own parallel runner (E149). The hook reads the tool call as JSON on stdin and refuses
# with rc 2. These run on whatever platform the suite runs on: the loop part is the same
# everywhere, and off Windows one named suite stays allowed.
HOOK="$REPO/.claude/hooks/suites-on-pve9.sh"
hook_rc() { printf '{"tool_input":{"command":%s}}' "$1" | bash "$HOOK" >/dev/null 2>&1; echo $?; }
HK="$(mktemp -d)"
LOOPVAR='$s'   # kept out of the literals below so this file never reads as a loop itself
check "hook: a for-loop over suites is refused" "2" \
      "$(hook_rc "\"for s in cron tui; do ./test/${LOOPVAR}/run.sh; done\"")"
check "hook: ...also with a quoted or braced name, and with xargs" "2:2:2" \
      "$(hook_rc "\"for s in a b; do bash test/\\\"${LOOPVAR}\\\"/run.sh; done\""):$(hook_rc "\"for s in a b; do test/\${s}/run.sh; done\""):$(hook_rc "\"ls test | xargs -I{} ./test/{}/run.sh\"")"
printf '#!/bin/bash\nwhile read -r s; do "./test/%s/run.sh"; done\n' "$LOOPVAR" > "$HK/runner"
check "hook: a scratch script that loops over suites is refused" "2" "$(hook_rc "\"bash $HK/runner\"")"
printf 'notes: test/%s/run.sh was the mistake\n' "$LOOPVAR" > "$HK/notes.txt"
check "hook: a text file that only mentions the pattern is not a script" "0" "$(hook_rc "\"git commit -F $HK/notes.txt\"")"
check "hook: the battery, one remote suite and bash -n stay allowed" "0:0:0" \
      "$(hook_rc '"./test/remote-battery.sh origin/x origin/main"'):$(hook_rc '"./test/remote-suite.sh tui origin/x only=f2"'):$(hook_rc '"for f in test/*.sh; do bash -n \"$f\"; done"')"
# R16.4: code is edited with the Edit tool, never by an inline Python program that rewrites
# the file (E141, E146, E150: the third repeat, so it is a refusal now, not a sentence).
check "hook: an inline Python program that writes a file is refused" "2:2" \
      "$(hook_rc "\"python3 - <<'EOF'\\np='x.sh'; s=open(p).read(); open(p,'w').write(s)\\nEOF\""):$(hook_rc "\"python -c \\\"open('x.sh', 'a').write('y')\\\"\"")"
check "hook: reading with Python stays allowed" "0" \
      "$(hook_rc "\"python3 -c \\\"import json; print(json.load(open('x.json')))\\\"\"")"
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) check "hook: on Windows one named suite is refused" "2" "$(hook_rc '"./test/tui/run.sh"')" ;;
    *)                    check "hook: off Windows one named suite is allowed" "0" "$(hook_rc '"./test/tui/run.sh"')"
                          # This file holds the loop pattern as test data; tracked code is not scanned.
                          check "hook: a tracked script is not scanned (it is reviewed code)" "0" "$(hook_rc '"./test/impact/run.sh"')" ;;
esac
rm -rf "$HK"

# .claude/hooks/merge-on-green.sh (Workflow V6.5 S9): the release PR #1611 was merged with the
# coverage check red. A merge call passes only for one endpoint, bound to the checked head by
# the payload's sha, with coverage SUCCESS and every other check green (PR #1614 review).
MGH="$REPO/.claude/hooks/merge-on-green.sh"; HM="$(mktemp -d)"
# The stand-in serves check runs page by page (`?page=N`, 30 a page, as GitHub); a page with
# no file is a failed read.
printf '#!/bin/bash\ncase "$2" in pulls/*) cat "%s/pr.json" ;; *check-runs*page=*) cat "%s/runs${2##*page=}.json" ;; *) exit 1 ;; esac\n' "$HM" "$HM" > "$HM/api"
echo '{"head":{"sha":"5eedf00d"}}' > "$HM/pr.json"; echo '{"merge_method":"merge","sha":"5eedf00d"}' > "$HM/m.json"
echo '{"merge_method":"merge","sha":"0ldhead0"}' > "$HM/old.json"; echo '{"merge_method":"merge"}' > "$HM/nosha.json"
mg_runs() {   # <total_count> <name:status:conclusion>...  -> runs1.json.. (30 a page) + one empty page
    local t=$1 sep="" x i=0 p=1; shift; rm -f "$HM"/runs*.json
    printf '{"total_count":%s,"check_runs":[' "$t" > "$HM/runs1.json"
    for x in "$@"; do
        if [ "$i" -gt 0 ] && [ $((i % 30)) -eq 0 ]; then
            echo ']}' >> "$HM/runs$p.json"; p=$((p + 1)); sep=""
            printf '{"total_count":%s,"check_runs":[' "$t" > "$HM/runs$p.json"
        fi
        i=$((i + 1))
        printf '%s{"id":%s,"head_sha":"5eedf00d","name":"%s","status":"%s","conclusion":%s}' "$sep" "$i" "${x%%:*}" \
            "$(echo "$x" | cut -d: -f2)" "$(c=$(echo "$x" | cut -d: -f3); [ "$c" = null ] && echo null || echo "\"$c\"")" >> "$HM/runs$p.json"; sep=,
    done
    echo ']}' >> "$HM/runs$p.json"; printf '{"total_count":%s,"check_runs":[]}\n' "$t" > "$HM/runs$((p + 1)).json"
}
mg_many() {   # <n green> <last run>: n "suite k" runs, then the given one (a push + a matrix)
    local k a=(); for k in $(seq 1 "$1"); do a+=("suite $k:completed:success"); done
    mg_runs $(( $1 + 1 )) "${a[@]}" "$2"
}
mg_rc() { printf '{"tool_input":{"command":%s}}' "$1" | MERGE_GUARD_API="$HM/api" bash "$MGH" >/dev/null 2>&1; echo $?; }
MCOV="review coverage since the published release"; MCMD="\"./test/gh-api.sh PUT pulls/1611/merge $HM/m.json\""
mg_runs 3 "syntax:completed:success" "$MCOV:completed:success" "suite tui:completed:skipped"
check "merge hook: every check green, coverage success, payload bound to the head -> allowed" "0" "$(mg_rc "$MCMD")"
check "merge hook: a command that merges nothing is not looked at" "0" "$(mg_rc '"./test/gh-api.sh GET pulls/1611"')"
check "merge hook: no payload file with a sha -> refused" "2:2" \
      "$(mg_rc '"./test/gh-api.sh PUT pulls/1611/merge"'):$(mg_rc "\"./test/gh-api.sh PUT pulls/1611/merge $HM/nosha.json\"")"
check "merge hook: a payload sha that is not the checked head -> refused" "2" "$(mg_rc "\"./test/gh-api.sh PUT pulls/1611/merge $HM/old.json\"")"
check "merge hook: two merge endpoints in one command -> refused" "2" \
      "$(mg_rc "\"./test/gh-api.sh PUT pulls/1611/merge $HM/m.json; ./test/gh-api.sh PUT pulls/1612/merge $HM/m.json\"")"
# Round 2: the payload checked must be the one gh-api.sh sends (its third argument), and one
# call merges one Pull Request -- so only the canonical call, alone, passes.
check "merge hook: a second .json after the payload (gh-api.sh sends the first) -> refused" "2" \
      "$(mg_rc "\"./test/gh-api.sh PUT pulls/1611/merge $HM/nosha.json $HM/m.json\"")"
check "merge hook: the SAME endpoint twice in one command -> refused" "2" \
      "$(mg_rc "\"./test/gh-api.sh PUT pulls/1611/merge $HM/m.json; ./test/gh-api.sh PUT pulls/1611/merge $HM/m.json\"")"
check "merge hook: the canonical call piped or chained -> refused" "2:2" \
      "$(mg_rc "\"./test/gh-api.sh PUT pulls/1611/merge $HM/m.json | head -1\""):$(mg_rc "\"cd x && ./test/gh-api.sh PUT pulls/1611/merge $HM/m.json\"")"
check "merge hook: the canonical call with a timeout prefix -> allowed" "0" "$(mg_rc "\"timeout 90 ./test/gh-api.sh PUT pulls/1611/merge $HM/m.json\"")"
mg_runs 2 "syntax:completed:success" "$MCOV:completed:failure"
check "merge hook: the coverage check red -> refused (the #1611 case)" "2" "$(mg_rc "$MCMD")"
mg_runs 2 "syntax:completed:success" "$MCOV:completed:skipped"
check "merge hook: the coverage check skipped is not coverage -> refused" "2" "$(mg_rc "$MCMD")"
mg_runs 2 "syntax:in_progress:null" "$MCOV:completed:success"
check "merge hook: a check still running -> refused" "2" "$(mg_rc "$MCMD")"
mg_runs 1 "syntax:completed:success"
check "merge hook: no coverage check yet (CI not scheduled) -> refused" "2" "$(mg_rc "$MCMD")"
# #1659 (2026-12-12): push gates + a dispatched matrix = 120 runs, all green, refused because
# only the first page was read. Every page is read now; a hole in the pages still refuses.
mg_many 119 "$MCOV:completed:success"
check "merge hook: 120 runs on 4 pages, all green, coverage on the last page -> allowed (#1659)" "0" "$(mg_rc "$MCMD")"
mg_many 119 "late:completed:failure"
check "merge hook: 120 runs, coverage nowhere, a red run on page 4 -> refused" "2" "$(mg_rc "$MCMD")"
mg_runs 120 $(for k in $(seq 1 89); do printf 'suite%s:completed:success ' "$k"; done) "late:in_progress:null" \
    $(for k in $(seq 1 29); do printf 'more%s:completed:success ' "$k"; done) "$MCOV:completed:success"
check "merge hook: 120 runs, one still running on page 3 -> refused" "2" "$(mg_rc "$MCMD")"
mg_many 119 "$MCOV:completed:failure"
check "merge hook: 120 runs, the coverage check red on page 4 -> refused" "2" "$(mg_rc "$MCMD")"
mg_many 119 "$MCOV:completed:success"; rm "$HM/runs3.json"
check "merge hook: page 3 of 4 cannot be read -> refused" "2" "$(mg_rc "$MCMD")"
mg_many 119 "$MCOV:completed:success"; cp "$HM/runs1.json" "$HM/runs2.json"
check "merge hook: page 2 repeats page 1 (ids twice) -> refused" "2" "$(mg_rc "$MCMD")"
mg_many 119 "$MCOV:completed:success"; sed -i 's/"total_count":120/"total_count":121/' "$HM/runs2.json"
check "merge hook: the pages disagree on total_count -> refused" "2" "$(mg_rc "$MCMD")"
mg_many 119 "$MCOV:completed:success"; sed -i 's/"head_sha":"5eedf00d"/"head_sha":"0ldhead0"/' "$HM/runs2.json"
check "merge hook: page 2 holds runs of another head -> refused" "2" "$(mg_rc "$MCMD")"
mg_runs 120 "syntax:completed:success" "$MCOV:completed:success"
check "merge hook: total_count 120 but 2 runs listed (pages missing) -> refused" "2" "$(mg_rc "$MCMD")"
mg_many 119 "$MCOV:completed:success"; echo 'not json' > "$HM/runs2.json"
check "merge hook: a page that is not JSON -> refused" "2" "$(mg_rc "$MCMD")"
: > "$HM/pr.json"
check "merge hook: the Pull Request cannot be read -> refused" "2" "$(mg_rc "$MCMD")"
rm -rf "$HM"

# --- summary -----------------------------------------------------------------
echo "--------------------------------------------"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
