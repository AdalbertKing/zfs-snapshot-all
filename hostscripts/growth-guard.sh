#!/bin/bash
# growth-guard.sh -- STRAŻNIK PODEJRZANEGO PRZYROSTU (U50, właściciel 2026-10-21; ustalenia
# 2026-10-15: "ransomware szyfruje, my widzimy po kaskadowym przyroście", "ostrożnie").
#
# TYLKO ALARM: nic nie kasuje, nic nie wstrzymuje. Dla każdego naszego datasetu ocenia KAŻDY
# przyrost (para kolejnych migawek, wszystkie rodziny razem), którego jeszcze nie ocenił --
# w godzinę mogą powstać dwie migawki (godzinowa i dobowa), na kolektor przychodzą paczką --
# względem normy tego datasetu sprzed tej pary:
#   L = `zfs send -nP -i @a ds@b`  (rozmiar logiczny przyrostu, z metadanych),
#   C = `zfs send -nPc -i @a ds@b` (te same bloki tak, jak leżą na dysku -- skompresowane);
#   L/C = kompresowalność samego przyrostu (zmierzone na pve10: tekst 1,22, dane losowe 1,00).
# ALARM, gdy jednocześnie: tempo L/czas >= factor x mediana tempa z ostatnich `days` dni
# (co najmniej 3 przyrosty historii -- inaczej brak normy); L >= min_mib; L/C <= max_ratio_pct/100.
# Konwersja baz (duży, ale kompresowalny przyrost) nie alarmuje; szyfrowanie plików -- tak.
#
# „Nasze” datasety: linie delsnaps.sh z configów hosta wyrenderowanych przez gen-cron.sh; zdalny
# wpis (relacja „tylko migawki na źródle”, U172) liczony przez ssh z opcjami tej linii. Host bez
# configu: nic do pilnowania, kod 0 (U173). Configi hosta wyrenderowane przez gen-cron.sh
# jako root (z -R także dzieci) -- to samo źródło zaufania co capacity-guard.sh
# (REV-20261021-158 F2): NIE crontaby, bo znacznik bloku w crontabie dowolnego konta niczego
# nie dowodzi. Config, jego katalog, gen-cron.sh i lib-cron.sh -- własność roota, bez zapisu dla
# grupy/innych; inaczej nic nie oceniam (kod 1, alert). Na źródle i na kolektorze. Pomijane z
# powodem w --plan: compression=off (każdy przyrost wygląda na niekompresowalny), za mało
# historii. Dysk VM szyfrowany w gościu ma zawsze ~1,00 -- tam zostaje sam skok przyrostu.
# Ocenione pary w $STATE/seen (jeden alarm na parę); pierwszy bieg na datasecie tylko
# zapamiętuje historię i ocenia najnowszą parę. Oszacowania zapamiętane po GUID-ach pary.
# Każdy błąd odczytu (configi, zfs list, zfs send -nP, zła liczba) = kod 1 i alert
# "strażnik nie działa" -- nigdy ciche "w porządku".
# #A5 (właściciel 2026-12-16): para z alarmem na lokalnym zvolu vm-<id>-disk-<n> działającej
# tu VM z Windows -- najpierw znane przyczyny z hostscripts/growth-known.tsv (checkout):
# dziennik zdarzeń gościa przez agenta QEMU w oknie pary. Potwierdzona i przyrost poniżej
# pułapu tej przyczyny = bez maila, linia w logu i w $STATE/known. Każdy inny wynik = alarm
# jak dotąd, z dopiskiem, co sprawdzono. Zvol musi być dyskiem tej VM (pvesm path): replika
# na kolektorze nie jest, więc tam bez sprawdzania; zdalne wpisy (U172) też bez.
#
# Ustawienia [growth] w settings.ini (F10), kolejność env > settings.ini > zfs-alert.conf >
# domyślne (alert-env.sh): alert off|on (ZFS_GROWTH_ALERT, domyślnie off), factor 5
# (2-100), min_mib 1024 (1-10485760), max_ratio_pct 110 (100-200), days 7 (2-60). Zła
# wartość = nic, kod 1, alert z nazwą.
# Użycie: growth-guard.sh [--plan]  -- --plan: wynik dla każdego datasetu, bez alertów
# (działa także przy alert = off).
# cron starts jobs with PATH=/usr/bin:/bin; ZFS before 2.1 has zfs/zpool only in /sbin and /usr/sbin (U18).
for _u18 in /usr/local/sbin /usr/sbin /sbin; do case ":${PATH:-}:" in *":$_u18:"*) ;; *) PATH="${PATH:-/usr/bin:/bin}:$_u18" ;; esac; done; unset _u18; export PATH
set -u
PLAN=0
case "${1:-}" in --plan) PLAN=1 ;; "") ;; *) echo "użycie: growth-guard.sh [--plan]" >&2; exit 2 ;; esac

HERE="$(cd "$(dirname "$0")" && pwd)"
[ -r "$HERE/alert-env.sh" ] && . "$HERE/alert-env.sh"
ALERT="${ZFS_GROWTH_ALERT:-off}"
FACTOR="${ZFS_GROWTH_FACTOR:-5}"
MINMIB="${ZFS_GROWTH_MIN_MIB:-1024}"
MAXR="${ZFS_GROWTH_MAX_RATIO_PCT:-110}"
DAYS="${ZFS_GROWTH_DAYS:-7}"
NOTIFY="${ZFS_NOTIFY_SCRIPT:-/root/scripts/notify-fail.sh}"
CONFDIR="${ZFS_GUARD_CONFDIR:-/etc/zfs-snapshot-all}"
# gen-cron.sh z checkoutu, który instaluje deploy (dowiązanie /usr/local/bin/zfs-backup);
# zapas -- zwykła ścieżka. Zaufanie sprawdza trusted_path przy użyciu.
_zb="$(readlink -f /usr/local/bin/zfs-backup 2>/dev/null)"
GENCRON="${ZFS_GUARD_GENCRON:-${_zb:+$(dirname "$_zb")/gen-cron.sh}}"
[ -n "$GENCRON" ] && [ -e "$GENCRON" ] || GENCRON="${ZFS_GUARD_GENCRON:-/root/scripts/zfs-snapshot-all/gen-cron.sh}"
CONFHOST="${ZFS_GUARD_CONFHOST:-$(hostname -s 2>/dev/null || hostname)}"
TRUSTUID="${ZFS_GUARD_TRUST_UID:-0}"   # właściciel zaufanych plików; suita ustawia swoje uid
STATE="${ZFS_GROWTH_STATE:-/var/lib/zfs-snapshot-all/growth-guard}"
# #A5 (owner 2026-12-16): known causes of false alarms, a file of the checkout (it comes with
# every update; this script itself is a copy in /root/scripts). Data only: read with awk,
# each line names a check from the fixed list in known_check, never a command.
KNOWN="${ZFS_GROWTH_KNOWN:-${_zb:+$(dirname "$_zb")/hostscripts/growth-known.tsv}}"
[ -n "$KNOWN" ] || KNOWN=/root/scripts/zfs-snapshot-all/hostscripts/growth-known.tsv
HOST="$(hostname -s 2>/dev/null || hostname)"

say() { echo "$(date '+%Y-%m-%d %H:%M:%S') growth-guard: $*"; }
alert() {   # <temat> <treść>
    [ "$PLAN" -eq 1 ] && return 0
    if [ -x "$NOTIFY" ]; then "$NOTIFY" "$1" "$2" 2>/dev/null && return 0; fi
    # Fallback without notify-fail.sh: host and site in sender and subject (2026-11-25).
    if command -v alert_mail >/dev/null 2>&1; then
        printf '%s\n' "$2" | alert_mail "[ZFS][WARNING] $(zfs_mail_host): $1" "${ZFS_ALERT_EMAIL:-root}" 2>/dev/null && return 0
    else
        command -v mail >/dev/null 2>&1 && printf '%s\n' "$2" | mail -s "[ZFS][WARNING] $(hostname -f 2>/dev/null || hostname): $1" "${ZFS_ALERT_EMAIL:-root}" 2>/dev/null && return 0
    fi
    say "NIE DAŁO SIĘ wysłać alertu: $1"
    return 1     # alarm pary nie jest zapisany jako oceniony -- następny bieg spróbuje znowu
}
in_range() {   # <wartość> <min> <max>
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "${#1}" -le 9 ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

case "$ALERT" in on|off) ;; *)
    say "alert = '$ALERT' -- dozwolone on albo off; nic nie robię"
    alert "$HOST: strażnik przyrostu -- złe ustawienie alert" "alert = '$ALERT' (ZFS_GROWTH_ALERT / [growth] alert). Dozwolone: on, off."
    exit 1 ;;
esac
if [ "$ALERT" != on ] && [ "$PLAN" -eq 0 ]; then exit 0; fi
bad=""
in_range "$FACTOR" 2 100        || bad="$bad factor='$FACTOR' (2-100)"
in_range "$MINMIB" 1 10485760   || bad="$bad min_mib='$MINMIB' (1-10485760)"
in_range "$MAXR" 100 200        || bad="$bad max_ratio_pct='$MAXR' (100-200)"
in_range "$DAYS" 2 60           || bad="$bad days='$DAYS' (2-60)"
if [ -n "$bad" ]; then
    say "złe ustawienia:$bad -- nic nie robię"
    alert "$HOST: strażnik przyrostu -- złe ustawienia" "Strażnik przyrostu nie sprawdził nic. Złe ustawienia (ZFS_GROWTH_* / [growth] w settings.ini / zfs-alert.conf):$bad"
    exit 1
fi

# Start jak w capacity-guard.sh po REV-20261021-157: pliku blokady nie da się otworzyć albo
# flock zawodzi = strażnik nie działa (kod 1, alert); blokadę trzyma inny bieg = pominięcie
# (kod 0, bez alertu; --plan liczy dalej); nieudane mktemp = kod 1, alert.
LOCKF="${ZFS_GROWTH_LOCK:-/run/lock/zfs-growth-guard.lock}"
start_fail() {   # <powód>
    say "$1 -- strażnik nie startuje"
    alert "$HOST: strażnik przyrostu NIE działa" "Strażnik przyrostu nie wystartował: $1. Żaden dataset nie jest sprawdzany."
    exit 1
}
{ exec 9>"$LOCKF"; } 2>/dev/null || start_fail "nie da się otworzyć pliku blokady $LOCKF"
flock -n -E 75 9 2>/dev/null; lrc=$?
case "$lrc" in
    0) ;;
    75) if [ "$PLAN" -eq 0 ]; then say "inny bieg strażnika trzyma blokadę -- pomijam"; exit 0; fi
        echo "(inny bieg strażnika trwa -- plan liczony bez blokady)" ;;
    *) start_fail "flock $LOCKF zakończył się błędem ($lrc)" ;;
esac
WORK="$(mktemp -d 2>/dev/null)" || start_fail "nie da się utworzyć katalogu tymczasowego (TMPDIR=${TMPDIR:-/tmp})"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$STATE" 2>/dev/null
touch "$STATE/cache" "$STATE/seen" 2>/dev/null || [ "$PLAN" -eq 1 ] || start_fail "nie da się pisać do katalogu stanu $STATE"

errs=""
err() { errs="$errs
$*"; say "BŁĄD: $*"; }

# ---- datasety z lokalnych linii retencji (configi hosta przez gen-cron) -> "ds<TAB>rec" ----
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
roots() {
    [ -d "$CONFDIR" ] && [ -r "$CONFDIR" ] && [ -x "$CONFDIR" ] || { echo "nie da się czytać $CONFDIR" >&2; return 1; }
    local c n=0 cs=()
    for c in "$CONFDIR/jobs.$CONFHOST.conf" "$CONFDIR/jobs.$CONFHOST".*.conf; do [ -e "$c" ] && cs+=("$c"); done
    # U173 (2026-11-09): źródło bez configu (migawki i retencję robi mu kolektor przez ssh)
    # nie ma tu nic do pilnowania -- to nie awaria strażnika. Pilnuje go kolektor (U172).
    [ "${#cs[@]}" -gt 0 ] || return 0
    trusted_path "$GENCRON" || { echo "nie ufam $GENCRON (właściciel inny niż root albo zapisywalny dla grupy/innych)" >&2; return 1; }
    # gen-cron.sh dołącza lib-cron.sh (source) -- jako root, więc ten plik też musi być zaufany.
    trusted_path "$(dirname "$GENCRON")/lib-cron.sh" || { echo "nie ufam $(dirname "$GENCRON")/lib-cron.sh (właściciel inny niż root albo zapisywalny dla grupy/innych)" >&2; return 1; }
    # Najpierw do pliku, POTEM analiza: błąd jednego configu nie może zniknąć w potoku.
    : > "$WORK/managed"
    for c in "${cs[@]}"; do
        trusted_path "$c" || { echo "nie ufam $c (właściciel inny niż root albo zapisywalny dla grupy/innych)" >&2; return 1; }
        if ! bash "$GENCRON" -c "$c" >> "$WORK/managed" 2> "$WORK/gc.err"; then
            # Config bez żadnej reguły to nie błąd -- po prostu nic z niego nie wynika.
            grep -q 'no send/prune/monitor rules resolved' "$WORK/gc.err" \
                || { echo "gen-cron $c: $(head -1 "$WORK/gc.err")" >&2; return 1; }
        fi
    done
    # Wiersz: dataset, -R, konto@host (pusty = lokalny), opcje ssh linii (oddzielone \037),
    # etykieta relacji (-L). U172: zdalny wpis linii retencji (relacja "tylko migawki na
    # źródle": migawki i retencja z kolektora) jest liczony przez ssh z TYMI SAMYMI opcjami,
    # z którymi ta linia łączy się ze źródłem (jak w delsnaps.sh: -K/-O z przodu, potem
    # klucz hosta i port, potem szyfr).
    awk '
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
        (p = index($0, "/delsnaps.sh ")) > 0 {
            n = tok(substr($0, p + 13)); if (n < 0) next
            rec = 0; skip = 0; i = 1; port = 22; kh = ""; key = ""; ci = ""; xo = ""; lbl = ""
            while (i <= n && T[i] ~ /^-/) {
                o = T[i]; v = ""
                if (o ~ /^-[pkcKOPL]$/) { i++; v = T[i]; o = substr(o, 1, 2) }
                else if (o ~ /^-[pkcKOPL]./) { v = substr(o, 3); o = substr(o, 1, 2) }
                if (o == "-R" || o == "--recursive") rec = 1
                else if (o == "-B" || o == "-n") skip = 1
                else if (o == "-p") port = v
                else if (o == "-k") kh = v
                else if (o == "-c") ci = v
                else if (o == "-K") key = v
                else if (o == "-O") xo = xo "\037-o\037" v
                else if (o == "-L") lbl = v
                i++
            }
            if (skip || i > n) next
            so = ""
            if (key != "") so = so "\037-o\037IdentitiesOnly=yes\037-i\037" key
            so = so xo
            if (kh != "") so = so "\037-o\037StrictHostKeyChecking=yes\037-o\037UserKnownHostsFile=" kh
            else so = so "\037-o\037StrictHostKeyChecking=accept-new"
            so = so "\037-p\037" port
            if (ci != "") so = so "\037-c\037" ci
            so = substr(so "\037-o\037BatchMode=yes\037-o\037ConnectTimeout=30", 2)
            m = split(T[i], a, ",")
            for (k = 1; k <= m; k++) {
                if (a[k] == "") continue
                # Jak delsnaps.sh: zdalny tylko wtedy, gdy przed pierwszym ":" nie ma "/".
                c = index(a[k], ":")
                if (c == 0 || index(substr(a[k], 1, c - 1), "/") > 0) { print a[k] "\t" rec "\t\t\t"; continue }
                uh = substr(a[k], 1, c - 1); if (uh !~ /@/) uh = "root@" uh
                print substr(a[k], c + 1) "\t" rec "\t" uh "\t" so "\t" lbl
            }
        }' "$WORK/managed" | sort -u
}
if ! roots > "$WORK/roots" 2> "$WORK/roots.err"; then
    err "odczyt configów: $(head -1 "$WORK/roots.err")"
fi

# zfs tu albo, gdy UH jest ustawione, na źródle przez ssh z opcjami SSHO (U172). Nazwy ZFS
# nie mają apostrofu, więc każdy argument w apostrofach przechodzi do powłoki źródła dosłownie.
UH=""; SSHO=()
Z() {
    if [ -z "$UH" ]; then zfs "$@"; return; fi
    local c="zfs" a
    for a in "$@"; do c+=" '$a'"; done
    ssh -n "${SSHO[@]}" "$UH" "$c"
}
use_src() {   # <konto@host albo ""> <opcje ssh oddzielone \037>
    UH="$1"; SSHO=()
    [ -n "$UH" ] && IFS=$'\037' read -r -a SSHO <<< "$2"
    return 0
}

# ---- rozwinięcie do datasetów z ich kompresją ----------------------------------------
# Wiersz $WORK/ds: dataset, kompresja, konto@host, opcje ssh, relacja.
: > "$WORK/ds"
while IFS=$'\t' read -r r rec uh so lbl; do
    [ -n "$r" ] || continue
    use_src "$uh" "$so"
    if [ "$rec" = 1 ]; then out="$(Z list -H -o name,compression -t filesystem,volume -r "$r" 2>"$WORK/e")"
    else out="$(Z list -H -o name,compression -t filesystem,volume "$r" 2>"$WORK/e")"; fi
    if [ $? -ne 0 ]; then err "zfs list ${uh:+$uh:}$r: $(head -1 "$WORK/e")"; continue; fi
    printf '%s\n' "$out" | awk -F'\t' -v t="	$uh	$so	$lbl" 'NF { print $0 t }' >> "$WORK/ds"
done < "$WORK/roots"
awk -F'\t' '!s[$1 FS $3]++' "$WORK/ds" > "$WORK/ds1" && mv "$WORK/ds1" "$WORK/ds"

size_of() {   # <-c albo ""> <a> <ds@b> -> bajty albo kod 1
    local o v
    if [ -n "$1" ]; then o="$(Z send -nP "$1" -i "$2" "$3" 2>/dev/null)" || return 1
    else o="$(Z send -nP -i "$2" "$3" 2>/dev/null)" || return 1; fi
    v="$(printf '%s\n' "$o" | awk '$1 == "size" { print $2; exit }')"
    case "$v" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$v"
}

# ---- #A5: known causes, checked for a hot pair only -------------------------------------
# known_check <dataset> <t0> <t1> <L bytes> -> 0 = a cause proved inside the guest within the
# pair (t0..t1) and L under its cap: KC_WHY says which. Else 1 and KC_NOTE says why not (the
# alarm carries it). Only on the host where the VM runs: a local zvol vm-<id>-disk-<n> of a
# running Windows VM; the check reads its event log through the QEMU agent (read only).
# Any failure (no agent, timeout, no answer) proves nothing: the alarm goes out as before.
known_check() {
    local dsn="$1" t0="$2" t1="$3" L="$4" b id st cfg id_ c arg cap why log prov ids ps out n
    KC_WHY=""; KC_NOTE=""
    b="${dsn##*/}"
    [[ "$b" =~ ^vm-([0-9]+)-disk-[0-9]+$ ]] || return 1
    id="${BASH_REMATCH[1]}"
    [ -r "$KNOWN" ] || { KC_NOTE="znane przyczyny nie sprawdzone: brak pliku $KNOWN"; return 1; }
    trusted_path "$KNOWN" || { KC_NOTE="znane przyczyny nie sprawdzone: nie ufam $KNOWN"; return 1; }
    command -v qm >/dev/null 2>&1 || { KC_NOTE="znane przyczyny nie sprawdzone: brak qm"; return 1; }
    st="$(timeout 30 qm status "$id" </dev/null 2>/dev/null)"
    [ "$st" = "status: running" ] || { KC_NOTE="znane przyczyny nie sprawdzone: VM $id nie działa na tym hoście"; return 1; }
    local qc vol own=0
    qc="$(timeout 30 qm config "$id" </dev/null 2>/dev/null)"
    cfg="$(printf '%s\n' "$qc" | awk '$1 == "ostype:" { print $2 }')"
    case "$cfg" in win*) ;; *) KC_NOTE="znane przyczyny nie sprawdzone: VM $id to nie Windows (ostype ${cfg:-?})"; return 1 ;; esac
    # The zvol must BE a disk of that VM, not a namesake: a collector can hold the replica
    # vm-105-disk-0 of a source next to its own, different VM 105, and two storages of one host
    # can each hold a vm-<id>-disk-0 (measured on a lab host). pvesm path names the device.
    while read -r vol; do
        [ "$(timeout 30 pvesm path "$vol" </dev/null 2>/dev/null)" = "/dev/zvol/$dsn" ] && { own=1; break; }
    done < <(printf '%s\n' "$qc" | awk -v b="$b" '$1 ~ /^(scsi|virtio|sata|ide|efidisk|tpmstate|unused)[0-9]+:$/ { v = $2; sub(/,.*/, "", v); if (v ~ ("^[A-Za-z0-9_.-]+:" b "$")) print v }')
    [ "$own" -eq 1 ] || { KC_NOTE="znane przyczyny nie sprawdzone: $dsn to nie dysk VM $id na tym hoście"; return 1; }
    while IFS=$'\t' read -r id_ c arg cap why; do
        case "$id_" in ''|'#'*) continue ;; esac
        if ! [[ "$id_" =~ ^[a-z0-9-]+$ && "$cap" =~ ^[0-9]{1,7}$ && "$c" == win-event \
                && "$arg" =~ ^[A-Za-z0-9\ /_.-]+\|[A-Za-z0-9\ /_.-]+\|[0-9]{1,5}(,[0-9]{1,5})*$ ]]; then
            KC_NOTE="${KC_NOTE:+$KC_NOTE; }zła linia '$id_' w $KNOWN"; continue
        fi
        IFS='|' read -r log prov ids <<< "$arg"
        ps="\$s=[DateTimeOffset]::FromUnixTimeSeconds($t0).LocalDateTime;\$e=[DateTimeOffset]::FromUnixTimeSeconds($t1).LocalDateTime;"
        ps="$ps\$n=@(Get-WinEvent -FilterHashtable @{LogName='$log';ProviderName='$prov';Id=$ids;StartTime=\$s;EndTime=\$e} -ErrorAction SilentlyContinue).Count;Write-Output \"KNOWN=\$n\""
        out="$(timeout 90 qm guest exec "$id" --timeout 60 -- powershell.exe -NoProfile -NonInteractive -Command "$ps" </dev/null 2>&1)"
        n="$(printf '%s\n' "$out" | grep -o 'KNOWN=[0-9]\+' | head -1)"; n="${n#KNOWN=}"
        if [ -z "$n" ]; then
            KC_NOTE="${KC_NOTE:+$KC_NOTE; }$id_: brak odpowiedzi z VM $id ($(printf '%s' "$out" | tr -s '\n\t ' ' ' | cut -c1-80))"; continue
        fi
        if [ "$n" -eq 0 ]; then KC_NOTE="${KC_NOTE:+$KC_NOTE; }$id_: nie ($why)"; continue; fi
        if [ "$L" -gt $((cap * 1048576)) ]; then
            KC_NOTE="${KC_NOTE:+$KC_NOTE; }$id_: TAK ($why, $n zdarzeń), ale przyrost ponad pułap $cap MiB"; continue
        fi
        KC_WHY="$id_ -- $why, VM $id, $n zdarzeń w oknie pary, przyrost poniżej pułapu $cap MiB"
        return 0
    done < "$KNOWN"
    return 1
}

alarms=""; alarm_guids=""; nds=0; asub=""; nrem=0
win=$((DAYS * 86400))
while IFS=$'\t' read -r dsn comp uh so lbl; do
    [ -n "$dsn" ] || continue
    nds=$((nds + 1))
    use_src "$uh" "$so"
    # Nazwa w komunikatach i w stanie: zdalny dataset razem ze źródłem (ta sama nazwa może
    # być i tu, i na źródle).
    ds="${uh:+$uh:}$dsn"
    if [ "$comp" = off ]; then [ "$PLAN" -eq 1 ] && echo "$ds: pominięty -- compression=off (każdy przyrost wyglądałby na niekompresowalny)"; continue; fi
    # logicalreferenced (#52, a third firm's field report 2026-11-27): its change over a pair says whether the
    # increment is NEW data (an install: +832 MiB of 1890 MiB written) or rewritten data
    # (ordinary work, ~0; in-place encryption would be too -- their reading, untested).
    # Measured and SHOWN only; the rule is unchanged. A 4th column the listing may lack
    # (or "-") means "not measured", never 0.
    if ! Z list -H -p -t snapshot -o name,guid,creation,logicalreferenced -s creation -d 1 "$dsn" > "$WORK/s" 2>"$WORK/e"; then
        err "zfs list migawek $ds: $(head -1 "$WORK/e")"; continue
    fi
    if awk -F'\t' 'NF < 3 || NF > 4 || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ || (NF == 4 && $4 !~ /^([0-9]+|-)$/) { bad = 1 } END { exit !bad }' "$WORK/s"; then
        err "zły wiersz migawki w $ds"; continue
    fi
    newest="$(tail -1 "$WORK/s" | cut -f3)"
    [ -n "$newest" ] || { [ "$PLAN" -eq 1 ] && echo "$ds: brak migawek"; continue; }
    awk -F'\t' -v lim=$((newest - win)) '$3 + 0 >= lim' "$WORK/s" > "$WORK/w"
    np=$(( $(grep -c . "$WORK/w") - 1 ))
    if [ "$np" -lt 4 ]; then [ "$PLAN" -eq 1 ] && echo "$ds: brak normy -- $np przyrost(y) w ${DAYS} dniach, potrzeba 4 (3 historii + najnowszy)"; continue; fi
    # Wszystkie pary kolejnych migawek w oknie (wszystkie rodziny razem: godzinowe i dobowe
    # dają pary o różnych odstępach -- stąd tempo, nie sam rozmiar). Plik: koniec, guid
    # końca, L, C, tempo.
    : > "$WORK/p"; failed=0; prev=""
    while IFS=$'\t' read -r n g c lr; do
        if [ -n "$prev" ]; then
            IFS=$'\t' read -r pn pg pc plr <<< "$prev"
            key="$pg-$g"
            hit="$(awk -v k="$key" '$1 == k { print $2 "\t" $3; exit }' "$STATE/cache" 2>/dev/null)"
            if [ -n "$hit" ]; then L="${hit%%$'\t'*}"; C="${hit##*$'\t'}"
            else
                L="$(size_of "" "$pn" "$n")" || { err "zfs send -nP -i $pn $n nie podał rozmiaru"; failed=1; break; }
                C="$(size_of -c "$pn" "$n")" || { err "zfs send -nPc -i $pn $n nie podał rozmiaru"; failed=1; break; }
                [ "$PLAN" -eq 1 ] || printf '%s\t%s\t%s\n' "$key" "$L" "$C" >> "$STATE/cache"
            fi
            dt=$((c - pc)); [ "$dt" -ge 1 ] || dt=1
            dlr=-
            case "$lr$plr" in ''|*[!0-9]*) ;; *) [ -n "$lr" ] && [ -n "$plr" ] && dlr=$((lr - plr)) ;; esac
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$g" "$L" "$C" "$((L / dt))" "$dlr" "$pc" "$c" >> "$WORK/p"
        fi
        prev="$n	$g	$c	$lr"
    done < "$WORK/w"
    [ "$failed" -eq 0 ] || continue
    # KAŻDA para, której strażnik jeszcze nie ocenił (nie tylko najnowsza): w godzinę mogą
    # powstać dwie migawki (godzinowa i dobowa), a na kolektor przychodzą paczką -- skok w
    # parze, która przestała być najnowsza, przepadłby. Pierwszy bieg na datasecie tylko
    # zapamiętuje historię (bez alarmów za skoki sprzed włączenia), ocenia najnowszą.
    init=1; grep -qxF "init	$ds" "$STATE/seen" 2>/dev/null || init=0
    npairs=$(grep -c . "$WORK/p")
    i=0; shown=0
    while IFS=$'\t' read -r bn bg L C rate dlr t0 t1; do
        i=$((i + 1))
        [ "$i" -ge 4 ] || continue                                   # potrzeba 3 par historii
        if [ "$init" -eq 0 ] && [ "$i" -lt "$npairs" ]; then
            [ "$PLAN" -eq 1 ] || printf '%s\n' "$bg" >> "$STATE/seen"; continue
        fi
        grep -qxF "$bg" "$STATE/seen" 2>/dev/null && continue
        med="$(head -n $((i - 1)) "$WORK/p" | cut -f5 | sort -n | awk '{ v[NR] = $1 } END { if (NR % 2) print v[(NR + 1) / 2]; else print int((v[NR / 2] + v[NR / 2 + 1]) / 2) }')"
        if [ "$C" -gt 0 ]; then rpct=$((L * 100 / C)); else rpct=999; fi
        mib=$((L / 1048576))
        ratio="$(awk -v p="$rpct" 'BEGIN { printf "%.2f", p / 100 }')"
        if [ "$med" -gt 0 ]; then times="$(awk -v r="$rate" -v m="$med" 'BEGIN { printf "%.1f", r / m }')"; else times="?"; fi
        hot=0
        if [ "$med" -gt 0 ]; then fast=$(( rate >= FACTOR * med )); else fast=$(( rate > 0 )); fi
        if [ "$L" -ge $((MINMIB * 1048576)) ] && [ "$rpct" -le "$MAXR" ] && [ "$fast" -eq 1 ]; then hot=1; fi
        line="$ds${lbl:+ (relacja $lbl)}: przyrost ${mib} MiB (do $bn), tempo ${times}x normy, kompresja przyrostu ${ratio}"
        # #52 etap 5: the measure and a word for it, the alarm rule unchanged. 40 % is the
        # field report's proposed threshold (their replay: the Copilot update 43 %, ordinary
        # hours about 0); here it only chooses the words.
        case "$dlr" in
            -|'') ;;
            *)  if [ "$L" -gt 0 ]; then dpct=$(( dlr * 100 / L )); else dpct=0; fi
                line="$line, dane logiczne $([ "$dlr" -ge 0 ] && echo +)$(( dlr / 1048576 )) MiB (${dpct}% przyrostu)"
                [ "$dpct" -ge 40 ] && line="$line -- w większości NOWE dane (tak wygląda instalacja/aktualizacja)"
                [ "$dpct" -lt 40 ] && [ "$dpct" -gt -40 ] && line="$line -- dane nadpisane w miejscu" ;;
        esac
        shown=1
        KC_WHY=""; KC_NOTE=""
        if [ "$hot" -eq 1 ] && [ -z "$uh" ] && known_check "$dsn" "$t0" "$t1" "$L"; then
            # #A5 D2 (owner 2026-12-16): a cause proved in the guest, under its cap -- no mail;
            # the log line and $STATE/known say it, the pair counts as judged.
            hot=0
            if [ "$PLAN" -eq 1 ]; then echo "$line -- znana przyczyna: $KC_WHY (bez alarmu)"
            else
                say "znana przyczyna, bez alarmu: $line -- $KC_WHY"
                printf '%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$ds" "$bn" "$KC_WHY" >> "$STATE/known" 2>/dev/null
                printf '%s\n' "$bg" >> "$STATE/seen"
            fi
            continue
        fi
        [ -n "$KC_NOTE" ] && line="$line [$KC_NOTE]"
        if [ "$hot" -eq 1 ]; then
            # Para z alarmem trafia do seen dopiero po wysłanym alercie (niżej).
            if [ "$PLAN" -eq 1 ]; then echo "$line -- ALARM"; else alarms="$alarms
  $line"; alarm_guids="$alarm_guids $bg"
                # U172: alarm ze źródła -- temat mówi, które źródło, dataset i relacja.
                if [ -n "$uh" ]; then nrem=$((nrem + 1)); [ -n "$asub" ] || asub="$ds${lbl:+ (relacja $lbl)}"; fi; fi
        else
            [ "$PLAN" -eq 1 ] && echo "$line -- w porządku"
            [ "$PLAN" -eq 1 ] || printf '%s\n' "$bg" >> "$STATE/seen"
        fi
    done < "$WORK/p"
    [ "$PLAN" -eq 1 ] || [ "$init" -eq 1 ] || printf 'init\t%s\n' "$ds" >> "$STATE/seen"
    [ "$PLAN" -eq 1 ] && [ "$shown" -eq 0 ] && echo "$ds: brak nowych przyrostów od ostatniego sprawdzenia"
done < "$WORK/ds"

[ "$PLAN" -eq 0 ] && tail -n 5000 "$STATE/cache" > "$WORK/c" 2>/dev/null && cat "$WORK/c" > "$STATE/cache"
[ "$PLAN" -eq 0 ] && [ -f "$STATE/known" ] && tail -n 2000 "$STATE/known" > "$WORK/k" 2>/dev/null && cat "$WORK/k" > "$STATE/known"
[ "$PLAN" -eq 0 ] && { grep "^init" "$STATE/seen"; grep -v "^init" "$STATE/seen" | tail -n 20000; } > "$WORK/sn" 2>/dev/null && cat "$WORK/sn" > "$STATE/seen"
rc=0
if [ -n "$alarms" ]; then
    rc=1
    say "PODEJRZANY PRZYROST:$alarms"
    sub="$HOST: PODEJRZANY PRZYROST danych (możliwe szyfrowanie)"
    [ -n "$asub" ] && sub="$HOST: PODEJRZANY PRZYROST danych na źródle $asub$([ "$nrem" -gt 1 ] && echo " i $((nrem - 1)) inne") (możliwe szyfrowanie)"
    if alert "$sub" "Przyrost między migawkami jest wielokrotnie większy niż zwykle i prawie się nie kompresuje -- tak wygląda szyfrowanie plików (ransomware), ale też np. wgranie dużej ilości już skompresowanych danych.$alarms
Strażnik niczego nie zatrzymał (tylko alarm). Sprawdź, co się dzieje na tym datasecie, zanim retencja usunie starsze, czyste migawki."; then
        for g in $alarm_guids; do printf '%s\n' "$g" >> "$STATE/seen"; done
    fi
fi
if [ -n "$errs" ]; then
    rc=1
    alert "$HOST: strażnik przyrostu NIE działa w całości" "Nie dało się sprawdzić części datasetów -- dla nich nie ma ochrony:$errs"
fi
[ "$PLAN" -eq 1 ] && [ "$nds" -eq 0 ] && [ -z "$errs" ] && echo "Brak naszych datasetów (linii retencji, lokalnych ani zdalnych) na tym hoście."
exit "$rc"
