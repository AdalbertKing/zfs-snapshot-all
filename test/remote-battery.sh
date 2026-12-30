#!/bin/bash
# remote-battery.sh -- run, on the test host, the suites a change obliges that CI cannot run.
#
#   ./test/remote-battery.sh [--all] <ref> [base]        (base defaults to origin/main)
#
# WHAT RUNS HERE (Workflow V6 S6; owner 2026-11-28, "Testy na lab?"): only the impacted
# suites CI cannot run -- root, real ZFS, a git checkout (today snapsend, scenarios,
# delsnaps, reviewctl). An impacted suite that `test/ci-suites.sh` lists is printed as
# `CI <suite>` and left to the dispatched matrix, which runs them in parallel in minutes;
# this loop ran them serially (37 suites: 1754 s on 2026-11-27) and the matrix then ran
# them again. `--all` runs every impacted suite here, for when the matrix cannot be
# dispatched. Without a readable `test/ci-suites.sh` it also runs everything: not knowing
# what CI covers must not shrink what is tested. The same holds when this checkout's
# test/deps.conf or test/ci-suites.sh differ from the ref's, or the ref does not resolve
# here: the CI list must be the candidate's own list, the one the dispatch uses (Reviewer,
# PR #1387), or it is not used.
#
# The history of this script, kept for the reason behind it:
# Owner, 2026-11-15: the dev repository goes private, and GitHub Actions minutes on a
# private repository are counted (a full run had 55 jobs, measured 2026-11-15, each
# billed as at least a minute). CI there keeps only the gates (syntax, graph, ledger,
# release); the suite battery runs on pve9 instead. This is that battery:
# `remote-suite.sh list` lists the suites (`test/impact.sh --suites base...ref`,
# computed on the test host), and each runs through `remote-suite.sh`, so every
# constraint of that script holds here too. One line per suite (a failing one adds up
# to five failing cases); the full logs stay in the test host's remote-suite cache.
# `gencron` runs test/run.sh, as in CI. rc 0 only when every impacted suite ran here
# and passed; rc 3 when all that ran passed but a manual suite (`remote`, `r2pilot`) is still owed
# by hand (REV-20261116-199: a suite nobody ran must not read as passed); rc 1 when a
# suite failed; rc 2 when the selection itself failed. Put the summary in the Pull
# Request body. The rc speaks for the lab part only: the `CI` lines are green when the
# dispatched run for the same code is.
set -u
cd "$(dirname "$0")/.." || exit 2
all=0; [ "${1:-}" = --all ] && { all=1; shift; }
ref="${1:?usage: $0 [--all] <ref> [base]}"; base="${2:-origin/main}"
# IN PARALLEL (owner 2026-12-23, "Tak, przyspiesz"): REMOTE_BATTERY_SLOTS="HOST HOST HOST=suite,suite".
# One word is one suite at a time in a clone of its own; the same host may stand twice; `=...`
# limits a slot to the suites that host can run, stated in the command and never guessed from a
# failure (a suite that fails is a failure, it is not tried elsewhere). The selection is asked on
# the first host. Unset: one suite after another on REMOTE_SUITE_HOST, as before.
read -r -a slots <<< "${REMOTE_BATTERY_SLOTS:-}"
for i in "${slots[@]+"${slots[@]}"}"; do
    [[ "$i" =~ ^[A-Za-z0-9.-]+(=[a-z0-9,]+)?$ ]] || { echo "remote-battery: '$i' is not HOST or HOST=suite,suite" >&2; exit 2; }
done
[ "${#slots[@]}" -eq 0 ] || export REMOTE_SUITE_HOST="${slots[0]%%=*}"

list=$(./test/remote-suite.sh list "$ref" "$base") || { echo "remote-battery: cannot list the suites" >&2; exit 2; }
suites=$(printf '%s\n' "$list" | tr -d '\r' | grep -E '^[a-z0-9_]+$' || true)
# __ALL__ (an unknown file, or a change to the graph itself) comes from `list`, which the test
# host computes on freshly fetched refs, with the candidate's suite names as `all:<suite>`
# lines. Nothing here reads this checkout's refs or runners for it (Reviewer, PR #1391 B2):
# a stale or missing local ref cannot shrink the run. __ALL__ without names fails closed.
if printf '%s\n' "$list" | tr -d '\r' | grep -qx '__ALL__'; then
    suites=$(printf '%s\n' "$list" | tr -d '\r' | sed -n 's/^all:\([a-z0-9_]\{1,\}\)$/\1/p')
    [ -n "$suites" ] || { echo "remote-battery: the selection is __ALL__ but names no suite" >&2; exit 2; }
    echo "remote-battery: every suite of $ref (the test host's selection is __ALL__)" >&2
fi
# The code tree the results have to name. A selection without it is not a selection, not even an
# empty one: rc 0 with no output must not read as "nothing to run".
tree=$(printf '%s\n' "$list" | tr -d '\r' | sed -n 's/^tree:\([0-9a-f]\{40\}\)$/\1/p')
[ -n "$tree" ] || { echo "remote-battery: the selection names no code tree" >&2; exit 2; }
[ -n "$suites" ] || { echo "remote-battery: no suite is impacted by $base...$ref"; exit 0; }

ci=""
if [ "$all" -eq 0 ]; then
    if git rev-parse -q --verify "$ref^{commit}" >/dev/null 2>&1 \
       && git diff --quiet "$ref" -- test/deps.conf test/ci-suites.sh 2>/dev/null; then
        ci=$(./test/ci-suites.sh 2>/dev/null | tr -d '\r') || ci=""
        [ -n "$ci" ] || echo "remote-battery: test/ci-suites.sh gave no list -- running every impacted suite here" >&2
    else
        echo "remote-battery: this checkout's suite graph is not provably $ref's -- running every impacted suite here" >&2
    fi
fi

rc=0; ran=0; manual=""; left=""; todo=""; t0=$(date +%s)
for s in $suites; do
    if [ -n "$ci" ] && printf '%s\n' "$ci" | grep -qx -- "$s"; then echo "CI   $s  left to the CI matrix"; left="$left $s"; continue; fi
    # `remote` needs a SECOND host (test/deps.conf: --peer user@host); it is a manual
    # obligation, run by hand and recorded in the PR, never an unattended FAIL.
    if [ "$s" = remote ]; then echo "MANUAL $s  needs a second host (--peer), run by hand"; manual="$manual $s"; continue; fi
    # `r2pilot` needs a pool and two disks that the operator prepared (the header of its runner).
    if [ "$s" = r2pilot ]; then echo "MANUAL $s  needs prepared disks, by hand on that host"; manual="$manual $s"; continue; fi
    todo="$todo $s"
done

report() {   # <suite> <rc> <output file> [where] -> its line; a failure sets rc
    local tot; tot=$(grep -E '^PASS=|passed, [0-9]+ failed' "$3" | tail -n 1)
    [ -n "$tot" ] || tot=$(grep -v '^remote-suite: RESULT ' "$3" | tail -n 1 | cut -c1-200)
    ran=$((ran + 1))
    # An rc of 0 is not a result by itself (Reviewer, PR #1821 F1): remote-suite.sh has to say that
    # THIS suite ended with it on the tree of the selection.
    if [ "$2" = 0 ] && ! tr -d '\r' < "$3" | grep -xF "remote-suite: RESULT suite=$1 tree=$tree rc=0" >/dev/null; then
        rc=1; echo "FAIL $1  rc 0 without a result for tree ${tree:0:12}: $tot${4:+  [$4]}"
    elif [ "$2" = 0 ]; then echo "PASS $1  $tot${4:+  [$4]}"
    else rc=1; echo "FAIL $1  $tot${4:+  [$4]}"; grep -E '^FAIL ' "$3" | head -n 5 | sed 's/^/    /'; fi
}
OUTD=$(mktemp -d) || { echo "remote-battery: no temporary directory" >&2; exit 2; }
trap 'rm -rf "$OUTD"' EXIT

if [ "${#slots[@]}" -eq 0 ]; then
    for s in $todo; do ./test/remote-suite.sh "$s" "$ref" > "$OUTD/$s" 2>&1; report "$s" "$?" "$OUTD/$s"; done
else
    # The longest first, measured 2026-12-23 (snapsend 829 s of 1753); a name not listed goes last.
    order=""; for s in snapsend scenarios delsnaps slowmedium reviewctl $todo; do
        case " $order " in *" $s "*) continue ;; esac
        case " $todo " in *" $s "*) order="$order $s" ;; esac
    done
    # A `tester` suite is alone on its host whatever the clone (E180): these run last, one at a time.
    tail_=""; par=""
    for s in $order; do case " alertmail cleanclone quiesce restoregrant " in *" $s "*) tail_="$tail_ $s" ;; *) par="$par $s" ;; esac; done
    pids=(); busy=()
    takes() { case "${slots[$1]}" in *=*) case ",${slots[$1]#*=}," in *",$2,"*) return 0 ;; esac; return 1 ;; esac; }
    # Each slot has its own clone, so two may share a host. A second battery uses the same clones;
    # remote-suite.sh locks them on the host, so it waits instead of changing a running suite's tree.
    start() {   # <slot> <suite>
        REMOTE_SUITE_HOST="${slots[$1]%%=*}" REMOTE_SUITE_CLONE="/tmp/tt2/slot$1/zfs-snapshot-all" \
            ./test/remote-suite.sh "$2" "$ref" > "$OUTD/$2" 2>&1 &
        pids[$1]=$!; busy[$1]=$2
    }
    reap() {   # the finished slots report; -> 0 while one is still working
        local i r=1
        for i in "${!slots[@]}"; do
            [ -n "${busy[$i]:-}" ] || continue
            if kill -0 "${pids[$i]}" 2>/dev/null; then r=0; continue; fi
            wait "${pids[$i]}"; report "${busy[$i]}" "$?" "$OUTD/${busy[$i]}" "${slots[$i]%%=*}"; busy[$i]=""
        done
        return $r
    }
    # Every suite must have a slot that takes it before anything starts.
    for s in $order; do
        ok=0; for i in "${!slots[@]}"; do takes "$i" "$s" && ok=1; done
        [ "$ok" = 1 ] || { echo "remote-battery: no slot of REMOTE_BATTERY_SLOTS takes '$s'" >&2; exit 2; }
    done
    while [ -n "${par// /}" ]; do
        reap
        for i in "${!slots[@]}"; do
            [ -z "${busy[$i]:-}" ] || continue
            for s in $par; do
                takes "$i" "$s" || continue
                start "$i" "$s"; par=$(printf ' %s' $par | sed "s/ $s\$//; s/ $s / /"); break
            done
        done
        sleep "${REMOTE_BATTERY_POLL:-2}"
    done
    while reap; do sleep "${REMOTE_BATTERY_POLL:-2}"; done
    for s in $tail_; do
        for i in "${!slots[@]}"; do takes "$i" "$s" && break; done
        start "$i" "$s"; while reap; do sleep "${REMOTE_BATTERY_POLL:-2}"; done
    done
fi
# A suite that has no result is a failure, whatever lost it.
owed=$(echo $todo | wc -w)
[ "$ran" -eq "$owed" ] || { rc=1; echo "FAIL battery  $ran of $owed suites reported a result"; }
[ "$rc" -eq 0 ] && [ -n "$manual" ] && rc=3
echo "remote-battery: $ran suite(s) run at $ref against $base, $(( $(date +%s) - t0 ))s, rc=$rc${manual:+; NOT run (manual):$manual}${left:+; left to the CI matrix: $(echo $left | wc -w)}"
exit $rc
