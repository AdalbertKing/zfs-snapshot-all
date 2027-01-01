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
# na kolektorze nie jest, więc tam kolektor czyta werdykt strażnika źródła (B30); tak samo dla
# zdalnego wpisu (U172) będącego dyskiem VM (#A6), po lokalnych oknach godzin pod nazwą
# konto@host:dataset (#M2).
# A7 część 1 (#D14, właściciel 2026-12-23): mail o datasecie plikowym tego hosta podaje też, co się
# zmieniło (`zfs diff` pary). A8 (właściciel 2026-12-27): dysk Windows także, z bloków `zfs send -i`
# tej pary (growth-ntfs.py). Tylko informacja: o niczym nie decyduje i nie wstrzymuje alarmu.
#
# Ustawienia [growth] w settings.ini (F10), kolejność env > settings.ini > zfs-alert.conf >
# domyślne (alert-env.sh): alert off|on (ZFS_GROWTH_ALERT, domyślnie off), factor 5
# (2-100), min_mib 1024 (1-10485760), max_ratio_pct 110 (100-200), days 7 (2-60). Zła
# wartość = nic, kod 1, alert z nazwą.
# Użycie: growth-guard.sh [--plan]  -- --plan: wynik dla każdego datasetu, bez alertów
# (działa także przy alert = off).
#   growth-guard.sh --known-list | --known-add ID {--event=DZIENNIK|DOSTAWCA|ID[,ID] |
#     --dataset=DATASET --hours=GG-GG} --cap=MiB
#     --why=OPIS | --known-remove ID | --diagnose DATASET@MIGAWKA
# (#A5, właściciel 2026-12-16: "rekord do bazy dopisywany czasownikiem"; dla zfs-backup.sh
# growth-known). Dopisanie działa od razu, w pliku lokalnym (domyślnie
# /etc/zfs-snapshot-all/growth-known.local.tsv), i drukuje linię ZGŁOSZENIA do repo, które
# rozsyła ją wydaniem. Usunąć można tylko wpis lokalny. --diagnose niczego nie zmienia: para
# kończąca się na tej migawce, każda znana przyczyna i przegląd zdarzeń gościa w jej oknie.
# cron starts jobs with PATH=/usr/bin:/bin; ZFS before 2.1 has zfs/zpool only in /sbin and /usr/sbin (U18).
for _u18 in /usr/local/sbin /usr/sbin /sbin; do case ":${PATH:-}:" in *":$_u18:"*) ;; *) PATH="${PATH:-/usr/bin:/bin}:$_u18" ;; esac; done; unset _u18; export PATH
set -u
PLAN=0; MODE=""
case "${1:-}" in
    --plan) PLAN=1 ;;
    # Czasowniki bazy znanych przyczyn: bez alertów, bez stanu, bez blokady (jak --plan).
    --known-list|--known-add|--known-remove|--diagnose) MODE="${1#--}"; PLAN=1; shift ;;
    "") ;;
    *) echo "użycie: growth-guard.sh [--plan | --known-list | --known-add ID {--event=...|--dataset=... --hours=GG-GG} --cap=MiB --why=... | --known-remove ID | --diagnose DATASET@MIGAWKA]" >&2; exit 2 ;;
esac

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
# #A5 step 2 (D4, REV-20261216-B30): zfs-backup.sh of the same checkout reads a source's
# verdicts (verb growth-verdicts); the verdicts of THIS host go to VERDICTS.
BACKUP="${ZFS_GUARD_BACKUP:-${_zb:-/root/scripts/zfs-snapshot-all/zfs-backup.sh}}"
# Its own root directory, 0755: NOT /var/lib/zfs-snapshot-all (2775, group zfsalert, which holds
# a non-root account -- a member could replace the file and silence a collector).
VERDICTS="${ZFS_GROWTH_VERDICTS:-/var/lib/zfs-growth-verdicts/verdicts.tsv}"
CONFHOST="${ZFS_GUARD_CONFHOST:-$(hostname -s 2>/dev/null || hostname)}"
TRUSTUID="${ZFS_GUARD_TRUST_UID:-0}"   # właściciel zaufanych plików; suita ustawia swoje uid
STATE="${ZFS_GROWTH_STATE:-/var/lib/zfs-snapshot-all/growth-guard}"
# #A5 (owner 2026-12-16): known causes of false alarms, a file of the checkout (it comes with
# every update; this script itself is a copy in /root/scripts). Data only: read with awk,
# each line names a check from the fixed list in known_check, never a command.
KNOWN="${ZFS_GROWTH_KNOWN:-${_zb:+$(dirname "$_zb")/hostscripts/growth-known.tsv}}"
[ -n "$KNOWN" ] || KNOWN=/root/scripts/zfs-snapshot-all/hostscripts/growth-known.tsv
# Owner 2026-12-16: a cause added by the verb works at once on this host, from this file; the
# verb prints the line to report for the repository file (which a release takes everywhere).
KNOWN_LOCAL="${ZFS_GROWTH_KNOWN_LOCAL:-$CONFDIR/growth-known.local.tsv}"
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
    case "$1" in ''|*[!0-9]*|0?*) return 1 ;; esac   # 0?*: $(( )) takes 0100 for octal, 0900 breaks it (B43 F1)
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
if [ -n "$MODE" ]; then lrc=0   # czasowniki bazy (#A5): bez blokady biegu, jak odczyt
else
{ exec 9>"$LOCKF"; } 2>/dev/null || start_fail "nie da się otworzyć pliku blokady $LOCKF"
flock -n -E 75 9 2>/dev/null; lrc=$?
fi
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
# Zadania retencji tego hosta z listy zadań (gen-cron.sh --job-list, projekt A9), nie z tekstu
# crona. Wiersz: dataset, -R, konto@host (pusty = lokalny), opcje ssh zadania (oddzielone \037),
# etykieta relacji. U172: zdalny wpis (relacja "tylko migawki na źródle") jest liczony przez ssh
# z tymi samymi opcjami, z którymi jego retencja łączy się ze źródłem.
# Kod 1: czegoś nie dało się odczytać, powody wierszami na stderr. Wiersze, które dało się
# odczytać na pewno, są na stdout także wtedy: jeden zły config nie wyłącza pilnowania reszty.
roots() {
    [ -d "$CONFDIR" ] && [ -r "$CONFDIR" ] && [ -x "$CONFDIR" ] || { echo "nie da się czytać $CONFDIR" >&2; return 1; }
    local c cs=() d l="$WORK/list" why rc=0
    for c in "$CONFDIR/jobs.$CONFHOST.conf" "$CONFDIR/jobs.$CONFHOST".*.conf; do [ -e "$c" ] && cs+=("$c"); done
    # U173 (2026-11-09): źródło bez configu (migawki i retencję robi mu kolektor przez ssh)
    # nie ma tu nic do pilnowania -- to nie awaria strażnika. Pilnuje go kolektor (U172).
    [ "${#cs[@]}" -gt 0 ] || return 0
    # gen-cron.sh dołącza lib-cron.sh, a strażnik lib-joblist.sh (source) -- jako root.
    d="$(dirname "$GENCRON")"
    for c in "$GENCRON" "$d/lib-cron.sh" "$d/lib-joblist.sh"; do
        trusted_path "$c" || { echo "nie ufam $c (nie ma go, właściciel inny niż root albo zapisywalny dla grupy/innych)" >&2; return 1; }
    done
    . "$d/lib-joblist.sh" || { echo "nie da się wczytać $d/lib-joblist.sh" >&2; return 1; }
    : > "$WORK/rows" || { echo "nie da się pisać w $WORK" >&2; return 1; }
    for c in "${cs[@]}"; do
        trusted_path "$c" || { echo "nie ufam $c (właściciel inny niż root albo zapisywalny dla grupy/innych)" >&2; rc=1; continue; }
        rm -f "$l"
        if ! bash "$GENCRON" -c "$c" --job-list="$l" > /dev/null 2> "$WORK/gc.err"; then
            # Config bez żadnej reguły to nie błąd -- po prostu nic z niego nie wynika.
            grep -q 'no send/prune/monitor rules resolved' "$WORK/gc.err" \
                || { echo "gen-cron $c: $(head -1 "$WORK/gc.err")" >&2; rc=1; }
            continue
        fi
        why="$(joblist_check "$l" "$c" "$(id -un)" unknown-ok 2>&1)" \
            || { echo "$c: lista zadań nie nadaje się do użytku: $why" >&2; rc=1; continue; }
        # Zadanie retencji, którego generator nie umie opisać: niczego się nie domyślamy (żadnego
        # ssh z niepewnych danych), reszta tego configu jest pilnowana.
        why="$(joblist_unknown_retention "$l")" || why="błąd odczytu listy zadań"
        [ -z "$why" ] || { printf '%s\n' "$why" | while IFS= read -r d; do echo "$c: $d -- jego dataset nie jest pilnowany"; done >&2; rc=1; }
        joblist_rows_growth "$l" >> "$WORK/rows" || { echo "$c: błąd odczytu listy zadań" >&2; rc=1; }
    done
    sort -u "$WORK/rows" || { echo "sort zakończył się błędem" >&2; rc=1; }
    return "$rc"
}
if [ -n "$MODE" ]; then
    : > "$WORK/roots"     # czasowniki bazy (#A5) nie oceniają datasetów
elif ! roots > "$WORK/roots" 2> "$WORK/roots.err"; then
    while IFS= read -r _e; do err "odczyt configów: $_e"; done < "$WORK/roots.err"
    [ -s "$WORK/roots.err" ] || err "odczyt configów: nieudany, bez podanego powodu (pełny $WORK?)"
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
# known_valid <id> <check> <argument> <cap> <description>: every field has its fixed shape
# (the one rule for the files and for --known-add). Nothing of a line reaches a shell: the
# argument goes into a PowerShell string only as letters, digits, space, / _ . - and IDs.
known_valid() {
    # 6th field (owner 2026-12-16): the least share of NEW logical data in the increment, in %
    # ("-" none). 7th: the last day a LOCAL entry is valid, YYYY-MM-DD ("-" none). A 5-field
    # line is a line with both "-".
    local mn="${6:--}" ex="${7:--}" g='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    # win-event: LOG|PROVIDER|ID[,ID]. win-update-kb (REV-20261216-B29): SERVICES|KBS, each a
    # comma list or "-": the Windows Update installs (event 19) whose title names a KB, minus
    # the services and KBs listed (measured: Store apps carry no KB, definitions come daily).
    # The provider may hold "$" (REV-20261217-B31): a named SQL Server instance logs as
    # MSSQL$<instance>. It goes into a single-quoted PowerShell string, where $ is literal.
    local ev='^[A-Za-z0-9\ /_.-]{1,80}\|[A-Za-z0-9\ /_.$-]{1,80}\|[0-9]{1,5}(,[0-9]{1,5}){0,19}$'
    local kb="^(-|$g(,$g){0,9})\|(-|KB[0-9]{4,9}(,KB[0-9]{4,9}){0,49})$"
    # dataset-hours (REV-20261217-B31, owner 2026-12-17): DATASET|HH-HH, a pair of that dataset
    # lying wholly inside those hours (local time, one day, start < end) under the cap. Only in
    # this host's local file (the repository file refuses it).
    # #M2 (owner 2026-12-21): the DATASET may be a remote source's, named as in pairs.tsv,
    # ACCOUNT@HOST:DATASET (a "snapshots on the source only" relation of this host).
    local dh='^([A-Za-z0-9_][A-Za-z0-9_.-]{0,31}@[A-Za-z0-9][A-Za-z0-9.-]{0,252}:)?[A-Za-z0-9_.:/-]{1,200}\|([01][0-9]|2[0-3])-([01][0-9]|2[0-4])$'
    # win-dir (#260, owner 2026-12-21): an absolute guest path, "*" and "?" the only wildcards,
    # proved by a DIRECTORY it matches created in the pair's window. It goes into a
    # single-quoted PowerShell string: no quote, "$", "[", "]", backquote or separator here.
    local wd='^[A-Za-z]:\\[A-Za-z0-9 _.()*?\\-]{1,200}$'
    # The cap and the share carry no leading zero (REV-20261223-B43 F1): $(( )) reads 0100 as octal
    # 64 and breaks off the loop over the datasets on 0900.
    [[ "$1" =~ ^[a-z0-9-]{1,40}$ && "$4" =~ ^(0|[1-9][0-9]{0,6})$ \
       && ( ( "$2" == win-event && "$3" =~ $ev ) || ( "$2" == win-update-kb && "$3" =~ $kb ) \
            || ( "$2" == dataset-hours && "$3" =~ $dh ) || ( "$2" == win-dir && "$3" =~ $wd ) ) \
       && "$5" =~ ^[^[:cntrl:]]{1,120}$ && "$mn" =~ ^(-|0|[1-9][0-9]{0,2})$ && "$ex" =~ ^(-|[0-9]{4}-[0-9]{2}-[0-9]{2})$ ]] || return 1
    [ "$mn" = - ] || [ "$mn" -le 100 ] || return 1
    if [ "$2" = dataset-hours ]; then
        # Always ends (B31 round 2, Reviewer F2): an hours entry without an expiry is bad, on
        # load as on add -- a hand-written line cannot silence a dataset for ever.
        [ "$ex" != - ] || return 1
        local hh="${3##*|}"
        [ "$((10#${hh%-*}))" -lt "$((10#${hh#*-}))" ] || return 1
    fi
    [ "$ex" = - ] || [ "$(date -d "$ex" +%F 2>/dev/null)" = "$ex" ]
}
# known_load: the usable lines of both files into $WORK/kl ("repo"|"lokalny", then the seven
# fields, "-" for an empty 6th/7th); KL_NOTE says what was skipped (no repository file, an
# untrusted file, a bad line, an expired local entry -- also listed in $WORK/kx). A missing
# local file is normal: nothing was added on this host. An expiry belongs to a local entry:
# in the repository file it makes the line bad.
known_load() {
    local f src id_ c arg cap why mn ex today
    KL_NOTE=""; KL_LNOTE=""; : > "$WORK/kl"; : > "$WORK/kx"
    today="$(date +%F)"
    for f in "$KNOWN" "$KNOWN_LOCAL"; do
        if [ "$f" = "$KNOWN" ]; then src=repo; else src=lokalny; fi
        if [ ! -e "$f" ]; then [ "$src" = repo ] && KL_NOTE="${KL_NOTE:+$KL_NOTE; }brak pliku $f"; continue; fi
        if [ ! -r "$f" ] || ! trusted_path "$f"; then KL_NOTE="${KL_NOTE:+$KL_NOTE; }nie ufam $f"; [ "$src" = lokalny ] && KL_LNOTE="nie ufam $f"; continue; fi
        while IFS=$'\t' read -r id_ c arg cap why mn ex; do
            case "$id_" in ''|'#'*) continue ;; esac
            mn="${mn:--}"; ex="${ex:--}"
            if ! known_valid "$id_" "$c" "$arg" "$cap" "$why" "$mn" "$ex" || { [ "$src" = repo ] && [ "$ex" != - ]; } \
               || { [ "$src" = repo ] && [ "$c" = dataset-hours ]; }; then
                KL_NOTE="${KL_NOTE:+$KL_NOTE; }zła linia '$id_' w $f"
                [ "$src" = lokalny ] && KL_LNOTE="${KL_LNOTE:+$KL_LNOTE; }zła linia '$id_' w $f"; continue
            fi
            if [ "$ex" != - ] && [[ "$ex" < "$today" ]]; then
                KL_NOTE="${KL_NOTE:+$KL_NOTE; }wpis '$id_' wygasł $ex"
                KL_LNOTE="${KL_LNOTE:+$KL_LNOTE; }wpis '$id_' wygasł $ex"
                printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$src" "$id_" "$c" "$arg" "$cap" "$why" "$mn" "$ex" >> "$WORK/kx"
                continue
            fi
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$src" "$id_" "$c" "$arg" "$cap" "$why" "$mn" "$ex" >> "$WORK/kl"
        done < "$f"
    done
}
# vm_of <dataset>: KV_ID = the running Windows VM whose disk this zvol IS; else 1 and KV_NOTE.
# Not a namesake: a collector can hold the replica vm-105-disk-0 of a source next to its own,
# different VM 105, and two storages of one host can each hold a vm-<id>-disk-0 (measured on
# a lab host). pvesm path names the device.
vm_of() {
    local dsn="$1" b id st qc cfg vol own=0
    KV_ID=""; KV_NOTE=""
    b="${dsn##*/}"
    [[ "$b" =~ ^vm-([0-9]+)-disk-[0-9]+$ ]] || { KV_NOTE="$dsn to nie zvol VM (vm-<id>-disk-<n>)"; return 1; }
    id="${BASH_REMATCH[1]}"
    command -v qm >/dev/null 2>&1 || { KV_NOTE="brak qm"; return 1; }
    st="$(timeout 30 qm status "$id" </dev/null 2>/dev/null)"
    [ "$st" = "status: running" ] || { KV_NOTE="VM $id nie działa na tym hoście"; return 1; }
    qc="$(timeout 30 qm config "$id" </dev/null 2>/dev/null)"
    cfg="$(printf '%s\n' "$qc" | awk '$1 == "ostype:" { print $2 }')"
    case "$cfg" in win*) ;; *) KV_NOTE="VM $id to nie Windows (ostype ${cfg:-?})"; return 1 ;; esac
    while read -r vol; do
        [ "$(timeout 30 pvesm path "$vol" </dev/null 2>/dev/null)" = "/dev/zvol/$dsn" ] && { own=1; break; }
    done < <(printf '%s\n' "$qc" | awk -v b="$b" '$1 ~ /^(scsi|virtio|sata|ide|efidisk|tpmstate|unused)[0-9]+:$/ { v = $2; sub(/,.*/, "", v); if (v ~ ("^[A-Za-z0-9_.-]+:" b "$")) print v }')
    [ "$own" -eq 1 ] || { KV_NOTE="$dsn to nie dysk VM $id na tym hoście"; return 1; }
    KV_ID="$id"
}
# guest_ps <vm> <powershell>: runs it in the guest. PowerShell strings only in single
# quotes: Windows takes double quotes off a command line, and -Command joins its arguments.
#   qm's stdout goes to $WORK/kq.out as bytes, its stderr to $WORK/kq.err (note text only),
#   the exit of timeout/qm to KQ_RC.
guest_ps() {   # a third argument: the limit in seconds instead of 150
    local s="${3:-150}"
    timeout "$s" qm guest exec "$1" --timeout "$((s * 4 / 5))" -- powershell.exe -NoProfile -NonInteractive -Command "$2" \
        </dev/null >"$WORK/kq.out" 2>"$WORK/kq.err"
    KQ_RC=$?
}
kq_note() {   # what came back, for the note: stderr, then stdout, 80 characters
    { cat "$WORK/kq.err" "$WORK/kq.out"; } 2>/dev/null | tr -d '\000' | tr -s '\n\r\t ' ' ' | cut -c1-80
}
# The answer is one complete JSON document (REV-20261216-B28, design item 9, ruling
# ACCEPTED 4091f8f4): strict UTF-8, no duplicate key at any depth, no NaN/Infinity, no
# trailing data; a top-level object with exited the integer 1 and exitcode the integer 0
# (type int: true and "0" are refused), no signal, every *-truncated false or the integer 0,
# out-data a string. "count" prints the count only when the whole decoded out-data is
# KNOWN=<1-7 digits> plus the line end -- matched here, before any shell substitution
# could strip a line break or a NUL. "data" prints out-data. Any other answer exits non-zero.
GUEST_PY='
import sys, json, re
def pairs(p):
    d = {}
    for k, v in p:
        if k in d:
            raise ValueError("duplicate key")
        d[k] = v
    return d
def const(c):
    raise ValueError("constant")
def isint(v, n):
    return type(v) is int and v == n
o = json.loads(sys.stdin.buffer.read().decode("utf-8"), object_pairs_hook=pairs, parse_constant=const)
if type(o) is not dict or not isint(o.get("exited"), 1) or not isint(o.get("exitcode"), 0):
    sys.exit(3)
if "signal" in o:
    sys.exit(4)
for k, v in o.items():
    if k.endswith("-truncated") and not (v is False or isint(v, 0)):
        sys.exit(5)
d = o.get("out-data")
if type(d) is not str:
    sys.exit(6)
if sys.argv[1] == "count":
    m = re.fullmatch("KNOWN=([0-9]{1,7})\r?\n?", d)
    if not m:
        sys.exit(7)
    d = m.group(1)
sys.stdout.write(d)
'
# guest_out <count|data> -> KQ_DATA, or 1: qm failed, no python3, or the parser refused.
guest_out() {
    KQ_DATA=""
    [ "${KQ_RC:-1}" -eq 0 ] || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    KQ_DATA="$(python3 -I -c "$GUEST_PY" "$1" <"$WORK/kq.out" 2>/dev/null)" || { KQ_DATA=""; return 1; }
    [ -n "$KQ_DATA" ]
}
ps_window() {   # <t0> <t1> -> the PowerShell that sets $s and $e (local time of the guest)
    printf '$s=[DateTimeOffset]::FromUnixTimeSeconds(%s).LocalDateTime;$e=[DateTimeOffset]::FromUnixTimeSeconds(%s).LocalDateTime;' "$1" "$2"
}
# ps_list <a,b|-> -> a PowerShell array of single-quoted strings ("@()" for "-"); the items
# passed known_valid (hex, digits, KB, "-" only).
ps_list() {
    [ "$1" = - ] && { printf '@()'; return; }
    printf "@('%s')" "${1//,/\',\'}"
}
# cause_count <vm> <t0> <t1> <check> <argument> -> KQ_N events, or 1 with KQ_OUT (what came back).
cause_count() {
    local log prov ids svc kbs
    KQ_N=""; KQ_OUT=""
    if [ "$4" = win-update-kb ]; then
        # Event 19 (installed) of the Windows Update client; properties measured on a Windows
        # 11 guest: 0 the title (in the guest's language; the KB number is not), 3 the service.
        IFS='|' read -r svc kbs <<< "$5"
        guest_ps "$1" "$(ps_window "$2" "$3")\$xs=$(ps_list "$svc");\$xk=$(ps_list "$kbs");\$n=@(Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-WindowsUpdateClient';Id=19;StartTime=\$s;EndTime=\$e} -ErrorAction SilentlyContinue | Where-Object { \$k=[regex]::Match([string]\$_.Properties[0].Value,'KB[0-9]+').Value; \$k -ne '' -and \$xk -notcontains \$k -and \$xs -notcontains ([string]\$_.Properties[3].Value) }).Count;Write-Output ('KNOWN='+\$n)"
    elif [ "$4" = win-dir ]; then
        # Directories the path matches, created in the window (#260). Measured on a Windows 10
        # host, 2026-12-21: the Edge update to 159.0.4402.72 created Edge\Application\159.0.4402.72
        # and EdgeWebView\Application\159.0.4402.72 at the time it wrote them; the folders it only
        # rewrites (SetupMetrics, PlatformExperiencesHelper) keep their creation time. Compared in UTC.
        guest_ps "$1" "$(ps_window "$2" "$3")\$n=@(Get-Item -Path '$5' -Force -ErrorAction SilentlyContinue | Where-Object { \$_.PSIsContainer -and \$_.CreationTimeUtc -ge \$s.ToUniversalTime() -and \$_.CreationTimeUtc -le \$e.ToUniversalTime() }).Count;Write-Output ('KNOWN='+\$n)"
    else
        IFS='|' read -r log prov ids <<< "$5"
        guest_ps "$1" "$(ps_window "$2" "$3")\$n=@(Get-WinEvent -FilterHashtable @{LogName='$log';ProviderName='$prov';Id=$ids;StartTime=\$s;EndTime=\$e} -ErrorAction SilentlyContinue).Count;Write-Output ('KNOWN='+\$n)"
    fi
    if guest_out count; then KQ_N="$KQ_DATA"; return 0; fi
    KQ_OUT="$(kq_note)"
    return 1
}
# new_pct <dlr> <L> -> the share of new logical data in %, or 1 when not measured.
new_pct() {
    case "$1" in -|''|*[!0-9-]*) return 1 ;; esac
    [ "$2" -gt 0 ] 2>/dev/null || return 1
    printf '%s' "$(( $1 * 100 / $2 ))"
}
# dh_match <DATASET|HH-HH> <dataset> <t0> <t1> (REV-20261217-B31): 0 = the pair is of that
# dataset and lies wholly inside those hours of one local day; 1 = another dataset; 2 = this
# dataset, outside the hours (DH_NOTE says so). Seconds count (B31 round 2, Reviewer F1): an
# end at 04:00:59 is past 04. An end at exactly 24:00 is the next day's 00:00:00 and still
# inside "..-24". Timestamps that are no numbers, reversed, or that date cannot convert fail
# closed (2).
dh_match() {
    local d="${1%|*}" hh="${1##*|}" d0 d1 s0 s1
    DH_NOTE=""
    [ "$d" = "$2" ] || return 1
    DH_NOTE="para poza godzinami $hh (zły czas migawki)"
    [[ "$3" =~ ^[0-9]{1,12}$ && "$4" =~ ^[0-9]{1,12}$ ]] && [ "$3" -lt "$4" ] || return 2
    read -r d0 s0 <<< "$(date -d "@$3" '+%F %H %M %S' 2>/dev/null | awk 'NF == 4 { print $1, $2 * 3600 + $3 * 60 + $4 }')"
    read -r d1 s1 <<< "$(date -d "@$4" '+%F %H %M %S' 2>/dev/null | awk 'NF == 4 { print $1, $2 * 3600 + $3 * 60 + $4 }')"
    [[ "${s0:-}" =~ ^[0-9]+$ && "${s1:-}" =~ ^[0-9]+$ ]] || return 2
    if [ "$d1" != "$d0" ] && [ "$s1" -eq 0 ] && [ "$d1" = "$(date -d "$d0 +1 day" +%F 2>/dev/null)" ]; then
        d1="$d0"; s1=86400
    fi
    DH_NOTE="para $(date -d "@$3" '+%H:%M:%S')..$(date -d "@$4" '+%H:%M:%S') poza godzinami $hh"
    if [ "$d0" = "$d1" ] && [ "$s0" -ge $((10#${hh%-*} * 3600)) ] && [ "$s1" -le $((10#${hh#*-} * 3600)) ]; then
        DH_NOTE=""; return 0
    fi
    return 2
}
known_check() {
    local dsn="$1" t0="$2" t1="$3" L="$4" dlr="${5:--}" src id_ c arg cap why mn ex p what isvm=0 vm=-1 dhn=""
    KC_WHY=""; KC_NOTE=""; KC_CAP=""; KC_MN=""; KC_NOVM=0
    # A remote source's dataset (#M2) is named ACCOUNT@HOST:DATASET: only hours entries, no
    # guest of this host is asked about it (a ZFS dataset name has no "@").
    [[ "$dsn" != *@* && "${dsn##*/}" =~ ^vm-[0-9]+-disk-[0-9]+$ ]] && isvm=1
    known_load
    # Any other dataset hears only of its own trouble: a bad, expired or untrusted LOCAL entry
    # (B31 round 2, F2) -- the place its hours entries live.
    if [ "$isvm" -eq 1 ]; then
        [ -s "$WORK/kl" ] || { KC_NOTE="znane przyczyny nie sprawdzone: ${KL_NOTE:-brak wpisów}"; return 1; }
        KC_NOTE="$KL_NOTE"
    else
        KC_NOTE="$KL_LNOTE"
        [ -s "$WORK/kl" ] || return 1
    fi
    while IFS=$'\t' read -r src id_ c arg cap why mn ex; do
        if [ "$c" = dataset-hours ]; then
            # Any dataset, no guest asked (REV-20261217-B31): the hours and the cap are the proof.
            dh_match "$arg" "$dsn" "$t0" "$t1"
            case $? in 1) continue ;; 2) dhn="${dhn:+$dhn; }$id_: $DH_NOTE"; continue ;; esac
        else
            [ "$isvm" -eq 1 ] || continue
            # The VM is asked once, at the first entry that needs it.
            if [ "$vm" -eq -1 ]; then if vm_of "$dsn"; then vm=1; else vm=0; fi; fi
            [ "$vm" -eq 1 ] || continue
        fi
        # The least share of new data (owner 2026-12-16): an install writes new data, in-place
        # encryption rewrites (#52). Checked before the guest is asked; unmeasured = no proof.
        if [ "$mn" != - ]; then
            if ! p="$(new_pct "$dlr" "$L")"; then
                KC_NOTE="${KC_NOTE:+$KC_NOTE; }$id_: brak pomiaru nowych danych (logicalreferenced), wymagane co najmniej $mn%"; continue
            fi
            if [ "$p" -lt "$mn" ]; then
                KC_NOTE="${KC_NOTE:+$KC_NOTE; }$id_: nowe dane $p% przyrostu, wymagane co najmniej $mn%"; continue
            fi
        fi
        if [ "$c" = dataset-hours ]; then
            if [ "$L" -gt $((cap * 1048576)) ]; then
                KC_NOTE="${KC_NOTE:+$KC_NOTE; }$id_: para w godzinach ${arg##*|} ($why), ale przyrost ponad pułap $cap MiB"; continue
            fi
            KC_CAP="$cap"; KC_MN="$mn"
            KC_WHY="$id_ -- $why, para w godzinach ${arg##*|}, przyrost poniżej pułapu $cap MiB, wpis lokalny"
            return 0
        fi
        if ! cause_count "$KV_ID" "$t0" "$t1" "$c" "$arg"; then
            KC_NOTE="${KC_NOTE:+$KC_NOTE; }$id_: brak odpowiedzi z VM $KV_ID ($KQ_OUT)"; continue
        fi
        if [ "$KQ_N" -eq 0 ]; then KC_NOTE="${KC_NOTE:+$KC_NOTE; }$id_: nie ($why)"; continue; fi
        what="zdarzeń"; [ "$c" = win-dir ] && what="nowych katalogów"
        if [ "$L" -gt $((cap * 1048576)) ]; then
            KC_NOTE="${KC_NOTE:+$KC_NOTE; }$id_: TAK ($why, $KQ_N $what), ale przyrost ponad pułap $cap MiB"; continue
        fi
        KC_CAP="$cap"; KC_MN="$mn"
        KC_WHY="$id_ -- $why, VM $KV_ID, $KQ_N $what w oknie pary, przyrost poniżej pułapu $cap MiB$([ "$src" = lokalny ] && echo ', wpis lokalny')"
        return 0
    done < "$WORK/kl"
    # A VM zvol that is no disk of a running Windows VM here: KC_NOVM=1 -- on a collector, a
    # replica, whose source may judge it (B30). Its note replaces the guest notes, as before.
    if [ "$isvm" -eq 1 ] && [ "$vm" -ne 1 ]; then
        [ "$vm" -eq -1 ] && { vm_of "$dsn" && vm=1 || vm=0; }
        if [ "$vm" -eq 0 ]; then KC_NOVM=1; KC_NOTE="znane przyczyny nie sprawdzone: $KV_NOTE"; fi
    fi
    [ -z "$dhn" ] || KC_NOTE="${KC_NOTE:+$KC_NOTE; }$dhn"
    return 1
}

# ---- #A5: the verbs (growth-guard.sh --known-*, --diagnose; zfs-backup.sh growth-known) ---
# remote_src <name> (#M2): a name ACCOUNT@HOST:DATASET, as pairs.tsv writes a remote source's
# dataset. 0: a relation in this host's configs (roots) has that account@host and a root that
# is DATASET or, with -R, above it; UH and SSHO are set from that relation (its own ssh
# options, its host-key checking), RS_DS = DATASET. 1: no "@", a local name. 2: refused,
# RS_NOTE says why. No other host is ever contacted: the account@host comes from the configs.
remote_src() {
    local re='^([A-Za-z0-9_][A-Za-z0-9_.-]{0,31}@[A-Za-z0-9][A-Za-z0-9.-]{0,252}):([A-Za-z0-9_.:/-]{1,200})$'
    local want r rec uh so lbl
    RS_DS=""; RS_NOTE=""
    [[ "$1" == *@* ]] || return 1
    [[ "$1" =~ $re ]] || { RS_NOTE="zła nazwa '$1' -- konto@host:dataset, jak w pairs.tsv"; return 2; }
    want="${BASH_REMATCH[1]}"; RS_DS="${BASH_REMATCH[2]}"
    roots > "$WORK/roots" 2> "$WORK/roots.err" || { RS_NOTE="odczyt configów: $(head -1 "$WORK/roots.err")"; return 2; }
    while IFS=$'\t' read -r r rec uh so lbl; do
        [ -n "$uh" ] && [ "$uh" = "$want" ] || continue
        if [ "$r" = "$RS_DS" ] || { [ "$rec" = 1 ] && [[ "$RS_DS" == "$r"/* ]]; }; then
            use_src "$uh" "$so"; return 0
        fi
    done < "$WORK/roots"
    RS_NOTE="żadna relacja w configach tego hosta nie obejmuje $1"; return 2
}
known_write() {   # <contents file> -> $KNOWN_LOCAL replaced in one step, 0644
    local d t
    d="$(dirname "$KNOWN_LOCAL")"
    trusted_path "$d" || { echo "ODMOWA: nie ufam katalogowi $d (właściciel inny niż root albo zapisywalny dla grupy/innych)" >&2; return 1; }
    t="$(mktemp "$d/.growth-known.XXXXXX" 2>/dev/null)" || { echo "ODMOWA: nie da się pisać w $d" >&2; return 1; }
    if cat "$1" > "$t" && chmod 0644 "$t" && mv -f "$t" "$KNOWN_LOCAL"; then return 0; fi
    rm -f "$t"; echo "ODMOWA: zapis $KNOWN_LOCAL nie powiódł się" >&2; return 1
}
known_cmd() {
    local id_ ev="" cap="" why="" mn="-" ex="" hrs="" dsn="" a line rep spec t0 t1 t0x t1x prev L src c arg n v lr0 lr1 p mx rem zs
    case "$MODE" in
    known-list)
        known_load
        printf 'źródło\tid\tsprawdzenie\targument\tpułap_MiB\topis\tmin_nowe_pct\twazny_do\n'
        cat "$WORK/kl"
        awk -F'\t' -v OFS='\t' '{ $1 = $1 " (WYGASŁ)"; print }' "$WORK/kx"
        [ -z "$KL_NOTE" ] || echo "UWAGA: $KL_NOTE"
        return 0 ;;
    known-add)
        id_="${1:-}"; [ "$#" -gt 0 ] && shift
        for a in "$@"; do
            case "$a" in
                --event=*) ev="${a#--event=}" ;;
                --dataset=*) dsn="${a#--dataset=}" ;;
                --hours=*) hrs="${a#--hours=}" ;;
                --cap=*)   cap="${a#--cap=}" ;;
                --why=*)   why="${a#--why=}" ;;
                --min-new=*) mn="${a#--min-new=}" ;;
                --expires=*) ex="${a#--expires=}" ;;
                *) echo "ODMOWA: nieznany argument '$a'" >&2; return 2 ;;
            esac
        done
        # A local entry always ends (owner 2026-12-16): 30 days unless --expires says otherwise.
        [ -n "$ex" ] || ex="$(date -d '+30 days' +%F)"
        # One kind per entry: --event (a Windows guest's events) or --dataset with --hours
        # (REV-20261217-B31: one dataset of this host, a window of hours; local only).
        if [ -n "$dsn$hrs" ]; then
            if [ -n "$ev" ] || [ -z "$dsn" ] || [ -z "$hrs" ]; then
                echo "ODMOWA: --dataset i --hours idą razem i bez --event" >&2; return 2
            fi
            c=dataset-hours; arg="$dsn|$hrs"
        else
            c=win-event; arg="$ev"
        fi
        if ! known_valid "$id_" "$c" "$arg" "$cap" "$why" "$mn" "$ex" || [ "$ex" = - ]; then
            echo "ODMOWA: zły wpis. ID: [a-z0-9-], do 40 znaków; --event=DZIENNIK|DOSTAWCA|ID[,ID] (litery, cyfry, spacja, / _ . -, w dostawcy także \$; do 20 ID) albo --dataset=DATASET --hours=GG-GG (00..24, początek < koniec); --cap=MiB (do 7 cyfr, bez zera na początku); --why=opis bez znaków sterujących, do 120 znaków; --min-new=0..100 (opcja); --expires=RRRR-MM-DD (opcja, domyślnie za 30 dni)" >&2
            return 2
        fi
        if [ "$c" = dataset-hours ]; then
            remote_src "$dsn"
            case $? in
                0) if [ "$(Z list -H -o name "$RS_DS" 2>/dev/null)" != "$RS_DS" ]; then
                       echo "ODMOWA: nie ma datasetu $RS_DS na źródle $UH (albo źródło nie odpowiada)" >&2; return 2
                   fi ;;
                2) echo "ODMOWA: $RS_NOTE" >&2; return 2 ;;
                *) if [ "$(Z list -H -o name "$dsn" 2>/dev/null)" != "$dsn" ]; then
                       echo "ODMOWA: nie ma datasetu $dsn na tym hoście" >&2; return 2
                   fi ;;
            esac
        fi
        if [[ "$ex" < "$(date +%F)" ]]; then echo "ODMOWA: --expires=$ex już minęło" >&2; return 2; fi
        known_load
        if awk -F'\t' -v i="$id_" '$2 == i { f = 1 } END { exit !f }' "$WORK/kl" "$WORK/kx"; then
            echo "ODMOWA: wpis '$id_' już jest, także wygasły (growth-known list; wygasły: najpierw remove)" >&2; return 1
        fi
        if [ -e "$KNOWN_LOCAL" ] && ! trusted_path "$KNOWN_LOCAL"; then
            echo "ODMOWA: nie ufam $KNOWN_LOCAL (właściciel inny niż root albo zapisywalny dla grupy/innych)" >&2; return 1
        fi
        rep="$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$id_" "$c" "$arg" "$cap" "$why" "$mn")"
        line="$rep	$ex"
        if [ -e "$KNOWN_LOCAL" ]; then awk 1 "$KNOWN_LOCAL" > "$WORK/new"
        else printf '# growth-known.local.tsv -- known causes added on this host (growth-guard.sh --known-add).\n# Columns as in hostscripts/growth-known.tsv. Report each line for the repository.\n' > "$WORK/new"; fi
        printf '%s\n' "$line" >> "$WORK/new"
        known_write "$WORK/new" || return 1
        echo "dodano na tym hoście ($HOST): $KNOWN_LOCAL -- działa od następnego biegu strażnika, ważny do $ex"
        if [ "$c" = dataset-hours ]; then
            echo "wpis tylko lokalny (nazwa datasetu tego hosta albo źródła jego relacji) -- nie zgłasza się go do repo"; return 0
        fi
        echo "ZGŁOSZENIE do repo (hostscripts/growth-known.tsv), jedna linia, pola oddzielone tabulatorem (bez daty ważności):"
        printf '%s\n' "$rep"
        return 0 ;;
    known-remove)
        id_="${1:-}"
        [[ "$id_" =~ ^[a-z0-9-]{1,40}$ ]] || { echo "użycie: --known-remove ID" >&2; return 2; }
        if [ -e "$KNOWN_LOCAL" ] && awk -F'\t' -v i="$id_" '$1 == i { f = 1 } END { exit !f }' "$KNOWN_LOCAL"; then
            trusted_path "$KNOWN_LOCAL" || { echo "ODMOWA: nie ufam $KNOWN_LOCAL" >&2; return 1; }
            awk -F'\t' -v i="$id_" '$1 != i' "$KNOWN_LOCAL" > "$WORK/new"
            known_write "$WORK/new" || return 1
            echo "usunięto na tym hoście ($HOST): '$id_' z $KNOWN_LOCAL"
            echo "ZGŁOSZENIE: jeśli '$id_' trafił do repo, usuń go z hostscripts/growth-known.tsv"
            return 0
        fi
        known_load
        if awk -F'\t' -v i="$id_" '$1 == "repo" && $2 == i { f = 1 } END { exit !f }' "$WORK/kl"; then
            echo "ODMOWA: '$id_' jest w bazie z repo ($KNOWN) -- usuwa się go wydaniem" >&2; return 1
        fi
        echo "ODMOWA: nie ma wpisu '$id_'" >&2; return 1 ;;
    diagnose)
        spec="${1:-}"
        case "$spec" in ?*@?*) ;; *) echo "użycie: --diagnose DATASET@MIGAWKA" >&2; return 2 ;; esac
        dsn="${spec%@*}"
        # #M2: ACCOUNT@HOST:DATASET@SNAPSHOT, a remote source's pair as pairs.tsv names it; read
        # on that source through its relation's ssh (zs = the name there). The snapshot name is
        # checked here too: it reaches the source's shell inside single quotes.
        rem=0; zs="$spec"
        remote_src "$dsn"
        case $? in
            0) rem=1; zs="$RS_DS@${spec##*@}"
               [[ "${spec##*@}" =~ ^[A-Za-z0-9_.:-]{1,200}$ ]] || { echo "zła nazwa migawki '${spec##*@}'" >&2; return 2; } ;;
            2) echo "$RS_NOTE" >&2; return 2 ;;
        esac
        Z list -H -p -t snapshot -o name,creation,logicalreferenced -s creation -d 1 "${zs%@*}" > "$WORK/dg" 2>"$WORK/e" \
            || { echo "zfs list migawek $dsn: $(head -1 "$WORK/e")" >&2; return 1; }
        read -r prev t0 t1 lr0 lr1 < <(awk -F'\t' -v s="$zs" '$1 == s { if (p != "") print p "\t" pc "\t" $2 "\t" (pl == "" ? "-" : pl) "\t" ($3 == "" ? "-" : $3); exit } { p = $1; pc = $2; pl = $3 }' "$WORK/dg")
        [ -n "${t1:-}" ] || { echo "brak migawki $spec albo nie ma przed nią żadnej -- nie ma pary" >&2; return 1; }
        L="$(size_of "" "$prev" "$zs")" || L=""
        p=""
        if [[ "$lr0$lr1" =~ ^[0-9]+$ && "$lr0" =~ ^[0-9]+$ && "$lr1" =~ ^[0-9]+$ ]] && [ -n "$L" ]; then p="$(new_pct "$((lr1 - lr0))" "$L")" || p=""; fi
        echo "para: ${UH:+$UH:}$prev -> $spec"
        # REV-20261217-B31: a set value printed once (${X:+a}${X:-b} printed both).
        if [ -n "$L" ]; then a="$((L / 1048576)) MiB"; else a="nieznany (zfs send -nP)"; fi
        if [ -n "$p" ]; then v="$p%"; else v="nie zmierzone"; fi
        echo "okno: $(date -d "@$t0" '+%F %T') .. $(date -d "@$t1" '+%F %T'); przyrost: $a; nowe dane: $v"
        # For the cap of a dataset-hours entry: the largest pair of this dataset in pairs.tsv
        # (pairs of at least min_mib) whose end lies in the last 8 days.
        mx="$(awk -F'\t' -v d="$dsn" -v lim=$(( $(date +%s) - 8 * 86400 )) \
            '$2 == d && $5 ~ /^[0-9]+$/ && $6 ~ /^[0-9]+$/ && $5 + 0 >= lim && $6 + 0 > m { m = $6 + 0; w0 = $4; w1 = $5 } END { if (m) printf "%.0f %s %s\n", m, w0, w1 }' "$STATE/pairs.tsv" 2>/dev/null)"
        # B32 (#S4): mawk prints a number over 2^31-1 with print as 5.71401e+09; printf %.0f
        # keeps every digit. A value that is still no integer prints no line, never an error.
        if [[ "$mx" =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]]; then
            read -r a t0x t1x <<< "$mx"
            echo "największa para z ostatnich 8 dni (pairs.tsv): $((a / 1048576)) MiB, $(date -d "@$t0x" '+%F %H:%M')..$(date -d "@$t1x" '+%H:%M')"
        else
            echo "największa para z ostatnich 8 dni (pairs.tsv): brak par od min_mib w górę"
        fi
        known_load
        [ -z "$KL_NOTE" ] || echo "UWAGA: $KL_NOTE"
        n=0
        while IFS=$'\t' read -r src id_ c arg cap why mn ex; do
            [ "$c" = dataset-hours ] || continue
            dh_match "$arg" "$dsn" "$t0" "$t1"
            case $? in
                1) continue ;;
                2) v="$DH_NOTE -- alarm" ;;
                *) if [ -z "$L" ] || [ "$L" -gt $((cap * 1048576)) ]; then v="para w godzinach, ale przyrost ponad pułap $cap MiB albo nieznany -- alarm"
                   elif [ "$mn" != - ] && { [ -z "$p" ] || [ "$p" -lt "$mn" ]; }; then v="para w godzinach, ale nowe dane ${p:-nie zmierzone}${p:+%} < wymagane $mn% -- alarm"
                   else v="POTWIERDZONA, para w godzinach ${arg##*|}, przyrost poniżej pułapu $cap MiB -- bez alarmu"; fi ;;
            esac
            [ "$n" -eq 0 ] && echo "okna godzin dla $dsn:"
            n=$((n + 1))
            echo "  $id_ ($src, $why${ex:+$([ "$ex" != - ] && echo ", ważny do $ex")}): $v"
        done < "$WORK/kl"
        if [ "$rem" -eq 1 ]; then
            echo "dataset źródła zdalnego: znane przyczyny zdarzeń Windows sprawdza strażnik na źródle, tu tylko okna godzin (dysk VM: przed alarmem strażnik czyta werdykt źródła)"
            echo "okno godzin dla datasetu: zfs-backup.sh growth-known add ID --dataset=$dsn --hours=GG-GG --cap=MiB --why='opis' [--expires=RRRR-MM-DD]"
            [ "$n" -gt 0 ]; return $?
        fi
        if ! vm_of "$dsn"; then
            echo "znane przyczyny zdarzeń Windows nie do sprawdzenia: $KV_NOTE"
            echo "okno godzin dla datasetu: zfs-backup.sh growth-known add ID --dataset=$dsn --hours=GG-GG --cap=MiB --why='opis' [--expires=RRRR-MM-DD]"
            [ "$n" -gt 0 ]; return $?
        fi
        echo "znane przyczyny (VM $KV_ID):"
        while IFS=$'\t' read -r src id_ c arg cap why mn ex; do
            [ "$c" = dataset-hours ] && continue
            if ! cause_count "$KV_ID" "$t0" "$t1" "$c" "$arg"; then echo "  $id_ ($src): brak odpowiedzi z VM ($KQ_OUT)"; continue; fi
            if [ "$KQ_N" -eq 0 ]; then v="nie"
            elif [ -z "$L" ] || [ "$L" -gt $((cap * 1048576)) ]; then v="potwierdzona, ale przyrost ponad pułap $cap MiB albo nieznany -- alarm"
            elif [ "$mn" != - ] && { [ -z "$p" ] || [ "$p" -lt "$mn" ]; }; then v="potwierdzona, ale nowe dane ${p:-nie zmierzone}${p:+%} < wymagane $mn% -- alarm"
            else v="POTWIERDZONA, przyrost poniżej pułapu $cap MiB$([ "$mn" != - ] && echo ", nowe dane $p% >= $mn%") -- bez alarmu"; fi
            echo "  $id_ ($src, $why${ex:+$([ "$ex" != - ] && echo ", ważny do $ex")}): $KQ_N zdarzeń -- $v"
        done < "$WORK/kl"
        echo "zdarzenia gościa w oknie (dziennik|dostawca, ID|liczba; do 25 grup na dziennik):"
        guest_ps "$KV_ID" "$(ps_window "$t0" "$t1")foreach(\$l in @('System','Application')){Get-WinEvent -FilterHashtable @{LogName=\$l;StartTime=\$s;EndTime=\$e} -ErrorAction SilentlyContinue | Group-Object ProviderName,Id | Sort-Object Count -Descending | Select-Object -First 25 | ForEach-Object {'EV|'+\$l+'|'+\$_.Name+'|'+\$_.Count}}"
        n=""; guest_out data && n="$(printf '%s\n' "$KQ_DATA" | tr -d '\r' | grep '^EV|' | sed 's/^EV|/  /')"
        if [ -n "$n" ]; then printf '%s\n' "$n"; else echo "  (brak odpowiedzi albo brak zdarzeń: $(kq_note))"; fi
        echo "dopisanie przyczyny: zfs-backup.sh growth-known add ID --event='DZIENNIK|DOSTAWCA|ID[,ID]' --cap=MiB --why='opis' [--min-new=PROCENT] [--expires=RRRR-MM-DD] (okno godzin dla datasetu: --dataset=DATASET --hours=GG-GG zamiast --event)"
        return 0 ;;
    esac
}
# B32 (#S4): the verb runs in a subshell. A shell error in it (an arithmetic expansion) aborts
# the whole if-list without its exit, and the script went on into a --plan run (measured).
if [ -n "$MODE" ]; then ( known_cmd "$@" ); exit $?; fi

# ---- #A5 step 2 (D4, REV-20261216-B30; owner 2026-12-16 "Droga A", "Tak, 1 bieg") ---------
# COLLECTOR: src_verdict <dataset> <start guid> <end guid> <L> <dlr> <t1> -- a hot pair of a local
# replica zvol vm-<id>-disk-<n> (no VM disk here). The source's verdicts come through
# "zfs-backup.sh growth-verdicts" (the relationship's account and key; no root on the source),
# once per dataset and run. Snapshot GUIDs survive send/receive, so the pair is the chain of the
# source's pairs from the end GUID back to the start GUID, each of the same dataset (the replica
# name ends in /<source name>).
# With a 7th argument, <account@host> (#A6, owner 2026-12-23): the dataset lives on that source
# itself. The file is read with the ssh options of the relation's own line (SSHO, set by
# use_src for this dataset: account, key, host-key checking), and the names must be equal.
# The caller keeps other datasets out: only VM disks ever get a verdict.
#   0: every link small or known, at least one known, L under the least cap and the share of new
#      data at least the largest min_new -> SV_WHY;
#   2: no verdict for the end GUID, the source has not run since the end snapshot, and this pair
#      did not wait yet -> it waits one run ($STATE/defer, not seen);
#   1: alarm, SV_NOTE says why (no relationship, no answer, a bad line, a broken chain, "none").
# Only markers of EARLIER runs count as a wait ($WORK/defer0, copied before the loop): one source
# pair can be judged twice in a run, as the source's dataset and as its replica here (same GUIDs).
declare -A SV_FILE=() SV_ERR=()
# The source's own file, at its fixed place; this host's ZFS_GROWTH_VERDICTS says nothing about it.
# The source's file is read only when it and its directory are root's alone (not a link, no write for
# group or others): else a non-root account of the source could write a verdict that silences an alarm
# (REV-20261223-B43 N1). The command runs on the source, in the account's shell, no root needed.
# The same line stands in zfs-backup.sh (the zfsbackup suite compares them).
GROWTH_VERDICTS_READ='f=/var/lib/zfs-growth-verdicts/verdicts.tsv; x=$(find "${f%/*}" "$f" -maxdepth 0 \( ! -uid 0 -o -perm /022 -o -type l \) -print -quit) || exit 1; [ -z "$x" ] || { echo "nie ufam $x: prawo zapisu ma tam nie tylko root" >&2; exit 1; }; cat -- "$f"'
src_verdict() {
    local dsn="$1" pg="$2" g="$3" L="$4" dlr="$5" t1="$6" uh="${7:-}" k f x r st ran cap mn ids p
    SV_WHY=""; SV_NOTE=""
    # The same dataset name can be a replica here and a disk on a source: one answer for each.
    k="${uh:+$uh:}$dsn"
    if [ -z "${SV_FILE[$k]+x}" ]; then
        f="$WORK/sv.${#SV_FILE[@]}"; SV_FILE[$k]="$f"; SV_ERR[$k]=""; : > "$f"
        if [ -n "$uh" ]; then
            if ! timeout 120 ssh -n "${SSHO[@]}" "$uh" "$GROWTH_VERDICTS_READ" > "$f" 2> "$WORK/sv.err"; then
                x="$(grep -v '^[[:space:]]*$' "$WORK/sv.err" | tail -1 | tr -c '[:print:]' ' ' | cut -c1-200)"
                SV_ERR[$k]="${x:-źródło $uh nie odpowiedziało}"
            fi
        else
            # zfs-backup.sh runs as root and sources its lib-*.sh: all of them must be trusted.
            trusted_path "$BACKUP" || SV_ERR[$k]="nie ufam $BACKUP"
            for x in "$(dirname "$BACKUP")"/lib-*.sh; do
                [ -z "${SV_ERR[$k]}" ] && [ -e "$x" ] || continue
                trusted_path "$x" || SV_ERR[$k]="nie ufam $x"
            done
            if [ -z "${SV_ERR[$k]}" ] && ! timeout 120 bash "$BACKUP" growth-verdicts "$dsn" > "$f" 2> "$WORK/sv.err" < /dev/null; then
                x="$(grep -v '^[[:space:]]*$' "$WORK/sv.err" | tail -1 | tr -c '[:print:]' ' ' | cut -c1-200)"
                SV_ERR[$k]="${x:-zfs-backup growth-verdicts nie odpowiedział}"
            fi
        fi
    fi
    [ -z "${SV_ERR[$k]}" ] || { SV_NOTE="brak werdyktu źródła: ${SV_ERR[$k]}"; return 1; }
    # Every number is checked for its form and range before anything counts with it (REV-20261223-B43
    # F1): $(( )) on "1e+23" or "0900" breaks off the whole loop over the datasets: no alarm for this
    # pair and none of the datasets after it judged; [ ] on a number over 64 bits fails, which read as
    # "not run yet, wait". Cap up to 7 digits and min_new 0..100 as in known_valid; times up to 10
    # digits; L up to 19 (nothing here counts with the file's L). GUIDs stay text.
    r="$(awk -F'\t' -v d="$dsn" -v same="${uh:+1}" -v pg="$pg" -v g="$g" '
        function num(s, n) { return s ~ /^(0|[1-9][0-9]*)$/ && length(s) <= n }
        NR == 1 { ran = substr($0, 7); if (substr($0, 1, 6) != "# ran " || !num(ran, 10)) { bad = 1; exit } next }
        NF != 8 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $3 !~ /^[A-Za-z0-9_.:\/-]+$/ \
            || $4 !~ /^(small|none|known:[A-Za-z0-9_.-]+)$/ || !num($5, 19) \
            || !($6 == "-" || num($6, 7)) || !($7 == "-" || (num($7, 3) && $7 + 0 <= 100)) || !num($8, 10) \
            || ($4 ~ /^known:/ && $6 == "-") { bad = 1; exit }
        # N1 (round 2): two lines for one end GUID are ambiguous -- the whole file is rejected.
        (($1 "") in ALL) { bad = 1; exit }
        { ALL[$1 ""] = 1 }
        same ? ($3 == d) : (length(d) > length($3) && substr(d, length(d) - length($3)) == "/" $3) { S[$1] = $2; V[$1] = $4; CP[$1] = $6; MN[$1] = $7 }
        END {
            if (bad || ran == "") { print "bad"; exit }
            cur = g; k = 0; cap = -1; mn = -1; known = 0; ids = ""
            # GUIDs are 64-bit: compared and keyed as text ("" forces it), never as doubles.
            while ((cur "") != (pg "")) {
                if (!(cur in S)) { print "missing\t" ran; exit }
                if (V[cur] == "none") { print "none\t" ran; exit }
                if (V[cur] ~ /^known:/) {
                    known = 1; id = substr(V[cur], 7)
                    if (index("," ids ",", "," id ",") == 0) ids = ids (ids == "" ? "" : ",") id
                    if (cap < 0 || CP[cur] + 0 < cap) cap = CP[cur] + 0
                    if (MN[cur] != "-" && MN[cur] + 0 > mn) mn = MN[cur] + 0
                }
                cur = S[cur]
                if (++k > 1000) { print "bad"; exit }
            }
            if (!known) { print "small\t" ran; exit }
            print "known\t" ran "\t" cap "\t" mn "\t" ids
        }' "${SV_FILE[$k]}")"
    IFS=$'\t' read -r st ran cap mn ids <<< "$r"
    case "$st" in
        known)
            if [ "$L" -gt $((cap * 1048576)) ]; then
                SV_NOTE="werdykt źródła: TAK ($ids), ale przyrost tutaj ponad pułap $cap MiB"; return 1
            fi
            if [ "$mn" -ge 0 ]; then
                if ! p="$(new_pct "$dlr" "$L")"; then SV_NOTE="werdykt źródła: TAK ($ids), ale tutaj brak pomiaru nowych danych, wymagane co najmniej $mn%"; return 1; fi
                if [ "$p" -lt "$mn" ]; then SV_NOTE="werdykt źródła: TAK ($ids), ale tutaj nowe dane $p% przyrostu, wymagane co najmniej $mn%"; return 1; fi
            fi
            SV_WHY="$ids -- werdykt źródła (strażnik źródła sprawdził VM), przyrost tutaj poniżej pułapu $cap MiB"
            return 0 ;;
        none|small) SV_NOTE="werdykt źródła: brak znanej przyczyny w tej parze"; return 1 ;;
        missing)
            if [ "$ran" -ge "$t1" ]; then SV_NOTE="brak werdyktu źródła (strażnik źródła sprawdzał po tej migawce)"; return 1; fi
            if awk -F'\t' -v k="$g" '($1 "") == (k "") { f = 1; exit } END { exit !f }' "$WORK/defer0" 2>/dev/null; then
                SV_NOTE="brak werdyktu źródła (czekał jeden bieg)"; return 1
            fi
            # The same age rule that removes a wait marker forces the alarm: a pair older than
            # DEFER_MAX may have lost its marker, so it never waits (REV-20261216-B30 F1, round 2).
            if [ "$t1" -lt $((RUN0 - DEFER_MAX)) ]; then SV_NOTE="brak werdyktu źródła (migawka starsza niż 2 dni)"; return 1; fi
            return 2 ;;
        *) SV_NOTE="brak werdyktu źródła: zły plik werdyktów źródła"; return 1 ;;
    esac
}
# SOURCE: src_write -- every run, with or without a config (a pull source has none, U173). Each
# pair of consecutive snapshots of a local zvol vm-<id>-disk-<n> of a running Windows VM here,
# ending in the last 2 days and not judged yet: small (L under min_mib), known:<id> (known_check
# proved it; its cap and least share of new data go along) or none. No mail: the collector that
# sees the replica decides. The file: "# ran <start of this run>", then end guid, start guid,
# dataset, verdict, L, cap, min_new, end time; lines of the last 8 days; written whole and
# renamed, 0644 (zvol names and GUIDs, which zfs list shows to any user anyway), in a directory
# only root may write (checked each run): a non-root account must not forge a verdict.
src_write() {
    local now z n g c lr pn pg pc plr hit L dlr v cap mn prev vd t
    now="$(date +%s)"
    use_src "" ""
    vd="$(dirname "$VERDICTS")"
    [ -d "$vd" ] || mkdir -m 0755 "$vd" 2>/dev/null
    trusted_path "$vd" || { err "nie ufam katalogowi werdyktów #A5 $vd (właściciel inny niż root albo zapisywalny dla grupy/innych)"; return; }
    : > "$WORK/vn"; : > "$WORK/vo"; : > "$WORK/zv"
    # N1 (round 2): earlier lines are kept only from a file root alone may have written; else the
    # pairs are judged again and the error mail says why.
    if [ -e "$VERDICTS" ] && ! trusted_path "$VERDICTS"; then
        err "nie ufam $VERDICTS (właściciel inny niż root albo zapisywalny dla grupy/innych) -- oceniam pary od nowa"
    elif [ -r "$VERDICTS" ]; then
        awk -F'\t' -v lim=$((now - 8 * 86400)) 'NR > 1 && NF == 8 && $1 ~ /^[0-9]+$/ && $8 ~ /^[0-9]+$/ && $8 + 0 >= lim' "$VERDICTS" > "$WORK/vo"
    fi
    if command -v qm > /dev/null 2>&1; then
        zfs list -H -o name -t volume > "$WORK/zv" 2> "$WORK/e" || { err "zfs list zvoli (werdykty #A5): $(head -1 "$WORK/e")"; : > "$WORK/zv"; }
    fi
    while IFS= read -r z; do
        [[ "${z##*/}" =~ ^vm-[0-9]+-disk-[0-9]+$ ]] || continue
        vm_of "$z" || continue
        if ! zfs list -H -p -t snapshot -o name,guid,creation,logicalreferenced -s creation -d 1 "$z" > "$WORK/vs" 2> "$WORK/e"; then
            err "zfs list migawek $z (werdykty #A5): $(head -1 "$WORK/e")"; continue
        fi
        prev=""
        while IFS=$'\t' read -r n g c lr; do
            [[ "$g" =~ ^[0-9]+$ && "$c" =~ ^[0-9]+$ ]] || { err "zły wiersz migawki w $z (werdykty #A5)"; break; }
            if [ -n "$prev" ] && [ "$c" -ge $((now - 2 * 86400)) ] \
               && ! awk -F'\t' -v k="$g" '($1 "") == (k "") { f = 1; exit } END { exit !f }' "$WORK/vo" "$WORK/vn"; then
                IFS=$'\t' read -r pn pg pc plr <<< "$prev"
                hit="$(awk -v k="$pg-$g" '$1 == k { print $2; exit }' "$STATE/cache" 2>/dev/null)"
                if [ -n "$hit" ]; then L="$hit"
                else L="$(size_of "" "$pn" "$n")" || { err "zfs send -nP -i $pn $n nie podał rozmiaru (werdykty #A5)"; break; }; fi
                dlr=-
                case "$lr$plr" in ''|*[!0-9]*) ;; *) [ -n "$lr" ] && [ -n "$plr" ] && dlr=$((lr - plr)) ;; esac
                v=none; cap=-; mn=-
                if [ "$L" -lt $((MINMIB * 1048576)) ]; then v=small
                elif known_check "$z" "$pc" "$c" "$L" "$dlr"; then v="known:${KC_WHY%% -- *}"; cap="$KC_CAP"; mn="$KC_MN"; fi
                printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$g" "$pg" "$z" "$v" "$L" "$cap" "$mn" "$c" >> "$WORK/vn"
            fi
            prev="$n	$g	$c	$lr"
        done < "$WORK/vs"
    done < "$WORK/zv"
    if t="$(mktemp "$vd/.verdicts.XXXXXX" 2>/dev/null)" \
       && { printf '# ran %s\n' "$RUN0"; cat "$WORK/vo" "$WORK/vn"; } > "$t" && chmod 0644 "$t" && mv -f "$t" "$VERDICTS"; then :
    else
        [ -n "${t:-}" ] && rm -f "$t"; err "nie da się zapisać werdyktów #A5 do $VERDICTS"
    fi
}

# ---- A7 part 1 (#D14, owner 2026-12-23): what changed, in the alarm of a file dataset --------
# Evidence only: it is read after every dataset has been judged, and no result of it stops, changes
# or silences an alarm. One limit for the whole run (CHG_SECS, at most CHG_PAIRS pairs), whatever
# the number of alarms. It runs in the background, because a zfs stuck in the kernel dies of no
# signal: changes_wait gives up on it, and it holds neither the run's lock (fd 9) nor the mail.
CHG_SECS=60; CHG_PAIRS=10; CHG_LINES=200000
in_range "${ZFS_GROWTH_DIFF_SECS:-}" 1 600 && CHG_SECS="$ZFS_GROWTH_DIFF_SECS"   # the suite shortens it
: > "$WORK/al"   # alarm pairs: dataset, start and end snapshot, their times, account@host and ssh options ("-": here)
# from_zfs <seconds> <command...>: its output to stdout, its exit code to $WORK/cr, and only the
# first 400 bytes of its errors to $WORK/ce -- the rest is read and dropped, because a remote source
# could otherwise fill this host's disk (REV-20261227-B47 F3).
from_zfs() {
    local s="$1"; shift
    : > "$WORK/ce"; echo 1 > "$WORK/cr"
    { { timeout -k 5 "$s" nice -n 19 "$@" 2>&1 1>&3 3>&-; echo "$?" > "$WORK/cr"; } \
        | { head -c 400 > "$WORK/ce"; cat > /dev/null; } 3>&-; } 3>&1
}
# changes_one <dataset> <start snapshot> <end snapshot> <seconds> <t0> <t1> -> one line of text (a
# zvol: changes_vm). Names come from users of the share: they are data in awk, never in a shell word; control
# and direction characters are taken out, and the length is cut.
changes_one() {
    local p t m mp st rcd why="" k v w top="" ext="" n=0 c=0 d=0 r=0 o=0 bad=0 over=0
    p="$(timeout "$4" zfs list -H -o type,mounted,mountpoint "$1" 2>/dev/null)" || { echo "lista zmian: brak (zfs list nie podał typu datasetu)"; return; }
    IFS=$'\t' read -r t m mp <<< "$p"
    [ "$t" != volume ] || { changes_vm "$2" "$3" "$4" "$5" "$6"; return; }
    [ "$t" = filesystem ] || { echo "lista zmian: brak (nieznany typ datasetu)"; return; }
    [ "$m" = yes ] || { echo "lista zmian: brak (dataset nie jest zamontowany)"; return; }
    from_zfs "$4" zfs diff -H -F "$2" "$3" \
        | LC_ALL=C CHG_MP="${mp%/}" awk -F'\t' -v max="$CHG_LINES" '
        # zfs diff writes a byte outside "!".."~" and the backslash as \0ooo.
        function dec(s,   o, i, q, b) {
            o = ""
            while ((i = index(s, "\\")) > 0) {
                o = o substr(s, 1, i - 1); q = substr(s, i + 1, 4)
                if (q ~ /^0[0-3][0-7][0-7]$/) {
                    b = substr(q, 2, 1) * 64 + substr(q, 3, 1) * 8 + substr(q, 4, 1)
                    o = o ((b < 32 || b == 127) ? "?" : sprintf("%c", b)); s = substr(s, i + 5)
                } else { o = o "?"; s = substr(s, i + 1) }
            }
            o = o s; gsub(/[\001-\037\177]/, "?", o); return o
        }
        function top(A, tag,   i, j, best) {   # the three largest, by count, then by name
            for (j = 0; j < 3; j++) {
                best = ""
                for (i in A) if (best == "" || A[i] > A[best] || (A[i] == A[best] && i < best)) best = i
                if (best == "") return
                print tag "\t" A[best] "\t" best; delete A[best]
            }
        }
        NR > max { over = 1; exit }
        $1 !~ /^[-+MR]$/ || length($2) != 1 || $3 !~ /^\// || ($1 == "R" ? (NF != 4 || $4 !~ /^\//) : (NF != 3 && !(NF == 4 && $4 ~ /^\([-+][0-9]+\)$/))) { bad++; next }
        $2 !~ /^[F\/@BC|=>P]$/ { bad++; next }   # "?" and any kind not known here
        $2 != "F" { other++; next }
        {
            C[$1]++; f = dec($1 == "R" ? $4 : $3)
            if (index(f, ENVIRON["CHG_MP"] "/") == 1) f = substr(f, length(ENVIRON["CHG_MP"]) + 2)
            k = split(f, q, "/")
            D[substr(k == 1 ? "(katalog główny)" : q[1] (k > 2 ? "/" q[2] : ""), 1, 80)]++
            if ($1 == "+" || $1 == "R") {
                x = q[k]; if (x ~ /^.+\.[^.]+$/) { sub(/^.*\./, "", x); x = "." tolower(x) } else x = "(bez rozszerzenia)"
                E[substr(x, 1, 20)]++
            }
        }
        END {
            print "n\t" C["+"] + 0 "\t" C["M"] + 0 "\t" C["-"] + 0 "\t" C["R"] + 0 "\t" other + 0 "\t" bad + 0 "\t" over + 0
            top(D, "d"); top(E, "e")
        }' > "$WORK/cs"
    st=$?; rcd="$(cat "$WORK/cr" 2>/dev/null)"
    while IFS=$'\t' read -r k v w; do
        case "$k" in
            n) IFS=$'\t' read -r n c d r o bad over <<< "$v	$w" ;;
            d) top="$top${top:+, }$w ($v)" ;;
            e) ext="$ext${ext:+, }$w ($v)" ;;
        esac
    done < "$WORK/cs"
    if [ "$over" = 1 ]; then why="ponad $CHG_LINES zmian"
    elif [ "$rcd" = 124 ] || [ "$rcd" = 137 ]; then why="limit czasu"
    elif [ "$rcd" != 0 ] || [ "$st" -ne 0 ]; then why="zfs diff: $(head -c 400 "$WORK/ce" | tr -cs '[:print:]' ' ' | cut -c1-150)"
    elif [ -s "$WORK/ce" ] || [ "$bad" != 0 ]; then why="zfs diff podał niezrozumiałe linie"; fi
    if [ -n "$why" ] && [ "$((n + c + d + r + o))" -eq 0 ]; then echo "lista zmian: brak ($why)"; return; fi
    printf '%s' "${why:+lista zmian NIEPEŁNA ($why), co najmniej: }pliki nowe $n, zmienione $c, usunięte $d, przemianowane $r; inne (katalogi, dowiązania) $o"
    printf '%s\n' "${top:+; najwięcej w: $top}${ext:+; rozszerzenia nowych i przemianowanych: $ext}"
}
# A8 (owner 2026-12-27): the same for a VM's disk, from the blocks `zfs send -i` of the pair
# carries. Nothing is mounted or made visible on the host, and nothing on the pool changes; a
# remote source is asked over the relationship's own ssh, as for the size. growth-ntfs.py reads
# the guest's data without privileges and only NTFS. Records are matched by their dates, not proved to
# be one file each (two volumes, a disk image or a shadow copy inside the guest), so the numbers are
# called estimates in every output (REV-20261227-B47 F2); contents and
# removed files are not judged, and the text says so.
NTFSPY="${ZFS_GROWTH_NTFS:-${_zb:+$(dirname "$_zb")/hostscripts/growth-ntfs.py}}"
[ -n "$NTFSPY" ] || NTFSPY=/root/scripts/zfs-snapshot-all/hostscripts/growth-ntfs.py
changes_vm() {   # <start snapshot> <end snapshot> <seconds> <t0> <t1>; UH and SSHO from use_src
    local prog k v w n="" c=0 end="" rcs rcr why="" top="" ext="" big="" src=(zfs send -i "$1" "$2")
    prog="$(cat "$NTFSPY" 2>/dev/null)" && [ -n "$prog" ] && command -v python3 >/dev/null && command -v setpriv >/dev/null \
        || { echo "lista zmian: brak (na tym hoście brak growth-ntfs.py, python3 albo setpriv)"; return; }
    echo 1 > "$WORK/rr"
    [ -z "$UH" ] || src=(ssh -n "${SSHO[@]}" "$UH" "zfs 'send' '-i' '$1' '$2'")
    from_zfs "$3" "${src[@]}" \
        | (cd / && timeout -k 5 "$(($3 + 5))" nice -n 19 setpriv --reuid=65534 --regid=65534 --clear-groups --no-new-privs \
            env -i PATH=/usr/bin:/bin python3 -I -c "$prog" "$4" "$5"; echo "$?" > "$WORK/rr") 2>/dev/null \
        | LC_ALL=C tr -d '\000-\010\013-\037\177' | head -c 4000 > "$WORK/cs"
    rcs="$(cat "$WORK/cr" 2>/dev/null)"; rcr="$(cat "$WORK/rr" 2>/dev/null)"
    while IFS=$'\t' read -r k v w; do
        case "$k" in
            n) [[ "$v" =~ ^[0-9]+$ && "$w" =~ ^[0-9]+$ ]] && { n=$v; c=$w; } ;;
            d) top="$top${top:+, }$w ($v)" ;;
            x) ext="$ext${ext:+, }${w/#-/(bez rozszerzenia)} ($v)" ;;
            f) [[ "$v" =~ ^[0-9]{1,18}$ ]] && big="$big${big:+, }$w ($((v / 1048576)) MiB)" ;;
            end) end="$v" ;;
        esac
    done < "$WORK/cs"
    if [ "$rcs" = 124 ] || [ "$rcs" = 137 ]; then why="limit czasu"
    elif [ "$rcr" != 0 ] || [ "$end" = "" ] || [ -z "$n" ]; then why="program czytający przerwany"
    elif [ "$rcs" != 0 ] && [ "$rcs" != 141 ]; then   # any failure, also one without a word (B47 F1)
        w="$(tr -cs '[:print:]' ' ' < "$WORK/ce" | cut -c1-150 | sed 's/^ *//; s/ *$//')"; why="zfs send: ${w:-kod ${rcs:-nieznany}}"
    elif [ "$end" = bad ]; then why="niezrozumiały strumień zfs send"
    elif [ "$end" != ok ] || [ "$rcs" != 0 ]; then why="ponad limit plików albo strumień urwany"; fi
    if [ $((${n:-0} + c)) -eq 0 ]; then
        echo "lista zmian: brak (${why:-nie znaleziono plików NTFS z datą z tego czasu: dysk Linux, BitLocker albo zmiany poza plikami})"; return
    fi
    printf '%s' "${why:+lista zmian NIEPEŁNA ($why); }w Windows szacunkowo, według zapisów NTFS z datą z tego czasu: nowe ok. $n, zmienione lub przemianowane ok. $c (przybliżenie: zapisy, foldery i rozszerzenia mogą się powtarzać albo brakować; treści i usuniętych nie sprawdzono)"
    printf '%s\n' "${top:+; najwięcej w: $top}${ext:+; rozszerzenia: $ext}${big:+; największe: $big}"
}
# A6 (owner 2027-01-01): what Windows wrote about defragmentation since the start of the pair, for a
# VM disk of this host. Information beside the alarm, never a reason to withhold it: a retrim or an encryption
# can run at the same time. Event 258 is written when a volume is done; its text, in the guest's
# language, names the operation and the volume and is quoted as it is (measured on Windows 10). The
# state and the last start of the ScheduledDefrag task speak for a run that has not ended yet.
# #P13 (owner 2027-01-01): a second line with the last start of Windows, its page files and the time of
# Defender's definitions: after a restart both are rewritten, for hours. No event names the page file,
# so the line gives the times and leaves the judgement to the reader. What was not read is left out.
windows_note() {   # <dataset> <t0> <t1> <seconds> -> one or two lines of text, or nothing when it is no running Windows VM's disk
    local k a b c ev="" st="" end="" bt="" pf="" av="" WORK="$WORK/df"
    mkdir -p "$WORK" && vm_of "$1" || return 0
    guest_ps "$KV_ID" "$(ps_window "$2" "$3")\$t=Get-ScheduledTask -TaskPath '\\Microsoft\\Windows\\Defrag\\' -TaskName 'ScheduledDefrag' -ErrorAction SilentlyContinue;if(\$t){\$r=(\$t | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue).LastRunTime;\$u=0;if(\$r){\$u=([DateTimeOffset]\$r).ToUnixTimeSeconds()};Write-Output ('T|'+[string]\$t.State+'|'+\$u)};Get-WinEvent -FilterHashtable @{LogName='Application';ProviderName='Microsoft-Windows-Defrag';Id=258;StartTime=\$s} -Oldest -MaxEvents 5 -ErrorAction SilentlyContinue | ForEach-Object {'E|'+([DateTimeOffset]\$_.TimeCreated).ToUnixTimeSeconds()+'|'+[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]\$_.Message))};\$o=Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue;if(\$o){Write-Output ('B|'+([DateTimeOffset]\$o.LastBootUpTime).ToUnixTimeSeconds())};Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue | ForEach-Object {Write-Output ('P|'+\$_.AllocatedBaseSize+'|'+\$_.CurrentUsage+'|'+\$_.Name)};\$d=(Get-MpComputerStatus -ErrorAction SilentlyContinue).AntivirusSignatureLastUpdated;if(\$d){Write-Output ('D|'+([DateTimeOffset]\$d).ToUnixTimeSeconds())};Write-Output 'Z'" "$4"
    guest_out data || { echo "defragmentacja: nie sprawdzono (VM $KV_ID: $(kq_note))"; return 0; }
    while IFS='|' read -r k a b c; do
        case "$k" in
            T) [[ "$a" =~ ^[A-Za-z]{1,20}$ && "$b" =~ ^[0-9]{1,10}$ ]] || continue
               case "$a" in Ready) a="włączone" ;; Disabled) a="wyłączone" ;; Running) a="działa teraz" ;; esac
               st="$a$([ "$b" -lt 1000000000 ] || date -d "@$b" '+, ostatni start %Y-%m-%d %H:%M')" ;;
            E) [[ "$a" =~ ^[0-9]{1,10}$ && "$b" =~ ^[A-Za-z0-9+/=]{1,2000}$ ]] || continue
               ev="$ev${ev:+, }$(date -d "@$a" '+%Y-%m-%d %H:%M') „$(printf '%s' "$b" | base64 -d 2>/dev/null | LC_ALL=C tr -s '\000-\037\177' ' ' | head -c 200)”" ;;
            B) [[ "$a" =~ ^[0-9]{1,10}$ ]] && bt="; ostatni start $(date -d "@$a" '+%Y-%m-%d %H:%M')" ;;
            P) [[ "$a" =~ ^[0-9]{1,9}$ && "$b" =~ ^[0-9]{1,9}$ && "$c" =~ ^[A-Za-z]:[[:print:]]{1,100}$ ]] && pf="$pf; plik stronicowania $c $a MB, zajęte $b MB" ;;
            D) [[ "$a" =~ ^[0-9]{1,10}$ ]] && av="; definicje Defendera z $(date -d "@$a" '+%Y-%m-%d %H:%M')" ;;
            Z) end=1 ;;
        esac
    done <<< "$(printf '%s\n' "$KQ_DATA" | tr -d '\r' | head -n 20)"   # a longer answer loses its end mark: not used
    [ -n "$end" ] || { echo "defragmentacja: nie sprawdzono (VM $KV_ID: odpowiedź niepełna)"; return 0; }
    echo "defragmentacja w Windows (VM $KV_ID; tylko informacja, nie wyklucza szyfrowania): ${ev:-brak zapisu o zakończeniu od początku pary}; zadanie ScheduledDefrag: ${st:-stan nieznany}"
    a="$bt$pf$av"; [ -z "$a" ] || echo "praca Windows (VM $KV_ID; tylko informacja, nie wyklucza szyfrowania): ${a#; }"
}
changes_all() {
    local d a b t0 t1 uh so left n=0 all end=$((SECONDS + CHG_SECS)) x a0
    all="$(grep -c . "$WORK/al")"
    while IFS=$'\t' read -r d a b t0 t1 uh so; do
        n=$((n + 1)); left=$((end - SECONDS))
        if [ "$n" -gt "$CHG_PAIRS" ]; then echo "  dalsze pary ($((all - CHG_PAIRS))): lista zmian pominięta (limit $CHG_PAIRS par)"; break; fi
        if [ "$left" -lt 1 ]; then echo "  ${b:-$d}: lista zmian: brak (limit czasu biegu)"; continue; fi
        [ "$uh" != - ] || uh=""
        use_src "$uh" "$so"
        if [ -n "$uh" ]; then x="$(changes_vm "$a" "$b" "$left" "$t0" "$t1" < /dev/null)"
        else
            # first, and at most half of the run's time: a large pair's list can take all that is left
            x="$([ "$left" -lt 10 ] || windows_note "$d" "$t0" "$t1" "$((CHG_SECS / 2 < left ? CHG_SECS / 2 : left))" < /dev/null)"
            [ -z "$x" ] || { while IFS= read -r a0; do printf '  %s: %s\n' "$b" "$a0"; done <<< "$x"; left=$((end - SECONDS)); [ "$left" -gt 0 ] || left=1; }
            x="$(changes_one "$d" "$a" "$b" "$left" "$t0" "$t1" < /dev/null)"
        fi
        [ -z "$x" ] || printf '  %s: %s\n' "${uh:+$uh:}$b" "$x"
    done < "$WORK/al"
}
# changes_wait -> CHANGES: the lines ready within the limit (and 10 s for the kill), else what is there.
changes_wait() {
    local pid end=$((SECONDS + CHG_SECS + 10))
    CHANGES=""
    [ -s "$WORK/al" ] || return 0
    changes_all > "$WORK/chg" 2> /dev/null < /dev/null 9>&- & pid=$!
    while kill -0 "$pid" 2>/dev/null && [ "$SECONDS" -lt "$end" ]; do sleep 0.2; done
    if kill -0 "$pid" 2>/dev/null; then
        kill "$pid" 2>/dev/null; echo "  lista zmian: przerwana (zfs nie odpowiada)" >> "$WORK/chg"
    else wait "$pid" 2>/dev/null || echo "  lista zmian: przerwana (błąd)" >> "$WORK/chg"; fi
    # Names may hold any bytes: only valid UTF-8, without C1 controls and direction marks.
    CHANGES="$(iconv -f UTF-8 -t UTF-8 -c "$WORK/chg" 2>/dev/null | LC_ALL=C sed 's/\xc2[\x80-\x9f]//g; s/\xe2\x80[\x8b-\x8f\xa8-\xae]//g; s/\xe2\x81[\xa0-\xaf]//g')"
    [ -n "$CHANGES" ] || CHANGES="$(LC_ALL=C tr -cd '\012\040-\176' < "$WORK/chg")"
}

# Owner 2026-12-16 ("Tak", to keeping the features of each pair, to build signatures of the
# processes behind a growth later): one line per judged pair of at least MIN MiB into
# $STATE/pairs.tsv -- run, dataset, snapshot, window (t0 t1), L, C, rate, median rate, change
# of logical data, verdict (ok | alarm | znana:<id> | czeka: waits a run for the source's
# verdict, B30), note. Lines of one run share RUN0, so a cascade over datasets can be counted. An alarm pair is logged again on each run until its
# mail goes out (it enters seen only then).
RUN0="$(date +%s)"
DEFER_MAX=172800   # B30: the source's verdict is waited for only while the end snapshot is under 2 days old
vec() { [ "$PLAN" -eq 1 ] || [ "$L" -lt $((MINMIB * 1048576)) ] || printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$RUN0" "$ds" "$bn" "$t0" "$t1" "$L" "$C" "$rate" "$med" "${dlr:--}" "$1" "${KC_NOTE:--}" >> "$STATE/pairs.tsv" 2>/dev/null; }
alarms=""; alarm_guids=""; nds=0; asub=""; nrem=0
cat "$STATE/defer" > "$WORK/defer0" 2>/dev/null   # the waits of earlier runs (src_verdict)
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
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$g" "$L" "$C" "$((L / dt))" "$dlr" "$pc" "$c" "$pg" >> "$WORK/p"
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
    while IFS=$'\t' read -r bn bg L C rate dlr t0 t1 bpg; do
        i=$((i + 1))
        [ "$i" -ge 4 ] || continue                                   # potrzeba 3 par historii
        if [ "$init" -eq 0 ] && [ "$i" -lt "$npairs" ]; then
            [ "$PLAN" -eq 1 ] || printf '%s\n' "$bg" >> "$STATE/seen"; continue
        fi
        grep -qxF "$bg" "$STATE/seen" 2>/dev/null && continue
        med="$(head -n $((i - 1)) "$WORK/p" | cut -f5 | sort -n | awk '{ v[NR] = $1 } END { if (NR % 2) print v[(NR + 1) / 2]; else printf "%.0f\n", int((v[NR / 2] + v[NR / 2 + 1]) / 2) }')"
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
        KC_WHY=""; KC_NOTE=""; KC_NOVM=0; sv=1
        if [ "$hot" -eq 1 ]; then
            # $ds is $dsn for a local dataset. #M2 (owner 2026-12-21): a remote source's dataset
            # goes under the name pairs.tsv gives it (ACCOUNT@HOST:DATASET): this host's hours
            # entries only, no guest is asked.
            if known_check "$ds" "$t0" "$t1" "$L" "$dlr"; then sv=0
            else
                # Is there a source whose guard may have judged it? B30: a zvol that is no VM disk
                # here -- a replica. #A6 (owner 2026-12-23): a VM disk on a remote source ("snapshots
                # on the source only"). Any other dataset has no verdict and must not wait for one.
                askv=$KC_NOVM
                [ -n "$uh" ] && [[ "${dsn##*/}" =~ ^vm-[0-9]+-disk-[0-9]+$ ]] && askv=1
                if [ "$askv" -eq 1 ]; then
                    src_verdict "$dsn" "$bpg" "$bg" "$L" "$dlr" "$t1" "$uh"; sv=$?
                    case "$sv" in 0) KC_WHY="$SV_WHY" ;; *) KC_NOTE="${KC_NOTE:+$KC_NOTE; }$SV_NOTE" ;; esac
                fi
            fi
        fi
        if [ "$sv" -eq 2 ]; then
            # Owner 2026-12-16 "Tak, 1 bieg": not seen, so the next run judges it again.
            KC_NOTE="czeka jeden bieg na werdykt źródła"; vec czeka
            if [ "$PLAN" -eq 1 ]; then echo "$line -- czeka jeden bieg na werdykt źródła"
            else say "czeka jeden bieg na werdykt źródła: $line"; printf '%s\t%s\n' "$bg" "$t1" >> "$STATE/defer"; fi
            continue
        fi
        if [ "$sv" -eq 0 ]; then
            vec "znana:${KC_WHY%% -- *}"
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
        if [ "$hot" -eq 1 ]; then vec alarm; else vec ok; fi
        if [ "$hot" -eq 1 ]; then
            # Para z alarmem trafia do seen dopiero po wysłanym alercie (niżej).
            if [ "$PLAN" -eq 1 ]; then echo "$line -- ALARM"; else alarms="$alarms
  $line"; alarm_guids="$alarm_guids $bg"
                # A7, A8: the pair for the list of changed files; of a remote source only VM disks.
                [ -n "$uh" ] && ! [[ "${dsn##*/}" =~ ^vm-[0-9]+-disk-[0-9]+$ ]] || printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$dsn" "$(awk -F'\t' -v g="$bpg" '($2 "") == (g "") { print $1; f = 1; exit } END { if (!f) print "-" }' "$WORK/s")" "$bn" "$t0" "$t1" "${uh:--}" "${so:--}" >> "$WORK/al"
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

# REV-20261216-B30 F1 (round 2): a wait marker ("end GUID<TAB>end snapshot time") leaves only by
# age (its snapshot older than DEFER_MAX; src_verdict alarms at once for such a pair, so losing
# the marker never buys a second wait), never by a count: other pending pairs must not evict it.
[ "$PLAN" -eq 0 ] && [ -f "$STATE/defer" ] \
    && awk -F'\t' -v lim=$((RUN0 - DEFER_MAX)) 'NF == 2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $2 + 0 >= lim' "$STATE/defer" > "$WORK/k" 2>/dev/null \
    && cat "$WORK/k" > "$STATE/defer"
[ "$PLAN" -eq 0 ] && tail -n 5000 "$STATE/cache" > "$WORK/c" 2>/dev/null && cat "$WORK/c" > "$STATE/cache"
[ "$PLAN" -eq 0 ] && [ -f "$STATE/known" ] && tail -n 2000 "$STATE/known" > "$WORK/k" 2>/dev/null && cat "$WORK/k" > "$STATE/known"
[ "$PLAN" -eq 0 ] && [ -f "$STATE/pairs.tsv" ] && tail -n 20000 "$STATE/pairs.tsv" > "$WORK/k" 2>/dev/null && cat "$WORK/k" > "$STATE/pairs.tsv"
[ "$PLAN" -eq 0 ] && { grep "^init" "$STATE/seen"; grep -v "^init" "$STATE/seen" | tail -n 20000; } > "$WORK/sn" 2>/dev/null && cat "$WORK/sn" > "$STATE/seen"
rc=0
if [ -n "$alarms" ]; then
    rc=1
    say "PODEJRZANY PRZYROST:$alarms"
    sub="$HOST: PODEJRZANY PRZYROST danych (możliwe szyfrowanie)"
    [ -n "$asub" ] && sub="$HOST: PODEJRZANY PRZYROST danych na źródle $asub$([ "$nrem" -gt 1 ] && echo " i $((nrem - 1)) inne") (możliwe szyfrowanie)"
    changes_wait
    [ -z "$CHANGES" ] || { say "zmienione pliki:
$CHANGES"; alarms="$alarms
Co się zmieniło w plikach między migawkami:
$CHANGES"; }
    if alert "$sub" "Przyrost między migawkami jest wielokrotnie większy niż zwykle i prawie się nie kompresuje -- tak wygląda szyfrowanie plików (ransomware), ale też np. wgranie dużej ilości już skompresowanych danych.$alarms
Strażnik niczego nie zatrzymał (tylko alarm). Sprawdź, co się dzieje na tym datasecie, zanim retencja usunie starsze, czyste migawki."; then
        for g in $alarm_guids; do printf '%s\n' "$g" >> "$STATE/seen"; done
    fi
fi
# B30: this host's verdicts for its own Windows VM disks (a collector of its replicas reads
# them) -- after the alarm mail, so guest queries never delay it; before the error mail, which
# reports their failures too.
[ "$PLAN" -eq 0 ] && src_write
if [ -n "$errs" ]; then
    rc=1
    alert "$HOST: strażnik przyrostu NIE działa w całości" "Nie dało się sprawdzić części datasetów -- dla nich nie ma ochrony:$errs"
fi
[ "$PLAN" -eq 1 ] && [ "$nds" -eq 0 ] && [ -z "$errs" ] && echo "Brak naszych datasetów (linii retencji, lokalnych ani zdalnych) na tym hoście."
exit "$rc"
