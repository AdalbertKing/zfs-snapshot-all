# lib-joblist.sh -- readers of the job list (`gen-cron.sh --job-list=FILE`), sourced, never run.
#
# The list says what the config's job lines do, as data, so nothing has to parse shell text back
# (design A9). growth-guard.sh works from it; capacity-guard.sh still reads the lines, and its --compare
# sets the two side by side.
#
# A record: tab-separated, the kind first, then key=value. A key can repeat (exclude, sshopt);
# an empty value is "key=". Values hold no control character (the generator refuses them).
#   #joblist  1  config=..  account=..
#   copy      line=J3  ord=1/2  engine=get  source=..  remote=..  target=..  recursive=0|1 ...
#   snap      a line that only makes snapshots
#   prune     scope=snapshots | bookmarks | replica (the target of a replica, after its copy)
#   unknown   line=..  ord=1/1  reason=..
#   #end      jobs=N  retain=M  records=K
# line = J<n> or R<n>, the n-th transfer or retention line of the block; ord = which of the
# line's actions this is, of how many.

# Is the list whole, about THIS config and account, and every field one the generator can write?
# Prints the first reason and returns 1 when it is not. An `unknown` record is such a reason, unless the
# caller says unknown-ok and asks for them itself. ENVIRON, not -v: awk -v reads escapes.
joblist_check() {   # <file> <config> <account> [unknown-ok]
    JL_CONFIG="$2" JL_ACCOUNT="$3" JL_UNKNOWN="${4:-}" awk -F'\t' '
        function bad(m) { if (!err) { err = 1; print m } }
        # every field once and no other; exclude, exclude_family and sshopt may repeat or be absent
        function need(list,   a, n, i, f) {
            list = "line ord " list; n = split(list, a, " ")
            for (i = 1; i <= n; i++) { if (cnt[a[i]] != 1) bad("rekord " NR ": pole " a[i] " musi być dokładnie raz"); f[a[i]] = 1 }
            for (i in cnt) if (!(i in f) && i !~ /^(exclude|exclude_family|sshopt)$/) bad("rekord " NR ": nieznane pole " i)
        }
        function val(list, re,   a, n, i) { n = split(list, a, " "); for (i = 1; i <= n; i++) if (v[a[i]] !~ re) bad("rekord " NR ": zła wartość pola " a[i]) }
        NR == 1 {
            if ($1 != "#joblist" || $2 != "1") bad("brak nagłówka listy albo nieznana wersja")
            else if (NF != 4 || $3 !~ /^config=./ || $4 !~ /^account=./) bad("nagłówek nie mówi, czyja to lista")
            else if ($3 != "config=" ENVIRON["JL_CONFIG"]) bad("lista innego configu: " substr($3, 8))
            else if ($4 != "account=" ENVIRON["JL_ACCOUNT"]) bad("lista innego konta: " substr($4, 9))
            next
        }
        ended { bad("wiersz po końcu listy"); next }
        $1 == "#end" {
            ended = 1
            if (NF != 4 || $2 !~ /^jobs=[0-9]+$/ || $3 !~ /^retain=[0-9]+$/ || $4 !~ /^records=[0-9]+$/) { bad("zepsuta stopka listy"); next }
            J = substr($2, 6) + 0; R = substr($3, 8) + 0; K = substr($4, 9) + 0; next
        }
        {
            recs++; split("", v); split("", cnt)
            for (i = 2; i <= NF; i++) {
                p = index($i, "="); if (p < 2) { bad("rekord " NR ": pole bez nazwy"); next }
                k = substr($i, 1, p - 1); v[k] = substr($i, p + 1); cnt[k]++
            }
            if (cnt["line"] != 1 || cnt["ord"] != 1) { bad("rekord " NR ": line i ord muszą być dokładnie raz"); next }
            if (v["line"] !~ /^[JR][1-9][0-9]*$/ || v["ord"] !~ /^[1-9][0-9]*\/[1-9][0-9]*$/) { bad("rekord " NR ": zły numer linii albo czynności"); next }
            split(v["ord"], o, "/")
            if (o[1] + 0 > o[2] + 0) bad("linia " v["line"] ": czynność " o[1] " z " o[2])
            if (seen[v["line"], o[1]]++) bad("linia " v["line"] ": czynność " o[1] " powtórzona")
            if ((v["line"] in of) && of[v["line"]] != o[2]) bad("linia " v["line"] ": różne liczby czynności")
            of[v["line"]] = o[2]; got[v["line"]]++
            if ($1 == "copy") need("label schedule engine source local remote target recursive atomic tag passive medium disks exact skip_parent mirror source_keep options port key known_hosts cipher")
            else if ($1 == "snap") need("label schedule source remote recursive skip_parent options port key known_hosts cipher")
            else if ($1 == "prune") need("label schedule scope dataset remote recursive pattern pair port key known_hosts cipher")
            else if ($1 == "unknown") { if (ENVIRON["JL_UNKNOWN"] != "unknown-ok") bad("linia " v["line"] ": " v["reason"]) }
            else bad("rekord " NR ": nieznany rodzaj " $1)
            if ($1 == "unknown") next
            val("label schedule", "."); val("recursive", "^[01]$"); val("port", "^[0-9]*$")
            if ($1 == "copy") {
                val("engine", "^(send|get)$"); val("medium", "^(fixed|removable)?$"); val("source", ".")
                val("local atomic passive exact skip_parent mirror", "^[01]$")
                val("disks", "^([0-9]+(,[0-9]+)*)?$"); val("source_keep", "^([1-9][0-9]*)?$")
                if ((v["local"] == 1) != (v["remote"] == "")) bad("rekord " NR ": local i remote się wykluczają")
                if (v["engine"] == "send" && v["target"] == "") bad("rekord " NR ": kopia bez celu")
            } else if ($1 == "snap") { val("source", "."); val("skip_parent", "^[01]$") }
            else { val("dataset", "."); val("scope", "^(snapshots|bookmarks|replica)$") }
            if ((v["line"] ~ /^J/) != ($1 != "prune" || v["scope"] == "replica")) bad("rekord " NR ": " $1 " w linii " v["line"])
        }
        END {
            if (!NR) bad("lista jest pusta")
            if (!ended) bad("lista jest ucięta (brak stopki)")
            if (!err && recs + 0 != K) bad("rekordów jest " recs + 0 ", stopka mówi " K)
            for (l in of) if (got[l] != of[l]) bad("linia " l ": czynności " got[l] " z " of[l])
            for (i = 1; i <= J; i++) if (!(("J" i) in of)) bad("linia J" i " bez rekordu")
            for (i = 1; i <= R; i++) if (!(("R" i) in of)) bad("linia R" i " bez rekordu")
            for (l in of) if (substr(l, 2) + 0 > (l ~ /^J/ ? J : R)) bad("rekord linii " l ", której nie ma")
            exit err + 0
        }' "$1"
}

# The facts capacity-guard.sh takes from the lines, in its own rows:
#   OWN ds rec pattern | SRC ds rec dst tag atomic disks
# As its reader does today: a retention name with ":" gives no ownership, a prune of a replica's
# target or of bookmarks gives none either, and -X is not looked at (the source stays protected).
joblist_rows_capacity() {   # <file>
    awk -F'\t' '
        $1 !~ /^(copy|prune)$/ { next }
        {
            split("", v); for (i = 2; i <= NF; i++) { p = index($i, "="); v[substr($i, 1, p - 1)] = substr($i, p + 1) }
            if ($1 == "copy") {
                if (v["local"] == 1) print "SRC\t" v["source"] "\t" v["recursive"] "\t" v["target"] "\t" v["tag"] "\t" v["atomic"] "\t" v["disks"]
                next
            }
            if (v["scope"] != "snapshots" || v["remote"] != "" || v["dataset"] ~ /:/) next
            n = split(v["pattern"], a, ","); for (k = 1; k <= n; k++) if (a[k] != "") print "OWN\t" v["dataset"] "\t" v["recursive"] "\t" a[k]
        }' "$1"
}

# The retention lines the generator could not describe, one reason a line.
joblist_unknown_retention() {   # <file>
    awk -F'\t' '$1 == "unknown" && $2 ~ /^line=R/ { r = ""; for (i = 3; i <= NF; i++) if ($i ~ /^reason=/) r = substr($i, 8); print "linia " substr($2, 6) ": " r }' "$1"
}

# The datasets growth-guard.sh watches, in its own rows: ds, rec, user@host, ssh options, pair label.
joblist_rows_growth() {   # <file>
    awk -F'\t' '
        $1 != "prune" { next }
        {
            split("", v); xo = ""
            for (i = 2; i <= NF; i++) {
                p = index($i, "="); k = substr($i, 1, p - 1); v[k] = substr($i, p + 1)
                if (k == "sshopt") xo = xo "\037-o\037" v[k]
            }
            if (v["scope"] != "snapshots") next
            if (v["remote"] == "") { print v["dataset"] "\t" v["recursive"] "\t\t\t"; next }
            so = ""
            if (v["key"] != "") so = so "\037-o\037IdentitiesOnly=yes\037-i\037" v["key"]
            so = so xo
            if (v["known_hosts"] != "") so = so "\037-o\037StrictHostKeyChecking=yes\037-o\037UserKnownHostsFile=" v["known_hosts"]
            else so = so "\037-o\037StrictHostKeyChecking=accept-new"
            so = so "\037-p\037" (v["port"] != "" ? v["port"] : 22)
            if (v["cipher"] != "") so = so "\037-c\037" v["cipher"]
            uh = v["remote"]; if (uh !~ /@/) uh = "root@" uh
            print v["dataset"] "\t" v["recursive"] "\t" uh "\t" substr(so "\037-o\037BatchMode=yes\037-o\037ConnectTimeout=30", 2) "\t" v["pair"]
        }' "$1"
}

# One config, one render: what the guard reads from the lines against what the list says.
joblist_compare() {   # <config> <rows of the parsed lines> <list> -> rc 0 the same
    local why
    if ! why="$(joblist_check "$3" "$1" "$(id -un)")"; then echo "$1: lista zadań nie nadaje się do użytku: $why"; return 1; fi
    if grep -q '^BAD' "$2"; then echo "$1: stary odczyt nie umie: $(grep '^BAD' "$2" | head -1 | cut -f2)"; return 1; fi
    joblist_rows_capacity "$3" > "$3.rows" || { echo "$1: błąd odczytu listy zadań"; return 1; }
    if why="$(joblist_diff "$2" "$3.rows")"; then echo "$1: zgodne, faktów: $(grep -c . "$2")"; return 0; fi
    printf '%s: RÓŻNICE\n%s\n' "$1" "$why"
    return 1
}

# Both readings of ONE render: every row counted, not only present. rc 0 the same, 1 different.
joblist_diff() {   # <rows of the parsed lines> <rows of the list>
    local d
    LC_ALL=C sort "$1" > "$2.a" && LC_ALL=C sort "$2" > "$2.b" && LC_ALL=C comm -3 "$2.a" "$2.b" > "$2.d" \
        || { echo "  nie dało się porównać (sort albo comm)"; return 1; }
    d="$(cat "$2.d")" || { echo "  nie dało się porównać"; return 1; }
    [ -z "$d" ] && return 0
    printf '%s\n' "$d" | tr '\037' ' ' | awk '{ if (substr($0, 1, 1) == "\t") print "  tylko lista:       " substr($0, 2); else print "  tylko stary odczyt: " $0 }'
    return 1
}
