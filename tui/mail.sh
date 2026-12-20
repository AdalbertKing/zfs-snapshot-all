#!/bin/bash
# mail.sh -- okno "Poczta" (F10 -> Poczta) nad czasownikiem `zfs-backup.sh mail`.
#
# Właściciel 2026-12-07 (#181, „Akceptuję zakres okna Poczta”): odbiorca, nadawca, serwer
# pośredniczący z kontem (opcjonalnym), mail próbny z wynikiem z logu postfixa, stan poczty.
# Jak okno Ustawień: okno NIE ma własnej logiki. Wartości z `mail --tsv`, zmiany zbiera na
# liście, "Zapisz" pokazuje PLAN `mail set ...`, Uruchom wykonuje go z --yes (kopia plików
# postfixa przed zmianą, powrót przy błędzie, potem mail próbny). Hasło: whiptail
# --passwordbox do pliku 600 w katalogu tymczasowym tego okna, usuwanym przy wyjściu;
# nigdy w linii poleceń ani w planie.
#
# Środowisko (testy): ZFS_BACKUP = ścieżka do zfs-backup.sh, WHIPTAIL = binarka.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ZB="${ZFS_BACKUP:-$HERE/zfs-backup.sh}"
. "$HERE/tui/wt-lib.sh" || { echo "mail: brak $HERE/tui/wt-lib.sh -- katalog programu jest niekompletny" >&2; exit 1; }
WT_BACKTITLE="$(T 'Poczta hosta -- %s' "$(hostname)")"
TMPD="$(mktemp -d)" || exit 1
trap 'rm -rf "$TMPD"' EXIT

declare -A VAL NEW
read_state() {
    "$ZB" mail --tsv >"$TMPD/rows.tsv" 2>"$TMPD/err" || return 1
    local k v
    while IFS=$'\t' read -r k v; do [ -n "$k" ] && VAL[$k]="$v"; done <"$TMPD/rows.tsv"
    [ -n "${VAL[to]+x}" ]
}
geom
info "$(T Poczta)" "$(T 'Czytam pocztę hosta...')"
read_state || { wt --title "$(T Poczta)" --msgbox "$(Tv 'Nie mogę odczytać poczty hosta: $ERR' '$ERR' "$(tail -2 "$TMPD/err")")" 10 "$W"; exit 1; }
PW=""          # hasło nowego konta, tylko w pamięci okna do zapisu w pliku przy Uruchom

cur() { printf '%s' "${NEW[$1]:-${VAL[$1]}}"; }
shown() {   # <klucz> -> wartość do wiersza menu
    local k="$1" v; v="$(cur "$k")"
    case "$k:$v" in
        from:-)  printf '%s' "$(Tv '- (root@$H)' '$H' "$(hostname -f 2>/dev/null || hostname)")" ;;
        relay:-) T '- (prosto do serwera odbiorcy, port 25)' ;;
        login:-) T '- (bez logowania)' ;;
        *) printf '%s' "$v" ;;
    esac
    [ -n "${NEW[$k]+x}" ] && printf '  (%s %s)' "$(T było)" "${VAL[$k]}"
    [ "$k" = login ] && [ -n "$PW" ] && printf '  %s' "$(T '[nowe hasło]')"
    return 0
}

ask() {   # <klucz> <tytuł> <opis>
    local k="$1" v init
    # Puste pole, nie „-”: admin wpisujący od razu dostawał „-labuser” (lab 2026-12-12).
    init="$(cur "$k")"; [ "$init" = - ] && init=""
    geom
    wt --title "$2" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" --inputbox "$3" 12 "$W" "$init" || return 0
    v="$(printf '%s' "$WT_OUT" | tr -d '[:space:]')"; [ -n "$v" ] || v="-"
    if [ "$v" = "${VAL[$k]}" ]; then unset "NEW[$k]"; else NEW[$k]="$v"; fi
}

ask_login() {
    ask login "$(T 'Konto na serwerze pośredniczącym')" "$(T 'Nazwa konta (zwykle adres skrzynki nadawczej, np. kopie@firma.pl). Puste albo „-” = bez logowania.')"
    PW=""
    [ "$(cur login)" = - ] && return 0
    [ "$(cur relay)" != - ] || { wt --title "$(T Poczta)" --msgbox "$(T 'Konto działa tylko z serwerem pośredniczącym -- podaj też serwer.')" 8 "$W"; }
    geom
    wt --title "$(T 'Hasło konta')" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" \
       --passwordbox "$(Tv 'Hasło konta $A. Nie jest pokazywane ani zapisywane w planie; trafia tylko do konfiguracji postfixa (plik dostępny dla roota).' '$A' "$(cur login)")" 10 "$W" || return 0
    PW="$WT_OUT"
    [ -n "${NEW[login]+x}" ] || NEW[login]="$(cur login)"   # to samo konto, nowe hasło
}

save() {
    local args=() k
    for k in to from relay login; do [ -n "${NEW[$k]+x}" ] && args+=("$k=${NEW[$k]}"); done
    [ "${#args[@]}" -gt 0 ] || { geom; wt --title "$(T Poczta)" --msgbox "$(T 'Nic nie zmieniono -- nie ma czego zapisać.')" 8 "$W"; return 1; }
    # Zmiana serwera przy zostawionym koncie też potrzebuje hasła (postfix trzyma je przy serwerze).
    if [ -z "$PW" ] && [ "$(cur login)" != - ] && { [ -n "${NEW[relay]+x}" ] || [ -n "${NEW[login]+x}" ]; }; then
        geom
        wt --title "$(T 'Hasło konta')" --ok-button "$(T Dalej)" --cancel-button "$(T Wstecz)" \
           --passwordbox "$(Tv 'Hasło konta $A na nowym serwerze.' '$A' "$(cur login)")" 10 "$W" || return 1
        PW="$WT_OUT"
    fi
    local pwa=()
    if [ -n "$PW" ]; then ( umask 077; printf '%s\n' "$PW" >"$TMPD/pw" ) || return 1; pwa=("--password-file=$TMPD/pw"); fi
    "$ZB" mail set "${args[@]}" "${pwa[@]}" >"$TMPD/plan.txt" 2>&1 || {
        geom; wt --title "$(T 'Polecenie odmówiło -- nic nie zapisano')" --msgbox "$(verb_refusal "$TMPD/plan.txt")" 12 "$W"; return 1; }
    { T 'PLAN -- nic jeszcze nie zostało zmienione:'; echo; echo; grep -v '^plan only' "$TMPD/plan.txt"; echo
      T 'Po zapisie pójdzie mail próbny; jego wynik z logu postfixa zobaczysz na końcu.'; echo
      printf '%s  %s mail set' "$(T 'Komenda:')" "$(shq "$ZB")"; for a in "${args[@]}"; do printf ' %s' "$(shq "$a")"; done
      [ -n "$PW" ] && printf ' --password-file=%s' "$(T '<plik z hasłem>')"; echo " --yes"; } >"$TMPD/plan2.txt"
    yesno_text "$TMPD/plan2.txt" "$(T 'Poczta -- plan')" "$(T Uruchom)" "$(T Wstecz)" || return 1   # #247: Enter = Uruchom
    : >"$TMPD/run.log"
    RC=0; run_progress "$(T Poczta)" "$TMPD/run.log" "$ZB" mail set "${args[@]}" "${pwa[@]}" --yes || RC=$?
    rm -f "$TMPD/pw"; PW=""
    [ -n "${ZFS_TUI_LOG:-}" ] && { cat "$TMPD/run.log"; echo "rc=$RC"; } >>"$ZFS_TUI_LOG" 2>/dev/null
    # Sukces pokazuje, co postfix zrobił z mailem próbnym (live 2026-12-12: jedna linia
    # „Zapisano” szła tylko na pasek komunikatu, a wynik testu ginął).
    local r; r="$(grep -E 'postfix log:|hand-over UNKNOWN|delivered on this host|NOT independently verified' "$TMPD/run.log" | tail -2 | sed 's/^>>> *//; s/\\/\\\\/g')"
    if [ "$RC" -eq 0 ]; then result_box "$(T 'Poczta: GOTOWE')" 0 "$TMPD/run.log" "$(T 'Zapisano. Mail próbny -- co zrobił z nim postfix:')\n\n${r:-$(T '(brak linii w logu postfixa -- sprawdź skrzynkę odbiorcy)')}"
    else result_box "$(T Poczta)" "$RC" "$TMPD/run.log" "" "$(T 'Nie zapisano albo mail próbny nie przeszedł -- przyczyna w ostatnich liniach.')"; fi
    NEW=(); read_state || :
    return 0
}

LAST=to
while :; do
    geom
    n=0; for k in to from relay login; do [ -n "${NEW[$k]+x}" ] && n=$((n + 1)); done
    items=(to   "$(printf '%-12s %s' "$(T Odbiorca)" "$(shown to)")"
           from "$(printf '%-12s %s' "$(T Nadawca)" "$(shown from)")"
           relay "$(printf '%-12s %s' "$(T Serwer)" "$(shown relay)")"
           login "$(printf '%-12s %s' "$(T Konto)" "$(shown login)")"
           "#_" " "
           "#st" "$(printf '%-12s %s' "$(T Stan)" "$(clip_label "${VAL[health]:-?}" $((W - 22)))")"
           "#_2" " "
           test  "$(T 'Wyślij mail próbny (obecne ustawienia) i pokaż, co zrobił z nim postfix')"
           zapisz "$(Tv 'Zapisz zmiany ($n) -- plan, Uruchom, mail próbny' '$n' "$n")")
    wt --title "$(T 'Poczta hosta')" --ok-button "$(T Wybierz)" --cancel-button "$(T Wstecz)" --notags --default-item "$LAST" \
       --menu "$(T 'Dokąd i jak ten host wysyła maile o kopiach. Nic nie zostanie zmienione, dopóki nie wybierzesz „Zapisz zmiany” i Uruchom.')" \
       "$(fit 16)" "$W" 9 "${items[@]}" || exit 0
    LAST="$WT_OUT"
    case "$WT_OUT" in
        \#*) ;;
        to)    ask to "$(T Odbiorca)" "$(T 'Adres, na który idą maile o kopiach (np. admin@firma.pl). Można podać konto lokalne (root).')" ;;
        from)  ask from "$(T Nadawca)" "$(T 'Adres nadawcy, który przyjmie serwer odbiorcy albo pośredniczący (np. kopie@firma.pl). Puste albo „-” = root@<ten host>.')" ;;
        relay) ask relay "$(T 'Serwer pośredniczący')" "$(T 'Serwer poczty dostawcy, przez który host wysyła, np. smtp.firma.pl:587 (465 = TLS od początku). Puste albo „-” = prosto do serwera odbiorcy na porcie 25 (u wielu operatorów zablokowany).')" ;;
        login) ask_login ;;
        test)
            clear 2>/dev/null
            "$ZB" mail test 2>&1; echo; echo "$(T 'Enter = powrót do okna Poczta')"
            read -r _ </dev/tty 2>/dev/null || true
            read_state || : ;;
        zapisz) save || : ;;
    esac
done
