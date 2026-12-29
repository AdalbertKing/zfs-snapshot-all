#!/bin/bash
# capacity-guard.sh -- BEZPIECZNIK POJEMNOŚCI (U35, właściciel 2026-10-20).
#
# Wzór: host produkcyjny, gdzie cron przy zajętości 89 % kasuje najstarsze migawki. Tutaj tak
# samo, ale tylko to, co bezpiecznie usunąć -- i każda niepewność oznacza NIC NIE
# USUWAĆ (GitHub #655, audyt 2026-10-20):
#   - WŁASNOŚĆ z linii retencji, nie z nazwy: migawka jest „nasza” tylko gdy lokalna
#     linia delsnaps.sh obejmuje jej dataset (wprost albo jako dziecko przy -R) i jej nazwa
#     zaczyna się od JAWNEGO wzorca tej linii. Linie bierze się z configów hosta w
#     /etc/zfs-snapshot-all, renderowanych jako root przez gen-cron.sh (pliki roota,
#     niezapisywalne dla innych); crontaby kont NIE są czytane (REV-20261021-158). Linia z pustym wzorcem ("" -- wszystko, co nie chronione przez -P) nie
#     daje prawa kasowania; linia zdalna (host:dataset), -B (zakładki) i -n też nie;
#   - nigdy migawka pod hold (np. zfssnapall_inflight -- trwa transfer);
#   - nigdy NAJNOWSZA migawka datasetu (dowolna nazwa): po stronie celu silnik bierze za
#     bazę najnowszą wspólną, a gdy źródło jej nie ma -- zakładkę o GUID głowy celu;
#   - nigdy migawka wskazana przez zakładkę #tgt-* (baza, którą silnik zapisał po
#     udanym transferze);
#   - dataset, który jest ŹRÓDŁEM transferu -- lokalna linia snapsend.sh / lokalna
#     snapget.sh z celem albo zakres peera (/etc/zfs-snapshot-all/peers/*.scope: tu
#     ciągnie zdalny kolektor): każdy cel linii musi mieć SWOJĄ zakładkę (nazwa jak w
#     silniku: tgt- + md5(cel lądowania, -j)); u peera -- co najmniej jedna #tgt-;
#     replika na dyskach wymiennych z listą media_guids: swoją zakładkę
#     #med-<GUID puli>-<md5> musi mieć KAŻDY dysk z listy (#Z20261222-2);
#     transfer -r zakładki nie zapisuje. Brak = baza nieznana = w tym datasecie nic.
#     Chronione wszystko od najstarszej wymaganej zakładki w górę;
#   - w każdym datasecie i rodzinie zostaje dodatkowo N najnowszych (guard_min_keep, 2);
#   - od NAJDROBNIEJSZEGO szczebla (godzinowe, dobowe, tygodniowe, miesięczne, roczne),
#     w szczeblu od najstarszej;
#   - po każdym usunięciu pomiar zajętości (zpool sync); stop poniżej guard_target albo,
#     gdy nie ma już czego bezpiecznie usunąć -- wtedy alert "nie dało się". Nieudany
#     zpool sync albo nieczytelna zajętość = koniec biegu, żadnego kolejnego usunięcia;
#   - nieczytelna zajętość puli przed decyzją = ta pula pominięta, kod 1, alert; błąd
#     wykrycia pul (zpool list) = nic, kod 1, alert; pusta lista pul = kod 0 (brak pul);
#   - progi spoza zakresu (guard_at 50-99, guard_target 40-98 i poniżej guard_at,
#     guard_min_keep 1-100) albo guard inny niż on/off = nic, kod 1, alert z nazwą;
#   - rodziny zastrzeżone Proxmoxa (__replicate_, __migration__, vzdump) nigdy, bez względu
#     na wzorce;
#   - config albo gen-cron.sh, którym nie da się ufać (nie roota / zapisywalny dla innych),
#     błąd renderowania, `zfs list` (migawki, zakładki) albo linia transferu, której
#     nie rozumiemy = pula nietknięta, alert, kod 1. Nie „nic do usunięcia”. Dotyczy puli
#     powyżej progu: poniżej progu nic nie usuwa i nie alarmuje (configi czyta zawsze).
#
# Ustawienia (settings.ini [capacity], F10; alert-env.sh): kolejność ważności
# środowisko > settings.ini > zfs-alert.conf > domyślne.
#   guard = off|on (ZFS_GUARD, domyślnie off -- decyzja właściciela), guard_at = 89
#   (ZFS_GUARD_AT), guard_target = 85 (ZFS_GUARD_TARGET), guard_min_keep = 2
#   (ZFS_GUARD_MIN_KEEP).
# Użycie: capacity-guard.sh [--plan | --compare]  -- --plan: co by poszło, nic nie usuwa (działa
# także przy guard = off). --compare: to, co czyta z linii, obok listy zadań (A9); nic nie robi.
# Działa na źródle i na kolektorze (właściciel 2026-10-20: "W źródle i w celu").
# cron starts jobs with PATH=/usr/bin:/bin; ZFS before 2.1 has zfs/zpool only in /sbin and /usr/sbin (U18).
for _u18 in /usr/local/sbin /usr/sbin /sbin; do case ":${PATH:-}:" in *":$_u18:"*) ;; *) PATH="${PATH:-/usr/bin:/bin}:$_u18" ;; esac; done; unset _u18; export PATH
set -u
PLAN=0; COMPARE=0
case "${1:-}" in --plan) PLAN=1 ;; --compare) PLAN=1; COMPARE=1 ;; "") ;; *) echo "użycie: capacity-guard.sh [--plan | --compare]" >&2; exit 2 ;; esac

HERE="$(cd "$(dirname "$0")" && pwd)"
[ -r "$HERE/alert-env.sh" ] && . "$HERE/alert-env.sh"
GUARD="${ZFS_GUARD:-off}"
AT="${ZFS_GUARD_AT:-89}"
TARGET="${ZFS_GUARD_TARGET:-85}"
KEEP="${ZFS_GUARD_MIN_KEEP:-2}"
NOTIFY="${ZFS_NOTIFY_SCRIPT:-/root/scripts/notify-fail.sh}"
CONFDIR="${ZFS_GUARD_CONFDIR:-/etc/zfs-snapshot-all}"
# gen-cron.sh z checkoutu, który instaluje deploy (dowiązanie /usr/local/bin/zfs-backup);
# zapas -- zwykła ścieżka. Zaufanie sprawdza trusted_path przy użyciu.
_zb="$(readlink -f /usr/local/bin/zfs-backup 2>/dev/null)"
GENCRON="${ZFS_GUARD_GENCRON:-${_zb:+$(dirname "$_zb")/gen-cron.sh}}"
[ -n "$GENCRON" ] && [ -e "$GENCRON" ] || GENCRON="${ZFS_GUARD_GENCRON:-/root/scripts/zfs-snapshot-all/gen-cron.sh}"
CONFHOST="${ZFS_GUARD_CONFHOST:-$(hostname -s 2>/dev/null || hostname)}"
TRUSTUID="${ZFS_GUARD_TRUST_UID:-0}"   # właściciel zaufanych plików; suita ustawia swoje uid
PEERDIR="${ZFS_GUARD_PEERS:-/etc/zfs-snapshot-all/peers}"
HOST="$(hostname -s 2>/dev/null || hostname)"

say() { echo "$(date '+%Y-%m-%d %H:%M:%S') capacity-guard: $*"; }
alert() {   # <temat> <treść>
    if [ -x "$NOTIFY" ]; then "$NOTIFY" "$1" "$2" 2>/dev/null && return 0; fi
    # Fallback without notify-fail.sh: the same sender and subject as every other mail
    # (host and site, 2026-11-25) through alert_mail when alert-env.sh is there.
    if command -v alert_mail >/dev/null 2>&1; then
        printf '%s\n' "$2" | alert_mail "[ZFS][WARNING] $(zfs_mail_host): $1" "${ZFS_ALERT_EMAIL:-root}" 2>/dev/null
    else
        command -v mail >/dev/null 2>&1 && printf '%s\n' "$2" | mail -s "[ZFS][WARNING] $(hostname -f 2>/dev/null || hostname): $1" "${ZFS_ALERT_EMAIL:-root}" 2>/dev/null
    fi
    return 0
}

case "$GUARD" in on|off) ;; *)
    say "guard = '$GUARD' -- dozwolone on albo off; nic nie robię"
    [ "$PLAN" -eq 1 ] || alert "$HOST: bezpiecznik -- złe ustawienie guard" "guard = '$GUARD' (ZFS_GUARD / [capacity] guard). Dozwolone: on, off. Bezpiecznik nic nie usunął."
    exit 1 ;;
esac
if [ "$GUARD" != on ] && [ "$PLAN" -eq 0 ]; then exit 0; fi

# PROGI SPRAWDZANE, NIE PODMIENIANE (REV-20261021-155 F1): guard_at=0/guard_target=0
# przechodziły parsowanie, cel spadał do -1 i pętla usuwała wszystko, co wolno. Zakresy
# z rejestru F10 (zfs-backup.sh, capacity.*). Zła wartość z dowolnego źródła (env,
# settings.ini, zfs-alert.conf) = nic nie usuwam, kod 1, alert z nazwą ustawienia --
# także w --plan (bez alertu). Niższe źródło nie zastępuje złej wartości wyższego.
bad_setting=""
in_range() {   # <wartość> <min> <max>
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "${#1}" -le 3 ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}
in_range "$AT" 50 99         || bad_setting="$bad_setting guard_at='$AT' (50-99)"
in_range "$TARGET" 40 98     || bad_setting="$bad_setting guard_target='$TARGET' (40-98)"
in_range "$KEEP" 1 100       || bad_setting="$bad_setting guard_min_keep='$KEEP' (1-100)"
if [ -z "$bad_setting" ] && [ "$TARGET" -ge "$AT" ]; then
    bad_setting=" guard_target='$TARGET' nie jest poniżej guard_at='$AT'"
fi
if [ -n "$bad_setting" ]; then
    say "złe ustawienia:$bad_setting -- nic nie usuwam"
    [ "$PLAN" -eq 1 ] || alert "$HOST: bezpiecznik -- złe ustawienia" "Bezpiecznik nic nie usunął. Złe ustawienia (ZFS_GUARD_* / [capacity] w settings.ini / zfs-alert.conf):$bad_setting"
    exit 1
fi

# Jeden bezpiecznik naraz: cron co 15 min, a czyszczenie dużej puli trwa.
# Trzy różne przypadki (REV-20261021-157 F1), nie jeden "exit 0":
#   - pliku blokady nie da się otworzyć (brak katalogu, prawa, system tylko do odczytu) --
#     bezpiecznik NIE działa: kod 1, wpis ze ścieżką, alert (w --plan bez alertu);
#   - blokadę trzyma inny bieg bezpiecznika -- pominięcie, kod 0, bez alertu (tamten bieg
#     pilnuje puli; --plan, który nic nie usuwa, idzie dalej);
#   - inny błąd flock -- jak pierwszy przypadek.
# Bez trzymanej blokady nie ma drogi do zfs destroy.
LOCKF="${ZFS_GUARD_LOCK:-/run/lock/zfs-capacity-guard.lock}"
lock_fail() {   # <powód>
    say "blokada $LOCKF: $1 -- bezpiecznik nie startuje"
    [ "$PLAN" -eq 1 ] || alert "$HOST: bezpiecznik NIE działa -- blokada" "Bezpiecznik nie wystartował: $1 ($LOCKF). Żadna pula nie jest pilnowana; nic nie zostało usunięte."
    exit 1
}
if [ "$COMPARE" -eq 1 ]; then lrc=0   # sam odczyt: prawdziwy bieg nie może się przez niego pominąć
else
{ exec 9>"$LOCKF"; } 2>/dev/null || lock_fail "nie da się otworzyć pliku blokady"
flock -n -E 75 9 2>/dev/null; lrc=$?
fi
case "$lrc" in
    0) ;;
    75) if [ "$PLAN" -eq 0 ]; then say "inny bieg bezpiecznika trzyma blokadę -- pomijam"; exit 0; fi
        echo "(inny bieg bezpiecznika trwa -- plan liczony bez blokady, nic nie jest usuwane)" ;;
    *) lock_fail "flock zakończył się błędem ($lrc)" ;;
esac
# Zajętość puli w %: kod wyjścia samego `zpool list` sprawdzany wprost (nie maskuje go
# `tr` w potoku -- REV-20261021-156 F1), wynik musi być liczbą 0-100. Kod 1 = nie wiadomo
# -- nigdy "poniżej progu".
cap_of() {   # <pula> -> liczba albo kod 1
    local out
    out="$(zpool list -H -o capacity "$1" 2>/dev/null)" || return 1
    out="${out%\%}"; out="${out// /}"
    case "$out" in ''|*[!0-9]*) return 1 ;; esac
    [ "${#out}" -le 3 ] && [ "$out" -le 100 ] || return 1
    printf '%s' "$out"
}
# REV-20261021-157 F2: bez katalogu roboczego nie ma decyzji -- kod 1 i alert (pełny albo
# tylko do odczytu TMPDIR to właśnie chwila, w której bezpiecznik jest potrzebny).
WORK="$(mktemp -d 2>/dev/null)" || {
    say "nie da się utworzyć katalogu tymczasowego (TMPDIR=${TMPDIR:-/tmp}) -- nic nie robię"
    [ "$PLAN" -eq 1 ] || alert "$HOST: bezpiecznik NIE działa -- katalog tymczasowy" "Bezpiecznik nie wystartował: mktemp -d zawiódł (TMPDIR=${TMPDIR:-/tmp}, pełny albo tylko do odczytu?). Żadna pula nie jest pilnowana; nic nie zostało usunięte."
    exit 1
}
trap 'rm -rf "$WORK"' EXIT

# ---- 1. Własność i źródła transferów z configów hosta (renderowanych przez gen-cron) --
# Wynik (TAB): OWN ds rec wzorzec | SRC ds rec | BAD powód. Tokeny w cudzysłowach
# czytane wprost (bez eval); polecenie kończy się na przekierowaniu albo ';'.
# BAD dotyczy tylko linii transferu: niezrozumiana linia retencji tylko NIE daje
# własności (mniej usuwania), a niezrozumiana linia transferu mogłaby ukryć bazę.
#
# ŹRÓDŁO ZAUFANIA (REV-20261021-158 F2): NIE crontaby. Znacznik "# BEGIN zfs-backup-managed"
# w crontabie dowolnego konta niczego nie dowodzi -- każde konto pisze swój crontab. Linie
# są renderowane tutaj, jako root, przez gen-cron.sh z configów hosta
# ($CONFDIR/jobs.<host>.conf i jobs.<host>.<konto>.conf) -- tych samych, z których deploy
# i zfs-backup instalują cron. Config, jego katalog i gen-cron.sh muszą należeć do roota i
# nie być zapisywalne dla grupy ani innych; inaczej nic nie usuwam (kod 1, alert).
trusted_path() {   # <ścieżka> -> 0, gdy plik i jego katalog należą do roota i nie są zapisywalne przez g/o
    local x st
    for x in "$1" "$(dirname "$1")"; do
        st="$(stat -c '%u %a' "$x" 2>/dev/null)" || return 1
        set -- $st
        [ "$1" = "$TRUSTUID" ] || return 1
        [ $(( 8#$2 & 8#022 )) -eq 0 ] || return 1
    done
    return 0
}
render_managed() {   # -> $WORK/managed; przy --compare każdy config osobno, od razu porównany
    [ -d "$CONFDIR" ] && [ -r "$CONFDIR" ] && [ -x "$CONFDIR" ] || { echo "nie da się czytać $CONFDIR"; return 1; }
    trusted_path "$GENCRON" || { echo "nie ufam $GENCRON (właściciel inny niż root albo zapisywalny dla grupy/innych)"; return 1; }
    # gen-cron.sh dołącza lib-cron.sh (source) -- jako root, więc ten plik też musi być zaufany.
    trusted_path "$(dirname "$GENCRON")/lib-cron.sh" || { echo "nie ufam $(dirname "$GENCRON")/lib-cron.sh (właściciel inny niż root albo zapisywalny dla grupy/innych)"; return 1; }
    local c n=0 opt=()
    : > "$WORK/managed"
    for c in "$CONFDIR/jobs.$CONFHOST.conf" "$CONFDIR/jobs.$CONFHOST".*.conf; do
        [ -e "$c" ] || continue
        [ "$COMPARE" -eq 1 ] && { : > "$WORK/managed"; : > "$WORK/list"; opt=("--job-list=$WORK/list"); }
        trusted_path "$c" || { echo "nie ufam $c (właściciel inny niż root albo zapisywalny dla grupy/innych)"; return 1; }
        # --replica-full (#Z20261222-2): linia repliki ponad limit crona jest inaczej skracana do
        # "run-replicas --name=X --inner", bez silnika -- i transferu nie widać.
        if ! bash "$GENCRON" -c "$c" --replica-full "${opt[@]+"${opt[@]}"}" >>"$WORK/managed" 2> "$WORK/gc.err"; then
            # Config bez żadnej reguły to nie błąd -- po prostu nic z niego nie wynika.
            grep -q 'no send/prune/monitor rules resolved' "$WORK/gc.err" \
                || { echo "gen-cron $c: $(head -1 "$WORK/gc.err")"; return 1; }
        fi
        n=$((n + 1))
        if [ "$COMPARE" -eq 1 ]; then
            managed_facts && joblist_compare "$c" "$WORK/facts" "$WORK/list" capacity || CMPRC=3
        fi
    done
    [ "$n" -gt 0 ] || { echo "brak configu $CONFDIR/jobs.$CONFHOST.conf ani jobs.$CONFHOST.<konto>.conf"; return 1; }
}
read_managed() { render_managed && managed_facts && peer_facts; }
managed_facts() {   # $WORK/managed -> $WORK/facts
    awk -F'\n' '
    function tok(s,    i, c, t, out, n) {   # -> T[1..n], zwraca n; -1 = nie umiem
        n = 0; i = 1
        while (i <= length(s)) {
            c = substr(s, i, 1)
            if (c == " " || c == "\t") { i++; continue }
            if (c == "\"") {
                t = ""; i++
                while (i <= length(s) && substr(s, i, 1) != "\"") {
                    # jak sh w cudzysłowie: \ znosi znaczenie tylko \ " $ i odwrotnego apostrofu
                    # (gen-cron flags_sh pisze tak -X "^tank/a\$"), przed innym znakiem zostaje
                    if (substr(s, i, 1) == "\\" && index("\\\"$`", substr(s, i + 1, 1)) && i < length(s)) i++
                    if (substr(s, i, 1) < " ") return -1
                    t = t substr(s, i, 1); i++
                }
                if (i > length(s)) return -1
                i++; T[++n] = t; continue
            }
            t = ""
            while (i <= length(s) && substr(s, i, 1) != " " && substr(s, i, 1) != "\t") { t = t substr(s, i, 1); i++ }
            if (t ~ /^(2>|>|;|\||&)/) break
            if (t ~ /["\\]/) return -1
            for (j = 1; j <= length(t); j++) if (substr(t, j, 1) < " ") return -1   # znaki sterujące -- nie dane                   # dane, nie powłoka: $ i ^ w -X zostają
            T[++n] = t
        }
        return n
    }
    function emit_list(kind, list, rec, pat, dst,    a, m, k) {
        m = split(list, a, ",")
        for (k = 1; k <= m; k++) {
            if (a[k] == "" || (a[k] ~ /:/ && !loc)) continue   # zdalny -- nie nasz lokalnie
            if (kind == "OWN") print "OWN\t" a[k] "\t" rec "\t" pat
            else print "SRC\t" a[k] "\t" rec "\t" dst
        }
    }
    # Źródła linii repliki z kilkoma źródłami (gen-cron emit_replicas):
    #   for s in "a" "b"; do .../snapget.sh ... "$s" "cel"
    # -> lista po przecinku; "" = nie umiem odczytać (wołający daje BAD).
    function loop_sources(before,    q, r, seg, m, j, out) {
        q = 0; seg = before
        while ((r = index(seg, "for s in ")) > 0) { q = 1; seg = substr(seg, r + 9) }
        if (!q || (r = index(seg, "; do ")) == 0) return ""
        m = tok(substr(seg, 1, r - 1)); if (m < 1) return ""
        out = ""
        for (j = 1; j <= m; j++) {
            if (T[j] == "" || T[j] ~ /[,$]/) return ""
            out = out (j > 1 ? "," : "") T[j]
        }
        return out
    }
    # GUID-y dysków repliki z linii attach (media_guids): "" = brak listy, "?" = nieczytelna.
    function line_guids(s,    r, g) {
        if ((r = index(s, "/zfs-media-gate.sh attach ")) == 0) return ""
        s = substr(s, r); if ((r = index(s, ";")) > 0) s = substr(s, 1, r - 1)
        if ((r = index(s, " --guids ")) == 0) return ""
        g = substr(s, r + 9); sub(/ .*/, "", g)
        return (g ~ /^[0-9,]*[0-9][0-9,]*$/) ? g : "?"
    }
    {
        line = $0; loc = 0
        # Linia z silnikiem jest transferem, także gdy po kopii przycina nośnik (keep/vacuum:
        # delsnaps.sh -A na celu, #Z20261222-2) -- własności nie daje.
        if (index(line, "/snapsend.sh ") == 0 && index(line, "/snapget.sh ") == 0 && (p = index(line, "/delsnaps.sh ")) > 0) {
            n = tok(substr(line, p + 13)); if (n < 0) next
            rec = 0; skip = 0; i = 1
            while (i <= n && T[i] ~ /^-/) {
                o = T[i]
                if (o == "-R" || o == "--recursive") rec = 1
                else if (o == "-B" || o == "-n") skip = 1
                else if (o == "-F" || o == "-G" || o == "-v" || o == "--verbose") { }
                else if (o ~ /^-[pkcKOPL]$/) i++
                else if (o ~ /^-[pkcKOPL]./) { }
                else { skip = 1; break }                     # nie rozumiem -- bez własności
                i++
            }
            if (skip || i + 1 > n) next
            ds = T[i]; m = split(T[i + 1], pp, ",")
            for (k = 1; k <= m; k++) if (pp[k] != "") emit_list("OWN", ds, rec, pp[k], "")
            next
        }
        eng = ""
        if ((p = index(line, "/snapsend.sh ")) > 0) { eng = "send"; rest = substr(line, p + 13) }
        else if ((p = index(line, "/snapget.sh ")) > 0) { eng = "get"; rest = substr(line, p + 12) }
        if (eng == "") {
            if (line ~ /\/zfs-backup\.sh run-replicas --name=/) print "BAD\tlinia repliki bez polecenia silnika (run-replicas)"
            next
        }
        gds = line_guids(line)
        if (gds == "?") { print "BAD\tnieczytelna lista dysków (--guids) w linii repliki"; next }
        before = substr(line, 1, p)
        n = tok(rest); if (n < 0) { print "BAD\tlinia transferu z nieczytelnymi cudzysłowami"; next }
        argopts = (eng == "send") ? "mlvjpkqToxcbXKOLE" : "mlvjpkTqQoxcbXKOLE"
        known = (eng == "send") ? "mezZgNlvrRtniHjuUfwVpkAqToxcbFXSKOLE" : "mezZgNlvrRtniHjuUfwVpkATqQoxcbFMXSKOLEs"
        rec = 0; atomic = 0; sonly = 0; id = ""; i = 1; bad = 0
        while (i <= n && T[i] ~ /^-./) {
            if (T[i] ~ /^--/) {                              # długie opcje silnika (tylko --x=wartość)
                if (T[i] == "--recursive=atomic") { rec = 1; atomic = 1 }
                else if (T[i] == "--recursive=flat") rec = 1
                else if (T[i] !~ /^--(recursive=no|source-keep=[0-9]+|first-copy=(newest|second-oldest))$/) { bad = 1; break }
                i++; continue
            }
            o = substr(T[i], 2); j = 1
            while (j <= length(o)) {
                c = substr(o, j, 1)
                if (index(known, c) == 0) { bad = 1; break }
                if (c == "R") rec = 1
                if (c == "r") { rec = 1; atomic = 1 }
                if (c == "s") sonly = 1
                if (index(argopts, c) > 0) {
                    if (j < length(o)) v = substr(o, j + 1); else { i++; v = T[i] }
                    if (c == "j") id = v
                    break
                }
                j++
            }
            if (bad) break
            i++
        }
        if (bad) { print "BAD\tnieznana opcja w linii " eng; next }
        if (i > n) { print "BAD\tlinia " eng " bez argumentów"; next }
        src = T[i]; dst = (i + 1 <= n) ? T[i + 1] : ""
        # ":ds" to zapis silnika dla źródła lokalnego, którego nazwa może zawierać ":" (REV-20261112-194)
        if (eng == "get" && src ~ /^:/) { loc = 1; src = substr(src, 2) }
        if (eng == "get" && ((src ~ /:/ && !loc) || sonly)) next   # pull albo same migawki: źródło nie tutaj
        if (dst == "") next                                  # same migawki: nic nie jest wysyłane
        # tok() zapisuje T[], więc pętla jest czytana dopiero, gdy src i dst są już wzięte.
        if (src == "$s") src = loop_sources(before)
        if (src == "" || src ~ /[$]/) { print "BAD\tnieczytelne źródła w linii transferu"; next }
        emit_list("SRC", src, rec, "", dst "\t" id "\t" atomic "\t" gds)
    }' "$WORK/managed" > "$WORK/facts" || { echo "błąd analizy linii crona"; return 1; }
}
peer_facts() {
    # Źródło PULL dla zdalnego kolektora nie ma tu linii transferu (kolektor ciągnie i
    # sam prunuje źródło przez ssh), ale ma trwały zapis udostępnienia: zakres peera
    # z --commit-scope. Każdy peer to co najmniej jeden cel z własną zakładką #tgt-.
    local sc
    for sc in "$PEERDIR"/*.scope; do
        [ -e "$sc" ] || continue
        [ -r "$sc" ] || { echo "nie da się czytać $sc"; return 1; }
        trusted_path "$sc" || { echo "nie ufam $sc (właściciel inny niż root albo zapisywalny dla grupy/innych)"; return 1; }
        awk -v peer="$(basename "$sc" .scope)" '
            /^\[dataset:.*\]$/ { if (ds != "") print "SRC\t" ds "\t" ch "\tpeer:" peer "\t\t0"; ds = $0; sub(/^\[dataset:/, "", ds); sub(/\]$/, "", ds); ch = 0; next }
            /^[ \t]*include_children[ \t]*=[ \t]*yes/ { ch = 1 }
            END { if (ds != "") print "SRC\t" ds "\t" ch "\tpeer:" peer "\t\t0" }' "$sc" >> "$WORK/facts" \
            || { echo "błąd odczytu $sc"; return 1; }
    done
    return 0
}

# ---- 2. Kandydaci w puli -----------------------------------------------------------
# Wynik: "C<TAB>ranga<TAB>creation<TAB>nazwa" i "B<TAB>dataset<TAB>powód" (zablokowane).
# Kod 1 = odczyt puli nie wyszedł w całości -- wtedy nic.
candidates() {   # <pula>
    local pool="$1" to=""
    command -v timeout >/dev/null 2>&1 && to="timeout ${ZFS_GUARD_TIMEOUT:-600}"
    $to zfs list -H -p -t snapshot -o name,creation,userrefs,guid -r "$pool" > "$WORK/snaps" 2> "$WORK/snaps.err" \
        || { echo "zfs list migawek puli $pool: $(head -1 "$WORK/snaps.err")"; return 1; }
    $to zfs list -H -p -t bookmark -o name,guid,creation -r "$pool" > "$WORK/marks" 2> "$WORK/marks.err" \
        || { echo "zfs list zakładek puli $pool: $(head -1 "$WORK/marks.err")"; return 1; }
    # NAZWY ZAKŁADEK liczone TUTAJ, w bashu (REV-20261021-158 F1): cel i -j z linii crona
    # idą do md5sum jako BAJTY na wejściu (printf '%s\0%s' z argumentami), nigdy jako
    # fragment polecenia powłoki -- awk niczego nie uruchamia. Jak lib-zfs-snap.sh
    # bookmark_target_tag: tgt- + 8 znaków md5(<cel lądowania>\0<-j>). Cel lądowania jak w
    # silnikach: host:baza -> baza/ds; gołe user@host (lustro) -> ds; lokalny dst -> dst/ds.
    # Wynik: "ds<TAB>nr linii SRC<TAB>tgt-xxxxxxxx".
    cut -f1 "$WORK/snaps" | sed 's/@.*//' | sort -u > "$WORK/dslist"
    : > "$WORK/tags"
    local k=0 kind root rec dst id at gds ds L
    # Separator \037, nie tabulator: `read` skleja kolejne tabulatory (biały znak IFS), więc
    # puste -j przesuwałoby pola i liczyło md5 z cudzej wartości.
    while IFS=$'\037' read -r kind root rec dst id at gds; do   # gds (dyski) czyta awk niżej
        [ "$kind" = SRC ] || continue
        k=$((k + 1))
        case "$dst" in peer:*) continue ;; esac
        [ "$at" = 1 ] && continue
        while IFS= read -r ds; do
            [ "$ds" = "$root" ] || { [ "$rec" = 1 ] && [ "${ds#"$root"/}" != "$ds" ]; } || continue
            case "$dst" in
                *:*) L="${dst#*:}"; [ -n "$L" ] && L="$L/$ds" || L="$ds" ;;
                *@*) L="$ds" ;;
                *)   L="$dst/$ds" ;;
            esac
            printf '%s\t%s\t%s\n' "$ds" "$k" "tgt-$(printf '%s\0%s' "$L" "$id" | md5sum | cut -c1-8)" >> "$WORK/tags"
        done < "$WORK/dslist"
    done < <(tr '\t' '\037' < "$WORK/facts")
    awk -F'\t' -v keep="$KEEP" -v facts="$WORK/facts" -v marks="$WORK/marks" -v tags="$WORK/tags" '
        function under(ds, root, rec) { return ds == root || (rec && index(ds, root "/") == 1) }
        function rank(p) { return p ~ /hourly/ ? 1 : p ~ /daily/ ? 2 : p ~ /weekly/ ? 3 : p ~ /monthly/ ? 4 : p ~ /yearly|annual/ ? 5 : 9 }
        BEGIN {
            while ((getline l < tags) > 0) { split(l, f, "\t"); TG[f[1], f[2]] = f[3] }
            while ((getline l < facts) > 0) {
                split(l, f, "\t")
                if (f[1] == "OWN") { no++; ORoot[no] = f[2]; ORec[no] = f[3]; OPat[no] = f[4] }
                else if (f[1] == "SRC") { ns++; SRoot[ns] = f[2]; SRec[ns] = f[3]; SDst[ns] = f[4]; SId[ns] = f[5]; SAt[ns] = f[6]; SGd[ns] = f[7] }
            }
            while ((getline l < marks) > 0) {
                nf = split(l, f, "\t")
                if (nf != 3 || f[1] !~ /#/ || f[2] !~ /^[0-9]+$/ || f[3] !~ /^[0-9]+$/) { print "E\tzły wiersz zakładki: " l; bad = 1; continue }
                d = f[1]; sub(/#.*/, "", d); m = f[1]; sub(/^[^#]*#/, "", m)
                # #Z20261222-1: kotwica dysku wymiennego to med-<GUID puli>-<tag>, jedna na dysk;
                # cel zna tylko tag, więc liczy się najstarsza z kotwic jego dysków (MED).
                if (m ~ /^tgt-/ || m ~ /^med-[0-9]+-/) {
                    MK[d]++; MG[d, f[2]] = 1; MC[d, m] = f[3]
                    if (!(d in MOLD) || f[3] + 0 < MOLD[d] + 0) MOLD[d] = f[3]
                }
                if (m ~ /^med-[0-9]+-[0-9a-f]+$/) {
                    t8 = m; sub(/^med-[0-9]+-/, "", t8)
                    if (!((d, t8) in MED) || f[3] + 0 < MED[d, t8] + 0) MED[d, t8] = f[3]
                }
            }
        }
        # Dla datasetu ds: 0 = nie źródło; 1 = źródło, FLOOR[ds] ustawione; 2 = zablokowany (BL).
        function source_state(ds,    k, need, t, fl, ng, gi, G, md, miss) {
            if (ds in SST) return SST[ds]
            need = 0; fl = ""
            for (k = 1; k <= ns; k++) {
                if (!under(ds, SRoot[k], SRec[k])) continue
                need = 1
                if (SAt[k] == 1) { BL[ds] = "transfer atomowy (-r) -- silnik nie zapisuje zakładki, baza nieznana"; return SST[ds] = 2 }
                if (SDst[k] ~ /^peer:/) {
                    if (!(ds in MOLD)) { BL[ds] = "udostępniony peerowi " substr(SDst[k], 6) " bez zakładki #tgt- -- baza nieznana"; return SST[ds] = 2 }
                    t = MOLD[ds]
                } else {
                    if (!((ds, k) in TG)) { BL[ds] = "nazwa zakładki dla celu " SDst[k] " nie wyliczona -- baza nieznana"; return SST[ds] = 2 }
                    tg = TG[ds, k]; t8 = substr(tg, 5); t = ""
                    if ((ds, tg) in MC) t = MC[ds, tg]
                    if (SGd[k] != "") {
                        # #Z20261222-2: replika z listą dysków (media_guids) -- KAŻDY dysk jest celem i
                        # musi mieć swoją kotwicę. Stara wspólna #tgt- nie mówi, którego dysku jest:
                        # obniża podłogę, ale żadnego dysku nie zastępuje.
                        ng = split(SGd[k], G, ","); miss = ""
                        for (gi = 1; gi <= ng; gi++) {
                            if (G[gi] == "") continue
                            md = "med-" G[gi] "-" t8
                            if (!((ds, md) in MC)) { miss = miss (miss == "" ? "" : ", ") G[gi]; continue }
                            if (t == "" || MC[ds, md] + 0 < t + 0) t = MC[ds, md]
                        }
                        if (miss != "") { BL[ds] = "dysk " miss " repliki " SDst[k] " nie ma zakładki #med-<GUID>-" t8 " -- jego baza nieznana (włóż dysk i zrób kopię albo wycofaj go z repliki)"; return SST[ds] = 2 }
                    } else if ((ds, t8) in MED && (t == "" || MED[ds, t8] + 0 < t + 0)) t = MED[ds, t8]
                    if (t == "") { BL[ds] = "brak zakładki #" tg " (ani #med-*-" t8 ") dla celu " SDst[k] " -- baza nieznana"; return SST[ds] = 2 }
                }
                if (fl == "" || t + 0 < fl + 0) fl = t
            }
            if (!need) return SST[ds] = 0
            FLOOR[ds] = fl
            return SST[ds] = 1
        }
        {
            if (NF != 4 || $1 !~ /@/ || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ || $4 !~ /^[0-9]+$/) { print "E\tzły wiersz migawki: " $0; bad = 1; next }
            ns_++; N[ns_] = $1; CR[ns_] = $2; REF[ns_] = $3; GU[ns_] = $4
            ds = $1; sub(/@.*/, "", ds); DS[ns_] = ds
            if (!(ds in HEAD) || $2 + 0 > CR[HEAD[ds]] + 0) HEAD[ds] = ns_
        }
        END {
            if (bad) exit 3
            for (x = 1; x <= ns_; x++) {
                ds = DS[x]; s = N[x]; sub(/^[^@]*@/, "", s)
                # Rodziny zastrzeżone Proxmoxa (REV-20261021-158 F2.3): nigdy, niezależnie od
                # tego, jaki wzorzec pozornie je obejmuje -- pvesr, migracja, vzdump.
                if (s ~ /^(__replicate_|__migration__|vzdump)/) continue
                best = ""
                for (k = 1; k <= no; k++)
                    if (under(ds, ORoot[k], ORec[k]) && index(s, OPat[k]) == 1 && length(OPat[k]) > length(best)) best = OPat[k]
                if (best == "") continue                       # nie nasza
                if (REF[x] + 0 > 0) continue                   # pod hold
                # Najnowsza w datasecie i baza transferu LICZĄ SIĘ do N najnowszych
                # rodziny, ale nigdy nie trafiają na listę (PROT).
                if (HEAD[ds] == x) PROT[x] = 1
                # Źródło transferu: każdy cel musi mieć SWOJĄ zakładkę (dokładna nazwa;
                # u peera -- jakakolwiek #tgt-), inaczej dataset zablokowany. Chronione
                # wszystko od najstarszej z tych zakładek w górę: gdy ostatnie odświeżenie
                # zakładki zawiodło, baza jest nowsza od niej -- i dalej chroniona.
                st = source_state(ds)
                if (st == 2) continue
                if (st == 1 && CR[x] + 0 >= FLOOR[ds] + 0) PROT[x] = 1
                if ((ds, GU[x]) in MG) PROT[x] = 1             # każda zakładka #tgt-/#med- chroni swoją migawkę
                k2 = ds SUBSEP best; cnt[k2]++; I[k2, cnt[k2]] = x; R[k2] = rank(best)
            }
            for (ds in BL) print "B\t" ds "\t" BL[ds]
            for (k2 in cnt) {
                m = cnt[k2]
                for (i = 1; i <= m; i++) o[i] = I[k2, i]
                for (i = 2; i <= m; i++) { j = i; while (j > 1 && CR[o[j-1]] + 0 > CR[o[j]] + 0) { t = o[j]; o[j] = o[j-1]; o[j-1] = t; j-- } }
                for (i = 1; i <= m - keep; i++) if (!(o[i] in PROT)) print "C\t" R[k2] "\t" CR[o[i]] "\t" N[o[i]]
            }
        }' "$WORK/snaps" > "$WORK/cand" || { grep '^E' "$WORK/cand" | head -1 | cut -f2; [ -s "$WORK/cand" ] || echo "błąd analizy migawek puli $pool"; return 1; }
    return 0
}

# A9, krok 1a: lista zadań (gen-cron.sh --job-list) obok odczytu linii, z tego samego renderu.
# Tylko do wglądu: strażnik dalej decyduje z linii. Kod 0 zgodne, 3 różnice, 1 nie dało się odczytać.
if [ "$COMPARE" -eq 1 ]; then
    _jl="$(dirname "$GENCRON")/lib-joblist.sh"
    trusted_path "$_jl" || { echo "nie ufam $_jl (nie ma go, właściciel inny niż root albo zapisywalny dla grupy/innych)"; exit 1; }
    . "$_jl"
    CMPRC=0
    render_managed || exit 1
    exit "$CMPRC"
fi

rc=0
facts_err=""
facts_err="$(read_managed)" || facts_err="${facts_err:-błąd odczytu configów}"
if [ -z "$facts_err" ] && grep -q '^BAD' "$WORK/facts"; then facts_err="$(grep '^BAD' "$WORK/facts" | head -1 | cut -f2)"; fi
if [ -z "$facts_err" ] && ! grep -q '^OWN' "$WORK/facts"; then facts_err="brak lokalnych linii retencji z jawnym wzorcem -- nie wiem, które migawki są nasze"; fi

# Wykrycie pul (REV-20261021-156 F2): błąd `zpool list` = nic nie usuwam, kod 1 i alert
# (w --plan bez alertu). Pusta lista przy kodzie 0 to host bez pul ZFS -- nie ma czego
# pilnować: kod 0, wpis w dzienniku, bez alertu.
if ! pools="$(zpool list -H -o name 2>/dev/null)"; then
    say "zpool list nie działa -- nie wiem, jakie są pule; nic nie usuwam"
    [ "$PLAN" -eq 1 ] || alert "$HOST: bezpiecznik NIE działa -- zpool list zawodzi" "Bezpiecznik nie mógł ustalić listy pul (zpool list -H -o name zakończył się błędem). Żadna pula nie jest pilnowana; nic nie zostało usunięte."
    exit 1
fi
if [ -z "$pools" ]; then
    say "brak pul ZFS na tym hoście -- nie ma czego pilnować"
    [ "$PLAN" -eq 1 ] && echo "Brak pul ZFS na tym hoście."
    exit 0
fi
for pool in $pools; do
    # Nieczytelna zajętość (REV-20261021-156 F1): ta pula nie jest oceniana i nic z niej
    # nie znika; bieg kończy się kodem 1, alert (w --plan tylko wpis). Inne pule dalej.
    if ! cap="$(cap_of "$pool")"; then
        rc=1
        if [ "$PLAN" -eq 1 ]; then echo "Pula $pool: NIE da się odczytać zajętości -- nic nie usunie"; continue; fi
        say "pula $pool: nie da się odczytać zajętości -- nic w niej nie usuwam"
        alert "$HOST: bezpiecznik nie widzi puli $pool" "Nie da się odczytać zajętości puli $pool (zpool list -H -o capacity zawiódł albo zwrócił nie-liczbę). Ta pula nie jest pilnowana przez bezpiecznik; nic w niej nie zostało usunięte."
        continue
    fi
    if [ "$PLAN" -eq 0 ] && [ "$cap" -lt "$AT" ]; then continue; fi
    [ "$PLAN" -eq 1 ] && echo "Pula $pool: zajętość ${cap}%, bezpiecznik ${GUARD} (czyści od ${AT}% do ${TARGET}%, zostaje ${KEEP} najnowszych w rodzinie)"
    err="$facts_err"
    [ -z "$err" ] && { err="$(candidates "$pool")" || { err="${err:-odczyt puli nie wyszedł}"; }; }
    if [ -n "$err" ]; then
        rc=1
        if [ "$PLAN" -eq 1 ]; then echo "  NIC nie usunie: $err"; continue; fi
        say "pula $pool ${cap}% >= ${AT}% -- NIC nie usuwam: $err"
        alert "$HOST: bezpiecznik NIE zadziałał na puli $pool (${cap}%)" "Pula $pool: ${cap}% (próg ${AT}%). Bezpiecznik nic nie usunął, bo nie mógł bezpiecznie ustalić, co wolno usunąć:
$err
Potrzebna decyzja człowieka."
        continue
    fi
    list="$(grep '^C' "$WORK/cand" | sort -t "$(printf '\t')" -k2,2n -k3,3n | cut -f4)"
    blocked="$(grep '^B' "$WORK/cand" | cut -f2,3 | sed 's/\t/: /')"
    if [ "$PLAN" -eq 1 ]; then
        [ -n "$blocked" ] && printf '  zablokowane (bazy transferu nieznane):\n%s\n' "$(printf '%s\n' "$blocked" | sed 's/^/    /')"
        if [ -z "$list" ]; then echo "  nic do usunięcia (tylko najnowsze, bazy transferu, migawki pod hold albo nie nasze)"; continue; fi
        echo "  usuwałby w tej kolejności, aż zajętość spadnie poniżej ${TARGET}%:"
        printf '%s\n' "$list" | head -40 | sed 's/^/    /'
        [ "$(printf '%s\n' "$list" | grep -c .)" -gt 40 ] && echo "    ... razem $(printf '%s\n' "$list" | grep -c .)"
        continue
    fi
    say "pula $pool ${cap}% >= ${AT}% -- czyszczę do ${TARGET}%"
    gone=""; n=0
    while IFS= read -r s; do
        [ -n "$s" ] || continue
        if zfs destroy "$s" 2>/dev/null; then
            n=$((n + 1)); gone="$gone
  $s"
            say "usunięta $s"
        else
            say "nie dało się usunąć $s (pomijam)"
            continue
        fi
        # TWARDY STOP (REV-20261021-155 F2): bez udanego zpool sync i czytelnej zajętości
        # nie wiadomo, czy następne nieodwracalne usunięcie jest potrzebne. Koniec biegu
        # -- żadnego kolejnego zfs destroy, także na innych pulach; to, co już usunięte,
        # idzie w alercie.
        stop=""
        if ! zpool sync "$pool" 2>/dev/null; then stop="zpool sync $pool zawiódł"
        else
            cap="$(cap_of "$pool")"
            case "$cap" in ''|*[!0-9]*) stop="zajętość puli $pool po usunięciu nieczytelna ('$cap')" ;; esac
        fi
        if [ -n "$stop" ]; then
            say "STOP: $stop -- usunięto migawek: $n, dalej nic nie usuwam"
            alert "$HOST: bezpiecznik ZATRZYMANY na puli $pool" "Bezpiecznik przerwał czyszczenie puli $pool: $stop. Bez pomiaru nie wolno usuwać dalej.
Usunięte do tej chwili:$gone"
            exit 1
        fi
        [ "$cap" -lt "$TARGET" ] && break
    done <<EOF
$list
EOF
    if [ "$cap" -lt "$TARGET" ] 2>/dev/null; then
        say "pula $pool teraz ${cap}% -- usunięto migawek: $n"
        alert "$HOST: bezpiecznik wyczyścił pulę $pool (${cap}%)" "Pula $pool przekroczyła ${AT}%. Bezpiecznik usunął najstarsze migawki (sztuk: $n) (od najdrobniejszego szczebla; najnowsze, bazy transferu i ${KEEP} najnowsze w każdej rodzinie zostały) i zajętość spadła do ${cap}%.
Usunięte:$gone"
    else
        rc=1
        say "pula $pool dalej ${cap}% -- usunięto migawek: $n, więcej bezpiecznie się nie da"
        alert "$HOST: bezpiecznik NIE zwolnił puli $pool (${cap}%)" "Pula $pool: ${cap}% (próg ${AT}%, cel ${TARGET}%). Usunięto migawek: $n; zostały tylko najnowsze, bazy transferu, ${KEEP} w rodzinie, migawki pod hold i nie nasze (np. __replicate_, vzdump, ręczne, rodziny bez jawnego wzorca w retencji).${blocked:+
Zablokowane datasety (bazy transferu nieznane):
$blocked}
Potrzebna decyzja człowieka: więcej miejsca, krótsza retencja albo usunięcie danych.
Usunięte:${gone:- nic}"
    fi
done
exit "$rc"
