# zfs-snapshot-all — esencja

Wersja angielska: [ESSENTIALS.md](../en/ESSENTIALS.md).

Pakiet robi migawki ZFS, kopiuje je na drugi host (albo na dysk), przycina według retencji i pilnuje, czy
kopie są świeże. Jeden host — **kolektor** — zarządza całością: zakłada relacje, trzyma kopie, wysyła maile.
Wszystko w bashu, zadania chodzą z crona, a do codziennej pracy jest tekstowe GUI w konsoli serwera.

## Pojęcia

| pojęcie | znaczy |
|---|---|
| **relacja** | para: kolektor + host źródłowy (albo sam kolektor), wybrane datasety i harmonogram; ma nazwę |
| rodzaje relacji | **backup** (kolektor pobiera kopie i trzyma własną historię), **lustro** (to samo co na źródle), **kopia lokalna** (na tym samym hoście), **migawki lokalne / zdalne** (same migawki, bez kopii) |
| **szablon** | ile migawek trzymać na każdym szczeblu (godzinne, dobowe, tygodniowe…); w GUI do wyboru `default`, `full`, `d7h24`, `d30h24`, `m12w4d7h24-gfs`. Szablon służy tylko do założenia relacji (albo ponownie, wyborem szablonu w „Zmień relację”); po ręcznej zmianie szczebli (także liczb źródła w tym samym oknie co wybór szablonu) relacja jest „bez szablonu”; nazwa szablonu w rekordzie mówi tylko, z czego relacja powstała -- nic jej potem samo nie nakłada (`edit-relation` wymaga `--profile=`), a jej ustawienia można zapisać jako nowy szablon |
| **replika** | kopia kopii na osobny nośnik (USB albo druga pula), raz na dobę w nocy |
| **pasywnie** (kopia, replika) | przenosi migawki, które już są na źródle — stan z chwili ostatniej z nich, **nie stan bieżący**; dataset bez migawek nie jest kopiowany. Replika zawsze działa pasywnie. Bieżący stan daje tylko kopia z własnymi migawkami (robi migawkę sama). Migawek zarezerwowanych przez Proxmoksa (`__replicate_`, `vzdump`, `__migration__`) kopia pasywna nigdy nie bierze za najnowsze |
| **strażnik** | sprawdza wiek najnowszej migawki i alarmuje, gdy kopia przestała przychodzić |

## Pierwsze uruchomienie

1. Na kolektorze, jako root: pobierz pakiet i przygotuj host.

   ```bash
   apt-get install -y git      # świeży Proxmox nie ma gita
   git clone https://github.com/AdalbertKing/zfsbackup.git /root/scripts/zfs-snapshot-all
   cd /root/scripts/zfs-snapshot-all
   ./deploy.sh --backup-user=zfsbackup
   ```

   Jeśli `/root/scripts/zfs-snapshot-all` już istnieje (stare skrypty, bez `.git`), `git clone` tam się nie powiedzie:
   sprawdź w `crontab -l` roota, czy coś stamtąd chodzi, i odsuń katalog, np.
   `mv /root/scripts/zfs-snapshot-all /root/scripts/zfs-snapshot-all.old-RRRRMMDD`. Na źródle kreator
   sprawdza to samo i odmawia, zanim cokolwiek zmieni; gita na źródle doinstalowuje sam.

   To samo robi jeden skrypt, także na hoście ze starymi skryptami w tym katalogu:
   `bash install.sh --check` (niczego nie zmienia), potem `bash install.sh --move-old`
   (odsuwa stary katalog, zapisuje kopię crontaba roota i przepina jego linie na odsunięty katalog).
   Skrypt pobierzesz: `wget -O install.sh https://raw.githubusercontent.com/AdalbertKing/zfsbackup/main/install.sh`.
   Opcje, których nie zna (`--allow-quiesce`, `--grant-datasets=...`), przekazuje do `deploy.sh`.
   Adres alertów i wysyłka przez skrzynkę dostawcy, gdy port 25 jest zablokowany:
   `bash install.sh --email=ty@example.com --smtp-relay=smtp.example.com:587 --smtp-user=ty@example.com`
   (hasło pytane w terminalu; szczegóły: WDROZENIE-PROXMOX.md, „Wysyłka przez skrzynkę dostawcy poczty”).

   Bez opcji `deploy.sh` nadaje kontu uprawnienia na `rpool/data` i `rpool/ROOT/pve-1` (domyślne datasety
   Proxmoksa). Na hoście z innymi pulami podaj własne: `./deploy.sh --backup-user=zfsbackup --grant-datasets=hdd`
   (kilka po przecinku). Listę datasetów pokazuje `zfs list -H -o name`.

2. Uruchom GUI i załóż pierwszą relację: **F3 Relacje**, klawisz **Ins**. Kreator pyta o rodzaj relacji,
   host źródłowy, datasety, cel, szablon, ile migawek zostaje na źródle i nazwę, pokazuje podsumowanie
   i plan, a dopiero po **Uruchom** cokolwiek zmienia. Krok po kroku, dla każdego wariantu:
   [docs/tutorial/index.html](../tutorial/index.html).

   ```bash
   zfs-backup gui
   ```

   Do hosta źródłowego kolektor potrzebuje wstępu SSH jako root; pakiet na źródle kreator zainstaluje sam.

   Pasek tytułowy pokazuje wersję pakietu (np. `zfs-snapshot-all 1.0.34`).

   GUI startuje po angielsku. Po polsku: **F10** (ustawienia hosta), pozycja `language` = `pl`, albo

   ```bash
   zfs-backup settings set gui.language=pl --yes
   ```

   Komunikaty poleceń zostają po angielsku.

3. Sprawdź po godzinie: **F2 Przebiegi**. Są dwa widoki, oba czytane w dół od kreski „teraz”; biegi trwające stoją nad kreską.
   KOLEJKA (F2 otwiera się na niej): pod kreską biegi nadchodzące z najbliższych 6 godzin, najbliższy pierwszy.
   HISTORIA: pod kreską biegi zakończone z ostatnich 72 godzin (wynik, czas, powód błędu), najnowszy pierwszy.
   Ctrl-K przełącza kolejkę i historię; po przełączeniu kursor staje na pierwszym biegu trwającym, a gdy
   takiego nie ma, na pierwszym wierszu pod kreską. Linie crona jednej relacji, zadania i szczebla, które startują
   w odstępie najwyżej 5 minut (po jednej linii na dataset), to jeden wiersz, `N datasetów`, z najgorszym
   wynikiem; Enter rozwija go do wiersza na dataset. Bieg, który padł bez zakończenia, pokazuje się jako PRZERWANY.

## Na co dzień

| chcę… | gdzie |
|---|---|
| zobaczyć, czy kopie są aktualne | F3 Relacje — kolumna „Kopie” |
| zmienić datasety, harmonogram, retencję | F3, Enter na relacji, `e` |
| wstrzymać relację (np. przegląd serwera) | F3, Enter, F8 Pauza |
| odzyskać dane | F4 Kopie, F9 Przywróć |
| przejrzeć pliki z migawki | F4 Kopie, Enter (albo F4 z biegu na F2) |
| dodać replikę na dysk | F6 Replika, Ins |
| podłączyć dysk repliki, żeby przejrzeć migawki albo odzyskać z niego dane, i odłączyć go z powrotem | F6 Replika, F9 Podłącz/odłącz (dopóki dysk trzyma operator, zaplanowana kopia pomija bieg) |
| zobaczyć, czy dysk repliki jest podłączony, jak jest pełny i czy kopia trwa | F6: kolumny Dysk (podłączony / odłączony / wewnętrzny) i Zajęte; trwająca kopia pokazuje `kopia trwa od …` |
| odróżnić maile | temat: `[ZFS][REPORT]` raport dzienny, `[ZFS][WARNING]` ostrzeżenie, pojemność puli, przyrost danych, `[ZFS][ALERT]` nieudany bieg; F10 `alerts.site` (albo `deploy.sh --site=NAZWA`) wstawia nazwę instalacji do tematu i nadawcy każdego maila; bez niej stoi tam pełna nazwa hosta |
| zrobić to samo z linii poleceń | [KOMENDY.md](KOMENDY.md) |

## Gdzie dalej

- [JAK-TO-DZIALA.md](JAK-TO-DZIALA.md) — jak to działa w środku, prostym językiem;
- [WDROZENIE-PROXMOX.md](WDROZENIE-PROXMOX.md) — wdrożenie krok po kroku na dwóch hostach Proxmox;
- [WDROZENIE-KOLEKTOR-DWA-ZRODLA-REPLIKA.md](WDROZENIE-KOLEKTOR-DWA-ZRODLA-REPLIKA.md) — kolektor z dwoma
  źródłami i repliką na USB, łańcuch trzech hostów;
- [ODZYSK-Z-REPLIKI.md](ODZYSK-Z-REPLIKI.md) — odzysk z dysku repliki;
- [PAUZA-I-BLOKADA.md](PAUZA-I-BLOKADA.md) — pauza i twarda blokada relacji;
- [KOMENDY.md](KOMENDY.md) — ściąga poleceń;
- instrukcja techniczna (wszystkie opcje silników, config, alerty): [REFERENCJA.md](REFERENCJA.md).
