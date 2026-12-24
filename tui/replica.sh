#!/bin/bash
# replica.sh [NAZWA] -- replika na nośnik w oknach whiptail (F6 Nośniki: Ins = nowa,
# Enter + 'e' = zmiana).
#
# Okno NIE ma własnej logiki: pyta o to, o co pyta `zfs-backup.sh add-replica`
# (nazwa, źródła, nośnik, rodzaj, harmonogram), pokazuje PLAN tego czasownika (bez
# --install) i po "Uruchom" uruchamia go z --install --yes. add-replica z istniejącą
# nazwą nadpisuje jej sekcję -- to jest zmiana repliki. Czego czasownik odmawia (zły
# dataset, nośnik zajęty przez inną replikę), odmawia tu tak samo, jego słowami.
#
# Środowisko (testy): ZFS_BACKUP = ścieżka do zfs-backup.sh, WHIPTAIL = binarka.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ZB="${ZFS_BACKUP:-$HERE/zfs-backup.sh}"
. "$HERE/tui/wt-lib.sh" || { echo "replica: brak $HERE/tui/wt-lib.sh -- katalog programu jest niekompletny" >&2; exit 1; }
. "$HERE/tui/basket-lib.sh" || { echo "replica: brak $HERE/tui/basket-lib.sh -- katalog programu jest niekompletny" >&2; exit 1; }
NAME="${1:-}"
EDIT=0; [ -n "$NAME" ] && EDIT=1
if [ "$EDIT" -eq 1 ]; then WT_BACKTITLE="$(Tv 'Zmiana repliki $NAME -- kolektor $(hostname)' '$NAME' "$NAME" '$(hostname)' "$(hostname)")"
else WT_BACKTITLE="$(Tv 'Nowa replika -- kolektor $(hostname)' '$(hostname)' "$(hostname)")"; fi
TMPD="$(mktemp -d)" || exit 1
trap 'rm -rf "$TMPD"' EXIT

geom
info "$(T 'Replika')" "$(T 'Czytam repliki, datasety i nośniki...')"
"$ZB" list-replicas --json >"$TMPD/rep.json" 2>"$TMPD/rep.err" || echo '{"replicas":[]}' >"$TMPD/rep.json"
# rep.tsv: nazwa <TAB> źródła(,) <TAB> dst <TAB> harmonogram <TAB> media <TAB> recursive <TAB> próg ostrzeżenia <TAB> prefiks ("-" = pasywna) <TAB> wyjątki (-X, spacjami)
#          ... <TAB> pomijane rodziny migawek (-E, po przecinku) <TAB> odkurzacz (--vacuum, "-" = brak; ostatnia kolumna)
"$PY" - "$TMPD/rep.json" >"$TMPD/rep.tsv" <<'PYEOF'
import sys, json
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    d = {}
for r in d.get("replicas", []):
    print("\t".join([r.get("name") or "-", ",".join(r.get("sources") or [r.get("source") or ""]) or "-",
                     r.get("dst") or "-", r.get("schedule") or "-", r.get("media") or "-", r.get("recursive") or "-",
                     r.get("monitor_warn") or "-", r.get("prefix") or "-", " ".join(r.get("exclude_child") or []) or "-",
                     r.get("media_guids") or "-", r.get("on_insert") or "no", r.get("keep") or "-", r.get("raw") or "no", r.get("history") or "all",
                     r.get("exclude_family") or "-", r.get("vacuum") or "-", r.get("first_copy") or "newest",
                     r.get("rotate_every") or "-", r.get("rotate_beep") or "-"]))
PYEOF
SRCS=""; DST=""; SCHED="auto"; MEDIA=removable; REC=yes; TRIG=no; UNTRIG=no; MONDAYS=""; PASSIVE=""
GUIDS=""; ONINS=no; CURGUIDS=""; KEEP=""; RAW=no; HIST=all; ENGINE_ONLY=0; VAC=""; VAC_WAS=""; FCOPY=newest; ROT=""; BEEP=""; BEEP_WAS=""
# A22 (teren 2026-11-06): pasywna replika pomija te rodziny jak relacja (exclude_family);
# __replicate_ pvesr wymienia co kilka godzin i przemianowuje przy odbiorze.
EXFAM="__replicate_,vzdump,__migration__"
RULES="${ZFS_REPLICA_RULES:-/etc/udev/rules.d/90-zfs-replica.rules}"
if [ "$EDIT" -eq 1 ]; then
    if ! IFS=$'\t' read -r _n SRCS DST SCHED MEDIA REC CURWARN CURPFX CURX CURGUIDS ONINS KEEP RAW HIST EXFAM VAC FCOPY ROT BEEP < <(awk -F'\t' -v n="$NAME" '$1==n' "$TMPD/rep.tsv"); then
        _rerr="$(tail -1 "$TMPD/rep.err" 2>/dev/null)"
        wt --title "$(Tv 'Nie ma repliki '\''$NAME'\''' '$NAME' "$NAME")" --msgbox "$(Tv 'W configu tego kolektora nie ma [replica:$NAME].\n(list-replicas: $_rerr)' '$NAME' "$NAME" '$_rerr' "$_rerr")" 10 "$W"
        exit 1
    fi
    [ "$MEDIA" = - ] && MEDIA=fixed
    case "$REC" in yes|1|true) REC=yes ;; *) REC=no ;; esac
    [ "${CURPFX:-}" = - ] && PASSIVE=yes || PASSIVE=no
    [ "${CURGUIDS:-}" = - ] && CURGUIDS=""; GUIDS="$CURGUIDS"
    [ "${ONINS:-}" = yes ] || ONINS=no
    [ "${KEEP:-}" = - ] && KEEP=""
    [ "${VAC:-}" = - ] && VAC=""
    [ "${RAW:-}" = yes ] || RAW=no
    case "${HIST:-}" in ''|-) HIST=all ;; esac
    [ "${FCOPY:-}" = second-oldest ] || FCOPY=newest
    [ "${ROT:-}" = - ] && ROT=""
    [ "${BEEP:-}" = - ] && BEEP=""
    BEEP_WAS="$BEEP"   # REV-20261214-B16
    # replika sprzed A22 nie ma listy: dostaje tę samą, plan ją pokazuje przed instalacją
    [ "${EXFAM:--}" = - ] && EXFAM="__replicate_,vzdump,__migration__"
    VAC_WAS="$VAC"
fi
# Reguła udev sprzed P5 (run-replicas bez --on-insert) uruchamiała przy włożeniu WSZYSTKIE
# repliki; plan ją wtedy odnawia (install-media-trigger --install), jak brakującą.
RULE_HERE=no; grep -qs 'Managed by zfs-backup.sh install-media-trigger' "$RULES" && RULE_HERE=yes
[ "$RULE_HERE" = yes ] && ! grep -qs 'run-replicas --on-insert' "$RULES" && RULE_HERE=old
# Reguła do 1.0.15 miała odwrotny ukośnik przed RUN+= -- na hoście wyszła jedna linia
# '... zfs_member", \  RUN+="..."' (pve1, 2026-11-09); systemd-udevd 247 ją odrzucał, więc
# włożenie dysku nic nie uruchamiało. Bieżąca reguła nie ma ukośnika w żadnej linii poza
# komentarzami, więc każdy taki ukośnik (w środku albo na końcu linii) znaczy "stara".
[ "$RULE_HERE" = yes ] && grep -qs '^[^#].*[\\]' "$RULES" && RULE_HERE=old
# Reguła bez systemd-run --collect: nieudany bieg zostawiał jednostkę "failed" i każde
# następne włożenie dysku pod tą samą nazwą jądra było odrzucane (pve1, 2026-11-09).
[ "$RULE_HERE" = yes ] && ! grep -qs -- '--collect' "$RULES" && RULE_HERE=old

# Lądowiska relacji na tym kolektorze (managed_datasets z status --json): replika,
# której źródło je obejmuje, ma domyślnie NIE robić własnych migawek (uwaga 20).
"$ZB" status --json 2>/dev/null | "$PY" -c '
import sys, json
try: d = json.load(sys.stdin)
except Exception: d = {}
for r in d.get("relations", []):
    if r.get("state") == "removed": continue
    for m in r.get("managed_datasets") or []:
        if m and m != "*": print(m)' >"$TMPD/landings" 2>/dev/null
covers_landing() {   # -> 0, gdy któreś źródło z $SRCS jest lądowiskiem albo je zawiera
    local s l
    for s in ${SRCS//,/ }; do
        while IFS= read -r l; do
            case "$l" in "$s"|"$s"/*) return 0 ;; esac
        done <"$TMPD/landings"
    done
    return 1
}
# Pule: zaimportowane i te w slocie (zpool import). Nośnikiem nie może być pula źródła.
zpool list -H -o name 2>/dev/null >"$TMPD/pools.here"
zpool import 2>/dev/null | awk '$1=="pool:"{print $2}' >"$TMPD/pools.slot"
# Koszyk (basket-lib.sh) w replice: datasety TEGO hosta, zawsze z dziećmi (-R), bez
# pozycji "Sposób". title() -- nagłówek okien koszyka jako krok 2/6 repliki.
HOST="$(hostname -s 2>/dev/null || hostname)"; RECURSION=flat; BASKET_NO_MODE=1
title() { rtitle 2 "$2"; }
# Kampania 2026-10-22: "6/6 kiedy" w oknie ZMIANY repliki nic nie mówi -- numer kroku tylko
# przy zakładaniu; w zmianie sam krok.
rtitle() {   # <nr kroku> <tekst>
    if [ "${EDIT:-0}" -eq 1 ]; then T 'Zmiana repliki %s: %s' "${NAME:-}" "$2"
    else T 'Replika %s -- %s/6 %s' "${NAME:-}" "$1" "$2"; fi
}
# #246 (test marudnego admina 19.12): po „6/6 kiedy kopiować?” szły jeszcze okna bez numeru
# (własny harmonogram, ostrzeżenie, po podłączeniu, wymiana, pisk) -- to dalsza część kroku 6.
rstep6() {   # <tytuł „Replika X -- coś”> -> przy zakładaniu „Replika X -- 6/6 coś”; w zmianie bez zmian
    if [ "${EDIT:-0}" -eq 1 ]; then printf '%s' "$1"; else printf '%s' "${1/ -- / -- 6\/6 }"; fi
}
basket_from_replica() {   # SRCS + CURX (wzorce -X) -> B_ROOT/B_EXCL; '^x$' to pominięty x, '^x/' jego dzieci
    local r x e own
    B_ROOT=(); B_EXCL=(); B_CLOSED=""; B_XRAW=(); B_XPAIR=()
    for r in ${SRCS//,/ }; do
        [ -n "$r" ] && [ "$r" != - ] || continue
        local ex=""
        for x in ${CURX:-}; do
            [ "$x" = - ] && continue
            case "$x" in "^$r/"*'$') x="${x#^}"; ex="$ex${ex:+$'\n'}${x%\$}" ;; esac
        done
        B_ROOT+=("$r"); B_EXCL+=("$ex")
    done
    # L3 (lab 2026-12-09): a -X written by hand (sejf-a: "-X /enc") is no basket pattern -- it
    # was dropped here, and the edit's add-replica --replace went out without it (refused for
    # the encrypted children it had kept out). Such a pattern goes back as it stands.
    # B03 round 2 (Reviewer F3): the basket owns a pattern only when basket_xargs writes the
    # SAME string back -- '^x$' for a basket entry x, and '^x/' when '^x$' stands beside it
    # (B_XPAIR keeps it even while x has no children). A prefix is no proof: '^r/private/'
    # alone or '^r/private.*' are kept as raw, or the copy would widen to what they kept out.
    for x in ${CURX:-}; do
        [ "$x" = - ] && continue
        own=0
        for e in "${B_EXCL[@]}"; do
            while IFS= read -r r; do
                [ -n "$r" ] || continue
                if [ "$x" = "^$r\$" ]; then own=1; break 2; fi
                if [ "$x" = "^$r/" ] && [[ " ${CURX} " == *" ^$r\$ "* ]]; then own=1; B_XPAIR+=("$r"); break 2; fi
            done <<<"$e"
        done
        [ "$own" -eq 1 ] || B_XRAW+=("$x")
    done
}
# U67 (owner 2026-10-21): zaznaczona cała pula = wszystkie datasety pod nią, rekurencyjnie.
# Silnik (gen-cron) bierze datasety, nie korzeń puli, więc pula staje się listą datasetów
# leżących bezpośrednio pod nią -- każdy z całym drzewem pod sobą (REC=yes). Dataset
# pominięty w koszyku w całości odpada; pominięcia głębiej idą za swoim datasetem.
pool_roots_to_children() {   # B_ROOT/B_EXCL -> SRC_ROOT/SRC_EXCL bez korzeni puli; 1 + POOL_EMPTY, gdy pula pusta
    # Koszyk (B_ROOT) zostaje taki, jak go zaznaczono: Wstecz do drzewa pokazuje całą pulę
    # zaznaczoną, nie "[-] część" (H-1, kampania na żywo 2026-10-21).
    local -a nr=() ne=()
    local i r c x e n list
    POOL_NOTE=""; POOL_EMPTY=""
    for i in "${!B_ROOT[@]}"; do
        r="${B_ROOT[$i]}"
        case "$r" in */*) nr+=("$r"); ne+=("${B_EXCL[$i]}"); continue ;; esac
        n=0; list=""
        for c in ${T_NAME[@]+"${T_NAME[@]}"}; do
            case "$c" in "$r"/*/*) continue ;; "$r"/*) ;; *) continue ;; esac
            printf '%s\n' "${B_EXCL[$i]}" | grep -qxF -- "$c" && continue
            e=""
            while IFS= read -r x; do case "$x" in "$c"/*) e="$e${e:+$'\n'}$x" ;; esac; done <<<"${B_EXCL[$i]}"
            nr+=("$c"); ne+=("$e"); n=$((n + 1)); list="$list  $c\n"
        done
        [ "$n" -gt 0 ] || { POOL_EMPTY="$r"; return 1; }
        POOL_NOTE="${POOL_NOTE}$(Tv 'Wybrana cała pula $r: replika kopiuje $n datasetów leżących bezpośrednio w niej, każdy z całą zawartością:\n${list}\nNowy dataset założony później bezpośrednio w $r trzeba dodać w zmianie repliki.\nNowe datasety głębiej dojdą same.\n' '$r' "$r" '$n' "$n" '${list}' "$list")"
    done
    SRC_ROOT=(${nr[@]+"${nr[@]}"}); SRC_EXCL=(${ne[@]+"${ne[@]}"})
}
basket_xargs() {          # B_EXCL -> XARGS: --exclude-child=^x$ (i ^x/, gdy x ma dzieci) -- jak w relacji
    local i x
    XARGS=()
    for i in "${!B_ROOT[@]}"; do
        while IFS= read -r x; do
            [ -n "$x" ] || continue
            XARGS+=("--exclude-child=^$x\$")
            if [ "$(kids_count "$x")" -gt 0 ] || [[ " ${B_XPAIR[*]-} " == *" $x "* ]]; then
                XARGS+=("--exclude-child=^$x/")
            fi
        done <<<"${B_EXCL[$i]}"
    done
    for x in ${B_XRAW[@]+"${B_XRAW[@]}"}; do XARGS+=("--exclude-child=$x"); done
}
XARGS=(); B_XRAW=(); B_XPAIR=()

# PRZYGOTOWANIE NOŚNIKA (uwaga 15, 2026-10-08): pusty dysk -> pula repliki, przez wsad
# prepare-media (zpool create -m none -o ashift=12 -o failmode=continue -O compression=zstd, zfs create POOL/BAZA, export).
# Dwie drogi, jeden czasownik: nowy nośnik (pula i baza do wpisania) albo kolejny dysk
# TEJ repliki (rotacja: ta sama pula i baza, brama rozróżnia dyski po GUID).
# 0 = przygotowano (PREP_DST), 1 = wstecz.
prep_media() {   # <pula> <baza> [add] -> PREP_DST, PREP_GUID ; 0 = sformatowany, 1 = wstecz
    # P5 (właściciel 2026-10-09): bez pytań o nazwy -- pula nazywa się sama (<host>-<replika>
    # albo pula tej repliki), baza "replica" (kolejny dysk: baza repliki). Dysk pamiętany po ID puli (GUID).
    local pool="$1" base="$2" items=() id sz model serial onit pg pp dev ttl txt
    info "$(Tv 'Replika $NAME -- nośnik' '$NAME' "$NAME")" "$(T 'Szukam dysków, których nic nie używa...')"
    "$ZB" prepare-media --list >"$TMPD/disks.tsv" 2>"$TMPD/disks.err" || :
    # Dysk z pulą INNEJ repliki nie jest do formatowania -- ta sama reguła co na liście
    # nośników (K45). Kampania pve10, 2026-10-29: jedynym dyskiem na liście był nośnik usb9
    # („UWAGA: ma pulę pve10-usb9”), jeden Enter od wyczyszczenia cudzej repliki.
    local others=""
    [ -s "$TMPD/rep.tsv" ] && others="$(awk -F'\t' -v n="$NAME" '$1!=n && $3!="-" {split($3,a,"/"); printf "|%s|", a[1]}' "$TMPD/rep.tsv")"
    while IFS=$'\t' read -r id sz model serial onit pg pp; do
        [ -n "$id" ] || continue
        # Kilka partycji = lista po przecinku: pula innej repliki chowa dysk, gdziekolwiek stoi.
        local _e _mine=""
        for _e in ${onit//,/ }; do
            case "$_e" in zfs:*) case "$others" in *"|${_e#zfs:}|"*) continue 2 ;; esac ;; esac
            [ "$_e" != "zfs:$pool" ] || _mine="$_e"
        done
        [ -z "$_mine" ] || onit="$_mine"
        # B25 (wlasciciel 2026-12-16, lab .92): dysk zapisany juz w TEJ replice (ID puli w
        # GUIDS) byl na liscie tylko z "UWAGA: ma pulę <pula>" -- nazywamy go wprost.
        local _own=""
        if [ "$onit" = "zfs:$pool" ] && [ -n "$GUIDS" ]; then
            local _g
            for _g in ${pp//,/ }; do case "$_g" in "$pool="*) _g="${_g#*=}"; case ",$GUIDS," in *",$_g,"*) _own="$_g" ;; esac ;; esac; done
        fi
        # #90 (lab 2026-12-03): a disk with a file system said only "ma: ext4" -- the same
        # warning as a pool: formatting erases it.
        if [ -n "$_own" ]; then onit="$(T 'UWAGA: dysk TEJ repliki, kasuje jej kopie; ID %s' "$_own")"
        else case "$onit" in -) onit="$(T 'pusty')" ;; *unreadable*) onit="$(T 'UWAGA: nie da się odczytać, mogą na nim być kopie')" ;; zfs:*) onit="$(T 'UWAGA: ma pulę %s' "${onit#zfs:}")" ;; *) onit="$(T 'UWAGA: ma %s -- zostanie skasowany' "$onit")" ;; esac
        fi
        items+=("$id" "$(clip_label "$sz  $model  $serial  ($onit)" $((W - 12)))")
    done <"$TMPD/disks.tsv"
    if [ "${#items[@]}" -eq 0 ]; then
        wt --title "$(T 'Brak wolnego dysku')" --msgbox "$(T 'Każdy dysk tego hosta jest w puli albo zamontowany.\nPodłącz inny dysk i wybierz to jeszcze raz.')$( [ -s "$TMPD/disks.err" ] && printf '\n\n%s' "$(tail -2 "$TMPD/disks.err")")" 10 "$W"
        return 1
    fi
    geom
    # Okno mówi, co się stanie: przy "Dodaj dysk" jest droga bez kasowania (B45 N1).
    ttl="$(Tv 'Replika $NAME -- który dysk sformatować?' '$NAME' "$NAME")"; txt="$(T 'Dyski, których nic nie używa. Wybrany zostanie WYCZYSZCZONY.')"
    if [ "${3:-}" = add ]; then
        ttl="$(Tv 'Replika $NAME -- który dysk dodać?' '$NAME' "$NAME")"
        txt="$(T 'Dyski, których nic nie używa. Dysk z pulą tej repliki można dodać bez kasowania; inny będzie sformatowany (zapytam).')"
    fi
    wt --title "$ttl" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" --notags \
       --menu "$txt" "$(fit $((${#items[@]} / 2 + 4)))" "$W" "$((${#items[@]} / 2))" \
       "${items[@]}" || return 1
    dev="$WT_OUT"
    # #Z20261224-1 (2026-12-24): dysk sformatowany, a zapis repliki się nie udał -- pula tej
    # repliki już na nim jest, brakuje tylko jej ID. Dodanie nie wymaga drugiego kasowania.
    # ID tylko z pary "pula=ID" (kolumna 7): obca pula na drugiej partycji ma własne ID (B45 F2).
    # Pula bez ID albo z dwoma ID, i dysk, którego nie da się odczytać: nic nie dodajemy, a
    # formatowanie wymaga osobnego "tak" (domyślnie Wstecz).
    local row have unsure=0
    row="$(awk -F'\t' -v d="$dev" '$1 == d {print "," $5 "\t" $7; exit}' "$TMPD/disks.tsv")"
    have="$(printf '%s' "${row#*$'\t'}" | tr ',' '\n' | awk -v p="$pool=" 'index($0, p) == 1 {print substr($0, length(p) + 1)}' | sort -u)"
    case "${row%%$'\t'*}," in *",unreadable,"*) unsure=1 ;; *",zfs:$pool,"*) [ -n "$have" ] || unsure=1 ;; esac
    case "$have" in *[!0-9]*) unsure=1 ;; esac
    [ -n "$row" ] || unsure=1
    if [ "$unsure" -eq 1 ]; then
        wt --title "$(Tv 'Replika $NAME -- dysk nierozpoznany' '$NAME' "$NAME")" --defaultno --yes-button "$(T 'Sformatuj mimo to')" --no-button "$(T Wstecz)" \
           --yesno "$(T 'Nie udało się odczytać, co jest na tym dysku, albo czyja jest jego pula.\nMogą na nim być kopie. Do repliki nic nie dodano.\n\nSformatować go mimo to?')" 12 "$W" || return 1
    elif [ "${3:-}" = add ] && [ -n "$have" ]; then
        case ",$GUIDS," in *",$have,"*) ;; *)
            wt --title "$(Tv 'Replika $NAME -- dysk jest już przygotowany' '$NAME' "$NAME")" --yes-button "$(T 'Dodaj bez kasowania')" --no-button "$(T 'Sformatuj')" \
               --yesno "$(T 'Na tym dysku jest już pula o nazwie dysku tej repliki (ID %s),\nale replika jej nie zna. Dodać go tak, jak jest?\n\nNic nie zostanie skasowane. Zawartość dysku sprawdzi pierwsza kopia.' "$have")" 12 "$W"
            case $? in
                0) PREP_DST="$pool/$base"; PREP_GUID="$have"; return 0 ;;
                1) ;;
                *) return 1 ;;
            esac ;;
        esac
    fi
    # W19(b) (właściciel 2026-10-11, "ma być proste"): jedno pytanie, domyślnie Tak.
    # Kolejny dysk puli, która ma już klucz, jest szyfrowany tym samym kluczem bez pytania
    # -- dyski jednej repliki muszą dać się czytać tak samo.
    local enc=() kf="${ZFS_MEDIA_KEY_DIR:-/etc/zfs-snapshot-all/keys}/$pool.key"
    if [ -s "$kf" ]; then
        enc=(--encrypt)
    elif wt --title "$(Tv 'Replika $NAME -- szyfrowanie' '$NAME' "$NAME")" --yes-button "$(T Tak)" --no-button "$(T Nie)" \
           --yesno "$(T 'Szyfrować nośnik?\n\nGdy dysk zginie albo zostanie skradziony, nikt nie odczyta kopii.\nKlucz zostaje na tym serwerze; kopie robią się same, bez hasła.\nPo formatowaniu pokażę klucz -- zapisz go poza tym serwerem.')" 12 "$W"; then
        enc=(--encrypt)
    fi
    "$ZB" prepare-media "$pool" "$dev" --base="$base" "${enc[@]}" >"$TMPD/prep.plan" 2>&1
    if ! grep -q '^PLAN' "$TMPD/prep.plan"; then
        wt --title "$(T 'Polecenie odmówiło -- nic nie zmieniono')" --msgbox "$(grep -E 'FATAL' "$TMPD/prep.plan" | sed 's/^FATAL: //' | fold -s -w $((W - 6)))" 12 "$W"
        return 1
    fi
    # Wiersz CLI ("Re-run with --yes") nie jest dla okna: tu zatwierdza przycisk (pve1, 2026-11-09).
    sed -i '/^>>> plan only/d' "$TMPD/prep.plan"
    yesno_text "$TMPD/prep.plan" "$(Tv 'Replika $NAME -- formatowanie nośnika' '$NAME' "$NAME")" "$(T 'Sformatuj (KASUJE dysk)')" "$(T Wstecz)" --defaultno || return 1
    info "$(Tv 'Replika $NAME -- nośnik' '$NAME' "$NAME")" "$(Tv 'Formatuję $dev...' '$dev' "$dev")"
    if ! "$ZB" prepare-media "$pool" "$dev" --base="$base" "${enc[@]}" --yes >"$TMPD/prep.log" 2>&1; then
        wt --title "$(T 'Formatowanie nie powiodło się')" --msgbox "$(tail -4 "$TMPD/prep.log" | fold -s -w $((W - 6)))" 12 "$W"
        return 1
    fi
    PREP_DST="$pool/$base"
    PREP_GUID="$(sed -n 's/^guid=//p' "$TMPD/prep.log" | tr -dc '0-9' | head -c 40)"
    local key; key="$(sed -n 's/^key=//p' "$TMPD/prep.log" | head -1)"
    if [ -n "$key" ]; then
        _kf="$(sed -n 's/^keyfile=//p' "$TMPD/prep.log" | head -1)"
        wt --title "$(Tv 'Klucz nośnika $pool -- ZAPISZ GO' '$pool' "$pool")" --msgbox "$(Tv 'Nośnik jest zaszyfrowany. Klucz:\n\n  $key\n\nZapisz go POZA tym serwerem (np. w sejfie haseł). Bez klucza i bez tego\nserwera kopii z dysku nie odczytasz. Na F6 pokażesz go znowu (F8).\nPlik na serwerze: $_kf' '$key' "$key" '$_kf' "$_kf")" 14 "$W"
    fi
    return 0
}
guid_of_pool() {   # <pula> -> ID puli: zaimportowanej z zpool get, w slocie ze skanu importu
    local g
    g=$(zpool get -H -o value guid "$1" 2>/dev/null) && [ -n "$g" ] && { echo "$g"; return 0; }
    zpool import 2>/dev/null | awk -v p="$1" '$1=="pool:" {inp=($2==p)} inp && $1=="id:" {print $2; exit}'
}
add_guid() {   # <id> -> GUIDS bez powtórzeń
    [ -n "$1" ] || return 0
    case ",$GUIDS," in *",$1,"*) ;; *) GUIDS="${GUIDS:+$GUIDS,}$1" ;; esac
}
# USTAWIENIA SILNIKA REPLIKI (właściciel 2026-10-12, "tak, rób okno ustawień silnika dla
# repliki"): to samo okno co dla relacji (W16), trzy wiersze, które dla repliki mają sens --
# kopia jest lokalna, więc bez kompresji, szyfru i limitu łącza. Zmiana idzie tym samym
# add-replica co cały kreator (plan, potem Uruchom), z pozostałymi ustawieniami bez zmian.
eng_hist_words() { case "$1" in all) echo "$(T 'wszystkie migawki pomiędzy')" ;; newest) echo "$(T 'tylko różnica do najnowszej')" ;; auto:*) echo "$(T 'auto (po %s odstępach tylko różnica)' "${1#auto:}")" ;; *) echo "$1" ;; esac; }
# ODKURZACZ: WŁASNA RETENCJA, TRZY WARIANTY (właściciel 2026-11-30: "odkurzacz ma mieć swoją
# retencję", "ograniczenie możliwości wyboru"). Relacja nie wchodzi w liczby. Godzinowe i roczne
# nie są kopiowane (-E). #91 (właściciel 2026-12-09, „Dodać 'własne liczby'”): czwarta pozycja
# wpisuje własne liczby dobowych, tygodniowych i miesięcznych -- to nadal siatka okna (te same
# trzy rodziny, godzinowe i roczne pominięte). Inne rodziny tylko w CLI (--vacuum=).
VAC_BASE="automated_daily:10 automated_weekly:8 automated_monthly:"
VAC_SKIP="automated_hourly automated_yearly"
vac_months() {   # <siatka> -> liczba miesięcznych wariantu; 1 = to nie wariant
    case "$1" in "${VAC_BASE}12"|"${VAC_BASE}36"|"${VAC_BASE}60") printf '%s' "${1##*:}" ;; *) return 1 ;; esac
}
vac_counts() {   # <siatka> -> "D W M" (0 = rodzina pominięta); 1 = to nie siatka okna
    local t f n d=0 w=0 m=0 order=""
    [ -n "$1" ] || return 1
    for t in $1; do
        f="${t%%:*}"; n="${t#*:}"
        case "$n" in ''|*[!0-9]*|0*) return 1 ;; esac
        [ "${#n}" -le 6 ] || return 1
        case "$f" in
            automated_daily)   [ -z "$order" ] || return 1; d="$n"; order=d ;;
            automated_weekly)  case "$order" in ''|d) ;; *) return 1 ;; esac; w="$n"; order=w ;;
            automated_monthly) case "$order" in ''|d|w) ;; *) return 1 ;; esac; m="$n"; order=m ;;
            *) return 1 ;;
        esac
    done
    printf '%s %s %s' "$d" "$w" "$m"
}
vac_words() {    # <siatka> -> po ludzku
    local c d w m
    if c=$(vac_counts "$1"); then
        read -r d w m <<<"$c"
        T '%s dobowych, %s tygodniowych, %s miesięcznych' "$d" "$w" "$m"
    else printf '%s' "$1"; fi
}
vac_skip_of() {  # <siatka okna> -> rodziny, których nie kopiuje: godzinowe, roczne i te z liczbą 0
    local c d w m out="$VAC_SKIP"
    c=$(vac_counts "$1") || return 1
    read -r d w m <<<"$c"
    # #91: rodzina z 0 nie jest w siatce, a odkurzacz kopiuje rodzinę spoza siatki i jej nie
    # kasuje (plan: "kopiowane, nigdy nie kasowane"). "0 = nie trzymać" = nie kopiować jej.
    [ "$d" -eq 0 ] && out="$out automated_daily"
    [ "$w" -eq 0 ] && out="$out automated_weekly"
    [ "$m" -eq 0 ] && out="$out automated_monthly"
    printf '%s' "$out"
}
exfam_eff() {    # -> pomijane rodziny: siatka okna dokłada swoje (vac_skip_of)
    local x="$EXFAM" f sk
    sk=$(vac_skip_of "$VAC") && for f in $sk; do
        case ",$x," in *",$f,"*) ;; *) x="${x:+$x,}$f" ;; esac
    done
    printf '%s' "$x"
}
vac_menu() {     # <tytuł> <bieżąca siatka> -> VAC_OUT; 1 = Wstecz
    local def="${VAC_BASE}12" items note cur="$2" c d w m v
    while :; do
        items=("${VAC_BASE}12" "$(T 'Rok     10 dobowych, 8 tygodniowych, 12 miesięcznych')"
               "${VAC_BASE}36" "$(T '3 lata  10 dobowych, 8 tygodniowych, 36 miesięcznych')"
               "${VAC_BASE}60" "$(T '5 lat   10 dobowych, 8 tygodniowych, 60 miesięcznych')")
        note="$(T 'Ile zostaje na dysku, także po skasowaniu na źródle.\nGodzinowe i roczne nie są kopiowane.')"
        if [ -n "$cur" ]; then
            def="$cur"
            if vac_months "$cur" >/dev/null; then :
            elif vac_counts "$cur" >/dev/null; then
                items+=("$cur" "$(T 'Własne  %s' "$(vac_words "$cur")")")
            else
                items+=("$cur" "$(T 'Bez zmian (własne): %s' "$(printf '%s' "$cur" | cut -c1-$((W - 38)))")")
                note="$(T 'Ile zostaje na dysku, także po skasowaniu na źródle.\nGodzinowe i roczne nie są kopiowane (własne: bez zmian).')"
            fi
        fi
        items+=(__custom__ "$(T 'Własne liczby…  dobowe, tygodniowe, miesięczne')")
        wt --title "$1" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" --notags --default-item "$def" \
           --menu "$note" 14 "$W" $((${#items[@]} / 2)) "${items[@]}" || return 1
        [ "$WT_OUT" = __custom__ ] || { VAC_OUT="$WT_OUT"; return 0; }
        # Własne liczby: jedno pole, trzy liczby; 0 = tej rodziny nie trzymać.
        c=$(vac_counts "$cur") || c="10 8 12"
        wt --title "$(T 'Własne liczby odkurzacza')" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" \
           --inputbox "$(T 'Ile migawek ma zostawać na dysku: DOBOWYCH TYGODNIOWYCH MIESIĘCZNYCH,\ntrzy liczby oddzielone spacją, np. 14 8 24. 0 = tej rodziny nie trzymać.\nGodzinowe i roczne nie są kopiowane.')" 11 "$W" "$c" || continue
        read -r d w m v <<<"$WT_OUT"
        if [ -n "$v" ] || [ -z "$m" ] \
           || ! [[ "$d" =~ ^[0-9]{1,6}$ && "$w" =~ ^[0-9]{1,6}$ && "$m" =~ ^[0-9]{1,6}$ ]] \
           || [ $((10#$d + 10#$w + 10#$m)) -eq 0 ]; then
            wt --title "$(T 'Nieprawidłowe liczby')" --msgbox "$(Tv ''\''$WT_OUT'\'' -- trzy liczby całkowite 0-999999 oddzielone spacją, nie wszystkie 0.' '$WT_OUT' "$WT_OUT")" 8 "$W"
            continue
        fi
        v=""
        [ "$((10#$d))" -gt 0 ] && v="automated_daily:$((10#$d))"
        [ "$((10#$w))" -gt 0 ] && v="${v:+$v }automated_weekly:$((10#$w))"
        [ "$((10#$m))" -gt 0 ] && v="${v:+$v }automated_monthly:$((10#$m))"
        VAC_OUT="$v"; return 0
    done
}
# Co źródło ma teraz dla odkurzacza -- wiersze do planu. Czyta migawki źródeł bez wykluczonych
# z koszyka; pominięty dataset kończy bieg bez błędu, więc mówi o tym plan.
# #156 (lab 2026-12-06): plan mówił tylko "dopóki źródło ich nie robi", gdy relacja źródła
# (d30h24) w ogóle nie robi tygodniowych ani miesięcznych, a dla datasetu bez żadnej relacji
# tak samo. Teraz czyta też zadania relacji tego hosta (list-jobs): rodzina, której żadne
# zadanie nie stempluje w źródle, i źródło bez żadnej relacji są nazwane wprost. Zadanie
# pasywne (bez prefiksu) bierze, co ma druga strona -- wtedy rodzin nie da się ustalić i
# plan nic o nich nie twierdzi.
vac_plan_notes() {
    local s lines kind a b x=()
    for s in ${XARGS[@]+"${XARGS[@]}"}; do case "$s" in --exclude-child=*) x+=("${s#--exclude-child=}") ;; esac; done
    : >"$TMPD/vacsnaps"
    for s in ${SRCS//,/ }; do
        if [ "$REC" = yes ]; then zfs list -H -t snapshot -o name -r "$s" >>"$TMPD/vacsnaps" 2>/dev/null
        else zfs list -H -t snapshot -o name -d 1 "$s" >>"$TMPD/vacsnaps" 2>/dev/null; fi \
            || { echo "$(T 'UWAGA: nie udało się odczytać migawek źródła %s -- nie sprawdzono, co pójdzie na dysk' "$s")"; return 0; }
    done
    "$ZB" list-jobs --json >"$TMPD/vacjobs.json" 2>/dev/null || : >"$TMPD/vacjobs.json"
    lines=$("$PY" - "$TMPD/vacsnaps" "$VAC" "$(exfam_eff)" "$TMPD/vacjobs.json" "$SRCS" "$REC" ${x[@]+"${x[@]}"} <<'PYEOF'
import io, json, re, sys
fams = [t.rsplit(":", 1)[0] for t in sys.argv[2].split()]
skip = [f for f in sys.argv[3].split(",") if f]
srcs = [s for s in sys.argv[5].split(",") if s]
rec = sys.argv[6] == "yes"
xs = [re.compile(x) for x in sys.argv[7:]]
try:
    jobs = json.load(io.open(sys.argv[4], encoding="utf-8")).get("jobs") or []
    jobs_ok = True
except Exception:
    jobs, jobs_ok = [], False


def related(sc, jrec):
    return any(sc == s or (rec and sc.startswith(s + "/")) or (jrec and s.startswith(sc + "/")) for s in srcs)


mk = [j for j in jobs if j.get("section_kind") == "dataset" and related(j.get("scope") or "", bool(j.get("recursive")))]
never = set()
if jobs_ok and not mk:
    never = set(fams)
elif jobs_ok and all(j.get("prefix") for j in mk):
    never = set(f for f in fams if not any((j.get("prefix") or "").startswith(f) for j in mk))
have = {}
for line in io.open(sys.argv[1], encoding="utf-8"):
    ds, _at, sn = line.strip().partition("@")
    if sn and not any(x.search(ds) for x in xs):
        have.setdefault(ds, []).append(sn)


def some(v, n=3):
    return ", ".join(v[:n]) + (" (+%d)" % (len(v) - n) if len(v) > n else "")


def keeps(sn):
    return not any(sn.startswith(f) for f in skip)


out = []
if not jobs_ok:
    out.append(("nojobs", "-", ""))
elif not mk:
    out.append(("norel", ", ".join(srcs), ""))
else:
    out.append(("nomake", ", ".join(f for f in fams if f in never), ""))
bare = sorted(d for d in have if not any(keeps(s) for s in have[d]))
live = sorted(d for d in have if d not in bare)
gone = [f for f in fams if f not in never and not any(s.startswith(f) for d in live for s in have[d])]
out.append(("gone", ", ".join(gone), ""))
for f in fams:
    if f not in gone and f not in never:
        out.append(("lack", f, some([d for d in live if not any(s.startswith(f) for s in have[d])
                                        and not all(s.startswith("replica_") for s in have[d])])))
out.append(("bare", some(bare), ""))
other = sorted(set(re.sub(r"[-_.:]*[0-9].*$", "", s) or s for d in live for s in have[d]
                   if keeps(s) and not any(s.startswith(f) for f in fams)))
out.append(("other", some(other, 4), ""))
for r in out:
    if r[1] and (r[0] != "lack" or r[2]):
        sys.stdout.write("|".join(r) + "\n")
PYEOF
) || { echo "$(T 'UWAGA: nie udało się odczytać migawek źródła %s -- nie sprawdzono, co pójdzie na dysk' "$SRCS")"; return 0; }
    while IFS='|' read -r kind a b; do
        b="${b%$'\r'}"
        case "$kind" in
            norel)  echo "$(T 'UWAGA: żadna relacja na tym hoście nie robi migawek w %s -- odkurzacz nic nie dostanie' "$a")" ;;
            nomake) echo "$(T 'UWAGA: żadna relacja nie robi w źródle migawek: %s -- na dysku ich nie będzie' "$a")" ;;
            nojobs) echo "$(T 'UWAGA: nie odczytano zadań relacji -- nie sprawdzono, czy któraś robi te migawki')" ;;
            gone)  echo "$(T 'UWAGA: źródło nie ma teraz migawek: %s -- na dysku ich nie będzie, dopóki źródło ich nie robi' "$a")" ;;
            lack)  echo "$(T 'UWAGA: bez migawek %s: %s' "$a" "$b")" ;;
            bare)  echo "$(T 'UWAGA: bez kopii, mają tylko pomijane migawki: %s' "$a")" ;;
            other) echo "$(T 'Inne:       %s -- kopiowane, nigdy nie kasowane' "$a")" ;;
        esac
    done <<<"$lines"
    [ "$EDIT" -eq 0 ] || [ "$VAC" = "$VAC_WAS" ] \
        || echo "$(T 'Migawki innych rodzin, które już są na dysku, zostają i nie są kasowane.')"
}
# Z configu: godzinowe i roczne wariantu dokłada exfam_eff -- przy przejściu na inny wybór znikają
if [ "$EDIT" -eq 1 ] && _sk=$(vac_skip_of "$VAC"); then
    for _f in $_sk; do _x=",$EXFAM,"; _x="${_x/,$_f,/,}"; _x="${_x#,}"; EXFAM="${_x%,}"; done
    [ -n "$EXFAM" ] || EXFAM="__replicate_,vzdump,__migration__"
fi
replica_engine() {   # 0 = coś zmienione (ARGV zbuduje krok 6), 1 = Wstecz bez zmian
    local p_pas="$PASSIVE" p_keep="$KEEP" p_h="$HIST" p_vac="$VAC" items v N
    while :; do
        geom
        items=(mig "$(T 'Migawki          ')$([ "$p_pas" = yes ] && T 'migawki kolektora od pierwszej kopii' || T 'tylko stan na chwilę kopii (własne replica_)')")
        # X10 (właściciel 2026-10-12/14): sprzecznych ustawień nie da się wybrać. "Kopia kolektora"
        # przenosi migawki kolektora od pierwszej kopii, a "N ostatnich migawek" -- tylko migawki replica_
        # (silnik wysyła wtedy samo najnowsze: pośrednie trafiałyby na dysk bez sprzątania).
        # W obu wiersz Historia nie ma czego wybierać.
        [ "$p_pas" != yes ] && [ -z "$p_keep" ] && items+=(hist "$(T 'Historia         ')$(eng_hist_words "$p_h")$([ "$p_h" = all ] && T ' (wbudowane)')")
        [ "$p_pas" = yes ] || items+=(disk "$(T 'Na dysku         ')$([ -n "$p_keep" ] && T '%s ostatnich migawek replica_ (pośrednie nie trafiają)' "$p_keep" || T 'odbicie kolektora (wbudowane)')")
        [ "$RAW" = yes ] && items+=(raw "$(T 'Szyfrowane       wysyłka zaszyfrowana (raw)')")
        items+=(__done__ "$(T Gotowe)")
        wt --title "$(Tv 'Ustawienia kopiowania: replika $NAME' '$NAME' "$NAME")" --ok-button "$(T Wybierz)" --cancel-button "$(T Wstecz)" --notags --default-item __done__ \
           --menu "$(T 'Jak replika przenosi kopie na dysk.')" "$(fit $((${#items[@]} / 2 + 2)))" "$W" "$((${#items[@]} / 2))" "${items[@]}" || return 1
        case "$WT_OUT" in
            mig)
                wt --title "$(T 'Migawki')" --ok-button "$(T Wybierz)" --cancel-button "$(T Wstecz)" --notags --default-item "$([ "$p_pas" = yes ] && echo passive || echo own)" \
                   --menu "$(T 'Jakie migawki ma przenosić replika?')\n\n$(T 'Pasywnie = istniejące migawki źródła: idzie stan z ostatniej z nich, nie bieżący; dataset bez migawek nie jest kopiowany.')" 13 "$W" 2 \
                   passive "$(T 'Kopia kolektora -- migawki od pierwszej kopii, póki kolektor je trzyma')" \
                   own "$(T 'Tylko stan na chwilę kopii -- jedna migawka replica_ na dysku; najmniej miejsca')" || continue
                [ "$WT_OUT" = passive ] && { p_pas=yes; p_keep=""; p_h=all; } || p_pas=no ;;
            hist)
                wt --title "$(T 'Historia')" --ok-button "$(T Wybierz)" --cancel-button "$(T Wstecz)" --notags --default-item "${p_h%%:*}" \
                   --menu "$(T 'Co przenosić, gdy na dysku brakuje kilku migawek.')" 11 "$W" 3 \
                   all    "$(T 'Wszystkie migawki pomiędzy -- pełna historia na dysku')" \
                   newest "$(T 'Tylko różnica do najnowszej -- mniej miejsca, bez historii pośredniej')" \
                   auto   "$(T 'Auto -- wszystkie, a przy dużej zaległości tylko różnica')" || continue
                if [ "$WT_OUT" = auto ]; then
                    N=3; case "$p_h" in auto:*) N="${p_h#auto:}" ;; esac
                    wt --title "$(T 'Historia: auto')" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" \
                       --inputbox "$(T 'Po ilu zgubionych przebiegach przejść na migawkę różnicową?')" 9 "$W" "$N" || continue
                    case "$WT_OUT" in ''|*[!0-9]*|0*) wt --title "$(T 'Nieprawidłowa liczba')" --msgbox "$(Tv ''\''$WT_OUT'\'' -- liczba od 1 do 999.' '$WT_OUT' "$WT_OUT")" 8 "$W"; continue ;; esac
                    [ "${#WT_OUT}" -le 3 ] || { wt --title "$(T 'Nieprawidłowa liczba')" --msgbox "$(Tv ''\''$WT_OUT'\'' -- liczba od 1 do 999.' '$WT_OUT' "$WT_OUT")" 8 "$W"; continue; }
                    p_h="auto:$WT_OUT"
                else
                    p_h="$WT_OUT"
                fi ;;
            disk)
                wt --title "$(T 'Na dysku')" --ok-button "$(T Wybierz)" --cancel-button "$(T Wstecz)" --notags --default-item "$([ -n "$p_vac" ] && echo vacuum || { [ -n "$p_keep" ] && echo keep || echo mirror; })" \
                   --menu "$(T 'Co ma zostawać na dysku repliki?')" 11 "$W" 3 \
                   mirror "$(T 'Kopia kolektora -- dysk trzyma to, co kolektor')" \
                   keep "$(T 'Trzymaj N ostatnich kopii -- własna historia dysku, niezależna od kolektora')" \
                   vacuum "$(T 'Odkurzacz -- własna retencja dysku; trzyma to, co źródło skasuje')" || continue
                if [ "$WT_OUT" = vacuum ]; then
                    vac_menu "$(T 'odkurzacz -- ile na dysku')" "$p_vac" || continue
                    p_pas=yes; p_keep=""; p_h=all; p_vac="$VAC_OUT"
                elif [ "$WT_OUT" = keep ]; then
                    wt --title "$(T 'Ile kopii na dysku')" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" \
                       --inputbox "$(T 'Ile ostatnich kopii (migawek replica_) ma zostawać na dysku?')" 9 "$W" "${p_keep:-12}" || continue
                    case "$WT_OUT" in ''|*[!0-9]*|0*) wt --title "$(T 'Nieprawidłowa liczba')" --msgbox "$(Tv ''\''$WT_OUT'\'' -- liczba całkowita większa od 0.' '$WT_OUT' "$WT_OUT")" 8 "$W"; continue ;; esac
                    p_keep="$WT_OUT"; p_h=all; p_vac=""
                else
                    p_keep=""; p_vac=""
                fi ;;
            raw)
                wt --title "$(T 'Wysyłka zaszyfrowana')" --msgbox "$(T 'Źródło repliki jest zaszyfrowane i kopie idą zaszyfrowane (raw).\nTego nie zmienia się w działającej replice -- zmiana to nowa kopia od zera.')" 10 "$W"
                continue ;;
            __done__)
                [ "$p_pas" = "$PASSIVE" ] && [ "$p_keep" = "$KEEP" ] && [ "$p_h" = "$HIST" ] && [ "$p_vac" = "$VAC" ] && return 1
                PASSIVE="$p_pas"; KEEP="$p_keep"; HIST="$p_h"; VAC="$p_vac"
                return 0 ;;
        esac
    done
}
step=1
# ZMIANA REPLIKI = JEDNA LISTA (U8, właściciel 2026-10-18: "musiałem przejść całą ścieżkę
# repliki, żeby wybrać »nie« przy »uruchom po włożeniu« -- kreator jest do bani"). Lista
# pokazuje OBECNE wartości; pozycja uruchamia tylko swój krok kreatora i wraca tutaj (ONE),
# "Po podłączeniu dysku" przełącza się od razu, "Zapisz zmiany" = plan i Uruchom (krok 6,
# ta sama komenda add-replica co w kreatorze).
MENU=0; ONE=""
trig_calc() {    # TRIG/UNTRIG: czy plan zakłada albo zdejmuje regułę udev "po włożeniu"
    TRIG=no
    if [ "$MEDIA" = removable ]; then
        { [ "$SCHED" = on-insert ] || [ "$ONINS" = yes ]; } && [ "$RULE_HERE" != yes ] && TRIG=yes
    fi
    # W DRUGĄ STRONĘ (właściciel 2026-10-18: "skoro możemy włączać, chcemy móc
    # wyłączyć"): reguła jest jedna na host, więc schodzi, gdy po tej zmianie
    # ŻADNA replika -- ta ani inne -- nie rusza po włożeniu dysku.
    UNTRIG=no
    if [ "$RULE_HERE" != no ] && [ "$TRIG" = no ] \
       && ! { [ "$MEDIA" = removable ] && { [ "$SCHED" = on-insert ] || [ "$ONINS" = yes ]; }; } \
       && ! awk -F'\t' -v n="$NAME" '$1 != n && ($4 == "on-insert" || $11 == "yes") { f = 1 } END { exit !f }' "$TMPD/rep.tsv"; then
        UNTRIG=yes
    fi
}
sched_words() {
    case "$1" in
        auto) echo "$(T 'codziennie w nocy, o wolnej godzinie')" ;;
        "0 4 * * *") echo "$(T 'codziennie 4:00')" ;; "0 22 * * *") echo "$(T 'codziennie 22:00')" ;; "0 22 * * 5") echo "$(T 'co tydzień, piątek 22:00')" ;;
        "0 22 1 * *") echo "$(T 'co miesiąc, 1. dnia 22:00')" ;; on-insert) echo "$(T 'tylko po podłączeniu dysku')" ;;
        *) echo "cron: $1" ;;
    esac
}
# rotate_every (właściciel 2026-12-12): "czas, po którym dysk nie zmieniany staje się
# nieświeży". Puste = bez pilnowania wymiany. Liczba = dni; 36h / 2w też przyjęte.
rot_words() {
    case "$1" in
        '') T 'nie pilnowana' ;;
        *d) Tv 'co $n dni (potem mail: dysk nie wymieniony)' '$n' "${1%d}" ;;
        *h) Tv 'co $n h (potem mail: dysk nie wymieniony)' '$n' "${1%h}" ;;
        *w) Tv 'co $n tyg. (potem mail: dysk nie wymieniony)' '$n' "${1%w}" ;;
        *)  printf '%s' "$1" ;;
    esac
}
rot_ask() {   # -> ROT; 1 = Wstecz
    local _d="${ROT%d}"
    while :; do
        wt --title "$(rstep6 "$(Tv 'Replika $NAME -- wymiana dysku' '$NAME' "$NAME")")" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" \
           --inputbox "$(T 'Co ile dni dysk ma być wymieniony (wyjęty z serwera)?\nPo tym czasie bez wymiany przyjdzie mail „dysk nie wymieniony”.\nKilka dysków: wymiana = inny dysk. Jeden dysk: wyjęty i włożony ponownie.\nPuste = bez pilnowania wymiany.')" 13 "$W" "$_d" || return 1
        _d="${WT_OUT// /}"
        case "$_d" in
            '') ROT=""; BEEP=""; return 0 ;;   # REV-20261214-B16: pisk bez wymiany odmawia (add-replica), więc znika razem z nią
            [1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ROT="${_d}d"; return 0 ;;
            [1-9]*[hdw]) case "${_d%?}" in *[!0-9]*) ;; *) ROT="$_d"; return 0 ;; esac ;;
        esac
        wt --title "$(T 'Zła wartość')" --msgbox "$(T 'Podaj liczbę dni od 1 do 999 (np. 7), 36h albo 2w, albo zostaw puste.')" 8 "$W"
    done
}
# REV-20261214-B16: rotate_beep -- gdy dysk zalega dłużej niż rotate_every, serwer piszczy
# (karta dźwiękowa i głośnik PC) pon-pt w podanych godzinach. yes = 08-16. Wymaga rotate_every; mail zawsze.
beep_words() {
    case "$1" in
        '') T 'wyłączony' ;;
        yes) T '08-16, pon-pt' ;;
        *) printf '%s' "$1, $(T 'pon-pt')" ;;
    esac
}
beep_ask() {   # -> BEEP; 1 = Wstecz
    local _b
    if [ -z "$ROT" ]; then
        wt --title "$(rstep6 "$(Tv 'Replika $NAME -- pisk' '$NAME' "$NAME")")" --msgbox "$(T 'Pisk działa tylko z ustawioną „Wymianą dysku”.')" 8 "$W"
        return 0
    fi
    # B34 (#241, właściciel 2026-12-18 u klienta: „beep albo nie beep -- po co jakieś gmatwanki”):
    # wybór Tak/Nie, godziny tylko jako trzecia pozycja. O głośniku okno nie mówi: plan
    # add-replica pisze BEEP:, gdy host nie umie piszczeć, a --install go ustawia (#R1).
    local _d
    case "$BEEP" in '') _d=nie ;; yes) _d=tak ;; *) _d=godz ;; esac
    while :; do
        wt --title "$(rstep6 "$(Tv 'Replika $NAME -- pisk' '$NAME' "$NAME")")" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" --notags --default-item "$_d" \
           --menu "$(T 'Piszczeć, gdy dysk zalega w slocie dłużej niż „Wymiana dysku”?\nMail przychodzi zawsze.')" 12 "$W" 3 \
           nie "$(T 'Nie')" \
           tak "$(T 'Tak (pon-pt, 08-16)')" \
           godz "$(T 'Tak, w innych godzinach…')" || return 1
        case "$WT_OUT" in
            nie) BEEP=""; return 0 ;;
            tak) BEEP=yes; return 0 ;;
        esac
        _b="$BEEP"; case "$_b" in ''|yes) _b=08-16 ;; esac
        while wt --title "$(rstep6 "$(Tv 'Replika $NAME -- pisk' '$NAME' "$NAME")")" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" \
                 --inputbox "$(T 'Godziny pisku, pon-pt: HH-HH (np. 07-15).')" 9 "$W" "$_b"; do
            _b="${WT_OUT// /}"
            if [[ "$_b" =~ ^([01][0-9]|2[0-3])-([01][0-9]|2[0-4])$ ]] && [ "$((10#${_b%-*}))" -lt "$((10#${_b#*-}))" ]; then
                BEEP="$_b"; return 0
            fi
            wt --title "$(T 'Zła wartość')" --msgbox "$(T 'Podaj godziny HH-HH (np. 08-16), początek przed końcem.')" 8 "$W"
        done
        _d=godz    # Wstecz z godzin -> znów wybór
    done
}
one_allows() {   # <krok> -> 0, gdy krok należy do pozycji wybranej z listy
    case "$ONE:$1" in
        zrodla:2|dysk:25|dysk:26|dysk:27|nosnik:3|nosnik:4|kiedy:5|zapisz:6) return 0 ;;
    esac
    return 1
}
# #S3 pkt 4 (właściciel 2026-12-16, Salamon: "zbyt ukryte w menu, powinno być wyżej"): dodanie
# i usunięcie dysku wymiennej repliki to dwie funkcje, wołane z kroku Nośnik (W12), z karty
# zmiany (pozycje pod kreską) i wprost z okna repliki F6 (klawisze a / u, DISK_DO). Zmieniają
# tylko listę ID (GUIDS); zapis jak zawsze przez plan i Uruchom.
disk_del() {   # -> 0 dysk wypisany z GUIDS, 1 Wstecz
    local cur="${DST%%/*}" g menu=()
    for g in ${GUIDS//,/ }; do
        menu+=("$g" "$(T 'dysk ID %s' "$g")$([ "$g" = "$(guid_of_pool "$cur")" ] && T '  (teraz podłączony)')")
    done
    wt --title "$(Tv 'Replika $NAME -- usuń dysk' '$NAME' "$NAME")" --ok-button "$(T Usuń)" --cancel-button "$(T Wstecz)" --notags \
       --menu "$(T 'Który dysk przestaje należeć do repliki? Dane na nim ZOSTAJĄ;\npodłączony później będzie odrzucony jako obcy.')" "$(fit $((${#menu[@]} / 2 + 4)))" "$W" "$((${#menu[@]} / 2))" \
       "${menu[@]}" || return 1
    g="$WT_OUT"; GUIDS="$(printf '%s' ",$GUIDS," | sed "s/,$g,/,/; s/^,//; s/,\$//")"
    return 0
}
disk_add() {   # -> 0 nowy dysk sformatowany i dopisany do GUIDS, 1 Wstecz
    local cur="${DST%%/*}" g
    local g0="$GUIDS"   # Wstecz oddaje listę ID bez zmian
    # Replika sprzed zapisu ID (P5) ma pustą listę: dopisane byłoby TYLKO nowe ID,
    # a jej stary dysk zostałby odrzucony jako obcy (W11, pve9b 2026-10-11).
    if [ -z "$GUIDS" ]; then
        g="$(guid_of_pool "$cur")"
        if [ -n "$g" ]; then
            add_guid "$g"
        else
            wt --title "$(T 'Obecny dysk nie jest zapisany')" --yes-button "$(T Dalej)" --no-button "$(T Wstecz)" \
               --yesno "$(Tv 'Replika '\''$NAME'\'' nie ma jeszcze zapisanych ID dysków, a jej obecny dysk jest odłączony.\nPo dodaniu nowego dysku stary będzie odrzucany jako obcy -- dodasz go, gdy go podłączysz\n(zmiana repliki, nośnik, wybór obecnego dysku).' '$NAME' "$NAME")" 11 "$W" || return 1
        fi
    fi
    prep_media "$cur" "${DST#*/}" add || { GUIDS="$g0"; return 1; }
    add_guid "$PREP_GUID"
    wt --title "$(T 'Kolejny dysk gotowy')" --msgbox "$(Tv 'Dysk dopisany do repliki '\''$NAME'\'' (ID puli $PREP_GUID).\nDyski są równorzędne: replika kopiuje na ten, który jest podłączony.\nPodłączaj JEDEN naraz. Zapisze się po kliknięciu Uruchom w planie.\nKopia na ten dysk ruszy o porze z harmonogramu; uruchamianie po włożeniu (jeśli włączone) zadziała przy następnym włożeniu dysku.' '$NAME' "$NAME" '$PREP_GUID' "$PREP_GUID")" 13 "$W"
    return 0
}
# E-1 (kampania 2026-10-22): ta sama karta co zmiana relacji (U65) -- nazwa w nagłówku,
# zmieniona pozycja z '*' i "[zmiana]", pod kreską tylko akcje, licznik przy zapisie,
# Wstecz przy zmianach pyta. Stan wyjściowy zapamiętany raz: przy pierwszej karcie albo
# przed czynnością DISK_DO (#S3 pkt 4), żeby karta po Wstecz w planie znała zmianę.
sig() { case "$1" in
    zrodla) printf '%s|%s' "$SRCS" "${XARGS[*]-}" ;; dysk) printf '%s|%s|%s' "$PASSIVE" "$KEEP" "$VAC" ;;
    nosnik) printf '%s|%s|%s' "$DST" "$MEDIA" "$GUIDS" ;; kiedy) printf '%s' "$SCHED" ;;
    onins) printf '%s' "$ONINS" ;; silnik) printf '%s' "$HIST" ;; wymiana) printf '%s' "$ROT" ;; pisk) printf '%s' "$BEEP" ;; esac; }
sig_init() {
    local n
    [ -z "${O_SIG_SET:-}" ] || return 0
    for n in zrodla dysk nosnik kiedy onins silnik wymiana pisk; do printf -v "O_SIG_$n" '%s' "$(sig "$n")"; done
    O_SIG_SET=1
}
edit_menu() {    # -> step ustawiony na pierwszy krok pozycji (albo exit)
    local n _src np
    sig_init
    ch() { local o="O_SIG_$1"; [ "$(sig "$1")" != "${!o}" ]; }
    rp_row() {   # <tag> <nazwa> <wartość>
        CARD_TAGS+=("$1"); CARD_FIXED+=(0)
        if ch "$1"; then CARD_NAMES+=("* $2"); CARD_VALUES+=("$3 $(T '[zmiana]')"); np=$((np + 1))
        else CARD_NAMES+=("  $2"); CARD_VALUES+=("$3"); fi
    }
    while :; do
        n=$(printf '%s' "$SRCS" | tr ',' '\n' | grep -c .)
        _src="${SRCS%%,*}"; [ "$n" -gt 1 ] && _src="$_src (+$((n - 1)))"
        CARD_TAGS=(); CARD_NAMES=(); CARD_VALUES=(); CARD_FIXED=(); np=0
        rp_row zrodla "$(T 'Źródła')" "$_src"
        rp_row dysk "$(T 'Na dysku')" "$([ -n "$VAC" ] && T 'odkurzacz -- %s' "$(vac_words "$VAC")" || { [ "$PASSIVE" = yes ] && T 'migawki kolektora od pierwszej kopii (istniejące)' || { [ -n "$KEEP" ] && T 'własne, %s ostatnich' "$KEEP" || T 'własne, odbicie kolektora'; }; })"
        rp_row nosnik "$(T 'Nośnik')" "$DST ($([ "$MEDIA" = fixed ] && T 'stały' || T 'wymienny'))"
        rp_row kiedy "$(T 'Kiedy')" "$(sched_words "$SCHED")"
        if [ "$MEDIA" = removable ] && [ "$SCHED" != on-insert ]; then
            rp_row onins "$(T 'Po podłączeniu')" "$([ "$ONINS" = yes ] && T 'kopia minutę po podłączeniu dysku' || T 'nic, tylko wg harmonogramu')"
        elif ch onins; then np=$((np + 1)); fi
        if [ "$MEDIA" = removable ]; then rp_row wymiana "$(T 'Wymiana dysku')" "$(rot_words "$ROT")"
        elif ch wymiana; then np=$((np + 1)); fi
        # REV-20261214-B16
        if [ "$MEDIA" = removable ]; then rp_row pisk "$(T 'Pisk przy dysku')" "$([ -n "$ROT" ] && beep_words "$BEEP" || T 'wyłączony (najpierw Wymiana dysku)')"
        elif ch pisk; then np=$((np + 1)); fi
        rp_row silnik "$(T 'Silnik')" "$(T 'historia: %s' "$(eng_hist_words "$HIST")")"
        CARD_ACT_TAGS=(zapisz)
        if [ "$np" -gt 0 ]; then CARD_ACT_LABELS=("$(Tv 'ZAPISZ ZMIANY ($np) -- najpierw plan do potwierdzenia' '$np' "$np")")
        else CARD_ACT_LABELS=("$(T 'Zapisz zmiany (brak zmian)')"); fi
        # #S3 pkt 4: dysk dodaje się i usuwa z tej karty, nie dwa poziomy niżej (Nośnik).
        if [ "$MEDIA" = removable ] && [ -n "$DST" ]; then
            CARD_ACT_TAGS+=(dodaj); CARD_ACT_LABELS+=("$(T 'Dodaj dysk (nowy zostanie sformatowany)')…")
            case "$GUIDS" in *,*) CARD_ACT_TAGS+=(usun); CARD_ACT_LABELS+=("$(T 'Usuń dysk z repliki (dane na nim zostają)')…") ;; esac
        fi
        CARD_ACT_TAGS+=(restart)
        CARD_ACT_LABELS+=("$(T 'Zacznij od nowa na tym dysku (pełna kopia)…')")
        # #46b (właściciel 2026-11-29): przerwanie kopii, która wisi; plan mówi, czy coś biegnie.
        CARD_ACT_TAGS+=(stop)
        CARD_ACT_LABELS+=("$(T 'Przerwij bieg (zawieszony dysk)…')")
        # #29 (właściciel 2026-11-29): scrub nośnika na żądanie; sam robi się co 30 dni.
        if [ "$MEDIA" = removable ]; then
            CARD_ACT_TAGS+=(scrub)
            CARD_ACT_LABELS+=("$(T 'Sprawdź dysk teraz (zpool scrub)…')")
        fi
        card_menu "$(Tv 'Edycja: $NAME' '$NAME' "$NAME")" "$(Tv 'replika $NAME   kolektor $(hostname)\nCo zmienić? Zapis dopiero w "Zapisz zmiany".' '$NAME' "$NAME" '$(hostname)' "$(hostname)")" "${LAST_ITEM:-zrodla}" "$(T Wstecz)" || {
            if [ "$np" -gt 0 ]; then
                wt --title "$(T 'Porzucić zmiany?')" --yes-button "$(T Porzuć)" --no-button "$(T Wstecz)" --defaultno \
                   --yesno "$(Tv 'Na liście czeka zmian: $np. Wyjść bez zapisu?' '$np' "$np")" 8 "$W"
                [ $? -ne 0 ] && continue   # Wróć albo Esc = zostań
            fi
            clear 2>/dev/null; wt_end_nochange "$(T 'Replika: przerwane, nic nie zmieniono')"; exit 1; }
        LAST_ITEM="$WT_OUT"
        case "$WT_OUT" in
            __sep__) LAST_ITEM=zapisz; continue ;;
            zrodla) ONE=zrodla; step=2; return 0 ;;
            dysk)   ONE=dysk; step=25; return 0 ;;
            nosnik) ONE=nosnik; step=3; return 0 ;;
            kiedy)  ONE=kiedy; step=5; return 0 ;;
            zapisz) ONE=zapisz; trig_calc; step=6; return 0 ;;
            onins)  [ "$ONINS" = yes ] && ONINS=no || ONINS=yes ;;
            dodaj) disk_add || : ;;
            usun) disk_del || : ;;
            wymiana) rot_ask || : ;;
            pisk) beep_ask || : ;;
            silnik) replica_engine || : ;;
            restart)
            # W18 (właściciel 2026-10-12): gdy łańcuch repliki się zerwał (relację usunięto
            # i założono od nowa), jedyna droga to pełna kopia. Nowa obok starej, stara znika
            # dopiero po udanej nowej -- plan i Uruchom, jak każda zmiana.
            info "$(Tv 'Replika $NAME' '$NAME' "$NAME")" "$(T 'Liczę plan...')"
            "$ZB" replica-restart "$NAME" >"$TMPD/rs.txt" 2>&1 || { wt --title "$(T 'Polecenie odmówiło -- nic nie zmieniono')" --msgbox "$(verb_refusal "$TMPD/rs.txt")" 10 "$W"; continue; }
            { echo "$(T 'PLAN -- nic jeszcze nie zostało zmienione:')"; echo; grep -v '^plan only' "$TMPD/rs.txt"; echo
              echo "$(T 'Komenda:')  $(shq "$ZB") replica-restart $NAME --yes"; } >"$TMPD/rs2.txt"
            yesno_text "$TMPD/rs2.txt" "$(Tv 'Replika $NAME -- zacznij od nowa' '$NAME' "$NAME")" "$(T Uruchom)" "$(T Wstecz)" --defaultno || continue
            : >"$TMPD/run.log"
            RC=0; run_progress "$(Tv 'Replika $NAME: zacznij od nowa' '$NAME' "$NAME")" "$TMPD/run.log" "$ZB" replica-restart "$NAME" --yes || RC=$?
            [ -n "${ZFS_TUI_LOG:-}" ] && { cat "$TMPD/run.log"; echo "rc=$RC"; } >>"$ZFS_TUI_LOG" 2>/dev/null
            if [ "$RC" -eq 0 ]; then
                Tv 'GOTOWE: replika '\''$NAME'\'' zaczęła od nowa (rc=0).' '$NAME' "$NAME" >"$TMPD/result.txt"
                result_box "$(Tv 'Replika $NAME: zacznij od nowa: GOTOWE' '$NAME' "$NAME")" 0 "$TMPD/run.log" "$(cat "$TMPD/result.txt")"
            else
                T 'Nie udało się -- stara kopia na dysku została.' >"$TMPD/result.txt"
                result_box "$(Tv 'Replika $NAME: zacznij od nowa' '$NAME' "$NAME")" "$RC" "$TMPD/run.log" "" "$(cat "$TMPD/result.txt")"
            fi
            exit "$RC" ;;
            stop)
            info "$(Tv 'Replika $NAME' '$NAME' "$NAME")" "$(T 'Liczę plan...')"
            "$ZB" stop-replica "$NAME" >"$TMPD/st.txt" 2>&1 || { wt --title "$(T 'Polecenie odmówiło -- nic nie zmieniono')" --msgbox "$(verb_refusal "$TMPD/st.txt")" 10 "$W"; continue; }
            { echo "$(T 'PLAN -- nic jeszcze nie zostało zmienione:')"; echo; grep -v '^plan only' "$TMPD/st.txt"; echo
              echo "$(T 'Komenda:')  $(shq "$ZB") stop-replica $NAME --yes"; } >"$TMPD/st2.txt"
            yesno_text "$TMPD/st2.txt" "$(Tv 'Replika $NAME -- przerwij bieg' '$NAME' "$NAME")" "$(T Przerwij)" "$(T Wstecz)" --defaultno || continue
            : >"$TMPD/run.log"
            RC=0; run_progress "$(Tv 'Replika $NAME: przerwij bieg' '$NAME' "$NAME")" "$TMPD/run.log" "$ZB" stop-replica "$NAME" --yes || RC=$?
            [ -n "${ZFS_TUI_LOG:-}" ] && { cat "$TMPD/run.log"; echo "rc=$RC"; } >>"$ZFS_TUI_LOG" 2>/dev/null
            if [ "$RC" -eq 0 ]; then
                { T 'GOTOWE: kopia przerwana; następny bieg wznowi ją od miejsca przerwania.'; echo
                  tail -n 1 "$TMPD/run.log" | sed 's/^[0-9: -]* - //'; } >"$TMPD/result.txt"
                result_box "$(Tv 'Replika $NAME: przerwij bieg: GOTOWE' '$NAME' "$NAME")" 0 "$TMPD/run.log" "$(cat "$TMPD/result.txt")"
            else
                result_box "$(Tv 'Replika $NAME: przerwij bieg' '$NAME' "$NAME")" "$RC" "$TMPD/run.log" "" "$(tail -n 1 "$TMPD/run.log" | sed 's/^[0-9: -]* - //')"
            fi
            exit "$RC" ;;
            scrub)
            # #29: scrub czyta cały dysk -- godziny na dużym USB. W tle, jak pierwsza kopia;
            # wynik w raporcie dziennym (monitor wieku nośnika), błędy jako [WARNING].
            "$ZB" scrub-media "$NAME" >"$TMPD/sc.txt" 2>&1 || { wt --title "$(T 'Polecenie odmówiło -- nic nie zmieniono')" --msgbox "$(verb_refusal "$TMPD/sc.txt")" 10 "$W"; continue; }
            { echo "$(T 'PLAN -- nic jeszcze nie zostało zmienione:')"; echo; grep -v '^plan only' "$TMPD/sc.txt"; echo
              echo "$(T 'Komenda:')  $(shq "$ZB") scrub-media $NAME --yes --log=$(T '<nowy dziennik tego biegu>')"; } >"$TMPD/sc2.txt"
            yesno_text "$TMPD/sc2.txt" "$(Tv 'Replika $NAME -- sprawdź dysk' '$NAME' "$NAME")" "$(T Uruchom)" "$(T Wstecz)" --defaultno || continue
            # B3 (REV-20261129-B02, round 3): this run's own log is created BEFORE the run goes to
            # the background (PENDING line); no log, no run. Its last line says whether the disk
            # was exported. Nothing here may imply that it is safe to unplug.
            "$ZB" scrub-media "$NAME" --new-log >"$TMPD/sc3.txt" 2>&1 || { wt --title "$(T 'Polecenie odmówiło -- nic nie zmieniono')" --msgbox "$(verb_refusal "$TMPD/sc3.txt")" 10 "$W"; continue; }
            _sclog=$(sed -n 's/^log: \([^ ]*\).*/\1/p' "$TMPD/sc3.txt" | head -n 1)
            [ -n "$_sclog" ] || { wt --title "$(T 'Polecenie odmówiło -- nic nie zmieniono')" --msgbox "$(verb_refusal "$TMPD/sc3.txt")" 10 "$W"; continue; }
            setsid -f "$ZB" scrub-media "$NAME" --yes --log="$_sclog" >/dev/null 2>&1 </dev/null
            wt --title "$(Tv 'Replika $NAME -- sprawdź dysk' '$NAME' "$NAME")" --msgbox "$(Tv 'Scrub ruszył w tle. Dysk odłączaj dopiero, gdy ostatnia linia $LOG to linia END, która kończy się słowami „SAFE TO UNPLUG.”. Nieudany eksport zgłosi też monitor nośnika jako [WARNING] (DO NOT UNPLUG).' '$LOG' "$_sclog")" 12 "$W"
            continue ;;
        esac
    done
}
if [ "$EDIT" -eq 1 ]; then
    MENU=1
    # Plan potrzebuje wzorców wyjątków (-X) z drzewa datasetów, jak po koszyku.
    info "$(Tv 'Replika $NAME' '$NAME' "$NAME")" "$(T 'Czytam datasety tego hosta...')"
    if ! "$ZB" list-datasets --json --own-snapshots >"$TMPD/ds.json" 2>"$TMPD/ds.err" || ! { drop_replica_media "$TMPD/ds.json" "$TMPD/rep.json"; basket_tree_from_json "$TMPD/ds.json"; }; then
        wt --title "$(T 'Nie udało się pobrać listy')" --msgbox "list-datasets:\n\n$(tail -3 "$TMPD/ds.err")" 12 "$W"
        clear 2>/dev/null; wt_end_nochange "$(T 'Replika: przerwane, nic nie zmieniono')"; exit 1
    fi
    basket_from_replica; basket_xargs
    # Próg ostrzeżenia repliki "po włożeniu" zostaje, gdy "Kiedy" nie jest ruszane.
    [ "$SCHED" = on-insert ] && case "${CURWARN:-}" in *d) MONDAYS="${CURWARN%d}" ;; esac
    # #S3 pkt 4: klawisz a / u w oknie repliki F6 (DISK_DO=add|del) -- od razu ta jedna
    # czynność, potem plan; Wstecz w planie wraca na kartę zmiany, jak zawsze.
    case "${DISK_DO:-}" in
        add|del)
            if [ "$MEDIA" != removable ] || { [ "$DISK_DO" = del ] && case "$GUIDS" in *,*) false ;; *) true ;; esac; }; then
                wt --title "$(Tv 'Replika $NAME' '$NAME' "$NAME")" --msgbox "$([ "$MEDIA" != removable ] && T 'Replika ma nośnik stały: dysków się nie dodaje ani nie usuwa.' || T 'Replika ma jeden dysk; ostatniego się nie usuwa (to Usuń replikę).')" 9 "$W"
                clear 2>/dev/null; wt_end_nochange "$(T 'Replika: przerwane, nic nie zmieniono')"; exit 1
            fi
            sig_init
            if [ "$DISK_DO" = add ]; then disk_add; else disk_del; fi || {
                clear 2>/dev/null; wt_end_nochange "$(T 'Replika: przerwane, nic nie zmieniono')"; exit 1; }
            ONE=zapisz; trig_calc; step=6 ;;
        *) edit_menu ;;
    esac
fi
while :; do
    geom
    if [ "$MENU" -eq 1 ] && ! one_allows "$step"; then
        edit_menu
        continue
    fi
    case "$step" in
    1)  # nazwa
        if [ "$EDIT" -eq 1 ]; then step=2; continue; fi
        wt --title "$(T 'Nowa replika -- 1/6 nazwa')" --ok-button "$(T Dalej)" --cancel-button "$(T Wyjdź)" \
           --inputbox "$(T 'Nazwa repliki (litery, cyfry, . _ -), np. usb1 albo sejf-a.\nTak będzie widoczna na F6, w mailach i w nazwie puli nowego nośnika.')" 10 "$W" "$NAME" \
           || {
                # Kampania 3 (2026-10-23): Esc w kroku 1 wychodził bez pytania. Jak w kreatorze
                # relacji: pytanie, domyślnie i na Esc -- Zostań; przerwać tylko przyciskiem.
                wt --title "$(T 'Nowa replika: przerwać?')" --yes-button "$(T Przerwij)" --no-button "$(T Zostań)" --defaultno \
                   --yesno "$(T 'Przerwać tworzenie repliki? Nic nie zostało zmienione.')" 8 "$W" || continue
                clear 2>/dev/null; wt_end_nochange "$(T 'Replika: przerwane, nic nie zmieniono')"; exit 1; }
        n="${WT_OUT// /}"
        case "$n" in
            '') wt --title "$(T 'Brak nazwy')" --msgbox "$(T 'Wpisz nazwę repliki, np. usb1.')" 8 "$W"; continue ;;
            [-.]*|*[!A-Za-z0-9._-]*) wt --title "$(T 'Zła nazwa')" --msgbox "$(Tv ''\''$WT_OUT'\'' -- tylko litery, cyfry, kropka, myślnik, podkreślenie; na początku nie kropka ani myślnik.' '$WT_OUT' "$WT_OUT")" 8 "$W"; continue ;;
        esac
        if awk -F'\t' -v n="$n" '$1==n{f=1} END{exit !f}' "$TMPD/rep.tsv"; then
            wt --title "$(T 'Nazwa zajęta')" --msgbox "$(Tv 'Replika '\''$n'\'' już jest -- zmienisz ją w jej oknie na ekranie Replika.' '$n' "$n")" 8 "$W"; continue
        fi
        NAME="$n"; step=2 ;;
    2)  # co kopiować -- TEN SAM koszyk co w kreatorze relacji (uwaga 13, 2026-10-08)
        if [ "${#T_NAME[@]}" -eq 0 ]; then
            info "$(Tv 'Replika $NAME' '$NAME' "$NAME")" "$(T 'Czytam datasety tego hosta...')"
            if ! "$ZB" list-datasets --json --own-snapshots >"$TMPD/ds.json" 2>"$TMPD/ds.err" || ! { drop_replica_media "$TMPD/ds.json" "$TMPD/rep.json"; basket_tree_from_json "$TMPD/ds.json"; }; then
                wt --title "$(T 'Nie udało się pobrać listy')" --msgbox "list-datasets:\n\n$(tail -3 "$TMPD/ds.err")" 12 "$W"
                clear 2>/dev/null; wt_end_nochange "$(T 'Replika: przerwane, nic nie zmieniono')"; exit 1
            fi
            [ -n "$SRCS" ] && basket_from_replica
        fi
        # U175 (lab pve11 2026-11-09): pasywna replika kopiuje tylko istniejące migawki --
        # dataset bez żadnej nie trafia na dysk, a okno tego nie mówiło.
        if ! BASKET_LOCAL=1 BASKET_NO_CLOSE=1 BASKET_ZERO_NOTE="$(T 'bez migawek -- pasywna replika go nie skopiuje')" \
            BASKET_ZERO_KIDS_NOTE="$(T 'bez migawek -- pójdą tylko potomne')" basket_step; then
            [ "$MENU" -eq 1 ] && { step=0; continue; }
            [ "$EDIT" -eq 1 ] && { clear 2>/dev/null; wt_end_nochange "$(T 'Replika: przerwane, nic nie zmieniono')"; exit 1; }
            step=1; continue
        fi
        if ! pool_roots_to_children; then
            wt --title "$(Tv 'Replika $NAME' '$NAME' "$NAME")" --msgbox "$(Tv 'Pula $POOL_EMPTY nie ma żadnego datasetu do skopiowania.' '$POOL_EMPTY' "$POOL_EMPTY")" 8 "$W"
            continue
        fi
        if [ -n "$POOL_NOTE" ]; then
            wt --title "$(Tv 'Replika $NAME -- cała pula' '$NAME' "$NAME")" --msgbox "$POOL_NOTE" "$(fit "$(printf '%b' "$POOL_NOTE" | grep -c '')")" "$W"
        fi
        SRCS="$(IFS=,; printf '%s' "${SRC_ROOT[*]}")"; REC=yes; basket_xargs
        # ZASZYFROWANE ŹRÓDŁO = WYSYŁKA ZASZYFROWANA (właściciel 2026-10-12): kopia relacji
        # pobrana "raw" leży na kolektorze BEZ klucza i zwykła kopia jej nie odczyta.
        # Tylko dla NOWEJ repliki -- w istniejącej tryb zostaje (zmiana = nowa kopia od zera).
        if [ "$EDIT" -eq 0 ]; then
            RAW=no
            # Lab L8 (pve10, 2026-11-25): one encrypted child made the plan say "source
            # is encrypted". The file lists the topmost encrypted datasets, and the plan
            # names them when they are not the whole selection.
            "$PY" - "$TMPD/ds.json" "$TMPD/enc" "${B_ROOT[@]}" <<'PYEOF' && RAW=yes
import sys, json
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception:
    sys.exit(1)
roots = sys.argv[3:]
enc = sorted(x.get("name") or "" for x in d.get("datasets") or []
             if (x.get("encryption") or "-") not in ("off", "-", "")
             and any((x.get("name") or "") == r or (x.get("name") or "").startswith(r + "/") for r in roots))
top = [n for n in enc if not any(n.startswith(p + "/") for p in enc)]
open(sys.argv[2], "w", encoding="utf-8").write("" if sorted(top) == sorted(roots) else ", ".join(top))
sys.exit(0 if top else 1)
PYEOF
        fi
        step=25 ;;
    25) # CO MA BYĆ NA DYSKU (#45, decyzja właściciela 2026-11-26): jedno okno zamiast dwóch
        # ("migawki" + "co zostaje na dysku"). Cztery wybory, czwarty to odkurzacz (#42,
        # krok 27: trzy warianty, skasowane na źródle zostają). Z kreatora znika "własne migawki + odbicie kolektora" (CLI zostaje).
        # Kopie relacji na tym kolektorze dostają migawki od swojego źródła; migawka
        # replica_ postawiona na nich znika przy następnym pobraniu (kopia idzie za
        # źródłem) -- dla nich domyślnie migawki kolektora.
        def=keep; covers_landing && def=collector
        if [ "$PASSIVE" = yes ]; then def=collector; [ "$HIST" = newest ] && def=newest; [ "$FCOPY" = second-oldest ] && def=full; fi
        [ "$PASSIVE" = no ] && def=keep
        [ -n "$VAC" ] && def=vacuum
        [ "${DYSK_LAST:-}" = vacuum ] && def=vacuum    # Wstecz z okna wariantów: kursor na odkurzaczu
        lead=""; covers_landing && lead="$(T 'Źródło obejmuje kopie relacji tego kolektora.\n\n')"
        wt --title "$(rtitle 3 "$(T 'co ma być na dysku')")" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" --notags --default-item "$def" \
           --menu "${lead}$(T 'Co ma być na dysku repliki?')\n\n$(T 'Migawki kolektora: idzie stan z ostatniej z nich, nie bieżący; dataset bez migawek nie jest kopiowany.')" "$(fit 15)" "$W" 5 \
           collector "$(T 'Kopia kolektora -- historia od dziś (od pierwszej kopii); starsze migawki nie trafią')" \
           full "$(T 'Kopia kolektora -- od drugiej najstarszej migawki każdego datasetu (najstarsza pominięta)')" \
           newest "$(T 'Najnowsza migawka w każdym biegu -- bez pośrednich; mniej miejsca')" \
           keep "$(T 'N wersji wstecz -- własne migawki replica_, dysk trzyma N ostatnich')" \
           vacuum "$(T 'Odkurzacz -- zbiera migawki źródła i trzyma je, gdy źródło je skasuje')" || { step=2; continue; }
        DYSK_LAST="$WT_OUT"
        case "$WT_OUT" in
            collector) PASSIVE=yes; KEEP=""; VAC=""; HIST=all; FCOPY=newest; step=3 ;;
            full)      PASSIVE=yes; KEEP=""; VAC=""; HIST=all; FCOPY=second-oldest; step=3 ;;
            newest)    PASSIVE=yes; KEEP=""; VAC=""; HIST=newest; FCOPY=newest; step=3 ;;
            vacuum)    PASSIVE=yes; KEEP=""; HIST=all; FCOPY=newest; step=27 ;;
            *)         PASSIVE=no; VAC=""; HIST=all; FCOPY=newest; step=26 ;;
        esac ;;
    26) # N wersji wstecz (W18, właściciel 2026-10-11 -- dysk wkładany raz w miesiącu, 12 stanów).
        while :; do
            wt --title "$(rtitle 3 "$(T 'ile wersji na dysku')")" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" \
               --inputbox "$(T 'Ile ostatnich kopii (migawek replica_) ma zostawać na dysku?\nNp. 12 = rok przy dysku wkładanym raz w miesiącu.')" 10 "$W" "${KEEP:-12}" || { WT_OUT=""; break; }
            case "$WT_OUT" in ''|*[!0-9]*|0*) wt --title "$(T 'Nieprawidłowa liczba')" --msgbox "$(Tv ''\''$WT_OUT'\'' -- liczba całkowita większa od 0.' '$WT_OUT' "$WT_OUT")" 8 "$W"; continue ;; esac
            break
        done
        [ -n "$WT_OUT" ] || { step=25; continue; }
        KEEP="$WT_OUT"
        step=3 ;;
    27) # Odkurzacz (#42): trzy warianty; --vacuum zbiera migawki źródła, skasowane na źródle zostają.
        vac_menu "$(rtitle 3 "$(T 'odkurzacz -- ile na dysku')")" "$VAC" || { step=25; continue; }
        VAC="$VAC_OUT"
        step=3 ;;
    3)  # rodzaj nośnika -- PRZED wyborem nośnika (P5, uwaga 7): od niego zależy lista
        wt --title "$(rtitle 4 "$(T 'rodzaj nośnika')")" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" --notags --default-item "$MEDIA" \
           --menu "$(T 'Wymienny: dysk jest podłączany do systemu na czas kopii i odłączany po niej (można go wyjąć).\nStały: dysk zawsze podłączony (np. osobna pula), nic się nie podłącza ani odłącza.')" 14 "$W" 2 \
           removable "$(T 'wymienny (USB, dysk do sejfu)')" fixed "$(T 'stały (inna pula na tym hoście)')" || { if [ -n "$VAC" ]; then step=27; elif [ "$PASSIVE" = yes ]; then step=25; else step=26; fi; continue; }
        MEDIA="$WT_OUT"; [ "$MEDIA" = fixed ] && GUIDS=""
        step=4 ;;
    4)  # nośnik -- tylko PODŁĄCZONY (uwaga 7: "wykluczamy definicje ad-hoc")
        # Czytane przy KAZDYM wejsciu (uwaga 14, 2026-10-08): dysk podpiety w trakcie kreatora
        # nie pojawial sie po "Wstecz", bo lista byla zrobiona raz, na starcie.
        zpool list -H -o name 2>/dev/null >"$TMPD/pools.here"
        zpool import 2>/dev/null | awk '$1=="pool:"{print $2}' >"$TMPD/pools.slot"
        cur="${DST%%/*}"; items=(); seen=""
        # S14 (lab pve10 2026-11-27): in a NEW replica "(current)" marked the disk picked a
        # moment ago in this wizard (Back from a later step) and read like an existing one.
        if [ "$EDIT" -eq 1 ]; then curw="$(T ' (obecny)')"; else curw="$(T ' (wybrany)')"; fi
        # Dysk INNEJ repliki nie jest do wyboru (jeden nośnik = jedna replika; czasownik
        # odmawiał dopiero w planie -- kampania 2026-10-09, K45).
        others="$(awk -F'\t' -v n="$NAME" '$1!=n && $3!="-" {split($3,a,"/"); printf "|%s|", a[1]}' "$TMPD/rep.tsv")"
        busy=""
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            case ",$SRCS," in *",$p,"*|*",$p/"*) continue ;; esac   # pula źródła nie jest nośnikiem
            case "$others" in *"|$p|"*) busy="$busy $p"; continue ;; esac
            items+=("$p" "$p  $(T 'dysk podłączony')$([ "$p" = "$cur" ] && printf '%s' "$curw")"); seen="$seen|$p|"
        done <"$TMPD/pools.here"
        # Stały nośnik jest zawsze zaimportowany; dyski w slocie tylko dla wymiennego.
        if [ "$MEDIA" = removable ]; then
            while IFS= read -r p; do
                [ -n "$p" ] || continue; case "$seen" in *"|$p|"*) continue ;; esac
                case "$others" in *"|$p|"*) busy="$busy $p"; continue ;; esac
                items+=("$p" "$p  $(T 'dysk podłączony, pula nieaktywna')$([ "$p" = "$cur" ] && printf '%s' "$curw")"); seen="$seen|$p|"
            done < <(sort -u "$TMPD/pools.slot")
        fi
        # Zmiana repliki, której dysku teraz nie ma: zostaje przy swoim (bez wpisywania).
        if [ "$EDIT" -eq 1 ] && [ -n "$cur" ]; then
            case "$seen" in *"|$cur|"*) ;; *) items+=("$cur" "$cur  $(T 'bieżący dysk repliki (teraz odłączony)')") ;; esac
        fi
        # FORMATOWANIE NIGDY NICZEGO NIE WYŁĄCZA (właściciel 2026-10-09): nowa replika --
        # nowy nośnik; zmiana wymiennej -- kolejny dysk tej repliki (ta sama pula, dyski
        # równorzędne, do starego wraca się wkładając go); zmiana stałej -- nic.
        if [ "$EDIT" -eq 0 ]; then
            items+=(__prep__ "$(T 'Sformatuj nowy nośnik (dysk zostanie wyczyszczony)')")
        elif [ "$MEDIA" = removable ] && [ -n "$cur" ]; then
            # W12 (właściciel 2026-10-11): dwie pozycje i nic więcej. Zepsuty dysk =
            # Usuń dysk, potem Dodaj dysk (dodanie i tak formatuje).
            items+=(__add__ "$(T 'Dodaj dysk (nowy zostanie sformatowany)')")
            # Ostatniego dysku się nie usuwa -- replika bez dysku to "Usuń replikę".
            case "$GUIDS" in *,*) items+=(__del__ "$(T 'Usuń dysk z repliki (dane na nim zostają)')") ;; esac
        fi
        # Domyślnie dysk, który już jest -- nie formatowanie (kampania 2026-10-19: Enter
        # na tym kroku wybierał "Sformatuj", a następny Enter kasował dysk z pulą).
        def="$cur"
        if [ -z "$def" ]; then
            for ((_k = 0; _k < ${#items[@]}; _k += 2)); do case "${items[$_k]}" in __*) ;; *) def="${items[$_k]}"; break ;; esac; done
        fi
        def="${def:-__prep__}"
        wt --title "$(rtitle 5 "$(T 'nośnik')")" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" --notags --default-item "$def" \
           --menu "$(T 'Nośnik musi być podłączony. Kopia ląduje pod  <pula>/replica/<dataset źródła>.')$([ -n "$busy" ] && T '\nDyski innych replik (nie do wyboru):%s' "$busy")" "$(fit $((${#items[@]} / 2 + 3)))" "$W" "$((${#items[@]} / 2))" \
           "${items[@]}" || { step=3; continue; }
        pool="$WT_OUT"
        if [ "$pool" = __prep__ ]; then
            np="$(hostname -s 2>/dev/null || hostname)-$NAME"; np="$(printf '%s' "$np" | tr -c 'A-Za-z0-9._:\n-' '-')"
            prep_media "$np" replica || continue
            DST="$PREP_DST"; GUIDS=""; add_guid "$PREP_GUID"; step=5; continue
        fi
        if [ "$pool" = __del__ ]; then disk_del || :; continue; fi
        if [ "$pool" = __add__ ]; then disk_add || continue; step=5; continue; fi
        if [ "$pool" = "$cur" ]; then
            d="$DST"
        else
            d="$pool/replica"
        fi
        if grep -qxF "$pool" "$TMPD/pools.here" && ! zfs list -H -o name "$d" >/dev/null 2>&1; then
            wt --title "$(Tv 'Brak $d' '$d' "$d")" --yes-button "$(T Utwórz)" --no-button "$(T Wstecz)" \
               --yesno "$(Tv 'Pula '\''$pool'\'' jest zaimportowana, ale nie ma na niej '\''$d'\''.\nUtworzyć go teraz (zfs create -p $d)? Tylko na dysku przeznaczonym na replikę.' '$pool' "$pool" '$d' "$d")" 10 "$W" || continue
            zfs create -p "$d" 2>"$TMPD/zc.err" || { wt --title "$(T 'zfs create nie powiódł się')" --msgbox "$(tail -3 "$TMPD/zc.err")" 10 "$W"; continue; }
        fi
        # ID dysku (P5): inna pula = nowa tożsamość; ta sama -- obecny dysk dopisany,
        # jeśli go jeszcze nie ma (replika sprzed P5 dostaje ID przy pierwszej zmianie).
        if [ "$MEDIA" = removable ]; then
            [ "$pool" = "$cur" ] || GUIDS=""
            add_guid "$(guid_of_pool "$pool")"
        fi
        DST="$d"; step=5 ;;
    5)  # harmonogram -- okno A "Kiedy kopiować?" i okno B "także po włożeniu?"
        # (właściciel 2026-10-08, zastępuje uwagi 16 i 19). Reguła udev nie ma
        # osobnego pytania: gdy jest potrzebna i jej nie ma, plan wymienia ją jako krok.
        # auto (właściciel 2026-10-23): pierwsza godzina nocy, w której nie startuje żadna
        # inna replika -- dwie pełne kopie na nośniki nie nachodzą na siebie.
        items=(auto "$(T 'codziennie w nocy, o wolnej godzinie (wybierze program)')" "0 22 * * *" "$(T 'codziennie o 22:00')" "0 22 * * 5" "$(T 'co tydzień, piątek 22:00')" "0 22 1 * *" "$(T 'co miesiąc, 1. dnia o 22:00')"
               __other__ "$(T 'własny harmonogram (cron)…')")
        # Tylko wymienny: stały dysk nigdy nie jest "podłączany" (kopia po podłączeniu).
        [ "$MEDIA" = removable ] && items+=(on-insert "$(T 'tylko po podłączeniu dysku')")
        def="$SCHED"; case "$SCHED" in auto|"0 22 * * *"|"0 22 * * 5"|"0 22 1 * *"|on-insert) ;; *) def=__other__ ;; esac
        [ "$MEDIA" = fixed ] && [ "$SCHED" = on-insert ] && def=auto
        # Odkurzacz biegnie po nocnych migawkach źródła (szablony: do 03:31), nie przed nimi.
        if [ -n "$VAC" ]; then
            items=("0 4 * * *" "$(T 'codziennie o 4:00, po nocnych migawkach źródła')" "${items[@]}")
            if [ "$SCHED" = "0 4 * * *" ] || { [ "$EDIT" -eq 0 ] && [ "$SCHED" = auto ]; }; then def="0 4 * * *"; fi
        fi
        wt --title "$(rtitle 6 "$(T 'kiedy kopiować?')")" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" --notags --default-item "$def" \
           --menu "$([ "$MEDIA" = removable ] && T 'Nośnik wymienny jest podłączany tylko na czas kopii.' || T 'Nośnik stały jest stale podłączony: kopia idzie o tej porze.')$([ "$EDIT" -eq 1 ] && printf '%s' " $(T 'Teraz:') $([ "$SCHED" = on-insert ] && T 'tylko po podłączeniu' || echo "$SCHED")")" "$(fit $((${#items[@]} / 2 + 3)))" "$W" "$((${#items[@]} / 2))" "${items[@]}" || { step=4; continue; }
        if [ "$WT_OUT" = __other__ ]; then
            # Błąd wpisu wraca DO POLA z tym, co wpisano (kampania pve10, 2026-10-29: po "Zły
            # harmonogram" kreator wracał do menu z "auto" podświetlonym -- Enter dawał auto po
            # cichu). Zakresy pól też: "61 25 * * *" przechodziło.
            _c="$(case "$SCHED" in on-insert|auto) ;; *) echo "$SCHED" ;; esac)"
            _back=0
            while :; do
                wt --title "$(rstep6 "$(Tv 'Replika $NAME -- własny harmonogram' '$NAME' "$NAME")")" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" \
                   --inputbox "$(T 'Pięć pól crona: minuta godzina dzień miesiąc dzień-tygodnia. Najpierw MINUTA. Przykłady: 7 0 * * * = codziennie 00:07; 0 22 * * 5 = piątek 22:00.')" 11 "$W" "$_c" || { _back=1; break; }
                _c="$(printf '%s' "$WT_OUT" | tr -s ' ' | sed 's/^ //; s/ $//')"
                # Kampania 2026-10-22: "0 22 * * *zle" przechodził aż do planu. Pięć pól ze znaków crona.
                if printf '%s\n' "$_c" | awk '
                        function inr(x, i) { return (i == 1 && x <= 59) || (i == 2 && x <= 23) || (i == 3 && x >= 1 && x <= 31) || (i == 4 && x >= 1 && x <= 12) || (i == 5 && x <= 7) }
                        { if (NF != 5) exit 1
                          n = "^(\\*|[0-9]+(-[0-9]+)?)(/[0-9]+)?(,(\\*|[0-9]+(-[0-9]+)?)(/[0-9]+)?)*$"
                          w = "^[A-Za-z][A-Za-z][A-Za-z](-[A-Za-z][A-Za-z][A-Za-z])?(,[A-Za-z][A-Za-z][A-Za-z](-[A-Za-z][A-Za-z][A-Za-z])?)*$"
                          for (i = 1; i <= 5; i++) {
                              if ($i ~ w && i >= 4) continue
                              if ($i !~ n) exit 1
                              # liczby pola (bez kroku po "/") w zakresie pola
                              m = split($i, part, ",")
                              for (j = 1; j <= m; j++) {
                                  sub(/\/.*/, "", part[j]); if (part[j] == "*") continue
                                  k = split(part[j], ab, "-")
                                  for (q = 1; q <= k; q++) if (!inr(ab[q] + 0, i)) exit 1
                              }
                          } }'; then
                    break
                fi
                wt --title "$(T 'Nieprawidłowy harmonogram')" --msgbox "$(Tv ''\''$_c'\'' -- potrzeba pięciu pól crona (minuta 0-59, godzina 0-23, dzień 1-31, miesiąc 1-12, dzień tygodnia 0-7), np. 30 21 * * 1-5.' '$_c' "$_c")" 9 "$W"
            done
            [ "$_back" -eq 1 ] && continue
            SCHED="$_c"
        else
            SCHED="$WT_OUT"
        fi
        # OSTRZEŻENIE (2026-10-08): przy harmonogramie progi idą z niego same
        # (dobowo 2/4 dni, tygodniowo 9/14, miesięcznie 35/45). "Po podłączeniu" nie ma
        # rytmu, więc tu pytamy: po ilu dniach bez kopii ostrzec (puste = wcale).
        MONDAYS=""
        _defdays=""; case "${CURWARN:-}" in *d) _defdays="${CURWARN%d}" ;; esac
        if [ "$SCHED" = on-insert ]; then
            wt --title "$(rstep6 "$(Tv 'Replika $NAME -- ostrzeżenie' '$NAME' "$NAME")")" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" \
               --inputbox "$(T 'Po ilu dniach bez kopii na tym nośniku ostrzec (mail z raportu dziennego)?\nAlarm przyjdzie po półtora raza tylu dniach. Puste = bez ostrzeżenia.')" 10 "$W" "$_defdays" || continue
            MONDAYS="${WT_OUT// /}"
            case "$MONDAYS" in ''|*[!0-9]*) [ -n "$MONDAYS" ] && { wt --title "$(T 'To nie liczba')" --msgbox "$(T 'Podaj liczbę dni albo zostaw puste.')" 8 "$W"; continue; } ;; esac
        fi
        # Okno B: tylko nośnik wymienny z harmonogramem, i tylko gdy reguły jeszcze nie
        # ma -- reguła jest jedna na host i uruchamia przy włożeniu WSZYSTKIE repliki,
        # więc gdy już jest, "nie" niczego by nie zmieniło.
        # Okno B (P5, uwaga 6): ZAWSZE dla wymiennego z harmonogramem -- "po włożeniu" jest
        # ustawieniem TEJ repliki (on_insert), nie hosta. Reguła udev (jedna na host)
        # zakładana albo odnawiana, gdy potrzebna.
        if [ "$MEDIA" = removable ] && [ "$MENU" -eq 0 ]; then
            if [ "$SCHED" != on-insert ]; then
                _dn=""; [ "$ONINS" = yes ] || _dn="--defaultno"
                if wt --title "$(rstep6 "$(Tv 'Replika $NAME -- także po podłączeniu?' '$NAME' "$NAME")")" --yes-button "$(T Tak)" --no-button "$(T Nie)" $_dn \
                   --yesno "$(T 'Uruchamiać kopię także po podłączeniu dysku tej repliki?\n\nTak: podłączony dysk -- kopia minutę po podłączeniu (czas na wyjęcie złego dysku),\npotem dalej wg harmonogramu.\nNie: tylko wg harmonogramu. Inny dysk -- nic się nie dzieje.')" 12 "$W"; then ONINS=yes; else ONINS=no; fi
            fi
            rot_ask || continue
            # B34 (#240, właściciel 2026-12-18: „nie było w GUI tego ustawienia”): pisk pytany
            # zaraz po wymianie -- dawniej tylko z karty zmiany istniejącej repliki.
            if [ -n "$ROT" ]; then beep_ask || continue; fi
        fi
        trig_calc
        step=6 ;;
    6)  # plan
        ARGV=("$ZB" add-replica "$NAME" --replace "--source=$SRCS" "--dst=$DST" "--schedule=$SCHED")
        [ "$MEDIA" = fixed ] && ARGV+=(--fixed) || ARGV+=(--removable)
        [ "$REC" = yes ] && ARGV+=(--recursive=yes) || ARGV+=(--recursive=no)
        ARGV+=(${XARGS[@]+"${XARGS[@]}"})
        [ "$PASSIVE" = yes ] && ARGV+=(--passive)
        _xf="$(exfam_eff)"
        [ "$PASSIVE" = yes ] && [ -n "$_xf" ] && ARGV+=("--exclude-family=$_xf")
        [ -n "$KEEP" ] && ARGV+=("--keep=$KEEP")
        [ -n "$VAC" ] && ARGV+=("--vacuum=$VAC")
        [ "$RAW" = yes ] && ARGV+=(--raw)
        [ "$HIST" != all ] && ARGV+=("--history=$HIST")
        [ "$PASSIVE" = yes ] && ARGV+=("--first-copy=$FCOPY")
        [ "$MEDIA" = removable ] && [ -n "$ROT" ] && ARGV+=("--rotate-every=$ROT")
        # REV-20261214-B16: pusty pisk, który był ustawiony, idzie jako =no; bez wymiany pisku nie ma
        if [ "$MEDIA" = removable ]; then
            if [ -n "$ROT" ] && [ -n "$BEEP" ]; then ARGV+=("--rotate-beep=$BEEP")
            elif [ -n "$BEEP_WAS" ]; then ARGV+=("--rotate-beep=no"); fi
        fi
        if [ "$MEDIA" = removable ]; then
            [ -n "$GUIDS" ] && ARGV+=("--media-guid=$GUIDS")
            [ "$SCHED" != on-insert ] && ARGV+=("--on-insert=$ONINS")
        fi
        [ -n "$MONDAYS" ] && ARGV+=("--monitor-warn=${MONDAYS}d" "--monitor-crit=$(( (MONDAYS * 3 + 1) / 2 ))d")
        info "$(Tv 'Replika $NAME' '$NAME' "$NAME")" "$(T 'Liczę plan...')"
        if ! "${ARGV[@]}" --plan >"$TMPD/plan.txt" 2>&1; then
            verb_refusal "$TMPD/plan.txt" | fold -s -w $((W - 6)) >"$TMPD/why.txt"
            [ -s "$TMPD/why.txt" ] || tail -5 "$TMPD/plan.txt" >"$TMPD/why.txt"
            wt --title "$(T 'Polecenie odmówiło -- nic nie zmieniono')" --msgbox "$(cat "$TMPD/why.txt")" "$(fit "$(grep -c '' "$TMPD/why.txt")")" "$W"
            step=2; continue
        fi
        {
            echo "$(T 'PLAN -- nic jeszcze nie zostało zmienione:')"
            echo
            echo "$(T 'Replika:    ')$NAME$([ "$EDIT" -eq 1 ] && T '  (zmiana istniejącej)')"
            echo "$(Tv 'Źródła:     ${SRCS//,/, }  (z potomnymi, także przyszłymi)' '${SRCS//,/, }' "${SRCS//,/, }")"
            for _i in "${!B_ROOT[@]}"; do
                [ -n "${B_EXCL[$_i]}" ] && echo "$(T 'Pomijane:   ')$(printf '%s' "${B_EXCL[$_i]}" | paste -sd, - | sed 's/,/, /g')"
            done
            [ "${#B_XRAW[@]}" -gt 0 ] && echo "$(T 'Pomijane:   ')$(T 'wg wzorca -X (bez zmian): %s' "${B_XRAW[*]}")"
            # #45: the plan names the same three choices the window offered.
            if [ -n "$VAC" ]; then echo "$(T 'Na dysku:   ')$(T 'odkurzacz -- %s' "$(vac_words "$VAC")")"
            elif [ "$PASSIVE" = yes ] && [ "$HIST" = newest ]; then echo "$(T 'Na dysku:   ')$(T 'najnowsza migawka kolektora z każdego biegu; starsze -- póki kolektor je trzyma')"
            elif [ "$PASSIVE" = yes ] && [ "$FCOPY" = second-oldest ]; then echo "$(T 'Na dysku:   ')$(T 'migawki kolektora od drugiej najstarszej w każdym datasecie, póki kolektor je trzyma (bez własnych)')"
            elif [ "$PASSIVE" = yes ]; then echo "$(T 'Na dysku:   ')$(T 'migawki kolektora od pierwszej kopii, póki kolektor je trzyma (bez własnych)')"
            else echo "$(T 'Migawki:    ')$(T 'stan na chwilę kopii (własne, replica_)')"; fi
            [ "$PASSIVE" = yes ] && echo "$(T 'Pasywnie = istniejące migawki źródła: idzie stan z ostatniej z nich, nie bieżący; dataset bez migawek nie jest kopiowany.')"
            [ "$PASSIVE" = yes ] && [ -n "$_xf" ] && echo "$(T 'Pomijane migawki z prefiksami:') ${_xf//,/, }."
            [ -z "$VAC" ] || vac_plan_notes
            [ "$PASSIVE" = yes ] || echo "$(T 'Na dysku:   ')$([ -n "$KEEP" ] && T '%s ostatnich kopii, niezależnie od kolektora' "$KEEP" || T 'odbicie kolektora')"
            _enc=""; [ -s "$TMPD/enc" ] && _enc=$(cat "$TMPD/enc")
            if [ "$RAW" = yes ] && [ -n "$_enc" ]; then
                echo "$(T 'Szyfrowane: %s -- idą zaszyfrowane (raw), kolektor nie potrzebuje klucza; reszta idzie zwykle' "$_enc")"
            elif [ "$RAW" = yes ]; then
                echo "$(T 'Szyfrowane: źródło jest zaszyfrowane -- kopia idzie zaszyfrowana (raw), kolektor nie potrzebuje klucza')"
            fi
            # #62 (właściciel 2026-11-28, "Ostrzeżenie dokładne"): cel replikacji Proxmox (pvesr)
            # w źródle -- ostrzeżenie add-replica tutaj, w planie, bo po Uruchom ginie w dzienniku.
            # Te same datasety co pvesr_targets_under w zfs-backup.sh, bez wykluczonych z koszyka.
            _pvl=""
            for _ps in ${SRCS//,/ }; do
                if [ "$REC" = yes ]; then zfs list -H -t snapshot -o name -r "$_ps" 2>/dev/null
                else zfs list -H -t snapshot -o name -d 1 "$_ps" 2>/dev/null; fi
            done | sed -n 's/@__replicate_.*//p' | sort -u > "$TMPD/pvesr" || :
            while IFS= read -r _pd; do
                [ -n "$_pd" ] || continue
                _px=0
                for _xa in ${XARGS[@]+"${XARGS[@]}"}; do
                    case "$_xa" in --exclude-child=*) grep -Eq -- "${_xa#--exclude-child=}" <<<"$_pd" && { _px=1; break; } ;; esac
                done
                [ "$_px" -eq 1 ] || _pvl="$_pvl $_pd"
            done < "$TMPD/pvesr"
            if [ -n "$_pvl" ]; then
                echo
                echo "$(T 'UWAGA pvesr:%s -- cel replikacji Proxmox. Póki replika z niego wysyła, pvesr pada: pierwsza kopia jest pełna (godziny albo dni na dysku USB), każda następna tylko na czas przyrostu, zwykle minuty; potem pvesr nadrabia. Jeśli pvesr nie może stanąć -- odznacz go w koszyku.' "$_pvl")"
            fi
            # X10: przy kopii kolektora i przy "N ostatnich" Historia nie jest wyborem -- plan mówi,
            # co naprawdę idzie, a nie wartość, której silnik nie użyje.
            if [ -n "$VAC" ]; then echo "$(T 'Historia:   pierwsza kopia = najnowsza migawka, potem wszystkie; skasowane na źródle zostają na dysku')"
            elif [ "$PASSIVE" = yes ] && [ "$HIST" = newest ]; then echo "$(T 'Historia:   bieg kopiuje tylko najnowszą migawkę kolektora (bez pośrednich)')"
            elif [ "$PASSIVE" = yes ] && [ "$FCOPY" = second-oldest ]; then echo "$(T 'Historia:   pierwsza kopia od drugiej najstarszej migawki każdego datasetu (tygodniowej, miesięcznej lub rocznej; inaczej od najnowszej), reszta w tym samym biegu; najstarsza pominięta')"
            elif [ "$PASSIVE" = yes ] && [ "$EDIT" -eq 1 ]; then echo "$(T 'Historia:   od pierwszej kopii każdego datasetu; starsze migawki źródła nie trafią na dysk')"
            elif [ "$PASSIVE" = yes ]; then echo "$(T 'Historia:   od pierwszej kopii (od dziś); starsze migawki źródła nie trafią na dysk')"
            elif [ -n "$KEEP" ]; then echo "$(T 'Historia:   tylko najnowsza migawka replica_ (pośrednie nie trafiają)')"
            else echo "$(T 'Historia:   ')$(eng_hist_words "$HIST")"; fi
            # #251 (test marudnego admina 19.12): zmiana repliki z kopiami od 15.12 mówiła „od dziś”.
            # Pierwsza kopia dotyczy tylko datasetu, którego na dysku jeszcze nie ma (silnik pomija
            # obecne przy wyborze pierwszej kopii, add-replica); te, które są, zostają.
            if [ "$EDIT" -eq 1 ] && [ "$PASSIVE" = yes ] && [ -z "$VAC" ] && [ "$HIST" != newest ]; then
                echo "            $(T 'Datasety już na dysku: bez zmian, ich kopie zostają; ta reguła dotyczy dopisanych.')"
            fi
            echo "$(T 'Nośnik:     ')$DST  ($([ "$MEDIA" = fixed ] && T 'stały' || T 'wymienny'))"
            if [ "$MEDIA" = removable ]; then
                if [ -n "$GUIDS" ]; then echo "$(Tv 'Dyski:      $_gn (po ID puli: $_gl) -- inny dysk z tą nazwą puli nie zostanie użyty' '$_gn' "$(printf '%s' "$GUIDS" | tr ',' '\n' | grep -c .)" '$_gl' "${GUIDS//,/, }")"
                else echo "$(T 'Dyski:      rozpoznawane po nazwie puli (ID nieznane -- dysk odłączony)')"; fi
            fi
            # #255 (test marudnego admina 19.12): „Kiedy: auto”, a godzina tylko w angielskiej linii
            # silnika („runs at 'M H * * *'”). Godzina z tej linii; bez niej -- słowa z menu.
            _when="$SCHED"
            if [ "$SCHED" = on-insert ]; then _when="$(T 'tylko po podłączeniu dysku')"
            elif [ "$SCHED" = auto ]; then
                _slot="$(sed -n "s/.* runs at '\([0-9][0-9]*\) \([0-9][0-9]*\) \* \* \*'.*/\2 \1/p" "$TMPD/plan.txt" | head -1)"
                if [ -n "$_slot" ]; then _when="$(T 'codziennie o %s (wolna godzina nocna, wybrał program)' "$(printf '%02d:%02d' $_slot)")"
                else _when="$(T 'codziennie w nocy, o wolnej godzinie (wybierze program)')"; fi
            fi
            echo "$(T 'Kiedy:      ')$_when"
            if [ -n "$MONDAYS" ]; then echo "$(Tv 'Ostrzeżenie: po $MONDAYS dniach bez kopii, krytyczny po $_crit' '$MONDAYS' "$MONDAYS" '$_crit' "$(( (MONDAYS * 3 + 1) / 2 ))")"
            elif [ "$SCHED" = on-insert ]; then echo "$(T 'Ostrzeżenie: brak (replika po podłączeniu bez progu)')"
            else echo "$(T 'Ostrzeżenie: z harmonogramu (dobowo 2/4 dni, tygodniowo 9/14, miesięcznie 35/45)')"; fi
            [ "$MEDIA" = removable ] && echo "$(T 'Wymiana:    ')$(rot_words "$ROT")"
            [ "$MEDIA" = removable ] && echo "$(T 'Pisk:       ')$([ -n "$ROT" ] && beep_words "$BEEP" || T 'wyłączony (najpierw Wymiana dysku)')"   # REV-20261214-B16
            if [ "$MEDIA" = removable ]; then
                if [ "$SCHED" = on-insert ] || [ "$ONINS" = yes ]; then
                    if [ "$TRIG" = yes ]; then
                        _rw="$([ "$RULE_HERE" = old ] && T 'ODNOWIONA' || T 'ZAŁOŻONA')"
                        echo "$(Tv 'Po podłączeniu: kopia z opóźnieniem (replica.insert_wait, domyślnie 60 s) -- krok: reguła udev ZOSTANIE $_rw' '$_rw' "$_rw")"
                        echo "                $(T '(wyzwalacz podłączenia nośnika (--install); jedna na host)')"
                    else
                        echo "$(T 'Po podłączeniu: kopia z opóźnionym startem (replica.insert_wait, domyślnie 60 s); reguła udev jest na hoście')"
                    fi
                else
                    echo "$(T 'Po podłączeniu: nic -- kopia tylko wg harmonogramu')"
                fi
            fi
            if [ "$UNTRIG" = yes ]; then
                echo "$(T 'Reguła udev "po podłączeniu" ZOSTANIE ZDJĘTA -- żadna replika z niej nie korzysta')"
                echo "             $(T '(remove-media-trigger --install; jedna na host)')"
            fi
            grep -E '^(!!!|WARNING|>>> )' "$TMPD/plan.txt" | grep -iv 'plan' | grep -v " runs at '" | sed 's/^/  /' | head -4   # #255: godzina jest w „Kiedy”
            echo
            echo "$(T 'Zadanie w cronie:')"
            # Both sides of the diff: a line that goes ("-") is a change too (REV-20261213-B14: a
            # cleared "Wymiana dysku" removed its monitor and the plan listed nothing).
            sed -n '/what will change in the crontab/,$p' "$TMPD/plan.txt" | grep -E "^\s+[-+]\S" | grep -F "replica" \
                | sed -E 's/^\s+//' | awk -v oi="$(T 'po podłączeniu')" -v mon="$(T 'monitor: wiek kopii na nośniku')" -v rot="$(T 'monitor: wymiana dysku')" '{s=substr($0,1,1); $0=substr($0,2); w=($1=="#on-insert")?oi:$1" "$2" "$3" "$4" "$5; m=match($0,/zfs-job\.sh "[^"]*"/); l=m?substr($0,RSTART+12,RLENGTH-13):(/zfs-media-gate\.sh age|check-snap-age\.sh/?mon:(/zfs-media-gate\.sh rotation/?rot:"?")); print "  " s " " w "   " l}' | head -8
            if [ "$EDIT" -eq 1 ]; then
                echo
                echo "$(T 'Źródło usunięte z listy zostawia swoją kopię na nośniku (wyczyścić dysk: Dodaj dysk = formatowanie).')"
            fi
            echo
            echo "$(T 'Komenda:')  $(for a in "${ARGV[@]}"; do printf '%s ' "$(shq "$a")"; done)--install --yes"
        } >"$TMPD/plan2.txt"
        # Enter = Uruchom, jak w kreatorze relacji (jedno zachowanie planów).
        if ! yesno_text "$TMPD/plan2.txt" "$(Tv 'Replika $NAME -- plan' '$NAME' "$NAME")" "$(T Uruchom)" "$(T Wstecz)"; then
            if [ "$ENGINE_ONLY" -eq 1 ]; then
                replica_engine && continue
                clear 2>/dev/null; wt_end_nochange "$(T 'Replika: przerwane, nic nie zmieniono')"; exit 1
            fi
            step=5; continue
        fi
        : >"$TMPD/run.log"
        RC=0; run_progress "$(Tv 'Replika $NAME: instaluję' '$NAME' "$NAME")" "$TMPD/run.log" "${ARGV[@]}" --install --yes || RC=$?
        if [ "$RC" -eq 0 ] && [ "$TRIG" = yes ]; then
            run_progress "$(Tv 'Replika $NAME: instaluję' '$NAME' "$NAME")" "$TMPD/run.log" "$ZB" install-media-trigger --install || RC=$?
        fi
        if [ "$RC" -eq 0 ] && [ "${UNTRIG:-no}" = yes ]; then
            run_progress "$(Tv 'Replika $NAME: instaluję' '$NAME' "$NAME")" "$TMPD/run.log" "$ZB" remove-media-trigger --install || RC=$?
        fi
        if [ -n "${ZFS_TUI_LOG:-}" ]; then
            { cat "$TMPD/run.log"; echo "rc=$RC"; } >>"$ZFS_TUI_LOG" 2>/dev/null || :
        fi
        if [ "$RC" -eq 0 ]; then
            # U11 (właściciel 2026-10-19): pełne zdania, bez skrótu "F7 na F6".
            if [ "$SCHED" = on-insert ]; then _first="$(T 'ruszy opóźniona po podłączeniu dysku')"
            elif [ "$MEDIA" = removable ] && [ "$ONINS" = yes ]; then _first="$(T 'ruszy opóźniona po podłączeniu dysku albo o czasie z harmonogramu')"
            else _first="$(T 'ruszy o czasie z harmonogramu')"; fi
            # U179(1): the "start now" question below says it already -- the F6/F7 hint only without it.
            _pool="${DST%%/*}"; _ask_now=0
            if [ "$EDIT" -eq 0 ] && [ "$MEDIA" = removable ] \
               && { zpool list -H -o name "$_pool" >/dev/null 2>&1 \
                    || zpool import 2>/dev/null | awk -v p="$_pool" '$1 == "pool:" && $2 == p {f=1} END {exit !f}'; }; then _ask_now=1; fi
            { if [ "$EDIT" -eq 1 ]; then Tv 'GOTOWE: replika '\''$NAME'\'' zmieniona (rc=$RC).' '$NAME' "$NAME" '$RC' "$RC"; echo; Tv '    Następna kopia $_first.' '$_first' "$_first"; echo
              else Tv 'GOTOWE: replika '\''$NAME'\'' zainstalowana (rc=$RC).' '$NAME' "$NAME" '$RC' "$RC"; echo; Tv '    Pierwsza kopia $_first.' '$_first' "$_first"; echo; fi
              [ "$_ask_now" -eq 1 ] || { Tv '    Żeby zrobić ją od razu: ekran Replika (klawisz F6), zaznacz '\''$NAME'\'' i naciśnij F7 (Uruchom teraz).' '$NAME' "$NAME"; echo; }
            } >"$TMPD/result.txt"
            result_box "$(Tv 'Replika $NAME: GOTOWE' '$NAME' "$NAME")" 0 "$TMPD/run.log" "$(cat "$TMPD/result.txt")"
            # A8 (field 2026-11-05): dysk był podłączony przy instalacji, a pierwsza kopia
            # ruszyła dopiero następnej nocy -- udev reaguje tylko na WŁOŻENIE. Nowa replika
            # na dysku, który już jest: pytanie, czy zacząć teraz. Bieg w tle, ten sam
            # czasownik co F7, przeżywa wyjście z GUI.
            if [ "$_ask_now" -eq 1 ] \
               && wt --title "$(Tv 'Replika $NAME' '$NAME' "$NAME")" --yes-button "$(T 'Tak, teraz')" --no-button "$(T 'Nie')" \
                     --yesno "$(Tv 'Dysk $POOL jest podłączony. Zacząć pierwszą kopię teraz?\n\nKopia działa w tle, także po wyjściu z programu. Stan: F2 Przebiegi.' '$POOL' "$_pool")" 10 "$W"; then
                setsid -f "$ZB" run-replicas --name="$NAME" </dev/null >/dev/null 2>&1 || :
            fi
        else
            T 'Nie udało się -- nic nie zainstalowano.' >"$TMPD/result.txt"
            result_box "$(Tv 'Replika $NAME: instaluję' '$NAME' "$NAME")" "$RC" "$TMPD/run.log" "" "$(cat "$TMPD/result.txt")"
        fi
        exit "$RC" ;;
    esac
done
