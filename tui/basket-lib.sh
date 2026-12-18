# basket-lib.sh -- KOSZYK MIEJSC: wybór datasetów wspólny dla kreatorów (dołączany
# przez tui/new-relation.sh, tui/replica.sh i tui/edit-relation.sh; nie uruchamiać
# samodzielnie).
#
# Model (właściciel 2026-09-18, zmierzony na pve10<-pve11): pozycja koszyka to MIEJSCE
# -- kopiowane jest ono i wszystko, co pod nim JEST i co POWSTANIE; wyjątek to dataset
# pod miejscem, który jest pomijany; -R/-r to "jak", nie "co". Wydzielone z
# new-relation.sh 2026-10-09 (uwaga 13); od X12 (2026-10-12) wybór to jedno drzewo z
# kratkami (basket_step -> tui/tree.py).
#
# Wołający daje: wt-lib.sh (wt, geom, fit, info, clip_label; H W LH), TMPD, PY, HERE,
# title <nr> <tekst> (nagłówek okna; koszyk pyta o krok 4), HOST (nazwa w tekstach),
# RECURSION (flat|atomic). BASKET_NO_MODE=1 chowa "Sposób" (zawsze -R).
# BASKET_NO_EXC=1 nie pozwala pomijać (Zmień relację: add-source bierze cały dataset).
# BASKET_LOCAL=1: datasety tego hosta (dolna zakładka z ich migawkami).
# BASKET_HIDE: cel kopii, ukryty w drzewie razem z tym, co pod nim.
# Stan: T_NAME/T_KIDS/T_LABEL (drzewo), B_ROOT/B_EXCL (koszyk; pominięte po jednym w linii).
T_NAME=(); T_KIDS=(); T_LABEL=()
B_ROOT=(); B_EXCL=()

# basket_tree_from_json <list-datasets --json> -> T_*[] (+ $TMPD/own.tsv: migawki spoza
# rodzin Proxmoksa na dataset, gdy JSON je ma). rc 1 = brak datasetów (powód w $TMPD/ds.err).
basket_tree_from_json() {
    "$PY" - "$1" "$TMPD/own.tsv" <<'PYEOF' | tr -d '\r' >"$TMPD/tree.tsv"
import sys, json
ds = json.load(open(sys.argv[1], encoding="utf-8")).get("datasets") or []
names = [d.get("name", "") for d in ds]
# Migawki spoza rodzin Proxmoksa, na dataset (U8: krok 6 przy synchro).
with open(sys.argv[2], "w", encoding="utf-8", newline="\n") as of:
    for d in ds:
        # 4. kolumna: epoch najnowszej migawki rodziny (pytanie "kto je robi?", 2026-10-24)
        of.write("%s\t%d\t%d\t%d\n" % (d.get("name", ""), int(d.get("own_snapshots") or 0), int(d.get("family_snapshots") or 0),
                                     int(d.get("family_newest") or 0)))
def human(n):
    n = float(n or 0)
    for u in ("B", "K", "M", "G", "T", "P"):
        if n < 1024 or u == "P":
            return ("%d%s" % (n, u)) if u == "B" or n >= 100 else ("%.1f%s" % (n, u))
        n /= 1024.0
def kids_words(k):
    return "%d pod nim" % k
rows = []
for d in ds:
    n = d.get("name", ""); depth = n.count("/")
    label = ("  " * depth) + (n if depth == 0 else n.rsplit("/", 1)[1])
    kids = sum(1 for x in names if x.startswith(n + "/"))
    rows.append((n, kids, label, human(d.get("used")), "zvol" if d.get("type") == "volume" else ""))
wl = max([len(r[2]) for r in rows] + [10])
for n, kids, label, used, typ in rows:
    print("%s\t%d\t%s  %7s  %-4s  %s" % (n, kids, label.ljust(wl), used, typ, kids_words(kids) if kids else ""))
PYEOF
    T_NAME=(); T_KIDS=(); T_LABEL=(); BASKET_DS_JSON="$1"
    local n k l
    while IFS=$'\t' read -r n k l; do
        [ -n "$n" ] || continue
        T_NAME+=("$n"); T_KIDS+=("$k"); T_LABEL+=("$l")
    done <"$TMPD/tree.tsv"
    [ "${#T_NAME[@]}" -gt 0 ] || { { T 'źródło nie ma żadnego datasetu'; echo; } >"$TMPD/ds.err"; return 1; }
    return 0
}

kids_count() { local i; for i in "${!T_NAME[@]}"; do [ "${T_NAME[$i]}" = "$1" ] && { echo "${T_KIDS[$i]}"; return; }; done; echo 0; }
describe() {    # <indeks> -> jedno zdanie o pozycji koszyka
    local r="${B_ROOT[$1]}" e="${B_EXCL[$1]}" k short x
    k="$(kids_count "$r")"; short=""
    while IFS= read -r x; do [ -n "$x" ] && short="$short${short:+, }${x#"$r"/}"; done <<<"$e"
    if [ "$k" -eq 0 ]; then T 'dziś nic pod nim; nowe wejdą same'; echo
    elif [ -z "$short" ]; then Tv 'dziś $k pod nim; nowe wejdą same' '$k' "$k"; echo
    else Tv 'dziś $k pod nim; BEZ: $short' '$k' "$k" '$short' "$short"; echo; fi
}
mode_words() { [ "$RECURSION" = atomic ] && T 'całe drzewo datasetów atomowo' || T 'każdy dataset osobno'; echo; }
any_excl() { local i; [ -n "${B_CLOSED:-}" ] && return 0; for i in "${!B_ROOT[@]}"; do [ -n "${B_EXCL[$i]}" ] && return 0; done; return 1; }

# basket_step -> 0 = Dalej z niepustym wyborem, 1 = Wstecz. X12 (właściciel 2026-10-12): JEDNO
# okno -- drzewo z kratkami jak w eksploratorze (tui/tree.py, curses: drugi wyjątek od whiptail,
# po grid.py) -- zamiast listy i trzech okien (Dodaj miejsce / Wyjątki / Usuń pozycję). Wynik
# ten sam co dawniej: B_ROOT (miejsca), B_EXCL (pominięte pod każdym, po jednym w linii),
# RECURSION. Zaznaczona gałąź = miejsce; odznaczona pod zaznaczoną = wyjątek. BASKET_HIDE
# (nazwy po spacji) chowa cel kopii razem z tym, co pod nim -- listy tylko poprawne wybory.
# ZFS_TREE podmienia program okna (testy: tree.py --keys, jak ZFS_GRID dla grid.py).
basket_step() {
    local mode=1 noexc=0 k a b
    { [ "${MODE:-}" = local ] || [ "${BASKET_NO_MODE:-0}" = 1 ]; } && mode=0
    [ "${BASKET_NO_EXC:-0}" = 1 ] && noexc=1
    # Kampania 2026-10-22: przy migawkach (lokalnych albo zdalnych) nic się nie kopiuje, a okno
    # pytało "Co kopiować z ...?" i mówiło "[x] kopiowane". Słowa okna z rodzaju relacji.
    local q lg="" hn="${HOSTNAME_R:-}"     # replika i zmiana relacji nie mają HOSTNAME_R (set -u)
    hn="${hn%%.*}"; hn="${hn:-$HOST}"   # U111: nazwa, którą zgłosił host (kreator); w zmianie relacji HOST to już nazwa
    q="$(Tv 'Co kopiować z $HOST?' '$HOST' "$hn")"
    if [ "${NOCOPY:-0}" = 1 ] || [ "${MODE:-}" = snaponly ]; then
        q="$(Tv 'Gdzie robić migawki na $HOST?' '$HOST' "$hn")"
        lg="$(T ' [x] z migawkami, razem z potomnymi, także przyszłymi   [-] tylko obecne albo część   [.] bez, coś pod nim z   [ ] bez')"
    fi
    BASKET_CLOSED="${B_CLOSED:-}" BASKET_LEGEND="$lg" "$PY" - "$BASKET_DS_JSON" "$TMPD/tree-spec.json" "$(title 4 "$q")" "$HOST" "$mode" "$noexc" \
        "${RECURSION:-flat}" "${BASKET_HIDE:-}" "${#B_ROOT[@]}" ${B_ROOT[@]+"${B_ROOT[@]}"} ${B_EXCL[@]+"${B_EXCL[@]}"} <<'PYEOF' || return 1
import sys, json, os
ds = json.load(open(sys.argv[1], encoding="utf-8")).get("datasets") or []
# #14 (pve0 hdd/backups 2026-11-25): a dataset without snapshots whose descendants have them --
# a recursive replica copies the descendants, so "will not copy it" alone read as "nothing goes"
_kids = {d.get("name", "") for d in ds if isinstance(d.get("snapshots"), int) and d["snapshots"]}
def zero_note(name):
    if any(k.startswith(name + "/") for k in _kids) and os.environ.get("BASKET_ZERO_KIDS_NOTE"):
        return os.environ["BASKET_ZERO_KIDS_NOTE"]
    return os.environ.get("BASKET_ZERO_NOTE", "")
n = int(sys.argv[9]); roots = sys.argv[10:10 + n]; ex = sys.argv[10 + n:10 + 2 * n]
spec = {"title": sys.argv[3], "host": sys.argv[4], "show_mode": sys.argv[5] == "1", "no_exc": sys.argv[6] == "1",
        "recursion": sys.argv[7], "hide": sys.argv[8].split(),
        "datasets": [dict({"name": d.get("name", ""), "used": d.get("used"), "type": d.get("type")},
                          # U175: liczba migawek (list-datasets --own-snapshots) i uwaga przy zerze
                          **({"snaps": d["snapshots"], "note": zero_note(d.get("name", "")) if not d["snapshots"] else ""}
                             if isinstance(d.get("snapshots"), int) else {}),
                          # U194: the newest snapshot -- when, USED, REFER (list-datasets newest_*)
                          **({"newest": [d["newest_epoch"], d.get("newest_used", -1), d.get("newest_refer", -1)]}
                             if isinstance(d.get("newest_epoch"), int) and d["newest_epoch"] > 0 else {})) for d in ds],
        "roots": roots, "excl": {r: [x for x in e.split("\n") if x] for r, e in zip(roots, ex)},
        "closed": [x for x in os.environ.get("BASKET_CLOSED", "").split("\n") if x],
        "no_close": os.environ.get("BASKET_NO_CLOSE") == "1"}
# U121: migawki datasetu pod kursorem -- tylko gdy to datasety TEGO hosta (zfs list lokalnie)
spec["snap_tab"] = os.environ.get("BASKET_LOCAL") == "1"
if os.environ.get("BASKET_LEGEND"):
    spec["legend"] = os.environ["BASKET_LEGEND"]
with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump(spec, f, ensure_ascii=False)
PYEOF
    ${ZFS_TREE:-$PY $HERE/tui/tree.py} --spec "$TMPD/tree-spec.json" --out "$TMPD/tree-out.json" || return 1
    "$PY" - "$TMPD/tree-out.json" <<'PYEOF' | tr -d '\r' >"$TMPD/tree-out.tsv" || return 1
import sys, json
o = json.load(open(sys.argv[1], encoding="utf-8"))
print("R\t" + (o.get("recursion") or "flat"))
for r in o.get("roots") or []:
    print("B\t%s\t%s" % (r, "\x1f".join((o.get("excl") or {}).get(r) or [])))
for c in o.get("closed") or []:
    print("C\t%s\t" % c)
PYEOF
    B_ROOT=(); B_EXCL=(); B_CLOSED=""
    while IFS=$'\t' read -r k a b; do
        case "$k" in
            R) RECURSION="$a" ;;
            B) B_ROOT+=("$a"); B_EXCL+=("$(printf '%s' "$b" | tr '\037' '\n')") ;;
            C) B_CLOSED="${B_CLOSED:+$B_CLOSED$'\n'}$a" ;;
        esac
    done <"$TMPD/tree-out.tsv"
    [ "${#B_ROOT[@]}" -gt 0 ]
}

# H-7 (kampania 2026-10-21): pula nośnika INNEJ repliki (replab) była na liście źródeł nowej.
# Kampania 3 (2026-10-23): to samo w kreatorze kopii/migawek lokalnych (gwlive, replab jako źródła).
# Nośnik wymienny = cała jego pula; nośnik stały = katalog docelowy z poddrzewem. Z listy
# datasetów (ds.json) znikają, zanim powstanie z niej drzewo.
drop_replica_media() {   # <ds.json> <rep.json (list-replicas --json)> -- ds.json poprawiony w miejscu
    "$PY" - "$1" "$2" <<'PYEOF' || true
import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    r = json.load(open(sys.argv[2], encoding="utf-8"))
except Exception:
    sys.exit(0)
hide = []
for x in r.get("replicas") or []:
    dst = (x.get("dst") or "").strip("/")
    if not dst:
        continue
    hide.append(dst.split("/")[0] if x.get("media") == "removable" else dst)
if hide:
    d["datasets"] = [x for x in d.get("datasets") or []
                     if not any(x.get("name") == h or (x.get("name") or "").startswith(h + "/") for h in hide)]
    # Stały nośnik: pula zostaje, bo może trzymać coś jeszcze. Gdy po schowaniu celu
    # nie ma w niej nic poza nim (pve10 replab -> replab/replica, przejście 2026-10-23),
    # sama pula też jest tylko nośnikiem i nie jest źródłem do wyboru.
    names = [x.get("name") or "" for x in d["datasets"]]
    pools = {h.split("/")[0] for h in hide if "/" in h}
    empty = {p for p in pools if not any(n.startswith(p + "/") for n in names)}
    d["datasets"] = [x for x in d["datasets"] if (x.get("name") or "") not in empty]
    json.dump(d, open(sys.argv[1], "w", encoding="utf-8"))
PYEOF
}

# WYJĄTKI JEDNAKOWO W KAŻDYM RODZAJU RELACJI (właściciel 2026-10-25: "nie widzę przyczyny, dlaczego
# dla konfiguracji z kopią i bez to zachowuje się i wygląda inaczej"). Drzewo zawsze daje korzeń
# z wyjątkami: [x] = z potomnymi, także przyszłymi; [-] = tylko zaznaczone.
#
# basket_expand <ds.json> -- B_ROOT/B_EXCL -> lista po przecinku: korzeń bez wyjątków zostaje sobą,
# korzeń z wyjątkami = on sam i każdy jego potomek spoza wyłączonych poddrzew. Tak relacja
# migawek zdalnych dostaje "część" (zakres źródła wymienia datasety), bez -X, którego jej
# przycinanie (delsnaps) nie zna.
basket_expand() {
    local i out=""
    for i in "${!B_ROOT[@]}"; do
        printf 'B\t%s\t%s\n' "${B_ROOT[$i]}" "$(printf '%s' "${B_EXCL[$i]}" | tr '\n' '\037')"
    done | "$PY" -c '
import sys, json
names = [d.get("name", "") for d in (json.load(open(sys.argv[1], encoding="utf-8")).get("datasets") or [])]
under = lambda a, b: a == b or a.startswith(b + "/")
out = []
for line in sys.stdin:
    _, r, ex = line.rstrip("\n").split("\t")
    ex = [x for x in ex.split("\x1f") if x]
    if not ex:
        out.append(r); continue
    out += [n for n in names if under(n, r) and not any(under(n, x) for x in ex)]
print(",".join(dict.fromkeys(out)))' "$1" | tr -d '\r'
}

# basket_collapse <ds.json> <lista po przecinku> -- odwrotność: z datasetów relacji (rekord,
# "sources") korzenie i ich wyjątki do drzewa okna zmiany. Wpis pod innym wpisem listy znaczy
# korzeń wymieniony z dziećmi; potomek korzenia spoza listy to wyjątek (najwyższy wyłączony).
# Wypisuje "B<TAB>korzeń<TAB>wyjątki rozdzielone \037" -- ten sam kształt co tree-out.tsv.
basket_collapse() {
    "$PY" -c '
import sys, json
names = [d.get("name", "") for d in (json.load(open(sys.argv[1], encoding="utf-8")).get("datasets") or [])]
lst = [x for x in sys.argv[2].split(",") if x and x != "-"]
under = lambda a, b: a.startswith(b + "/")
roots = [x for x in lst if not any(under(x, y) for y in lst if y != x)]
for r in roots:
    listed = set(x for x in lst if under(x, r))
    ex = []
    if listed:
        for n in names:
            if under(n, r) and n not in listed and not any(under(n, e) or n == e for e in ex):
                ex.append(n)
    print("B\t%s\t%s" % (r, "\x1f".join(ex)))' "$1" "$2" | tr -d '\r'
}

# DRZEWO <-> POZYCJE RELACJI (projekt „relacja = config”, 2026-10-25). Jedna reguła dla każdego
# rodzaju relacji: [x] = DS:flat (z dziećmi, także przyszłymi), [-] = DS:no (sam dataset; jego
# zaznaczone dzieci to osobne pozycje, wg tej samej reguły), [ ] = nic.
#
# basket_entries <ds.json> -- B_ROOT/B_EXCL (korzenie i wyłączone poddrzewa) -> "DS<TAB>flat|no".
basket_entries() {
    local i
    for i in "${!B_ROOT[@]}"; do
        printf 'B\t%s\t%s\n' "${B_ROOT[$i]}" "$(printf '%s' "${B_EXCL[$i]}" | tr '\n' '\037')"
    done | BASKET_CLOSED="${B_CLOSED:-}" "$PY" -c '
import sys, json, os
names = [d.get("name", "") for d in (json.load(open(sys.argv[1], encoding="utf-8")).get("datasets") or [])]
closed = set(x for x in os.environ.get("BASKET_CLOSED", "").split("\n") if x)
kids = {}
for n in names:
    if "/" in n: kids.setdefault(n.rsplit("/", 1)[0], []).append(n)
under = lambda a, b: a.startswith(b + "/")
out = []
cur = {}
if len(sys.argv) > 2:   # obecne pozycje: liść (bez dzieci) zachowuje swoją rekurencję
    for line in open(sys.argv[2], encoding="utf-8"):
        p = line.rstrip("\r\n").split("\t")
        if len(p) > 1: cur[p[0]] = p[1]
def emit(n, ex):
    if not any(under(e, n) for e in ex) and not (n in closed and kids.get(n)):
        out.append((n, cur.get(n, "flat") if not kids.get(n) else "flat")); return
    out.append((n, "no"))
    for c in kids.get(n, []):
        if c in ex: continue
        emit(c, ex)
for line in sys.stdin:
    _, r, e = line.rstrip("\n").split("\t")
    emit(r, [x for x in e.split("\x1f") if x])
for n, rec in dict.fromkeys(out):
    print("%s\t%s" % (n, rec))' "$@" | tr -d '\r'
}

# basket_from_entries <ds.json> <entries file> -- odwrotność: pozycje relacji ("DS<TAB>flat|no",
# z relation-sources) -> "B<TAB>korzeń<TAB>wyjątki rozdzielone \037" (kształt tree-out.tsv).
# Pokryte = pozycja albo potomek pozycji flat; wyjątek = najwyższy niepokryty potomek korzenia.
basket_from_entries() {
    "$PY" -c '
import sys, json
names = [d.get("name", "") for d in (json.load(open(sys.argv[1], encoding="utf-8")).get("datasets") or [])]
ents = []
for line in open(sys.argv[2], encoding="utf-8"):
    p = line.rstrip("\r\n").split("\t")
    if p and p[0]: ents.append((p[0], p[1] if len(p) > 1 else "flat"))
under = lambda a, b: a.startswith(b + "/")
lst = [e for e, _ in ents]
flat = [e for e, r in ents if r == "flat"]
covered = lambda n: n in lst or any(under(n, f) for f in flat)
# B33 (#238): korzeniem jest pozycja, której rodzic nie jest zaznaczony -- także pod pominiętym
# przodkiem innej pozycji (rpool:no + rpool/data/subvol:flat, bez rpool/data). Dawniej korzeniem
# była tylko pozycja bez pozycji nad sobą, a taki liść znikał z drzewa (leżał w wyjątku).
for r in [e for e in lst if "/" not in e or not covered(e.rsplit("/", 1)[0])]:
    ex = []
    for n in names:
        if under(n, r) and not covered(n) and not any(n == e or under(n, e) for e in ex):
            ex.append(n)
    print("B\t%s\t%s" % (r, "\x1f".join(ex)))
haskids = set(n.rsplit("/", 1)[0] for n in names if "/" in n)
for e, rec in ents:
    if rec == "no" and e in haskids:
        print("C\t%s\t" % e)' "$1" "$2" | tr -d '\r'
}
