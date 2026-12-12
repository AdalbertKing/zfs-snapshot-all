#!/bin/bash
# fastprune-lib.sh -- U136 FASTPRUNE, wspólne dla kreatora relacji (Zaawansowane) i
# "Zmień relację" (migawki zdalne). Właściciel 2026-11-04: Zaawansowane, „jedno pole”.
#
# Źródło bez miejsca: każdy szczebel wybranego szablonu żyje na źródle N godzin
# (retain = -h<N>, czyszczenie co godzinę); monitor zostaje tylko szczeblom częstszym niż N --
# wieku rzadszych pilnuje archiwum (kopia pasywna z repliki na kolektorze).
#
# Wołający ustawia: ZB, PY, TMPD, W (wt-lib.sh) i plik $TMPD/prof.json (list-profiles --json).
#
# Kreator i okno zmiany relacji czytają i zmieniają CONFIG relacji (fp_cfg, fp_ops -> set-tiers)
# i żadnego szablonu nie czytają ani nie zapisują (REV-20261104-187 runda 3; A-B64: kreator też,
# bez ukrytej kopii szablonu relacja-<NAZWA>-fastprune).

# fp_ask <obecne N albo ""> [edit] -> FP_ANS (N albo ""); rc 1 = Wstecz. Kreator: puste = bez
# krótkiej retencji. "edit" (okno zmiany relacji): puste = bez zmiany -- to okno jej nie wyłącza.
fp_ask() {
    local v="$1" ask bad
    if [ "${2:-}" = edit ]; then
        ask="$(T 'Ile godzin żyje na źródle każda migawka (wszystkie szczeble). Puste = bez zmiany.\nCzyszczenie co godzinę; monitor zostaje tylko szczeblom częstszym niż ta liczba --\nwieku rzadszych pilnuje archiwum (kopia pasywna z repliki na kolektorze).\nWyłączenie: Harmonogram -> szablon (liczby sztuk z szablonu).')"
        bad="$(T 'Liczba godzin: same cyfry, puste = bez zmiany.')"
    else
        ask="$(T 'Ile godzin żyje na źródle każda migawka (wszystkie szczeble). Puste = wyłączone.\nCzyszczenie co godzinę; monitor zostaje tylko szczeblom częstszym niż ta liczba --\nwieku rzadszych pilnuje archiwum (kopia pasywna z repliki na kolektorze).')"
        bad="$(T 'Liczba godzin: same cyfry, puste = wyłączone.')"
    fi
    while :; do
        geom
        wt --title "$(T 'Krótka retencja źródła')" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" \
           --inputbox "$ask" 12 "$W" "$v" || return 1
        v="${WT_OUT// /}"
        case "$v" in
            ''|0) FP_ANS=""; return 0 ;;
            *[!0-9]*) wt --title "$(T 'Nieprawidłowa liczba')" --msgbox "$bad" 8 "$W"; continue ;;
        esac
        v=$((10#$v))
        if [ "$v" -lt 4 ]; then
            wt --title "$(T 'Za mało')" --msgbox "$(T 'Najmniej 4 godziny: replika pvesr co 2 h musi zdążyć przenieść migawkę dwa razy.')" 8 "$W"; continue
        fi
        if [ "$v" -lt 24 ]; then
            wt --title "$(T 'Mniej niż doba')" --yes-button "$(T Dalej)" --no-button "$(T Wstecz)" \
               --yesno "$(Tv 'Migawka dobowa przeżyje na źródle tylko $v godz. Jeśli replika albo archiwum stoją dłużej, migawka zniknie, zanim trafi do archiwum.' '$v' "$v")" 10 "$W" || continue
        fi
        FP_ANS="$v"; return 0
    done
}


# #D10 (site-B 2026-12-11): fp_unarchived "<dataset> <dataset>..." -> te z nich (przecinek+spacja),
# których nie obejmuje żadna aktywna kopia pasywna na tym hoście (archiwum krótkiej retencji:
# replika pvesr ląduje pod tą samą nazwą, kopia pasywna bierze ją dalej). Obejmuje = źródło kopii
# to ten dataset albo jego przodek. rpool/data z archiwum -- tak; rpool/ROOT bez -- wypisany.
# REV-20261211-B08 F3 (fail closed): pusty wynik znaczy "każdy ma archiwum" TYLKO przy rc 0.
# rc 2 = nie udowodniono: status padł, JSON zły, kształt nie ten (np. "relations":[null]),
# lista niepełna (not_readable), Python padł. Archiwum = relacja pasywna lokalna w stanie
# "active" -- nie samo "nie removed" (seeding/pending_enroll jeszcze niczego nie trzyma).
fp_unarchived() {
    local _j _o
    _j="$("$ZB" status --json 2>/dev/null)" || return 2
    _o="$(printf '%s' "$_j" | "$PY" -c '
import sys, json
want = [d for d in sys.argv[1].split() if d and d != "-"]
try:
    doc = json.load(sys.stdin)
except Exception:
    sys.exit(3)
if not isinstance(doc, dict) or not isinstance(doc.get("relations"), list) or doc.get("not_readable"):
    sys.exit(3)
src = []
for r in doc["relations"]:
    if not isinstance(r, dict):
        sys.exit(3)
    ss = r.get("sources") or []
    if not isinstance(ss, list) or not all(isinstance(s, str) for s in ss):
        sys.exit(3)
    if r.get("state") != "active" or str(r.get("passive") or "") != "1" or (r.get("peer_host") or "-") not in ("", "-"):
        continue
    src += [s.rsplit(":", 1)[-1] for s in ss if s]
out = [d for d in want if not any(d == s or d.startswith(s + "/") for s in src)]
print("OK:" + ", ".join(out))' "$1" 2>/dev/null)" || return 2
    case "$_o" in OK:*) ;; *) return 2 ;; esac
    printf '%s\n' "${_o#OK:}" | tr -d '\r'
}

# U136 / REV-20261104-187 runda 3: krótka retencja źródła czytana z CONFIGU relacji (show-tiers),
# nie z ukrytego szablonu: N, gdy każdy szczebel z migawkami trzyma `retain = -h<N>` (to samo N)
# i czyści co godzinę. fp_cfg <plik show-tiers.json> -> N albo nic.
fp_cfg() {
    "$PY" - "$1" <<'PYEOF' 2>/dev/null | tr -d '\r'
import sys, json, re
try:
    t = [x for x in json.load(open(sys.argv[1], encoding="utf-8")).get("target", []) if x.get("send_schedule")]
except Exception:
    sys.exit(0)
ns = set()
for x in t:
    m = re.match(r"^-h([0-9]+)$", x.get("retain") or "")
    if not m or not re.match(r"^\S+ \* \* \* \*$", x.get("prune_schedule") or ""):
        sys.exit(0)
    ns.add(m.group(1))
if len(ns) == 1:
    print(ns.pop())
PYEOF
}
# fp_ops <plik show-tiers.json> <N> -> słowa set-tiers, jedno w linii: każdy szczebel z migawkami
# trzyma N godzin i czyści co godzinę (minuta czyszczenia zostaje z configu, bez niej 21); szczebel, którego
# odstęp jest co najmniej N, traci progi monitora (U136). Reszta configu zostaje, jak jest.
fp_ops() {
    "$PY" - "$1" "$2" <<'PYEOF' 2>/dev/null | tr -d '\r'
import sys, json
n = int(sys.argv[2])
def every(c):
    f = (c or "").split()
    if len(f) < 5: return 0
    mi, h, dom, mon, dow = f[:5]
    if h == "*": return 1
    if h.startswith("*/"): return int(h[2:]) if h[2:].isdigit() else 1
    if dow != "*": return 168
    if dom != "*" and mon == "*": return 744
    if dom == "*" and mon == "*": return 24
    return 8760
for x in json.load(open(sys.argv[1], encoding="utf-8")).get("target", []):
    if not x.get("send_schedule"): continue
    print("--tier=" + x["name"]); print("--retain=-h%d" % n)
    m = ((x.get("prune_schedule") or "").split() or ["21"])[0]
    print("--prune-schedule=%s * * * *" % m)
    if every(x["send_schedule"]) >= n and (x.get("monitor_warn") or x.get("monitor_crit")):
        print("--monitor-warn="); print("--monitor-crit=")
PYEOF
}
