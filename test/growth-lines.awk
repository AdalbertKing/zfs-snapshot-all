# The retention lines of a rendered crontab block, read back from their shell text. This was the
# growth guard's own reader until it took the job list (design A9); here it is the independent
# side of the comparison, and the source of the lists the guard's stubbed suite feeds it.
#   awk -f growth-lines.awk BLOCK                            rows: ds, rec, user@host, ssh options, pair label
#   awk -v list=1 -v config=C -v account=A -f ... BLOCK      the same lines as a job list
function tok(s,    i, c, t, n) {
    n = 0; i = 1
    while (i <= length(s)) {
        c = substr(s, i, 1)
        if (c == " " || c == "\t") { i++; continue }
        if (c == "\"") { t = ""; i++; while (i <= length(s) && substr(s, i, 1) != "\"") { t = t substr(s, i, 1); i++ }
                         if (i > length(s)) return -1; i++; T[++n] = t; continue }
        t = ""; while (i <= length(s) && substr(s, i, 1) != " " && substr(s, i, 1) != "\t") { t = t substr(s, i, 1); i++ }
        if (t ~ /^(2>|>|;|\||&)/) break
        T[++n] = t
    }
    return n
}
BEGIN { if (list) print "#joblist\t1\tconfig=" config "\taccount=" account }
(p = index($0, "/delsnaps.sh ")) > 0 {
    n = tok(substr($0, p + 13)); if (n < 0) next
    rec = 0; skip = 0; bm = 0; i = 1; port = 22; kh = ""; key = ""; ci = ""; xo = ""; lo = ""; lbl = ""
    while (i <= n && T[i] ~ /^-/) {
        o = T[i]; v = ""
        if (o ~ /^-[pkcKOPL]$/) { i++; v = T[i]; o = substr(o, 1, 2) }
        else if (o ~ /^-[pkcKOPL]./) { v = substr(o, 3); o = substr(o, 1, 2) }
        if (o == "-R" || o == "--recursive") rec = 1
        else if (o == "-B") { skip = 1; bm = 1 }
        else if (o == "-n") skip = 1
        else if (o == "-p") port = v
        else if (o == "-k") kh = v
        else if (o == "-c") ci = v
        else if (o == "-K") key = v
        else if (o == "-O") { xo = xo "\037-o\037" v; lo = lo "\tsshopt=" v }
        else if (o == "-L") lbl = v
        i++
    }
    if (i > n || (skip && !(list && bm))) next
    so = ""
    if (key != "") so = so "\037-o\037IdentitiesOnly=yes\037-i\037" key
    so = so xo
    if (kh != "") so = so "\037-o\037StrictHostKeyChecking=yes\037-o\037UserKnownHostsFile=" kh
    else so = so "\037-o\037StrictHostKeyChecking=accept-new"
    so = so "\037-p\037" port
    if (ci != "") so = so "\037-c\037" ci
    so = substr(so "\037-o\037BatchMode=yes\037-o\037ConnectTimeout=30", 2)
    m = split(T[i], a, ","); w = 0
    for (k = 1; k <= m; k++) if (a[k] != "") a[++w] = a[k]
    if (w) lines++
    for (k = 1; k <= w; k++) {
        # As in delsnaps.sh: remote only when there is no "/" before the first ":".
        ds = a[k]; uh = ""; c = index(ds, ":")
        if (c && index(substr(ds, 1, c - 1), "/") == 0) { uh = substr(ds, 1, c - 1); ds = substr(ds, c + 1); if (uh !~ /@/) uh = "root@" uh }
        if (list) {
            recs++
            print "prune\tline=R" lines "\tord=" k "/" w "\tlabel=x\tschedule=x\tscope=" (bm ? "bookmarks" : "snapshots") "\tdataset=" ds "\tremote=" uh \
                  "\trecursive=" rec "\tpattern=" T[i + 1] "\tpair=" lbl "\tport=" port "\tkey=" key "\tknown_hosts=" kh "\tcipher=" ci lo
        } else if (uh == "") print ds "\t" rec "\t\t\t"
        else print ds "\t" rec "\t" uh "\t" so "\t" lbl
    }
}
END { if (list) print "#end\tjobs=0\tretain=" lines + 0 "\trecords=" recs + 0 }
