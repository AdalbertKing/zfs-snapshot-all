# zfs-snapshot-all: referencja techniczna

Wersja angielska: [REFERENCE.md](../en/REFERENCE.md).

To jest referencja poszczególnych programów, flag i sekcji configu.
Procedurę stawiania dwóch hostów znajdziesz najpierw w
[WDROZENIE-PROXMOX.md](WDROZENIE-PROXMOX.md); gotowe configi dla zaawansowanych są w
[PRZYKLADY-CONFIGU.md](PRZYKLADY-CONFIGU.md). Pełna lista czasowników `zfs-backup.sh` jest w
[KOMENDY.md](KOMENDY.md), a to, jak elementy do siebie pasują, opisuje
[JAK-TO-DZIALA.md](JAK-TO-DZIALA.md).

## Spis treści

- [Komponenty w skrócie](#komponenty-w-skrócie)
- [Drzwi wejściowe i GUI](#drzwi-wejściowe-i-gui)
  - [Rodzaje relacji](#rodzaje-relacji)
  - [Komendy według przeznaczenia](#komendy-według-przeznaczenia)
  - [GUI](#gui)
- [Podstawowe pojęcia](#podstawowe-pojęcia)
  - [Dopasowanie po GUID](#dopasowanie-po-guid)
  - [Przyrostowy fallback oparty na bookmarkach](#przyrostowy-fallback-oparty-na-bookmarkach)
  - [Transfery wznawialne](#transfery-wznawialne)
  - [Ochrona migawek w locie przez hold](#ochrona-migawek-w-locie-przez-hold)
  - [Identyfikatory zadań](#identyfikatory-zadań)
  - [Pomijanie migawek pośrednich](#pomijanie-migawek-pośrednich)
    - [Automatyczny próg nadrabiania](#automatyczny-próg-nadrabiania)
  - [Zamrażanie gości Proxmoxa](#zamrażanie-gości-proxmoxa)
  - [Autodostrajanie łącza](#autodostrajanie-łącza)
  - [Kompresja](#kompresja)
  - [Ograniczanie przepustowości](#ograniczanie-przepustowości)
  - [Montowanie celu](#montowanie-celu)
  - [Log statystyk JSON-lines](#log-statystyk-json-lines)
- [snapsend.sh (wysyłka)](#snapsendsh-wysyłka)
- [snapget.sh (pobranie)](#snapgetsh-pobranie)
  - [Tryby rekurencji](#tryby-rekurencji)
  - [Filtrowanie rozwinięcia](#filtrowanie-rozwinięcia)
- [delsnaps.sh (retencja i prune)](#delsnapssh-retencja-i-prune)
  - [Ochrona zarezerwowanych prefiksów](#ochrona-zarezerwowanych-prefiksów)
  - [Prune bookmarków](#prune-bookmarków)
  - [Drabina kaskadowa GFS](#drabina-kaskadowa-gfs)
- [check-snap-age.sh (strażnik świeżości)](#check-snap-agesh-strażnik-świeżości)
- [gen-cron.sh (generator crona sterowany configiem)](#gen-cronsh-generator-crona-sterowany-configiem)
  - [Opcje](#opcje)
  - [Bloki relacji: co zapisuje narzędzie](#bloki-relacji-co-zapisuje-narzędzie)
  - [Typy sekcji](#typy-sekcji)
  - [Ręcznie pisane configi z szablonami](#ręcznie-pisane-configi-z-szablonami)
  - [Co egzekwuje generator](#co-egzekwuje-generator)
  - [Sekcje prune tylko ze strażnikiem](#sekcje-prune-tylko-ze-strażnikiem)
  - [Drabina GFS w sekcji prune](#drabina-gfs-w-sekcji-prune)
- [Alerty](#alerty)
  - [Wybór rytmu](#wybór-rytmu)
  - [Kolejka, digest i skrypty notify](#kolejka-digest-i-skrypty-notify)
  - [Kondycja puli](#kondycja-puli)
  - [Rotacja logów](#rotacja-logów)
- [deploy.sh (przygotowanie hosta)](#deploysh-przygotowanie-hosta)
- [Przykłady z praktyki](#przykłady-z-praktyki)

Testy są opisane w [../../test/README.md](../../test/README.md).

## Komponenty w skrócie

| Program | Rola |
|---|---|
| [`zfs-backup.sh`](../../zfs-backup.sh) | Drzwi wejściowe. Tworzy, aktywuje, pauzuje, edytuje i usuwa relacje; uruchamia repliki; startuje GUI (`zfs-backup gui`). Orkiestruje programy poniżej i nigdy nie zapisuje na produkcyjnych danych klienta (to zadanie `zfs-restore.sh`) |
| [`zfs-restore.sh`](../../zfs-restore.sh) | Powierzchnia odzysku (planer, bezpieczny odzysk do osobnej przestrzeni nazw, destrukcyjne zastąpienie za wyraźną zgodą). `zfs-backup.sh restore` przekazuje do niego wywołanie |
| [`snapsend.sh`](../../snapsend.sh) | Tworzy migawkę i replikuje dataset wysyłką (źródło zawsze lokalne, cel lokalny lub zdalny) |
| [`snapget.sh`](../../snapget.sh) | Replikuje dataset pobraniem (cel zawsze lokalny, źródło lokalne lub zdalne); także tryb lustra i tryb samych migawek |
| [`delsnaps.sh`](../../delsnaps.sh) | Prune migawek (wg wieku, liczby lub drabiny GFS) oraz osieroconych bookmarków |
| [`check-snap-age.sh`](../../check-snap-age.sh) | Sprawdzenie świeżości w stylu Nagiosa: wiek najnowszej pasującej migawki, lokalnie lub przez ssh |
| [`gen-cron.sh`](../../gen-cron.sh) | Generuje (i opcjonalnie instaluje) blok crontaba z jednego configu INI |
| [`zfs-job.sh`](../../zfs-job.sh) | Koperta wokół każdego wygenerowanego zadania crona (logowanie, znaczniki początku i końca, powiadomienie o błędzie). Polecenie silnika pozostaje czytelne w linii crontaba |
| [`deploy.sh`](../../deploy.sh) | Stawia hosta (zależności, checkout, alarmowanie, rotacja logów, test dymny, opcjonalne konto delegowane) i obsługuje parowanie (`--pair`, `--join`, `--leave`) |
| [`clean-relationships.sh`](../../clean-relationships.sh) | Audytuje jednego hosta pod kątem śladów relacji (rekordy, konta, klucze, uprawnienia, holdy) i na polecenie usuwa martwe |
| [`update-control.sh`](../../update-control.sh) | Samoaktualizacja, rollback i wstrzymanie aktualizacji, wdrażane poza checkoutem, którym zarządzają |
| [`zfs-pair-gate.sh`](../../zfs-pair-gate.sh) | Bramka po stronie partnera, która odmawia poleceń płaszczyzny danych wyłączonej relacji |
| [`zfs-media-gate.sh`](../../zfs-media-gate.sh) | Klamra `zpool import`, sync, `zpool export` wokół repliki na nośnik wymienny |
| [`zfs-quiesce-helper.sh`](../../zfs-quiesce-helper.sh) | Jedyna uprzywilejowana czynność, jaką konto delegowane może wykonać na gościu (freeze/thaw), za regułą sudo |
| [`tui/`](../../tui) | Tekstowe GUI (`zfs-tui.py` plus okna whiptail, które uruchamia) |
| [`hostscripts/`](../../hostscripts) | Skrypty, które host uruchamia z crona lub do alarmowania, instalowane przez kopiowanie: `notify-fail.sh`, `notify-warn.sh`, `alert-digest.sh`, `alert-env.sh`, `check-pool-capacity.sh`, `capacity-guard.sh`, `growth-guard.sh` |
| `lib-*.sh` | Wspólny kod, ładowany przez source i nigdy nie uruchamiany: [`lib-zfs-snap.sh`](../../lib-zfs-snap.sh) (silnik send/receive/quiesce dla snapsend i snapget), `lib-cron.sh` (jedyny zapisujący crontab), `lib-backup-common.sh`, `lib-pairing.sh`, `lib-scope.sh`, `lib-profile.sh`, `lib-record.sh`, `lib-rekey.sh` |
| [`profiles/`](../../profiles) | Szablony retencji; zobacz [profiles/README.md](../../profiles/README.md) |

Wersji tu nie podajemy, bo numer utrzymywany ręcznie w dwóch miejscach się starzeje. Zapytaj
program: `snapsend.sh`, `snapget.sh`, `delsnaps.sh`, `check-snap-age.sh` i `gen-cron.sh` odpowiadają
na `-V`; `deploy.sh` i `zfs-backup.sh` odpowiadają na `--version` (rewizja checkoutu). Changelogiem
jest `git log`; ten dokument opisuje wyłącznie bieżące zachowanie.

## Drzwi wejściowe i GUI

Zwykle nie wywołujesz silników sam. `zfs-backup.sh` tworzy relację, zapisuje config, instaluje
blok crona i pilnuje spójności elementów. Uruchom go bez argumentów, żeby wypisać pełny opis
użycia. Relację tworzy się czterema komendami (kolektor, źródło, kolektor, kolektor), jak pokazano w
[WDROZENIE-PROXMOX.md](WDROZENIE-PROXMOX.md); każdą komendę można uruchomić ponownie po
przerwaniu i wznawia ona pracę od trwałego stanu.

### Rodzaje relacji

Takich nazw używa GUI.

| Rodzaj | Co robi | Silnik |
|---|---|---|
| backup | Kolektor pobiera datasety źródła do własnego celu i trzyma warstwową historię po obu stronach | `snapget.sh`, `delsnaps.sh` |
| lustro (mirror) | Tryb sync: kolektor trzyma datasety źródła pod tymi samymi ścieżkami i po każdym pobraniu niszczy migawki celu, których źródło już nie ma, rozpoznawane po GUID (`snapget.sh -M`) | `snapget.sh -M` |
| kopia lokalna (local copy) | Kopia lokalnych datasetów na inną lokalną pulę, uruchamiana przez roota lub wskazane konto | `snapget.sh` z lokalnym źródłem |
| migawki lokalne (local snapshots) | Migawki na źródle, prune w miejscu, nic nie jest kopiowane (`--target=''`) | `snapsend.sh`, `delsnaps.sh` |
| migawki zdalne (remote snapshots) | Kolektor robi migawki na zdalnym źródle i niczego nie kopiuje (sekcja `[snaponly:]`, `snapget.sh -s`) | `snapget.sh -s`, `delsnaps.sh` |

Wysyłka zdalna (źródło wysyła do kolektora) to tryb CLI dla istniejących flot; GUI nie ma dla niej
okna. Zobacz [snapsend.sh](#snapsendsh-wysyłka).

### Komendy według przeznaczenia

| Cel | Czasowniki |
|---|---|
| Tworzenie | `--source=HOST:DATASET --target=DATASET [--install]` (zdalny backup; bez `--install` tylko planuje), `--mode=sync` (lustro), `--source=DATASET --target=DATASET` (kopia lokalna; źródło z dziećmi wymaga `--recursive=flat`, `atomic` albo `no`), `--target=''` (migawki lokalne), `new-relation` (kreator), `add-client`, `seed`, `activate` (`activate-client` to jego krok, do wznowienia zawieszonej aktywacji) |
| Zmiana | `edit-relation`, `set-tiers`, `show-tiers`, `set-transfer`, `set-bandwidth`, `add-source`, `remove-source`, `set-datasets`, `save-profile`, `list-profiles`, `delete-profile`, `edit-config` |
| Stan | `pause-client` / `resume-client` (pauza logiczna, `-L` w liniach zadań), `disable-client` / `enable-client` (partner odmawia relacji), `move-to-client`, `set-endpoint`, `verify-endpoint`, `final-catchup` |
| Usuwanie | `remove-client`, `delete-relation` (całe usunięcie jedną komendą) |
| Podgląd | `status`, `monitor`, `list-jobs`, `job-stats`, `show-config`, `show-scope`, `pair-snapshots`, `export-relation` / `import-relation`, `list-datasets`, `check-source`, `source-pruners`, `prepare-source`, `test` |
| Repliki (dodatkowe kopie na dyski, które się odłącza) | `add-replica`, `list-replicas`, `run-replicas`, `run-relation`, `prepare-media`, `install-media-trigger`, `remove-media-trigger`, `replica-restart`, `replica-orphans` (tylko wypisuje), `media-attach`, `media-detach`, `scrub-media`, `stop-replica`, `remove-replica` |
| Migracje (`deploy.sh` uruchamia je przy każdej aktualizacji; `--plan` niczego nie zapisuje) | `migrate-templates`, `migrate-nocopy` |
| Odzysk | `restore --plan`, `restore --dataset=D --snapshot=S` (bezpieczny odzysk obok), `browse NAME --ask` (montowanie migawki tylko do odczytu, kopiowanie plików) |

Czasowniki kończące się na `-client` działają na rekordzie relacji; czasowniki bez tej końcówki
działają na łączu lub na danych. Wiele czasowników tylko planuje, dopóki nie podasz `--yes` (albo
`--install`), a czytniki mają formę `--json`, która jest warstwą danych GUI.

### GUI

`zfs-backup gui` (równoważnie `./zfs-backup.sh gui`) otwiera pełnoekranowy interfejs tekstowy dla
sesji ssh. To cienka warstwa nad powyższymi czasownikami: czyta ich wyjście `--json` i uruchamia te
same komendy, więc wszystko, co robi, da się zrobić z linii poleceń. GUI startuje po angielsku;
po polsku: F10 Ustawienia, pozycja `language` (zapisuje `[gui] language = pl` w `settings.ini`);
jednorazowo: `ZFS_TUI_LANG=pl zfs-backup gui` albo `--lang=pl`.

Uruchomione z konta delegowanego (`~/zfs-snapshot-all/zfs-backup.sh gui` -- skrót
`/usr/local/bin/zfs-backup` prowadzi do checkoutu roota) GUI pokazuje relacje, kopie i zadania tego
konta, podpisane jego nazwą. Rekord relacji może czytać konto, które ten rekord wskazuje, przez jeden wpis POSIX ACL na UID
tego konta (`stat` pokazuje 0640: przy ACL bity grupy to maska; grupa i pozostali nie mają dostępu).
Gdy tego wpisu nie da się ustawić i odczytać -- brak `setfacl` (deploy instaluje pakiet `acl`),
system plików bez POSIX ACL (na ZFS: `acltype=posixacl`) -- rekord zostaje tylko dla roota (0600),
a wiersz na stderr podaje powód. Przynależność do grup nie ma znaczenia. Wpis wskazuje numer UID:
przed ręcznym usunięciem konta delegowanego najpierw `deploy --leave` albo deploy, żeby nowe konto
z tym samym UID nie dostało odczytu starych rekordów (przyjęte ryzyko, właściciel 2026-12-02); rekordów roota i innych kont nie, zwykły `status` liczy je w jednym
wierszu, `status --json` w polu `not_readable`. Pauza
relacji, od której zaczyna się odzysk, nadal wymaga roota.

| Klawisz | Okno lub akcja |
|---|---|
| F1 | Pomoc |
| F2 | Przebiegi, dwa widoki czytane w dół od kreski „teraz”: KOLEJKA (otwiera się na niej): trwające nad kreską, nadchodzące z 6 h pod nią, najbliższy pierwszy; HISTORIA: trwające nad kreską, wykonane z 72 h pod nią, najnowszy pierwszy; trwająca kopia lub replika ma w kolumnie Czas, jak długo trwa, a w kolumnie Przesłane, co już dotarło i z jaką prędkością; nadchodzący termin repliki, gdy jej kopia trwa, brzmi „pominie”; linie crona jednej relacji, czynności i szczebla startujące najwyżej 5 min po sobie (kreator rozrzuca je po wolnych minutach) to jeden wiersz „N datasety” (Enter rozwija) |
| F3 | Relacje (Ins = nowa, Del = usuń, Enter = otwórz, `e` = edytuj w oknie relacji; Tab do datasetów, Enter = migawki obu stron) |
| F4 | Kopie (Enter/Tab do migawek, Enter na migawce albo F7 przegląda pliki, F9 przywraca); panel kopii ma wiersz Zajętość: ile zajmuje (dane + migawki, a gdy są: podrzędne, rezerwacja), a pod nim ile cała relacja („Cała relacja”) albo wszystkie kopie na nośniku („Kopie na nośniku”); drzewo Przeglądaj pokazuje rozmiar każdego datasetu, a w faktach ile z tego to migawki. Kolumna i wiersz „Przesłane” w F2, F3 i F6 to bajty przesłane w biegach, nie zajętość |
| F5 | Szablony |
| F6 | Replika |
| F7 | Uruchom teraz (F2, F3, F6), Przeglądaj (F4) |
| F8 | pauza/wznów na relacji (F3), Klucz (F6) |
| F9 | Plik -- eksport/import (F3), Przywróć (F4), podłącz/odłącz nośnik wymienny (F6) |
| Ctrl-G | Grupuj po relacji (F2, F4; potem ramka proponuje „oś czasu” w F2, „jedna lista” w F4); w F2 grupy leżą na tej samej osi, a grupy z trwającym biegiem są pierwsze; podpis na dolnej ramce listy |
| Ctrl-K | Przełącz kolejkę i historię (F2); ramka mówi „Ctrl-K historia” albo „Ctrl-K kolejka”, a tytuł nazywa widok; po przełączeniu kursor staje na pierwszym biegu trwającym, a gdy go nie ma, na pierwszym wierszu pod kreską |
| F10 | Ustawienia (`settings.ini` hosta, zobacz [Alerty](#alerty)); pozycja „Poczta” otwiera okno poczty (odbiorca, nadawca, serwer pośredniczący, mail próbny) |
| F12 | Wyjście |

Odzysk z dysku (dawne okno F11 Odzysk) jest od 2026-10-27 w F4 Kopie: wiersz dysku, F9. F11 jest wolne.

Szczegóły okien:

- Pasek tytułu pokazuje wersję pakietu, czytaną z pierwszego nagłówka wersji pliku `CHANGELOG.md` dostarczanego obok programu.
- F2 listuje w widoku historii wykonane przebiegi z ostatnich 72 godzin, a w obu widokach zawsze listuje przebieg trwający, także po Ctrl-K i gdy zaczął się przed tym oknem. Przebieg bez rekordu końca, którego proces `zfs-job.sh` już nie istnieje, jest pokazany jako PRZERWANY (`job-stats --runs` daje mu rc `-2`); tam, gdzie nie da się czytać procesów innych użytkowników (`hidepid`), zostaje „trwa”. Przebieg kopii repliki, w którym brama nośnika napisała `SKIPPED: medium ... is not here`, kończy się rc 0 (dysk w sejfie nie alarmuje), ale `job-stats --runs` daje mu rc `-4` i tekst tej linii; GUI pokazuje go jako „brak dysku”, nie OK — w Przebiegach F2 i F6, w kolumnie Ostatni przebieg listy F6 i w Zdrowiu, gdzie wiersz Ostatnia kopia podaje koniec ostatniego biegu z rc 0 w oknie przebiegów. Przebieg trwający ma w dolnej zakładce F6 Czas (ile już trwa) i Przesłane (ile przyszło, a szybkość, gdy silnik ją podaje), tak jak w F2. Silnik zabity przez TERM/INT/HUP sam zamyka swoje rekordy postępu jako przerwane. Wiersz znajduje swoje przebiegi po etykiecie własnej linii crona, więc wiersze migawek relacji tylko-migawki i wiersz lokalnego prune złożony z kilku datasetów pokazują własne przebiegi. W bezczynności ekran jest przerysowywany w całości raz na minutę, więc komunikat z konsoli nie zostawia śmieci.
- F4 opisuje dataset repliki, który nie ma jeszcze migawki, jako „kopia trwa”, gdy kopia biegnie, a jako „przerwana, wznowi się”, gdy przerwany odbiór zostawił token wznowienia (`zfs-tree --json` niesie `resume`). Listuje dyski gości relacji tylko-migawki, które replikuje `pvesr`, i pokazuje nośnik repliki słowami F6 (NIE TEN DYSK albo Podłączony, gdy pula nie jest zaimportowana).
- Dysk VM otwarty z migawki (F4) staje się na ten czas urządzeniem hosta. Przeglądarka zakłada wtedy osłonę `/etc/udev/rules.d/59-zfs-snapshot-shield.rules`: udev nie czyta migawek dysków VM ani dysku odblokowanego tu kluczem, więc identyfikatory, LVM i RAID gościa nie stają się częścią hosta. Regułę wczytuje na nowo przed każdym otwarciem dysku, a plik zostaje na następny restart; gdy udev jej nie wczyta albo nie zastosuje, dysk się nie otworzy. Sprawdzone na PVE 9.3 i Debianie 13 (restart na Debianie), nie na starszych PVE ani z własnymi regułami udev. Polecenia uruchomione ręcznie (`vgs`, `blkid`) nadal widzą te partycje. Po odinstalowaniu pakietu plik można usunąć ręcznie.
- F4 pomija ścieżkę kopii, która nie jest nazwą datasetu (relacja lokalna bez linii w cronie daje `pula/baza/?/...`), zamiast tracić przez nią kopie wszystkich relacji; nieudany odczyt `zfs-tree` pisze „nie odczytano datasetów: ...”, nie „brak datasetów kopii”. F4 otwarte z F2 albo F3 na kopii lokalnej wskazuje kopię (`baza/źródło`), nie bazę. Przywróć (F9): z dysku na istniejący cel bez wspólnej migawki z kopią (po GUID) okno nie proponuje „Nadpisz” (polecenie by odmówiło), tylko podaje `zfs destroy -r <cel>` i wraca do nazwy; na miejsce podsumowanie mówi, co zginie: na źródle wszystko po wybranej migawce (cały dataset, gdy źródło nie ma z kopią wspólnej migawki), na kopii liczba nowszych migawek, które skasuje następny bieg relacji.
- Okno repliki na F6 (Enter): `e edycja` otwiera kartę zmiany o tytule „Edycja: NAZWA”; przy replice wymiennej `a` dodaje dysk (nowy zostanie sformatowany; dysk z pulą tej repliki można dodać bez kasowania), a `u` usuwa dysk z repliki (tylko przy dwóch dyskach lub więcej; dane na nim zostają). Klawisz robi tę jedną czynność i pokazuje plan; Wstecz w planie wraca na kartę zmiany. Te same dwie pozycje są na karcie zmiany na pierwszym poziomie (pod kreską) i jak dotąd w kroku Nośnik. Wiersz Wymiana dysku przy wyłączonym pilnowaniu mówi, co ono daje i gdzie je włączyć.
- Każdy dysk repliki wymiennej ma swój rekord: brama nośnika zapisuje `<etykieta>.disk.<guid>` (`seen`, `model`, `serial` przy podłączeniu; `current` przy zapisanej kopii albo pominięciu; `size`, `alloc`, `newest` przy odłączeniu). Nieudany zapis to linia `note:`. `list-replicas --json` daje je jako `disks` (w kolejności `media_guids`) z `here_guid`, ID dysku w slocie. F6 pokazuje dysk w slocie w kolumnie Dysk (model …4 ostatnie znaki numeru seryjnego), Wykonana dla tego dysku (bez dysku: najnowszą kopię i który dysk ją ma), a w szczegółach pod Dyski wiersz na dysk, ► przy włożonym.
- F6 przy NIE TEN DYSK repliki wymiennej mówi powód, gdy pula o nazwie puli repliki ma ID spoza jej dysków (dysk sformatowany ponownie albo inny): podaje oba ID i drogę przypisania (zmiana repliki, krok nośnik, pula oznaczona (obecny) -- dopisuje ID bez formatowania). `list-replicas --json` niesie `wrong_why` (`guid`, albo `dataset` przy innych odmowach bramy) i `wrong_guid` (ID puli); w innych stanach oba puste.
- F6 ma kolumnę „Zajęte” i linię nośnika „zajęte N% (X z Y)”, gdy pula dysku jest zaimportowana. Trwająca kopia czyta się „kopia trwa od ...” zamiast ostatniego zakończonego przebiegu; póki bieg nie zaimportował jeszcze puli, stan dysku to „podłączanie dysku”. Świeżo włożony dysk, którego kopia czeka, pokazuje „dysk podłączony, kopia za ~N s” zamiast „odłączony”. Lista replik jest czytana ponownie co 15 s, gdy F6 jest otwarte.
- Kreator repliki pokazuje w drzewie datasetów liczbę migawek każdego datasetu (wszystkie rodziny; daje ją `list-datasets --own-snapshots` jako `snapshots`), a przy zerze uwagę, że replika pasywna go nie skopiuje (gdy jego potomne mają migawki: „pójdą tylko potomne” -- replika rekursywna kopiuje potomne). Panel datasetu pod kursorem pokazuje poza liczbą migawek także najnowszą: „Ostatnia <RRRR-MM-DD GG:MM>  USED <rozmiar>  REFER <rozmiar>” (kolumny nazwane jak w `zfs list`). Jego plan mówi, jak duża będzie pierwsza kopia i ile potrwa przy 3 MB/s (środek pomiaru 2,5-4 MB/s na dysku SMR przez USB), np. „około 74 h (3 dni)” dla 800 GB, a przy zaimportowanej puli nośnika ile jest wolnego, z `!!!`, gdy się nie zmieści. Przy dysku już podłączonym pyta, czy zacząć pierwszą kopię teraz (w tle, jak F7).

### Repliki na nośnikach wymiennych

**Zmiana repliki.** `add-replica` z nazwą istniejącej repliki ją zmienia. Bez `--replace` każda opcja, której
wywołanie nie podaje, zostaje z zainstalowanej sekcji: harmonogram, `--passive`/`--prefix`,
`--exclude-family`, `--exclude-child`, `--media-guid`, `--on-insert`, `--keep`, `--vacuum`, `--raw`,
`--notify`, `--history`, progi monitora, `--fixed`/`--removable` i `--recursive`; wiersz dziennika
wymienia zachowane opcje (harmonogram widać w planie). `--source` i `--dst` podaje się zawsze. Zachowana
opcja związana z podaną zostaje, jeśli gen-cron przyjmuje ją z wynikiem, a inaczej znika i dziennik
ją wymienia: `--keep` znika przy `--passive`, `--vacuum` i `--exclude-family` wymagają `--passive`
(`--vacuum` także historii all), GUID-y dysku nośnika wymiennego. `--on-insert` zostaje niezależnie
od nośnika. Przed planem stara i nowa sekcja są porównywane pole po polu według tego, co czyta
gen-cron (wartości domyślne, yes/no dowolną wielkością liter, komentarze, kolejność opcji w `flags`):
pole, które zmieniłoby się bez podania, kończy edycję odmową. Instalacja też odmawia, gdy plik
konfiguracji zmienił się po odczycie przez edycję. `--replace` zapisuje tylko to, co podano,
poza harmonogramem, który replika zachowuje, dopóki nie poda się `--schedule` (jak dotąd). Tak
wyłącza się opcję z linii poleceń, a GUI zawsze wysyła `--replace`. Zachowaną wartość edycja czyta
tak jak gen-cron; wartość, której gen-cron by nie przyjął, albo `flags`, których nie umie rozebrać,
kończą edycję odmową, zanim cokolwiek zostanie zapisane. Gdy wywołanie nie podaje żadnej z `--exclude-child`,
`--exclude-family`, `--passive`, `--prefix`, `flags` wracają dosłownie.

Replika (`add-replica`, sekcja `[replica:<nazwa>]`) kopiuje datasety, które ten host już ma, na inną
pulę, zwykle na dysk, który się wypina. Każdy przebieg jest objęty klamrą `zfs-media-gate.sh`:
`attach` (importuje pulę, gdy trzeba; brak nośnika to cichy skip, nigdy alert), kopia, `detach`
(eksportuje tylko pulę zaimportowaną przez ten przebieg). Co gwarantują brama i jej pomocnicy:

- **Jeden przebieg repliki naraz.** Kopia, która jeszcze trwa, gdy przychodzi następny wyzwalacz
  (harmonogram albo ponowne wpięcie), nie startuje drugi raz: nowy przebieg kończy się z rc 75, mówi,
  od kiedy kopia trwa, i nie rusza nośnika; jego detach nie eksportuje dysku spod trwającej kopii.
  Gdy brama nie umie utworzyć lub zablokować swojego rekordu przebiegu albo zapisać go i odczytać,
  `attach` kończy się z rc 2 przed jakimkolwiek importem; detach, który trafi na nieczytelny rekord,
  nie eksportuje puli (pisze DO NOT UNPLUG, gdy pula jest zaimportowana). rc 75 to
  informacja: `zfs-job.sh` nie wysyła z jego powodu własnego maila. Monitor wieku
  (`zfs-media-gate.sh age`) liczy w czasie trwania kopii wiek od ostatniej UKOŃCZONEJ kopii (trwająca
  kopia nie czyni nośnika aktualnym): OK / WARNING / CRITICAL według tych samych progów co poza kopią,
  a linia nazywa trwającą kopię i jej postęp. PIERWSZA kopia (nic jeszcze ukończonego) czyta się
  „first copy: a copy is running since ..., now <dataset>: NG of MG at XM/s, dataset ends ~<czas>” i jest
  OK. Alarm „kopia stoi” (STALLED): postęp kopii (zapisane bajty, z rekordów postępu silników)
  niezmieniony przez 1 h daje WARNING, przez 6 h CRITICAL; brak widocznego rekordu postępu nie jest
  liczony jako zastój.
- **Dysk niewymieniany jest zgłaszany** (`rotate_every = 7d`, `add-replica --rotate-every=7d`, GUI F6
  „Wymiana dysku”; 1.1). Monitor wieku wyżej pilnuje kopii; dysk kopiowany co noc i nigdy niewyjmowany
  z serwera jest dla niego świeży. Z `rotate_every` linia monitora (`zfs-media-gate.sh rotation`) co
  kwadrans szuka dysku repliki bez importu (zaimportowany albo w slocie: skan `zpool import`) i zapisuje,
  który dysk jest w użyciu od kiedy (`<etykieta>.rotation`; F6 podaje tę datę tylko dla dysku, który jest w serwerze). Po tym czasie bez wymiany wysyła mail
  „disk not swapped” (rc 2). Wymiana to inny dysk, gdy replika ma kilka (`media_guids`); przy jednym
  dysku -- wyjęcie i ponowne włożenie. Dysk trzymany poza serwerem jest w porządku. Dysk uznaje się za
  wyjęty, gdy dwa kolejne sprawdzenia go nie widziały, więc jeden dysk wyjęty na krócej niż ok. pół
  godziny to nie wymiana. Nieudane sprawdzenie (błąd `zpool`, skan, który nie podaje ani pul, ani
  „no pools available”, nieistniejący `--dir`) to nie „brak dysku”: wynik UNKNOWN (rc 3, mail BROKEN),
  a zapis zostaje bez zmian. Tylko nośnik wymienny; brak pola = bez pilnowania.
  `zfs-media-gate.sh status` mówi „in the slot but not imported” o dysku zostawionym w serwerze po biegu.
- **Dysk zostawiony w serwerze także piszczy** (`rotate_beep = yes` albo `HH-HH`, `add-replica --rotate-beep`,
  GUI F6 „Pisk przy dysku”; wymaga `rotate_every`). Dopóki monitor mówi „disk not swapped”, serwer
  piszczy przy każdym biegu monitora (domyślnie co kwadrans), od poniedziałku do piątku w podanych
  godzinach (`yes` = 08-16), obiema drogami, które ma: karta dźwiękowa, której kodek steruje głośnikiem
  w obudowie, gra trzy tony 1 kHz po 0,3 s (`aplay`), a głośnik PC dostaje BEL. Na części płyt do
  głośnika dochodzi tylko kodek (HP EliteDesk: głośnik PC milczał, kodek był głośny). Linia maila mówi
  „beep sent (sound card, PC speaker)” albo jedno z nich, „beep FAILED (...)”, albo że host nie ma
  głośnika. `deploy.sh --enable-beep` pokazuje plan, a z `--yes`: dla takiej karty instaluje
  `alsa-utils` (gdy go brak; nieudana instalacja odświeża listy pakietów i próbuje ponownie, potem pakiety samego wydania, `-t <codename>`, z ostrzeżeniem), raz zapisuje mikser (`/etc/zfs-snapshot-all/beep-mixer-before.state`), ustawia Master
  i Speaker na 100% bez wyciszenia, zapamiętuje to na start (`alsactl store`) i raz odgrywa pisk; oraz
  ładuje moduł głośnika PC `pcspkr` (zablokowany na Proxmox VE 9, pomiar na labie) teraz i przy każdym
  starcie (`/etc/modules-load.d/zfs-snapshot-all-beep.conf`). `--disable-beep` cofa oba (zapisany
  mikser wraca; `alsa-utils` zostaje), `--uninstall` usuwa plik modules-load, gdy jest nasz. Serwer bez
  głośnika milczy; alarmem jest mail.
  `deploy.sh --beep-status` (tylko odczyt) mówi, czy pisk jest tu ustawiony (rc 0), albo czego brak
  (rc 1). `add-replica` z `rotate_beep` pyta o to: plan wymienia braki, a `--install` uruchamia wtedy
  `deploy.sh --enable-beep --yes` (jako root); gdy to zawiedzie, replika zostaje zainstalowana,
  polecenie ostrzega i kończy się rc 1. `--beep-status` czyta mikser karty taki, jaki jest teraz
  (Master i Speaker powyżej 0% i niewyciszone; UNVERIFIED, gdy nie da się go odczytać), a zapisany
  mikser innej karty uznaje za brak ustawienia, którego `--enable-beep` nie rusza; po `--enable-beep`
  gotowość jest czytana ponownie, zanim replika powie, że pisk jest ustawiony.
- **Pierwsza kopia, która się nie zmieści, jest odrzucana.** Przed zapisem brama sumuje źródła, które
  nie mają jeszcze kopii na nośniku (`zfs used` na źródle) i porównuje z wolnym miejscem; gdy go
  brakuje, odmawia z rc 2 (alert) i eksportuje dysk. Liczba, której nie da się odczytać, pomija
  sprawdzenie. Nośnik zaimportowany przed przebiegiem (przez przerwany przebieg tego narzędzia albo
  przez operatora) przechodzi te same sprawdzenia rodowodu i wolnego miejsca; po odmowie import
  operatora zostaje zaimportowany.
- **Nośnik innego rodowodu jest odrzucany**, ale tylko gdy żadna migawka celu nie ma wspólnego GUID
  z migawką lub zakładką źródła: liczy się migawka przemianowana po którejkolwiek stronie, liczy się
  też zakładka źródła niosąca GUID migawki dysku, więc dysk wracający po tym, jak retencja kolektora
  usunęła jego migawkę, nadal dostaje przyrost. Nieczytelne dowody nie prowadzą do odmowy ani do rady
  `zfs destroy`. Nazwa źródła zawierająca `:` (`tank/data:part`) jest kopiowana jako dataset lokalny,
  a nie czytana jako `host:dataset`.
- **Podłączenie dysku uruchamia tylko repliki, których to nośnik** (`run-replicas --on-insert`,
  wywoływane przez regułę udev z `install-media-trigger`). Przebieg czyta z `blkid` nazwę i GUID puli
  dysku i uruchamia replikę tylko wtedy, gdy GUID jest jednym z jej dysków (`media_guids`), a dla
  repliki bez listy GUID, gdy zgadza się nazwa puli. Dysk ZFS, którego nazwy i GUID `blkid` nie umie
  odczytać, nie uruchamia żadnej repliki: wpięcie jest zapisane w logu i nic nie rusza. Przebiegi
  z harmonogramu i ręczne są bez zmian; brama nadal głośno odrzuca zły dysk. Reguła to jedna fizyczna
  linia i wywołuje `systemd-run --collect`, więc nieudany przebieg po włożeniu nie blokuje kolejnego
  podłączenia dysku pod tą samą nazwą jądra; na hoście z starszą regułą uruchom ponownie
  `install-media-trigger --install` (kreator repliki uznaje regułę z odwrotnym ukośnikiem poza
  komentarzem albo bez `--collect` za starą i odnawia ją w planie). `list-replicas --json` podaje
  `insert_in` (sekundy do startu czekającej kopii) i `running_since` (rekord przebiegu bramy, żywy pid).
- **Dyski USB dostają głęboką kolejkę.** Dysk za `usb-storage` startuje z `nr_requests=2`; brama
  podnosi je do 128 na każdym całym dysku USB poniżej tej wartości, tuż przed `zpool import` (nigdy
  nie obniża, dysków nie-USB nie rusza, milczy, gdy sysfs jest tylko do odczytu), a `prepare-media`
  robi to przed `zpool create`. Ustawienie ginie przy każdym wypięciu, więc jest ustawiane przy
  każdym attach.
- **`prepare-media`** tworzy pulę z `ashift=12` (mostki USB zgłaszają sektory 512 B na dyskach 4 KiB)
  i ostrzega, gdy `physical_block_size` widziany przez jądro jest mniejszy niż podaje `smartctl`, czyli
  mostek ukrywa rozmiar sektora. Plan ostrzega też, gdy dysk jest SMR: `smartctl -i` pisze wtedy „Zoned
  Device: Device managed zones” (sprawdzane z `-d sat` także przez mostek USB). Na takim dysku 2,5" przez
  USB zmierzono 2,5-4 MB/s przy długiej kopii, więc pierwsza kopia 800 GB trwa około 3 dni; dysk CMR tego
  unika. Mostek USB tego dysku (0480:b301) oferuje tylko transport Bulk-Only (bez UAS), więc `usb-storage`
  nie jest wyborem hosta i żadne ustawienie nie przełączy go na UAS. Na pełne kopie wybierz dysk 3,5" CMR
  w obudowie z własnym zasilaczem. Świeżo sformatowany dysk jest sprawdzany, zanim zostanie uznany za
  gotowy: czeka, aż zwykłe `zpool import` wylistuje nową pulę, a w przeciwnym razie odmawia.
- **Zatrzymana kopia nadal odkłada dysk.** Linia crona uruchamia `detach` bramy także wtedy, gdy
  zabito całą grupę procesów zadania (TERM/INT/HUP).
- **Dziennik biegu nazywa dysk.** Przy dwóch dyskach w rotacji dziennik mówi, który był w gnieździe:
  jedna linia po imporcie (`medium in '<pula>': ...`) i jedna przed eksportem (`exporting the
  medium in '<pula>': ...`), każda z GUID puli oraz, gdy system je podaje, modelem, numerem
  seryjnym i ścieżką urządzenia dysku.
- **Operator może przytrzymać nośnik.** `media-attach NAZWA --yes` (GUI: F6, F9) importuje pulę
  repliki (tylko dysk tej repliki, gdy jej dyski są nazwane przez GUID) i wczytuje klucz
  zaszyfrowanego nośnika; do `media-detach NAZWA --yes` (ponownie F9) zaplanowana kopia repliki
  pomija bieg i niczego nie eksportuje, a monitor wieku alarmuje jak przy każdym nośniku bez kopii.
  `media-detach` eksportuje tylko pulę zaimportowaną przez `media-attach`. `media-attach` odmawia,
  gdy kopia trwa.
- **Scrub i zawieszona kopia.** Po dobrej kopii brama robi scrub nośnika, którego ostatni scrub ma
  30 dni lub więcej, a eksport czeka na jego koniec (`MEDIA_SCRUB_WAIT`, domyślnie 0 = bez limitu
  czasu; liczba sekund przywraca limit). Scrub niedokończony na dysku też jest wtedy wznawiany.
  Gdy eksport czeka, log zadania (od razu), `status`, monitor wieku i F6 mówią „the copy ended
  HH:MM; the disk is being scrubbed (NN% done) -- DO NOT UNPLUG” (F6: „kopia gotowa ..., trwa
  scrub dysku -- NIE ODŁĄCZAJ”); przy zaimportowanym dysku monitor pokazuje trwający albo wstrzymany
  scrub tego dysku; błąd albo nieudany ostatni scrub pozostaje ostrzeżeniem (WARNING), także gdy
  trwa nowy. W czasie `scrub-media` `status` i monitor mówią „a scrub of this disk without a copy”,
  a F6 nie pokazuje „kopia gotowa”.
  `scrub-media NAZWA` robi to na żądanie.
  `stop-replica NAZWA --yes` zatrzymuje trwającą kopię zawieszonego dysku (TERM, po 10 s KILL);
  następny bieg wznawia. Monitor robi to sam po 6 h bez zapisanych bajtów (`ZFS_STALL_STOP=0`
  wyłącza). Szczegóły: [KOMENDY.md](KOMENDY.md).
- **Dwa moduły, przełączane osobno dla każdej repliki.** `replica-module NAZWA new --install` oddaje
  biegi repliki programowi `zfs-replica.sh`; `old` cofa to w każdej chwili między kopiami, na tych
  samych dyskach i zakładkach. Przełączenie najpierw sprawdza, że oba wywołują to samo. Nowy moduł
  przyjmuje tylko repliki pasywne i rekurencyjne (lustro albo własna historia przez `vacuum`), czyta
  config drugi raz po podłączeniu dysku (zmieniony = nic nie kopiuje, rc 75) i odmawia przełączenia, zmiany,
  restartu i usunięcia repliki w trakcie biegu. Przy `vacuum` usuwa to, co jest ponad retencję, także przed kopią,
  żeby prawie pełny dysk zrobił miejsce na przyrost; nie robi tego, gdy zniknęłaby ostatnia migawka wspólna ze
  źródłem. Gdy przyrost i tak się nie mieści, log mówi, ile brakuje (`NO ROOM`). Gdy host użył już nowego modułu, linia starego działa tylko wtedy,
  gdy zainstalowany config nadal daje dokładnie tę linię dla repliki na starym module; inaczej niczego nie kopiuje
  (alarm podaje powód). Repliki takiego hosta nie mogą mieć tego samego tekstu `notify`.
  `delsnaps.sh -B` nigdy nie kasuje zakładki, po której wraca dysk z listy takiej repliki, bez względu na jej wiek;
  czyta to z configów tego hosta, `/etc/zfs-snapshot-all/jobs.*.conf`, i nie kasuje niczego, gdy któregoś nie da
  się odczytać. Config z taką repliką instaluje tylko `zfs-backup.sh`: zmiana zwykłym edytorem omija te blokady,
  a `gen-cron.sh --install` odmawia. Przed pierwszym przełączeniem na hoście poczekaj na koniec zadań
  uruchomionych przez starszy pakiet i upewnij się, że żaden inny host nie czyści jego zakładek.
- **Kopie, których żadne źródło już nie zasila, są nazwane, nigdy usuwane.** Gdy źródło odchodzi
  z repliki albo dataset ze źródła, jego kopia zostaje na nośniku. `replica-orphans NAZWA`,
  `list-replicas`, panel F6 („Bez źródła”) i raport dzienny wymieniają takie kopie z rozmiarem
  i najnowszą migawką (brama czyta nośnik przy każdym odłączeniu, które go eksportuje, więc lista
  istnieje, gdy dysk jest wyjęty). `replica-orphans` tylko wypisuje i odmawia `--yes`; nic w
  pakiecie ich nie usuwa: sprawdź każdą i usuń ręcznie przez `zfs destroy -r`.
- **Użyta ponownie nazwa migawki nie zatrzymuje repliki biernej.** Gdy źródło kasuje migawkę
  i robi nową pod tą samą nazwą (migawki dni tygodnia Proxmoxa), stara kopia na nośniku dostaje
  przed odbiorem nazwę `prev_<nazwa>_<jej GUID>` i nic nie jest niszczone; replika z vacuum trzyma
  7 takich kopii na dataset (`prev_:N` w jej polu `vacuum` ustawia inną liczbę).
- **`remove-replica --install`** każe bramie (czasownik `forget`) usunąć pliki stanu repliki w
  `/var/lib/zfs-snapshot-all/media/`; kopia trwająca w tej chwili jest nazwana w planie i w oknie Del
  (czasownik bramy `running`) i nie jest zatrzymywana, a jej rekordy przebiegu zostają dla jej
  własnego detach.
- **Replika pasywna** (`--passive`) nigdy nie zgłasza „could not record what ... now holds”: z
  założenia nigdy nie pomija. `--exclude-family=A,B` (z `--passive`) daje jej te same wykluczenia `-E`
  co relacji; kreator repliki ustawia `__replicate_,vzdump,__migration__` dla repliki pasywnej, która
  ich nie ma. `list-replicas --json` pokazuje tę listę jako `exclude_family`. Pierwsza kopia repliki
  lustrzanej (`snapget.sh -e -M`) wysyła w całości NAJNOWSZĄ kwalifikującą się migawkę, potem
  przyrosty do przodu: historia na dysku zaczyna się od pierwszej kopii, nie obejmuje starszych migawek
  kolektora. Od 2026-11-07 do 1.0.31 startowała od najstarszej -- tej, którą retencja kasuje jako
  następną; pełna kopia na USB trwa doby i trzymała ją zajętą, a pvesr i prune kolektora padały
  (pve0, 2026-11-27). `-i` i `-H` mają własne reguły.

## Podstawowe pojęcia

To są idee, przez które zestaw zachowuje się inaczej niż naiwna nakładka na `zfs send | zfs recv`.
Przejdź do [Scenariuszy roboczych](#przykłady-z-praktyki), żeby zobaczyć je w akcji.

### Dopasowanie po GUID

`find_common_snapshot()` najpierw próbuje dopasować migawki źródła i celu **po nazwie** (szybka
ścieżka). Jeśli nic nie pasuje, bo od ostatniej synchronizacji po którejś stronie zmieniono nazwę
migawki albo samego datasetu, przechodzi na dopasowanie **po GUID-zie ZFS**, czyli właściwości
identyfikującej migawkę niezależnie od jej obecnej nazwy. `zfs receive` wyznacza przyrost według
osadzonego w strumieniu `fromguid`, a nie według nazwy podanej w `-i`/`-I`, więc nazwa po stronie
źródła znaleziona przez GUID jest prawidłową bazą przyrostu.

Bez tego zmieniona nazwa migawki wymusza pełne ponowne wysłanie (a z `-f` destrukcyjny rollback
celu). Z tym replikacja przeżywa sytuację, gdy admin zmieni nazwę migawki dla czytelności albo
zrobi `zfs rename` samego datasetu.

### Przyrostowy fallback oparty na bookmarkach

Bookmark ZFS (`dataset#mark`) zapamiętuje txg i GUID migawki praktycznie bez kosztu miejsca. To
wystarcza, by posłużył jako baza przyrostowego wysyłania, ale nie jest migawką i nie można do niego
odbierać. Po każdym udanym, nierekurencyjnym transferze `record_send_bookmark()` odświeża **jeden**
bookmark na cel w datasecie **źródła**, zastępując poprzedni. Jeśli migawka, na której ten bookmark
się opierał, zostanie później usunięta ze źródła (przez `delsnaps.sh`, zanim cel nadrobił), to
`find_bookmark_base()` w następnym przebiegu nadal znajdzie prawidłową bazę przyrostu przez
bookmark, zamiast spadać do pełnego wysłania.

Bookmark wygrywa także ze **starszą** wspólną migawką. Jeśli najnowszej migawki celu nie ma już na
źródle, a bookmark nosi jej GUID, przyrost idzie z bookmarka; wcześniej bazą była starsza wspólna
migawka i `zfs recv -F` kasował na celu wszystkie nowsze (np. godzinowe po przerwie kolektora).
`zfs send -I` nie przyjmuje bookmarka, więc przyrost idzie w dwóch krokach: `-i` z bookmarka do
najstarszej migawki źródła po nim, której `-E` nie wyklucza, potem zwykłe `-I` do najnowszej, i migawki zrobione na źródle w
międzyczasie też docierają na cel.

Przyrost z bookmarka przechodzi te same kontrole co przyrost ze wspólnej migawki. Na celu sync
albo dokładnym (`-t`), do którego coś zapisano po jego najnowszej migawce, przebieg odmawia,
zamiast pozwolić `zfs recv -F` cofnąć ten zapis. Gdy nie da się w pełni wylistować migawek między
bookmarkiem a najnowszą, przebieg odmawia, a następny próbuje znowu; pojedyncza różnica pominęłaby
je na zawsze. `-T` liczy odstęp od chwili utworzenia bookmarka.

Nazwy bookmarków mają postać `tgt-<8 znaków hex>`: to skrót ścieżki datasetu celu (oraz
identyfikatora `-j`, jeśli jest). Nic innego na źródle ich nie rusza, więc dokładnie jeden bookmark
na parę (cel, identyfikator) się kumuluje, aż cel zostanie wycofany; o ich sprzątaniu zobacz
[Prune bookmarków](#prune-bookmarków). Przy `-r` (jeden atomowy strumień) silniki nie trzymają
żadnego bookmarka.

**Na nośniku wymiennym każdy dysk ma własne bookmarki** (#Z20261222-1): `med-<GUID puli>-<8 znaków hex>`,
ten sam skrót po GUID puli dysku. `snapget.sh` nadaje tę nazwę, gdy pula celu jest dyskiem
przyjętym przez bramkę nośnika (jej zapis `<etykieta>.disk.<guid>` w `MEDIA_STATE_DIR`); poza tym,
i w `snapsend.sh`, nazwa zostaje `tgt-`. Dwa dyski rotacji o tej samej nazwie puli mają więc osobne
bazy, a dysk, który wraca po tym, jak retencja źródła usunęła wszystkie jego migawki, dostaje
przyrost od własnego bookmarka. Domyślny wzorzec `[prune-bookmarks:]` `tgt-` nie pasuje do `med-`,
więc dysk trzymany poza maszyną dłużej niż wiek czyszczenia zachowuje bookmark. Dysk usunięty z
`media_guids` (`add-replica`, „usuń dysk”) zabiera przy `--install` swoje bookmarki `med-<guid>-`
na źródłach, gdy lista wymienia jeszcze inne dyski (pusta lista przyjmuje każdy dysk o tej nazwie
puli); plan je wymienia. Takie `--install` odmawia, gdy trwa kopia tej repliki albo jej nośnik jest jeszcze przez kopię
zaimportowany, i gdy operator trzyma nośnik (`media-attach`); na czas instalacji wstrzymuje kopie
z harmonogramu (#Z20261222-2). Przerwane wycofanie kończy następne `add-replica --install` tej repliki.
Znika też zapis dysku, a plik `<etykieta>.withdrawn.<guid>` w `MEDIA_STATE_DIR` nie wpuszcza na ten
dysk kopii uruchomionej ze starszego harmonogramu; ponowne dodanie dysku przez `add-replica` usuwa ten
plik (po ręcznej zmianie `media_guids` trzeba go usunąć ręcznie).
Strażnik pojemności wymaga bookmarka każdego dysku z `media_guids`: dopóki któregoś brakuje, nic
nie usuwa z tego datasetu, a alert podaje dysk.
Usunięcie całej repliki ich nie rusza. Bookmark `tgt-` sprzed tej
zmiany dalej służy (bazy są dopasowywane po GUID), dopóki nie zostanie usunięty.

**Ograniczenie `-r`, które z tego wynika** (z kodu, bez pomiaru): pobieranie
lub wysyłanie rekurencyjne nie ma zakładki w zapasie. Po dłuższej przerwie, gdy najnowszych migawek
celu nie ma już na źródle, bazą znów jest starsza wspólna migawka, a `zfs recv -F` usuwa z celu
migawki nowsze od niej (bieg zapisuje to jako „discarding”). Kopia, która musi je zachować, powinna
iść bez `-r` (`--recursive=flat`, zadanie na każdy dataset).

To samo ratuje aktywną replikę na węźle, który jest celem replikacji Proxmox VE (`pvesr`). Odbiór
pvesr (`zfs recv -F`) kasuje na tym węźle własną migawkę repliki, ale bookmark zostawia, więc
następna kopia idzie przyrostem z bookmarka (zmierzone 2026-11-07 na prawdziwym pvesr, PVE 7.4).
Dotyczy tylko zadania bez `-r`.

### Transfery wznawialne

Jeśli `zfs receive` zostanie przerwany w środku strumienia, ZFS zostawia na celu
`receive_resume_token`. Oba silniki go wykrywają i wznawiają przez `zfs send -t <token>` zamiast
zaczynać od nowa, maksymalnie `MAX_RESUME_ATTEMPTS` (3) razy, liczone na cel w `LOCKDIR`. Po tylu
nieudanych wznowieniach `zfs receive -A` porzuca stan częściowy (nie istniejącą historię celu),
a następny przebieg wraca do zwykłego wysłania przyrostowego lub pełnego.

### Ochrona migawek w locie przez hold

Migawka, którą czyta `zfs send`, albo od której wciąż zależy zablokowany token wznowienia, jest
chroniona przez `zfs hold` (tag `zfssnapall_inflight`). Egzekwuje to sam ZFS: `delsnaps.sh`
uruchomiony w tym samym oknie crona nie może usunąć migawki, która jest w trakcie transferu, bo
`zfs destroy` na migawce z holdem kończy się błędem. `delsnaps.sh` rozpoznaje ten hold i zgłasza
„in-flight, skipped” zamiast ogólnego błędu obiektu zależnego. Hold jest zdejmowany, gdy tylko
transfer się uda albo zakończy błędem bez tokenu wznowienia do ochrony.

Hold zakładany jest zaraz po migawce, przed utworzeniem celu, więc tworzenie przodków, tworzenie
celu, odmowa wymuszonego pełnego wysłania i listowanie migawek celu odbywają się, gdy hold trwa.
Każda z tych ścieżek błędu zdejmuje hold przy wyjściu: porzucony hold uczyniłby migawkę źródła
nieusuwalną, a `zfs destroy` zgłaszałby tylko mylące `dataset is busy`. Wyjątkiem jest celowo
ścieżka błędu transferu, bo przy tokenie wznowienia późniejszy przebieg potrzebuje właśnie tej
migawki.

**Wyjątek: datasety replikowane przez Proxmox VE nigdy nie dostają holda.** Jeśli dataset ma
jakąkolwiek migawkę `@__replicate_`, hold jest pomijany, a powód logowany. `pvesr` przenosi dane
przez `zfs send -Rpv | zfs recv -F`, a wymuszony odbiór strumienia replikacji niszczy każdą migawkę
celu, której strona wysyłająca już nie ma. Migawki z holdem nie da się zniszczyć, więc odbiór by
się przerwał, a replikacja pozostałaby zepsuta, dopóki ktoś nie zdejmie holda ręcznie. Uważaj na
migawki o nazwie `recv-<pid>-1`: tak wymuszony odbiór traktuje migawkę celu, której nie udało mu
się usunąć.

Pominięcie ma jeden koszt. Hold istnieje, by nikt nie skasował migawki w trakcie wysyłania, a w
datasecie zarządzanym przez `pvesr` zbiór migawek nie jest twoim do obrony, bo `pvesr` przepisuje
go przy każdej synchronizacji, żeby odbijał źródło. Odbiór `pvesr` może więc skasować migawkę, którą
kopia już zaplanowała (źródło pvesr usunęło ją swoją retencją); krok tej migawki kończy się wtedy
„cannot open …: dataset does not exist” (pve1, 2026-11-14, replika na nośnik). Dlatego oba silniki
planują taki dataset jeszcze raz, jeden raz, gdy kopia istniejących migawek (`-e` albo po quiesce)
padła na kroku, a migawka nazwana w tym kroku zniknęła ze źródła. Inna porażka -- brak miejsca,
sieć -- nie jest ponawiana. Ponowny plan czeka, aż nie trwa żaden `zfs recv` do tego datasetu ani do
zbioru nadrzędnego (`recv -d`/`-e` się nie liczy), najdłużej 900 s (`PVESR_WAIT_MAX`); gdy nie da
się tego sprawdzić (`ps` lub ssh zawiodło), czeka 60 s. Druga porażka zostaje porażką. Sprawdzenie
nie odróżnia źródła replikacji od celu i nie próbuje; skłanianie się ku „pomiń” wymienia odrobinę
ochrony na to, że replikacja nigdy się nie zablokuje.

### Identyfikatory zadań

Oba silniki domyślnie kluczują blokadę pojedynczej instancji i tag bookmarka wyłącznie po
`(źródło, cel)`, więc ręczne i zaplanowane uruchomienie tego samego zadania zawsze ustawiają się w
kolejce zamiast się ścigać. `-j <TAG>` wplata dodatkowy tag w oba, dzięki czemu **drugie,
niezależne zadanie** wycelowane w tę samą parę źródło/cel ma własną blokadę i własny bookmark
bazy przyrostu. Pomiń go, żeby zachować domyślne zachowanie.

```bash
# Two schedules hitting the same target, deliberately kept independent:
./snapsend.sh -e -j hourly  tank/data backup/tank/data
./snapsend.sh -e -j offsite tank/data backup/tank/data
```

### Pomijanie migawek pośrednich

Gdy znaleziono wspólną bazę, przyrost normalnie wykonuje `zfs send -I <baza> <najnowsza>`, co
przenosi **każdą** migawkę pomiędzy jako osobną migawkę na celu. Dzięki temu rzadszy szczebel
(dzienny, tygodniowy, ...) jedzie na przyroście zadania godzinowego do archiwum. `-i` przełącza to
jedno wysłanie na `zfs send -i <baza> <najnowsza>`: tylko różnica do najnowszej migawki, żadnej z
pośrednich.

Jest to przeznaczone dla celu, który długo był offline: przy domyślnym zachowaniu każda
godzinowa/dzienna/itd. migawka zrobiona pod jego nieobecność ląduje na celu i jest przesyłana w
całości; `-i` przenosi tylko stan końcowy, w jednym kroku. Cena jest taka, że cel nie zyskuje
własnej historii migawek pośrednich.

Łączy się z `-r`: `zfs send -R -i` jest prawidłowe i rekurencyjne, więc baza i najnowsza migawka
lądują w każdym datasecie poddrzewa, a pośrednie w żadnym. Przy `-R` (niezależne zadania per
dataset) każdy rozwinięty dataset ma własne szukanie wspólnej bazy, więc `-i` po prostu przełącza
ten wybór per dataset. Nie robi nic (jest zalogowane, nie odrzucone), gdy na początku nie ma ani
wspólnej migawki, ani zakładki. Od zakładki `-i` (i `-T`, gdy przekroczy próg) zostawia pojedynczą
różnicę; bez nich ten przyrost idzie dwoma krokami i niesie migawki pośrednie, zobacz
[Przyrost oparty na zakładce](#przyrostowy-fallback-oparty-na-bookmarkach).

```bash
# Target has been offline for a week; catch it up in one step instead of
# replaying every hourly/daily snapshot taken in the meantime:
./snapsend.sh -i tank/data backup/tank/data
```

#### Automatyczny próg nadrabiania

`-T <N>` rozstrzyga o `-i` automatycznie, per dataset, na podstawie tego, jak długo cel zalega,
wyrażonego **względem własnej kadencji migawek tego datasetu**, a nie jako bezwzględny czas czy
liczba. Próg bezwzględny tworzy arbitralny klif (23 h offline zachowuje każdą pośrednią, 26 h żadnej)
i jest błędny między szczeblami (zadanie godzinowe gromadzi około 24 migawek na dobę, dzienne
około jednej). Z `-T` próg brzmi „więcej niż N WŁASNYCH interwałów tego datasetu”, gdzie interwał
jest *zmierzony* (odstęp między dwiema najnowszymi migawkami na źródle pasującymi do prefiksu `-m`
tego przebiegu, nigdy zakładany).

| własna kadencja datasetu | własny interwał (zmierzony) | klif `-T 24` przy |
|---|---|---|
| godzinowa | ~1 h | ~24 h offline |
| dzienna | ~24 h | ~24 dni offline |

Dataset ze szczebla dziennego, offline od 5 dni, zostaje więc poniżej progu `N=24` i dalej wysyła
każdą migawkę dzienną, a dataset godzinowy offline od 26 godzin przekracza go i nadrabia jedną
różnicą.

```bash
./snapsend.sh -T 24 tank/data backup/tank/data
```

Przypadki niemierzalne (mniej niż dwie pasujące migawki na źródle, interwał zerowy lub ujemny,
wspólna migawka, której czasu utworzenia nie da się odczytać) zawsze rozstrzygają się na „nie”:
domyślne `-I` zostaje nietknięte, a `-T` nigdy nie wywala przebiegu. Jawne `-i` wygrywa bez
dyskusji i pomija sprawdzenie.

**Znane ograniczenie:** zadanie, którego prefiks `-m` pasuje naraz do kilku szczebli (na przykład
`-e -m automated_` pasujące do migawek godzinowych, dziennych, tygodniowych, miesięcznych i
rocznych), mierzy swój interwał z najczęstszego szczebla wśród dopasowań, co zaniża interwał dla
rzadszych szczebli jadących razem. Żeby tego uniknąć, używaj prefiksu `-m` jednego szczebla na
zadanie.

### Zamrażanie gości Proxmoxa

`-q <tryb>` zamraża gościa Proxmoxa, do którego należy dataset, tuż przed zrobieniem jego migawki,
dzięki czemu migawka jest spójna na poziomie systemu plików, a nie tylko spójna po awarii
(crash-consistent). Właściciel-gość jest wnioskowany z nazewnictwa datasetów Proxmoxa
(`vm-<id>-disk-N`, `subvol-<id>-disk-N`); wszystko inne dostaje migawkę normalnie, bez próby
zamrażania.
Przy renderowaniu `gen-cron.sh` wymienia VM pod zamrażanym LOKALNYM źródłem, których konfiguracja
(`/etc/pve/qemu-server/ID.conf`) nie ma `agent: 1` / `enabled=1`: przebieg nie mógłby ich zamrozić
i zrobiłby migawkę spójną tylko po awarii, `_crash_` (rc 8), a z `,strict` żadnej. Czytana jest tylko konfiguracja; agenta, który nie
odpowiada w gościu, nadal wykrywa przebieg. Źródło zdalne (ściągane) nie jest sprawdzane.

| tryb | mechanizm | dotyczy |
|---|---|---|
| `no` (domyślny) | nic | nikogo |
| `agent` | `qemu-guest-agent` `fsfreeze` | VM |
| `sync` | `pct exec <id> -- sync` (zrzut buforów, nie zamrożenie: kontenery nie mają agenta gościa, a ZFS nie implementuje `FIFREEZE`) | kontenery |
| `auto` | wybiera per gość wg jego typu | oba |

Okno zamrożenia zawiera **wyłącznie** `zfs snapshot`, nigdy transfer. Gość z kilkoma dyskami jest
zamrażany raz na przebieg, a wszystkie jego dyski dostają migawkę razem w jednym atomowym oknie.
Przebieg kopiuje potem dokładnie migawkę z tego okna, nawet gdy w międzyczasie inne zadanie zrobiło
nowszą migawkę tej samej rodziny. Jeśli tej migawki zabraknie przed kopią, przebieg odmawia,
zamiast skopiować inną.
`zfs snapshot` przyjmuje kilka nazw tylko w obrębie jednej puli, więc datasety rozłożone na kilka
pul dostają jedno atomowe wywołanie na pulę; każdy gość pozostaje zamrożony do powrotu ostatniego
wywołania, więc wszystkie dyski nadal lądują w tej samej chwili. Odmrożenie gwarantuje pułapka
`EXIT`, a gdy bieg ginie od `kill -9` albo OOM killera, odłączony nadzorca, który odmraża po zniknięciu procesu albo po
`QUIESCE_LOCAL_DEADMAN` sekundach (domyślnie 120, 0 wyłącza). Zamrażanie jest ignorowane razem z `-e` (nic nowego nie powstaje) i z `-n`.

**Budżet okna.** VSS ogranicza zamrożenie Windowsa do około 10 sekund i zwalnia je samodzielnie,
więc udane `fsfreeze-freeze` niczego nie dowodzi w chwili, gdy działa `zfs snapshot`. Silnik
zamraża VM-y dopiero tuż przed migawką (powolna, niezamrażająca praca, jak zrzut buforów
kontenerów, odbywa się wcześniej), tuż przed `zfs snapshot` pyta każdą VM jeszcze raz, czy nadal
jest zamrożona, i mierzy czas od pierwszego zamrożenia. Gość, który już nie jest zamrożony, albo
okno dłuższe niż budżet (`QUIESCE_MAX_WINDOW`, domyślnie 5 sekund), powoduje odmowę zrobienia
migawki, zamiast robić ją na zamrożeniu, które mogło już zniknąć. Zwiększaj budżet tylko wtedy,
gdy wiesz, że dane goście utrzymają zamrożenie.

**Co kopiuje przebieg z udanym zamrożeniem.** Każdy dataset objęty oknem kopiuje dokładnie migawkę
zrobioną w tym oknie, nigdy nowszą, którą w międzyczasie zrobiło inne zadanie. Jeśli tej migawki
brakuje (usunięta, wyłączona przez `-E`, albo dataset jest pusty lub nie ma żadnej migawki rodziny
`-m`), ten dataset kończy się błędem, a przebieg też; pod `-R` nie jest pomijany jako rusztowanie.
To samo, gdy migawka zniknie po jej wybraniu, a wznowiony przerwany transfer nie kończy datasetu
przed skopiowaniem migawki własnego okna. `snapget.sh -s` sprawdza, że migawka okna istnieje, a jego
lokalny tryb tylko-migawki nie robi drugiej, niezamrożonej migawki. Migawka awaryjna (`_crash_`) jest
robiona osobno dla każdego datasetu i tej zasady nie dotyczy. Przebiegi pasywne (bez okna) są bez
zmian.

**Polityka błędu.** Nieudane zamrożenie nadal robi migawkę, spójną po awarii, chyba że szczebel
mówi `,strict`:

- nazwa migawki zawiera `_crash_` między rodziną a znacznikiem czasu
  (`automated_daily_crash_2026-08-26_20-50-40`), więc nadal należy do tej samej rodziny dla
  retencji i monitoringu;
- przebieg kończy się kodem **8**, więc notyfikator crona to zgłasza;
- log mówi, które zamrożenie się nie powiodło i dlaczego.

Dopisz `,strict` (`-q auto,strict`), żeby nie robić migawki i zamiast tego zakończyć przebieg
błędem; użyj tego dla datasetów, w których kopia spójna po awarii jest bezużyteczna, na przykład
baza danych, której procedura odzysku zaczyna się od jej odrzucenia. `,degrade` nadal jest
przyjmowane i prosi o to, co teraz jest domyślne. Niektóre błędy są w obu przypadkach fatalne:
odmrożenie, które się nie udało, obce zamrożenie już istniejące i rollback, który nie mógł usunąć
własnych migawek tego przebiegu. Parser kwalifikatorów jest wspólny dla obu silników;
`no,<kwalifikator>` jest odrzucane.

**Pobranie.** `snapget.sh -q` przyjmuje te same tryby i kwalifikatory, a cała sekwencja
zamrożenie, atomowa migawka, odmrożenie biegnie w jednym zdalnym wywołaniu z własną pułapką
`EXIT` i odłączonym licznikiem deadman (`-Q <SEKUNDY>`, domyślnie 120, minimum 10), więc zerwane
połączenie lub zabite lokalne zadanie nie zostawi gościa zamrożonego. Potrzebuje uprawnień na
źródle: sparuj z `--as=root` albo zostaw konto delegowane i uruchom na źródle
`deploy.sh --join <pakiet> --allow-quiesce`, co instaluje `zfs-quiesce-helper.sh` i regułę sudo
dla tego jednego skryptu. Gdy nie zrobisz żadnego z tych dwóch, obowiązuje domyślna polityka
degradacji: migawka `_crash_` i kod wyjścia 8 (zobacz wyżej); z `,strict` zadanie kończy się
błędem bez migawki. Zakres bez dysku gościa (`vm-N-disk-M`, `subvol-N-disk-M`) nie ma czego
zamrażać i uprawnień nie potrzebuje: zwykła migawka, kod 0 (U188). Źródło lokalne zamraża gości na tym hoście.
Kod 8 (migawka bez zamrożenia gościa, `_crash_`) raport dzienny liczy jako OSTRZEŻENIE, osobno od błędów:
kolumna statystyk brzmi „błędy / ostrz.” (np. „1 / 1”), stan relacji „bez zamrożenia”, a przyczyną jest
linia silnika `Quiesce[<host>]: ...` ujęta po polsku („zamrożenie gościa na <host> nie powiodło się: ...”),
ucięta na granicy słowa z dopiskiem „… (cały wpis: F2)”.

Spójność systemu plików to nie spójność aplikacji. Dla migawki spójnej z bazą danych umieść własną
logikę zamrażania silnika bazy (`FLUSH TABLES WITH READ LOCK`, tryb backupu Postgresa, ...) w
`/etc/qemu/fsfreeze-hook` gościa, który agent uruchamia wewnątrz zamrożenia.

### Autodostrajanie łącza

`-A` mierzy prawdziwą próbkę `zfs send` z datasetu (potrzebuje istniejącej migawki i cicho się
wycofuje przy pierwszym przebiegu datasetu) oraz prędkość łącza do hosta celu, po czym decyduje,
czy kompresja strumienia opłaca się dla *tych* danych na *tym* łączu. Pomiary są buforowane przez 7
dni (prędkość łącza per host; współczynnik per dataset, bo kompresowalność należy do danych), więc
sonda trwająca około 10 sekund odpala najwyżej mniej więcej raz w tygodniu; ponowny pomiar
wymusisz przez `ZFS_SNAP_RETUNE=1`. Jawne `-z`/`-Z`/`-g`/`-N` zawsze wygrywa: `-A` uzupełnia tylko
decyzję, której nie podjąłeś. Tylko transfery zdalne; cel lokalny nie ma czego mierzyć. W
pobraniu kompresor działa na zdalnym źródle, więc tam jest mierzony współczynnik.

### Kompresja

Dwa niezależne mechanizmy:

- **Jawna kompresja strumienia**: `-z`/`-Z` (zstd), `-g` (pigz), `-l <poziom>`. Wobec zdalnego
  celu lub źródła kompresja jest domyślnie włączona (zstd poziom 3), chyba że podasz `-N`. Przy
  transferze lokalnym jest ignorowana, z linią w logu i nigdy fatalnie, bo nie ma łącza sieciowego,
  wobec którego opłaciłby się koszt CPU. zstd jest domyślny, bo na sprzęcie referencyjnym wypadł
  jednoznacznie lepiej niż pigz (współczynnik około 2,3x przy mniej więcej 450 MB/s dla zstd -3,
  wobec około 2,2x przy mniej więcej 140 MB/s dla pigz -6).
- **Skompresowane wysyłanie** (`zfs send -c`), automatyczne i bez flagi: wysyła rekordy tak, jak już
  leżą na dysku, zamiast dekompresować do zbudowania strumienia i kompresować ponownie przy odbiorze.
  Nie kosztuje dodatkowego CPU (odejmuje pracę), więc w odróżnieniu od `-z` pomaga także przy
  czysto lokalnym transferze. Jest automatycznie pomijane, gdy pula celu nie ma wymaganych funkcji
  (`feature@lz4_compress`, a dla rekordów skompresowanych zstd także `feature@zstd_compress`);
  zwykłe wysyłanie wymusisz przez `ZFS_SNAP_NO_COMPRESSED_SEND=1`.

### Ograniczanie przepustowości

`-b <TEMPO>` ogranicza transfer. TEMPO to specyfikacja tempa mbuffera: zwykła liczba **bajtów** na
sekundę albo liczba z przyrostkiem `b`/`k`/`M`/`G` (w mnożnikach 1024). Bajty, nie bity: łącze 20
Mbps to `-b 2M`. Domyślnie brak limitu.

Jest stosowane jako `mbuffer -r` do mbuffera, który i tak jest w każdym potoku, więc nie kosztuje
dodatkowego procesu ani pamięci. Ten mbuffer stoi po stronie odbierającej, zaraz za łączem i
*przed* jakąkolwiek dekompresją, czyli dokładnie tam, gdzie liczone bajty to bajty przechodzące
przez łącze, skompresowane czy nie. Mechanizm to przeciwciśnienie: mbuffer opróżnia strumień w
tempie TEMPO, przestaje czytać z gniazda, TCP zamyka okno, a nadawca blokuje się. Bufory przed nim
(własne 16 MB mbuffera, okno TCP, bufory ssh) pozwalają początkowym chwilom transferu wyprzedzić
limit o dziesiątki MB, co nie ma znaczenia przy czymkolwiek, co warto dławić.

Zmierzone na niekompresowalnym strumieniu 200 MB między dwoma hostami:

| | bez limitu | `-b 20M` | `-b 5M` |
|---|---|---|---|
| wysyłka (`snapsend.sh`) | 6,7 s | 14,1 s | 44,9 s |

Oba wyniki z limitem to czas transferu wynikający z limitu plus około 4 s stałego narzutu.

Przy transferze **lokalnym** nie ma łącza, ale limit nadal działa i dławi I/O między pulami, żeby
duży backup nie zagłodził gości. `-b` zasila też [`-A`](#autodostrajanie-łącza): decyzja zapada
względem `min(zmierzone, -b)`; limit jest stosowany przy wejściu do decyzji i nie jest zapisywany
w buforze.

Gdy parowanie tworzone jest z `--bandwidth=TEMPO`, limit należy do łącza (każda relacja z tym
partnerem); zmienia go `zfs-backup.sh set-bandwidth`.

### Montowanie celu

**Cel replikacji nie jest montowany.** To ustawienie domyślne; `-u` nadal jest przyjmowane i nic
nie robi, żeby istniejące linie crona się parsowały, a `-U` przywraca montowanie dla celu, który
ma być przeglądany.

Powodem nie jest porządek. Zwykły `zfs send` nie niesie właściwości, więc odebrany dataset dziedziczy
`mountpoint` po nowym rodzicu i ląduje nieszkodliwie pod celem. Ale `-r` i `-H` wysyłają
**strumień replikacji** (`zfs send -R`), który *niesie* właściwości, a źródło z lokalnie ustawionym
punktem montowania przynosi tę ścieżkę ze sobą:

```
# source: tank/mptest, mountpoint=/mnt/mptest_live (local)
# received with mounting enabled, then:
$ findmnt -n /mnt/mptest_live
/mnt/mptest_live tank/mptest                zfs rw,relatime,xattr,noacl
/mnt/mptest_live backup/dst/tank/mptest     zfs rw,relatime,xattr,noacl   <- the BACKUP, on top
```

Kopia zapasowa montuje się **nad** żywym datasetem i go przysłania: wszystko, co czyta tę ścieżkę,
czyta teraz backup. `rpool/ROOT/pve-1` ma lokalnie ustawione `mountpoint=/` na każdym hoście
Proxmoxa, więc ten sam mechanizm przy rekurencyjnym backupie tego datasetu celuje w `/`. Dwa
mniejsze powody: zamontowana kopia rootfs każdego kontenera jest przeglądana przez wszystko, co
skanuje system plików, a odbiorca bez roota w ogóle nie może montować (`mount(2)` wymaga
`CAP_SYS_ADMIN` niezależnie od `zfs allow`).

| sytuacja | wynik |
|---|---|
| cel utworzony przez te programy | `canmount=noauto`, nigdy niemontowany (każdy poziom ścieżki celu, nie tylko liść) |
| odbiór przyrostowy do zamontowanego celu | pozostaje zamontowany; `-u` rządzi chwilą odbioru, a przyrost nie montuje ponownie |
| odbiór pełny/początkowy do istniejącego zamontowanego celu | zostawiony niezamontowany |
| `-w`/`-f`, gdzie `recv` buduje liść ze strumienia | zostawiony niezamontowany |
| potomkowie odebrani przy `-r` | zamykani (`canmount=noauto`) po udanym transferze rekurencyjnym; tylko systemy plików; pomijane przy `-U` |

`canmount` na istniejącym wcześniej celu nigdy nie jest przepisywane, więc `zfs mount <dataset>`
przywraca którykolwiek z nich ręcznie. `-U` ustawia `canmount=on` dla celów, które tworzy, bo
`canmount=noauto` w przeciwnym razie przebiłoby flagę recv i uczyniło opt-out bezsilnym. Własny
`canmount` źródła nie jest nigdy ruszany. Potomkowie strumienia rekurencyjnego są tworzeni przez
sam `zfs recv` i przychodzą z `canmount` źródła; silniki zamykają potem odebrane poddrzewo, żeby
zagrożenie przysłonięcia montowaniem nie sięgało też ich.

### Log statystyk JSON-lines

Każdy przebieg dopisuje jeden obiekt JSON na linię do `STATS_LOG` (JSON-lines: jeden rekord na
linię, bez tablicy na najwyższym poziomie), więc możesz go odpytywać przez `jq` zamiast parsować
regexem. Domyślna ścieżka to `/root/scripts/zfs-snapshot-stats.log` dla roota i
`$HOME/zfs-snapshot-stats.log` dla konta bez roota.

```json
{"time":"2026-07-24T10:15:03Z","script":"snapsend.sh","label":"src-a","dataset":"tank/data","target":"backup/tank/data","status":"success","duration_s":42,"resumed":false,"bytes":42028656,"job":"pve1 daily backup (data)"}
{"time":"2026-07-24T10:16:01Z","script":"delsnaps.sh","dataset":"tank/data","pattern":"auto_","status":"success","duration_s":1,"deleted":2,"kept":3}
```

Rekordy `snapsend.sh`/`snapget.sh` niosą `label` (relację, z `-L`; pusty, gdy zadanie jej nie ma),
`target` i `resumed` (prawdziwy boolean). Od 1.0.30 niosą też `bytes` (ile przeniosły transfery
przebiegu, z `zfs send -v -P`; brak pola, gdy nic nie zmierzono) i `job` (zadanie crona, eksportowane
przez `zfs-job.sh`). „Dopisane” w raporcie dziennym, `job-stats --runs` (`xfers`) i historia
Przebiegów F2 liczą z nich każde zadanie i przebieg; bez nich wracają do `written` migawek celu
utworzonych w oknie. Raport bierze rekordy zadania dopiero, gdy pokrywają całe okno (jest rekord
starszy niż jego początek), więc tydzień po aktualizacji nie jest liczony z jednego dnia rekordów.
Kopia, której nie da się tak zmierzyć (nie ma puli nośnika, pasywna kopia z samymi starszymi
migawkami, zdalny koniec), ma w raporcie `?`, nigdy `0B`. Rekordy `delsnaps.sh` niosą zamiast tego
`pattern`/`deleted`/`kept`, bo robi prune, a nie transfer. `status` to `success`, błąd albo
odrębny niesukces, jak `skipped_paused` (relacja jest spauzowana), `skipped_lock` lub
`snapshot_only`, dzięki czemu pominięty przebieg nigdy nie zostanie odczytany jako świeży backup.
`skipped_lock` znaczy, że blokadę trzymał inny przebieg tego samego zadania: silnik kończy się z rc 75,
to informacja: `zfs-job.sh` nie wysyła z jego powodu własnego maila, a statystyki zadań, okno
Przebiegi i digest nie liczą go jako błędu. Raport dzienny pokazuje go szarym wierszem, nie jako błąd
ani „wymaga uwagi”, z przyczyną po polsku, np. „pominięty: trwa kopia na nośnik usb1 od 2026-11-24 18:05
(pid 4242)”; stan relacji brzmi „trwa poprzedni bieg (...)”, a kolumna NAJNOWSZA „trwa od <start>”, gdy
najnowsza jest właśnie ta trwająca kopia.
Bieg repliki, który nie zastał swojego dysku, kończy się rc 0 (dysk w sejfie to nie awaria). Raport mówi
to wprost: „kopia pominięta <kiedy>: brak dysku w serwerze”, NAJNOWSZA to ostatni bieg, który naprawdę
kopiował, a podsumowanie liczy takie biegi („1 bez dysku repliki”). Gdy raport nie umie ustalić, czy dysk był (brak
odpowiedzi `job-stats`), pisze „bieg <kiedy> niesprawdzony: nie wiadomo, czy był dysk”, a NAJNOWSZA jest
wtedy z monitora repliki albo „-”. To nie alarm.
Logowanie jest typu best-effort: niezapisywalna ścieżka jest połykana, zamiast wywalać backup,
który już się udał.

```bash
# Every non-success record since yesterday:
jq -c --arg since "$(date -u -d '1 day ago' +%FT%TZ)" 'select(.status != "success" and .time > $since)' "$STATS_LOG"

# Average send duration per dataset:
jq -s 'group_by(.dataset) | map({dataset: .[0].dataset, avg_s: (map(.duration_s) | add / length)})' "$STATS_LOG"
```

## snapsend.sh (wysyłka)

Źródło jest zawsze lokalne; cel może być lokalny lub zdalny (`[user@]host:dataset`). Tworzy nową
migawkę (albo użyje najnowszej istniejącej przy `-e`), znajduje najlepszą bazę przyrostu (dopasowanie
po nazwie, potem po GUID, potem po bookmarku, na końcu pełne wysłanie) i przesyła ją. Jest też
silnikiem odzysku na miejsce i lokalnych zadań samych migawek.

**Wysyłka zdalna to tryb CLI dla istniejących flot.** GUI tworzy relacje pobierania, lustra, kopii
lokalnej i samych migawek, a okna dla wysyłki nie ma. Żeby założyć ją ręcznie: uruchom
`deploy.sh --pair --role=push --peer=KOLEKTOR` na źródle i `deploy.sh --join=…` na kolektorze, potem
dodaj do configu źródła sekcję `[dataset:]` z `dst = konto@KOLEKTOR:cel` i
`flags = -K <klucz parowania> -k <przypięty known_hosts>` i zainstaluj ją przez
`gen-cron.sh --install`. Żeby przenieść taką relację na nowy adres kolektora, zmień `dst` i dodaj
`-O HostKeyAlias=<stary adres>` do `flags`, po czym zainstaluj ponownie: klucz hosta został
przypięty pod starym adresem i bez aliasu ssh odrzuci nowy. Żeby rozebrać, uruchom
`deploy.sh --unpair` na źródle, a potem trzy komendy, które wypisze, na kolektorze (`zfs unallow`,
`userdel -r`, `rm` manifestu).

```
Usage: snapsend.sh [options] DATASETS [REMOTE]
```

| Flaga | Znaczenie |
|---|---|
| `-m <KOMUNIKAT>` | Prefiks nazwy nowej migawki. Pominięcie jest dozwolone, ale ostrzegane, patrz niżej |
| `-e` | Użyj istniejącej najnowszej migawki zamiast tworzyć nową. Wskazany dataset bez migawek kończy przebieg błędem. Przy `-R` element bez migawek jest pomijany; gdy w całym poddrzewie nie ma żadnej migawki, przebieg zapisuje w logu „nothing to copy” i kończy się rc 0, a gdy migawki są, ale żadnej nie da się przejąć (inna rodzina, wszystkie wykluczone przez `-E`), przebieg kończy się błędem. Rodziny zarezerwowane przez Proxmoxa (`__replicate_`, `vzdump`, `__migration__`) nigdy nie są przyjmowane za najnowszą/bazę pod `-e`, z `-E` i bez; `-m` nazywające jedną z nich (`-e -m __replicate_`) wyłącza to dla tej rodziny. Dataset mający tylko migawki zarezerwowane odmawia („Every source snapshot on '<dataset>' matches an -E exclusion”), a pod `-R` jest pomijany jako rusztowanie. Element, który ma inne migawki, ale wszystkie wykluczone przez `-E` albo żadnej z rodziny `-m`, też jest pomijany, lecz koniec przebiegu go wymienia (`NOT COPIED: <dataset> -- ...`, rc zostaje 0), a `zfs-job.sh` wpisuje WARNING „datasets not copied” do raportu dziennego; daj mu migawkę kopiowanej rodziny albo wyklucz go przez `-X` |
| `-E <PREFIKS>` | Z `-e`: nigdy nie przyjmuj za najnowszą/bazę migawki, której nazwa zaczyna się od PREFIKS, nawet gdy jest nowsza (wygrywa najnowsza niewykluczona). Powtarzalne. Do biernego podbierania migawek obcego systemu. Przy strumieniu niosącym potomków (`-r`, pierwsza kopia przy `-H`) wykluczone migawki są szukane w całym poddrzewie; gdy pierwszego strumienia nie da się zacząć bez wykluczonej migawki, nic nie jest wysyłane, a log mówi dlaczego. Wewnątrz przyrostu wykluczona migawka leżąca między bazą a najnowszą też nie jest niesiona: silniki wysyłają wtedy te same dane jako łańcuch kroków `-i` przez migawki niewykluczone (migawki skopiowane wcześniej nie są usuwane). PREFIKS to nazwa rodziny migawek: tylko litery, cyfry i `_ . : -` |
| `-t` | Drugi argument to DOKŁADNY dataset do zapisu, a nie baza, pod którą dopisuje się nazwę źródła. Używane przez odzysk, gdzie kopia musi wrócić na swoją oryginalną ścieżkę. Odmowa przy kilku datasetach, bez bazy i z `-R` |
| `-z` / `-Z` | Kompresuj strumień zstd (`-Z` to synonim `-z`). Domyślnie włączone wobec zdalnego celu |
| `-g` | Kompresuj pigz zamiast tego (wyjście awaryjne, gdy zstd jest niedostępny) |
| `-N` | Bez kompresji: rezygnacja z domyślnej wobec zdalnego. Przeczy `-z`/`-Z`/`-g` |
| `-l <POZIOM>` | Poziom kompresji (domyślnie 3 dla zstd, 6 dla pigz; skale się różnią) |
| `-v <POZIOM>` | Gadatliwość od 0 (tylko błędy, domyślnie) do 4 (debug) |
| `-r` | Rekurencyjnie: dołącz datasety potomne w jednym atomowym strumieniu `zfs send -R` dla całego poddrzewa |
| `-R` | Płasko-rekurencyjnie, zgodnie z syncoid/sanoid: najpierw rozwiń do każdego potomka (`zfs list -r`, bez limitu głębokości), potem wyślij każdy jako osobne, niezależne zadanie. Wyklucza się z `-r`; zobacz [Tryby rekurencji](#tryby-rekurencji) |
| `-X <REGEX>` | **Tylko `-R`.** Odrzuć każdy rozwinięty dataset, którego pełna nazwa pasuje do REGEX (rozszerzony regex, bez kotwic). Powtarzalne. Zobacz [Filtrowanie rozwinięcia](#filtrowanie-rozwinięcia) |
| `-S` | **Tylko `-R`.** Skip-parent: wyślij potomków, ale nie sam wskazany dataset |
| `-n` | Próba na sucho: zgłoś konflikty, nic nie wysyłaj |
| `-H` | Wysyłka pełnej historii, jeśli nie ma wspólnej bazy (zamiast zwykłego pełnego wysłania) |
| `-u` | Przyjmowane i ignorowane: niemontowanie jest domyślne |
| `-U` | Zamontuj cel po odbiorze; zobacz [Montowanie celu](#montowanie-celu) |
| `-f` | Wymuś pełne wysłanie: zniszcz dane celu, pierwsza kopia od zera |
| `-w` | Wysyłka surowa (`zfs send -w`): przesyła zaszyfrowane źródło jako szyfrogram, żaden klucz nie jest potrzebny po żadnej stronie; praktycznie bez efektu na danych niezaszyfrowanych |
| `-p <PORT>` | Port SSH (domyślnie 22) |
| `-c <SPEC_SZYFRU>` | Szyfr(y) SSH do zażądania (`ssh -c`), np. `aes128-gcm@openssh.com` dla łącza ograniczonego przez CPU. Domyślnie: pozwól ssh/sshd wynegocjować. Bez efektu przy uruchomieniu lokalnym |
| `-k <PLIK>` | Weryfikuj klucz zdalnego hosta względem tego pliku known_hosts (domyślnie: zaufanie przy pierwszym użyciu, potem odmowa, jeśli klucz się zmieni) |
| `-K <PLIK>` | Prywatny klucz SSH (`ssh -i`, plus `-o IdentitiesOnly=yes`, żeby agent z innymi kluczami nie doprowadził do zablokowania konta przez limit max-auth-tries). Nie `-i`, które tu oznacza pomijanie pośrednich |
| `-O <OPCJA_SSH>` | Dodatkowe `ssh -o NAZWA=WARTOŚĆ`, dosłownie, np. `-O "ProxyJump=bastion"`. Powtarzalne. Umieszczane **na początku** linii poleceń ssh; OpenSSH zachowuje pierwszą wartość, jaką zobaczy dla klucza, więc jawne `-O` może nadpisać `-p`/`-k`/`-c`/`-K` albo wyłączyć multipleksowanie przez `-O ControlMaster=no` |
| `-b <TEMPO>` | Ogranicz tempo transferu; zobacz [Ograniczanie przepustowości](#ograniczanie-przepustowości) |
| `-A` | Autodostrajanie łącza; zobacz [Autodostrajanie łącza](#autodostrajanie-łącza) |
| `-q <TRYB>` | Najpierw zamroź gościa Proxmoxa będącego właścicielem; zobacz [Zamrażanie](#zamrażanie-gości-proxmoxa) |
| `-j <TAG>` | Identyfikator zadania; zobacz [Identyfikatory zadań](#identyfikatory-zadań) |
| `-i` | Pomiń migawki pośrednie przy przyroście (`zfs send -i` zamiast `-I`); zobacz [Pomijanie migawek pośrednich](#pomijanie-migawek-pośrednich) |
| `-T <N>` | Automatycznie przełącz na `-i`, gdy od wspólnej bazy upłynęło więcej niż N własnych interwałów migawek datasetu; zobacz [Automatyczny próg nadrabiania](#automatyczny-próg-nadrabiania) |
| `-o "<FLAGI>"` | Surowe flagi dopisywane dosłownie do `zfs send` (np. `-o "-L -e"`). Bez walidacji. Pomijane na ścieżce wznowienia, gdzie token już ustala format strumienia |
| `-x <WŁAŚCIWOŚĆ>` | Wyklucz WŁAŚCIWOŚĆ przy odbiorze (`zfs recv -x`). Powtarzalne; stosowane przy normalnym i wznowionym odbiorze |
| `-F` | Uzgodnij przed wysłaniem (rekurencyjnie przy `-r`; bez efektu przy `-R`): jeśli **potomny** dataset ma migawkę o nazwie takiej jak baza przyrostu pod *innym GUID-em* (prawdziwa kolizja, nie tylko starsza osierocona historia), podnieś ten przebieg do pełnego ponownego wysłania całego poddrzewa, tak jak robi `-f`. Celowo węższe niż raport `-n`: migawka tylko na celu, która nie jest kolizją nazwy (archiwum trzymające dłuższą historię niż źródło), jest normalna i zostaje w spokoju |
| `-L <ETYKIETA>` | Relacja (klient `zfs-backup.sh`), do której należy ten przebieg. Jeśli jest spauzowana (`pause-client`), przebieg kończy się kodem 0 z „SKIPPED: relationship ETYKIETA is paused” przed jakąkolwiek blokadą, migawką czy pracą ssh i loguje `skipped_paused`. Wpisywane w wygenerowane linie przez `pair_label`. Przebieg bez `-L` nie jest bramkowany: pauza to orkiestracja, nie granica bezpieczeństwa |
| `-V` | Wypisz wersję i zakończ |

**Uruchomienie bez `-m` jest dozwolone, ale ostrzegane** (gadatliwość 0, więc widać to w domyślnym
przebiegu crona). Nazwa migawki to `${MESSAGE}$(date ...)`, więc pusty `MESSAGE` daje sam znacznik
czasu (`2026-07-26_22-51-22` zamiast `automated_hourly_2026-07-26_22-51-22`), a `delsnaps.sh`
dopasowuje po dosłownym **prefiksie**, więc żaden prawdziwy wzorzec retencji nigdy do niej nie
pasuje. Nic takiej migawki nie usuwa, chyba że reguła celuje w nią wprost (zobacz drabina `-G`).
Każda linia wygenerowana przez `gen-cron.sh` jest przed tym bezpieczna, bo `prefix` jest tam
polem wymaganym, więc ostrzeżenie odpala tylko przy ręcznym wywołaniu. Ostrzeżenie **nie** odpala
przy `-e`: nic nowego nie powstaje, a najnowsza istniejąca migawka, nawet taka, której to narzędzie
nie zrobiło, jest podbierana bez zmian. To celowa elastyczność.

```bash
snapsend.sh -v1 pool/data backuppool/data_backup
snapsend.sh -r pool/data user@backuphost:tank/backups/data
```

## snapget.sh (pobranie)

Lustrzane odbicie `snapsend.sh`: cel jest zawsze lokalny, źródło może być lokalne lub zdalne.
Przyjmuje każdą flagę `snapsend.sh` (`-m -e -E -t -z -Z -g -N -l -v -r -R -X -S -n -H -i -T -u -U -f
-w -p -c -k -K -O -b -A -j -o -x -F -L -q -V`) z zamienionymi miejscami źródła i celu: `-o`
dotyczy zdalnego `zfs send`, `-x` lokalnego odbioru, `-F` zawsze niszczy lokalnie, bo cel jest
zawsze lokalny, a listowanie potomków przy `-R` biegnie przez ssh, gdy źródło jest zdalne. `-q`
działa tak, jak opisano w [Zamrażaniu](#zamrażanie-gości-proxmoxa): gość żyje na źródle, więc
zamrożenie odbywa się tam. Cztery flagi istnieją tylko tutaj:

| Flaga | Znaczenie |
|---|---|
| `-M` | Lustro (relacje sync): po udanym pobraniu zniszcz na celu każdą migawkę, której źródło już nie ma (żadna migawka źródła nie ma jej GUID, pod żadną nazwą, więc migawka o zmienionej nazwie zostaje), a która jest STARSZA niż wspólna baza, żeby cel trzymał to, co źródło. Nigdy bazy ani niczego nowszego, nigdy zarezerwowanej rodziny Proxmoxa, i nic w ogóle, gdy nie daje się odczytać lista źródła albo lista GUID którejś strony, albo gdy lista źródła wraca pusta. Rozstrzygane per dataset, więc przy `-R` każde rozwinięte dziecko lustruje swoje własne źródło. Nie z `-r` |
| `-s` | Tylko migawki, bez transferu: robi migawkę (migawki) źródła tam, gdzie źródło żyje (przez ssh dla `[user@]host:dataset`, lokalnie dla samego datasetu) i na tym kończy: nic nie jest wysyłane, odbierane, trzymane holdem, bookmarkowane, lustrowane ani tworzone tutaj. Dla datasetów, które inny mechanizm już kopiuje (`pvesr` w klastrze Proxmoxa) i które potrzebują tylko własnej rodziny migawek tej relacji. Przyjmuje dokładnie jeden argument pozycyjny (listę źródeł); argument celu i każda flaga, która tylko kształtuje transfer, są odrzucane przed jakimkolwiek ssh czy migawką (`-e -t -M -f -F` oraz `-z -Z -g -N -l -A -b -H -i -T -w -o -x -u -U -E`). `-m -j -v -n -r -R -X -S -q -Q -L -p -k -K -O -c` zostają. Nie potrzebuje ani mbuffera, ani kompresora. `-n` wypisuje jedną linię `PLAN=SNAPSHOT-ONLY src=<dataset>` na każdy wybrany dataset. Status w statystykach to `snapshot_only` lub `snapshot_only_failed`, nigdy `success`. `-q` wymaga tu zdalnego źródła (lokalne jest odrzucane; użyj `snapsend.sh -q`) |
| `-Q <SEKUNDY>` | Jak długo zdalny deadman czeka, zanim odmrozi bezwarunkowo (domyślnie 120, minimum 10). Ma sens tylko z `-q` |
| `--source-keep=N` | Dla repliki aktywnej (`-m`, `-i`): po udanym pobraniu migawki zrobionej przez ten przebieg niszczy na **źródle** starsze własne migawki zadania (dokładny prefiks `-m` plus znacznik czasu silnika albo jego postać awaryjna `_crash_`) poza N najnowszymi. Usuwane są tylko migawki, które oznaczył przebieg tego samego celu (właściwość użytkownika `zfsbackup:srckeep-owner`, z nazwą celu i GUID puli, więc dwa wymienne dyski o tej samej nazwie puli to dwóch właścicieli; migawka udanego okna zamrożenia też jest oznaczana) **i** które cel ma (według GUID), więc przy kilku nośnikach głowa każdego zostaje na źródle do jego własnego następnego przebiegu. Migawki nieoznaczone (starsza historia, pierwsza kopia `-H`, zrobione ręcznie), inne rodziny i migawki innych zadań nie są nigdy ruszane. Nieudane listowanie lub usunięcie to ostrzeżenie, nie błąd przebiegu; `-n` niczego nie niszczy; pod `-r` nic nie jest usuwane, pod `-R` każdy dataset osobno. N to liczba całkowita, co najmniej 1. Odrzucane z `-e`, z `-s`, bez `-m` i bez `-i`; `snapsend.sh` je odrzuca (tylko pull). `gen-cron.sh` zapisuje `--source-keep=1` dla repliki aktywnej z `keep`, działającej z `-i`, zobacz [Co egzekwuje generator](#co-egzekwuje-generator) |
| `--first-copy=newest\|second-oldest` | Z `-e`: pierwsza kopia do celu, który nie ma jeszcze migawek. `newest` (domyślnie) wysyła najnowszą kwalifikującą się migawkę; `second-oldest` wysyła drugą najstarszą, gdy jej nazwa jest tygodniowa, miesięczna lub roczna (inaczej najnowszą), a drugi przebieg tego samego biegu niesie resztę przez `-I`; najstarsza jest pominięta. Nie z `-r`, `-H`, `-i` ani `-f` (odmowa). `gen-cron.sh` dopisuje ją pasywnej replice z `first_copy = second-oldest`. Też z `-e`: migawka celu, której nazwę źródło użyło ponownie dla nowej migawki (inny GUID, starego GUID-u na źródle już nie ma), jest niszczona przed odbiorem, żeby nowa mogła przyjść (B17) |

```bash
snapget.sh -v1 pool/data backuppool/data_backup
snapget.sh -r user@sourcehost:pool/data tank/backups
```

Przy pobraniu strona zdalna jest CZYTANA i podawana dosłownie; strona lokalna dostaje opcjonalną
bazę.

### Tryby rekurencji

Oba przechodzą całe drzewo datasetów bez limitu głębokości. Różnica dotyczy jednostki pracy, a nie
głębokości:

- **`-r`**: jeden atomowy strumień `zfs send -R` niesie całe poddrzewo, a jeden `zfs recv` ląduje
  je w całości naraz. Wszystko albo nic, a pojedyncza kolizja GUID gdziekolwiek w drzewie (zobacz
  `-F`) wymusza pełne ponowne wysłanie wszystkiego, bo `zfs send -R -I` rozstrzyga pełne-kontra-
  przyrostowe per dziecko z historii *źródła*, a nie z tego, co przetrwało na celu. Silniki nie
  trzymają bookmarka przy `-r`, więc prune źródła, które postarza ostatnią wspólną migawkę, kończy
  relację aż do destrukcyjnej ponownej pełnej kopii.
- **`-R`**: zgodne z syncoid/sanoid. Najpierw rozwija drzewo do płaskiej listy, potem każdy dataset
  przechodzi niezależnie zwykłą ścieżką pojedynczego datasetu. Dziecko, które zawodzi lub koliduje,
  dotyka tylko siebie, a każde trzyma własny bookmark.

Używaj `-r` dla własnych dysków pojedynczego gościa, gdzie wszystko-albo-nic jest tym, czego
chcesz (zobacz [Zamrażanie](#zamrażanie-gości-proxmoxa)). Używaj `-R` dla całego poddrzewa
niezależnych datasetów, gdzie problem jednego datasetu nie powinien blokować reszty. W configach
to pole `recursive =` (`no`, `flat` = `-R`, `atomic` = `-r`); `-r`/`-R` w dowolnym polu `flags` to
twardy błąd.

**Zapomnienie obu jest wychwytywane.** Wskazanie datasetu, który trzyma tylko dzieci (na przykład
`rpool/data` na hoście Proxmoxa), bez `-r` ani `-R` wysyła rodzica i nic więcej, i *zgłasza
sukces*: rodzic jest prawdziwym datasetem, więc transfer się udaje, log statystyk zapisuje sukces,
a `check-snap-age.sh` widzi świeżą migawkę. Dlatego oba silniki sprawdzają bezpośrednie dzieci,
ilekroć żadna flaga rekurencji nie jest ustawiona, i ostrzegają przy gadatliwości 0 (więc także w
domyślnym przebiegu crona):

```
WARNING: rpool/data has 1 child dataset(s) but neither -r nor -R was given -- only rpool/data
itself is being sent, its children are NOT. Add -R (independent per-dataset jobs) or -r (one
atomic recursive stream) if you meant to include them.
```

To ostrzeżenie, a nie błąd, bo replikowanie samego rodzica jest uprawnione. Odpala także przy
`-n`, bo podgląd to najlepszy moment, żeby się dowiedzieć, że zadanie celuje w pusty kontener.

### Filtrowanie rozwinięcia

Przy `-r` poddrzewo to jeden atomowy strumień, w którym nie ma gdzie filtrować, więc `-X` i `-S`
są **odrzucane bez `-R`**, a nie ignorowane.

```bash
# Everything under rpool/data except the swap volumes:
snapsend.sh -R -X 'swap' -m daily_ rpool/data user@backup:hdd/backups/src-a

# Only the children; rpool/data itself is an empty container:
snapsend.sh -R -S -m daily_ rpool/data user@backup:hdd/backups/src-a
```

- **`-X <REGEX>`** (`--exclude` z syncoid): rozszerzony regex (`grep -E`), dopasowywany **bez
  kotwic** do pełnej nazwy datasetu. Powtarzalny; dataset odpada, jeśli pasuje którykolwiek wzorzec.
  W `snapget.sh` testowana nazwa to pełna ścieżka **po stronie źródła**, więc jeden regex czyta
  się tak samo w obu kierunkach. Błędny regex kończy się błędem przed zrobieniem jakiejkolwiek
  migawki.
- **`-S`** (`--skip-parent` z syncoid): wyślij potomków każdego wskazanego datasetu, nigdy sam
  dataset.

**Kotwiczenie ma znaczenie.** Pełna nazwa dziecka zawiera nazwę rodzica, więc wzorzec bez kotwic,
który pasuje do rodzica, pasuje też do wszystkiego pod nim:

| Wzorzec | `rpool/swap` | `rpool/swap/inner` |
|---|---|---|
| `-X swap` | wykluczony | **też wykluczony** |
| `-X 'swap$'` | wykluczony | nadal wysyłany |

Oba są uprawnione; zdecyduj, które miałeś na myśli. Wykluczenie datasetu samo z siebie nie wyklucza
jego potomków, a `zfs create -p` nadal tworzy pominięty poziom na celu jako pusty dataset, żeby
ocalałe dziecko miało gdzie wylądować.

**Odfiltrowanie wszystkiego to błąd** (kod 1, nic nie dostało migawki). Literówka w regexie albo
`-S` na datasecie bez dzieci kończyłyby się w przeciwnym razie kodem 0 przy niczym niewysłanym, co
w cronie nie różni się od zdrowego przebiegu.

## delsnaps.sh (retencja i prune)

Dwa wzajemnie wykluczające się tryby, wybierane wielkością litery flagi:

- **Wg wieku** (małe litery `-y -m -w -d -h`): usuń wszystko starsze niż zsumowany próg.
- **Wg liczby** (wielkie litery `-Y -M -W -D -H`): zostaw tylko N najnowszych pasujących migawek,
  sumowanych po slotach.

```
delsnaps.sh [options] <comma-separated datasets> <pattern> <age or count flags>

Options:
-R                 Recurse into every descendant dataset (each keeps its OWN retention)
-n                 Dry-run: print what would be deleted/kept, destroy nothing
-A                 A dataset that does not exist is nothing to prune: SKIPPED, not an error
                   (a replica medium before its first copy)
-S                 Only snapshots snapget renamed to prev_<name>_<own GUID> (carrying the
                   local property zfsbackup:s1-prev); what a vacuum replica prunes by count
-v, --verbose      Verbose tracing (also DEBUG=1)
-F                 Clear-cut: zfs destroy -R instead of a plain destroy. Cascades to
                   same-named descendant snapshots AND dependent clones. Opt-in; dangerous.
-B                 Bookmark mode: prune orphaned snapsend/snapget bookmarks instead of
                   snapshots (age-based only)
-G                 GFS cascading ladder instead of a flat count sum (count-based
                   -H/-D/-W/-M/-Y only)
-p <PORT>          SSH port for remote datasets
-k <FILE>          Known-hosts file for remote datasets
-c <CIPHER_SPEC>   SSH cipher(s) to request; same as snapsend.sh/snapget.sh -c
-K <FILE>          SSH private key (ssh -i + IdentitiesOnly=yes); same as -K there
-O <SSH_OPTION>    Extra "ssh -o NAME=VALUE", repeatable, placed first; same as -O there
-P <prefix>:<keep> How many of the NEWEST reserved snapshots to protect, per dataset
                   (default: __replicate_/__migration__/vzdump all protected)
-L <LABEL>         The relationship this run belongs to. While it is paused the run
                   exits 0 without destroying anything ("SKIPPED: relationship ... is paused")
-V, --version      Print version and exit
```

Zwykły destroy odmawia usunięcia migawki z zależnymi klonami (na przykład żywy dysk linked-clone
Proxmoxa); jest to zgłaszane i pomijane, a nie po cichu niszczone. `-F` włącza kaskadę, gdy
naprawdę jej chcesz. Datasety mogą być zdalne (`[user@]host:ścieżka`; zdalny tylko wtedy, gdy jest
`:` bez `/` przed nim), a wpisy lokalne i zdalne można mieszać w jednej liście rozdzielonej
przecinkami.

**Nieudane zdalne listowanie to błąd, a nie pusty wynik.** Każdy błąd ssh lub zfs przy listowaniu
migawek lub bookmarków zdalnego datasetu (zły port, odwołany klucz, fałszywy szyfr `-c`, host
wyłączony) kończy się kodem 1 i alarmuje jak każde inne zepsute zadanie, zamiast logować „No
snapshots found” i kończyć się kodem 0, co pozwoliłoby zdalnemu zadaniu retencji psuć się po cichu
w nieskończoność.

```bash
# Age-based, recursive, two datasets:
./delsnaps.sh -R "tank/data1,tank/data2" "backup-" -y1 -m6

# Count-based, single dataset, keep the 12 most recent monthlies:
./delsnaps.sh "tank/data4" "monthly-" -M12

# Preview only:
./delsnaps.sh -n "tank/data4" "monthly-" -M12

# Remote, custom SSH port:
./delsnaps.sh -p2222 "backup@src-a:tank/data" "monthly-" -M12
```

**Pusty wzorzec albo brak jakichkolwiek flag wieku/liczby jest celowo nieograniczony.** Dopasowanie
jest po dosłownym prefiksie, więc pusty wzorzec pasuje do *każdej* migawki w zakresie. Bez żadnej
flagi wieku ani liczby skrypt przyjmuje tryb wieku z progiem = teraz, co usuwa wszystko, co już
tam jest. Żadne z tych nie zostanie zwalidowane na zero: to narzędzie admina, a operator, który
wyraźnie prosi o prune każdej migawki w zakresie, dostaje dokładnie to. Dwie rzeczy przetrwają
każde takie wywołanie: `is_protected_snapshot()` (własne migawki Proxmoxa `__replicate_`,
`__migration__` i `vzdump`, chyba że poluzowano je przez `-P`) oraz hold `zfssnapall_inflight`
(`zfs destroy` odmawia, a migawka jest zgłaszana, a nie po cichu pomijana). Połączenie pustego
wzorca z `-F` czyni zarówno zakres dopasowania, jak i metodę niszczenia tak przyzwalającymi, jak
się da. Strzeżone jest to, żeby generator configu nie produkował tego przypadkiem, a nie na
życzenie; zobacz [Co wymusza generator](#co-egzekwuje-generator).

### Ochrona zarezerwowanych prefiksów

Migawki o nazwach `__replicate_*`, `__migration__*` i `vzdump*` należą do samego Proxmoxa, a
wykonanie prune jednej z nich spod `pvesr` nieodwracalnie psuje łańcuch replikacji, więc domyślnie
chronione są *wszystkie*. Ale ochrona absolutna czyni je **nieśmiertelnymi**, co jest błędne w
jednym miejscu: na **celu backupu**, który odebrał strumień replikacji. `-r`/`-H` niosą każdą
migawkę ze źródła, nie tylko te, które zrobiło to narzędzie, więc te zarezerwowane migawki lądują
na celu, gdzie nic ich nigdy nie czyści, choć wartość dla przyszłego przyrostu ma tylko najnowsza.
`-P <prefiks>:<ile>` (albo `[excluded:<prefiks>]` w configu) ustawia, ile **najnowszych** zachować,
*per dataset*:

```bash
./delsnaps.sh -P "__replicate_:1" tank/backups "__replicate_" -H0   # keep the newest, prune the rest
```

Działa **per prefiks** (poluzowanie `__replicate_` zostawia `__migration__` i `vzdump` absolutnie
chronione), **per dataset** (każdy niesie własny łańcuch replikacji) i tylko **rozluźnia
zabezpieczenie, nigdy nie poszerza dopasowania**: starsza zarezerwowana migawka nadal musi pasować
do wzorca przebiegu, żeby została usunięta, więc rutynowe zadanie `"automated_hourly_"` nie może
jej tknąć nawet przy całkowicie wyłączonej ochronie (`:0`).

### Prune bookmarków

`-B` sprząta polisę ubezpieczeniową jednego bookmarka na cel, którą zostawiają
`snapsend.sh`/`snapget.sh` (zobacz [Przyrostowy fallback oparty na
bookmarkach](#przyrostowy-fallback-oparty-na-bookmarkach)): gdy cel zostaje wycofany, jego
bookmark nigdy więcej nie jest ruszany i żyłby wiecznie. `-B` usuwa każdy bookmark, który nie był
odświeżony w podanym wieku. Wybierz próg bezpiecznie dłuższy niż twój najdłuższy prawdziwy cykl
backupu, bo inaczej wciąż ważny bookmark spauzowanego lub offline zadania zostanie usunięty za
wcześnie.

```bash
# Prune snapsend/snapget bookmarks untouched for 30+ days, across a whole subtree:
./delsnaps.sh -B -R "tank/data" "tgt-" -d30
```

### Drabina kaskadowa GFS

`-G` jest dla zakresu bez konwencji nazewniczej, po której dałoby się robić prune: migawek
zrobionych bez `-m` (same znaczniki czasu, zobacz [notkę o `-m`](#snapsendsh-wysyłka)) albo
każdego zakresu, w którym wszystkie migawki wyglądają dla dopasowania prefiksu tak samo. Zwykłe
flagi liczby **sumują się**: `-H24 -D7` zostawia 31 najnowszych migawek niezależnie od tego, jak
rozłożono je w czasie. `-G` nadaje tym samym pięciu literom sens GFS (Grandfather-Father-Son):
każda staje się własnym, nienakładającym się szczeblem kaskadowej wieży, przechodzonej w stałej
kolejności, a zasięg każdego szczebla zaczyna się tam, gdzie kończy się poprzedni:

| Flaga | Szczebel | Szerokość kubełka | Zachowany ocalały |
|---|---|---|---|
| `-H<N>` | Godzinowy | 1 godzina zegarowa | najnowsza migawka w tej godzinie |
| `-D<N>` | Dzienny | 1 doba czasu lokalnego, zaraz po końcu zasięgu godzinowego | najnowsza migawka w tej dobie |
| `-W<N>` | Tygodniowy | 1 tydzień (poniedziałek-niedziela), zaraz po końcu dziennego | najnowsza migawka w tym tygodniu |
| `-M<N>` | Miesięczny | 1 miesiąc kalendarzowy, zaraz po końcu tygodniowego | najnowsza migawka w tym miesiącu |
| `-Y<N>` | Roczny | 1 rok kalendarzowy, zaraz po końcu miesięcznego | najnowsza migawka w tym roku |

Kubełki są kalendarzowe (czas lokalny hosta, który sprząta; godziny w UTC), więc kubełek nie przesuwa
się z biegu na bieg i trzyma swojego ocalałego, dopóki szczebel go nie odrzuci. Kubełek z „teraz” jest
pierwszym kubełkiem pierwszego szczebla: `-D7` to dziś i sześć poprzednich dni; dopóki nie ma w nim
żadnej migawki, pierwszym jest poprzedni. Pierwszy kubełek
następnego szczebla to ta część tygodnia, miesiąca albo roku, której nie objęły drobniejsze. Migawka
nowsza niż sam bieg (zrobiło ją w tym czasie inne zadanie) zostaje.

Pominięta litera po prostu nie ma szczebla (`-H24 -D7` samo to prawidłowa drabina dwuszczeblowa).
Pusty kubełek (dziura w kadencji samego źródła) nie ma ocalałego i nic nie jest zmyślane, by go
wypełnić. Wszystko starsze niż najdalszy zażądany szczebel i wszystko wewnątrz szczebla, co nie
jest ocalałym danego kubełka, jest usuwane, z zachowaniem tych samych ochron zarezerwowanych
prefiksów i holdów w locie co w każdym innym trybie. Przy `-R` każdy potomek dostaje własną
drabinę, ale wszystkie dzielą jedno „teraz”, obliczone raz na początku przebiegu.

```bash
# Thousands of unpruned, unpatterned hourly snapshots. Preview first, always,
# the first time -G touches a real dataset:
./delsnaps.sh -n -G -R "hdd/backups" "" -H24 -D7 -W4 -M12 -Y3

# Output looks right? Drop -n and it actually prunes:
./delsnaps.sh -G -R "hdd/backups" "" -H24 -D7 -W4 -M12 -Y3
```

`-G` działa także z prawdziwym wzorcem: drabina układa w kubełki to, co najpierw pasuje do wzorca.
Jest odrzucane w połączeniu z małymi flagami wieku, z `-B` oraz gdy podano je bez żadnego
`-H`/`-D`/`-W`/`-M`/`-Y`.

## check-snap-age.sh (strażnik świeżości)

Tylko do odczytu, w stylu Nagiosa: dla każdego datasetu znajduje najnowszą migawkę, której nazwa
(po `@`) zaczyna się od podanego wzorca, i porównuje jej wiek z progami warn i crit. Niczego nie
tworzy, nie wysyła ani nie niszczy.

```
Usage: check-snap-age.sh [-R] [-v] [-L LABEL] [-x PREFIX]... [-S EPOCH] [-W] [-p PORT] [-k KNOWN_HOSTS] [-c CIPHER]
                         [-K KEY] [-O OPTION]... <comma-separated datasets> <pattern> <warn> <crit>
```

| Flaga | Znaczenie |
|---|---|
| `-R`, `--recursive` | Sprawdź też każdy dataset potomny, niezależnie, względem tego samego wzorca i progów |
| `-v`, `--verbose` | Wypisz linię stanu dla każdego datasetu, nie tylko dla tych, które przekraczają próg |
| `-L <ETYKIETA>` | Relacja, do której należą datasety. Gdy jest spauzowana, sprawdzenie kończy się OK z sformułowaniem wskazującym pauzę: nieświeżość jest oczekiwanym stanem celowo zatrzymanego backupu |
| `-x <PREFIKS>` | Powtarzalne. Migawki, których nazwa zaczyna się od PREFIKS, są dla strażnika niewidoczne: ani nie spełniają świeżości, ani jej nie podnoszą. Dla relacji biernych, które obserwują „cokolwiek obcy system stempluje” |
| `-S <EPOCH>` | Początek relacji (szczebla). Wiek liczy się od późniejszego z: najnowsza pasująca migawka i ten początek, więc szczebel, który nie doczekał pierwszego biegu, nie jest spóźniony; po przekroczeniu warn/crit alarmuje jak każdy inny. Dataset, którego jeszcze nie ma, czeka, a nie jest UNKNOWN. `zfs-backup.sh` zapisuje go raz (`monitor_since`) i nigdy nie przesuwa |
| `-W` | Wypisz linię `WAITING` (kod wyjścia bez zmian) dla każdego datasetu, który wciąż czeka na pierwszą migawkę w granicach warn. Prosi o to GUI; linia crona nie |
| `-p -k -c -K -O` | Port ssh, przypięty plik known_hosts (ścisła kontrola klucza hosta; bez `-k`, accept-new), szyfr, plik tożsamości i dodatkowe opcje `-o`. Te same pięć co w `delsnaps.sh`, używane dla wpisów zdalnych |
| `-V`, `--version` | Wypisz wersję i zakończ |

Wpis datasetu może mieć postać `[user@]host:dataset` i jest wtedy czytany przez ssh na tym hoście
(tylko do odczytu: wyłącznie `zfs list` i `zfs get`; ssh jest nieinteraktywne i ograniczone
czasowo). Strażnik działa na hoście, który jest właścicielem *harmonogramu*: dla relacji migawek
zdalnych jest to kolektor, którego cron robi migawki na źródle, więc źródło to miejsce, gdzie leżą
migawki, a kolektor to miejsce, gdzie się je sprawdza. Progi mają postać `<N><jednostka>` z
jednostką `m`/`h`/`d` (na przykład `90m`, `3h`, `9d`); crit musi być co najmniej równe warn.

**Kody wyjścia** (najgorszy spośród wszystkich sprawdzonych datasetów): `0` OK, `1` WARNING, `2`
CRITICAL, `3` UNKNOWN. UNKNOWN znaczy, że samo sprawdzenie nie mogło odpowiedzieć (złe argumenty,
brak `zfs`, nieistniejący dataset, nieudane ssh lub listowanie) i jest celowo odrębne od „odpowiedź
jest zła”, żeby zepsuty strażnik nie czytał się jako „wszystko w porządku”. Każdy odczyt jest
sprawdzany: nieudana lista migawek albo nieudane przejście `-R` to UNKNOWN, nigdy pusty sukces.
CRITICAL przeważa nad UNKNOWN w końcowym kodzie wyjścia, a każde ustalenie trafia też na stderr.
Dataset **bez** pasującej migawki jest oceniany po wieku *samego datasetu* tą samą drabiną
warn/crit, więc gość utworzony po ostatnim zaplanowanym przebiegu nie jest zgłaszany jako nieświeży
backup czegoś, co nie miało szansy go mieć; dataset, którego czasu utworzenia nie da się odczytać,
to UNKNOWN.

```bash
./check-snap-age.sh "rpool/data/vm-106-disk-0" "automated_hourly" 90m 3h
./check-snap-age.sh -R "hdd/backups/src-a" "automated_daily" 30h 48h
./check-snap-age.sh -p 2222 -K /etc/zfs-backup-id_ed25519 "backup@src-a:tank/data" "automated_hourly" 90m 3h
```

## gen-cron.sh (generator crona sterowany configiem)

Czyta jeden plik config w stylu INI i wypisuje blok crontaba, który dla danego hosta uruchamia
`snapsend.sh`/`snapget.sh`/`delsnaps.sh`/`check-snap-age.sh` — bez ręcznie pisanych linii crona.
`--install` jest idempotentne: zastępuje własny, wcześniej wygenerowany blok, zamiast dopisywać
nowy. Na hoście zarządzanym `zfs-backup.sh` zapisuje config i wywołuje generator za ciebie
(`zfs-backup.sh show-config NAME` wypisuje config, w którym jest dana relacja, a
`zfs-backup.sh edit-config` edytuje go z walidacją); bezpośrednie wywołanie `gen-cron.sh` jest drogą
dla ręcznie pisanego configu. Gotowe configi dla ekspertów znajdziesz w
[PRZYKLADY-CONFIGU.md](PRZYKLADY-CONFIGU.md).

### Opcje

```
Usage: gen-cron.sh [-c CONFIG] [--install] [--uninstall] [--reconcile] [--publish-inventory] [--migrate-recursion] [-V] [-h]
```

| Opcja | Znaczenie |
|---|---|
| `-c <FILE>` | Plik config (domyślnie `jobs.<hostname -s>.conf` obok skryptu) |
| `--install` | Zainstaluj lub zastąp zarządzany blok w crontabie tego użytkownika. Bez tej opcji blok jest wypisywany na stdout do przejrzenia |
| `--uninstall` | Usuń zarządzany blok i zakończ. Nie wymaga `-c`: zwykle powodem jest to, że config zniknął albo jest błędny. Usuwa tylko harmonogram, nigdy config ani datasety |
| `--reconcile` | Tylko do odczytu: porównuje to, co config zabezpiecza, z tym, co istnieje na tym hoście, i kończy się kodem różnym od zera, jeśli jakiś dataset nie ma zadania SEND. Dataset z samą regułą prune jest przycinany, a nie zabezpieczany. Odpowiada na awarię, w której gość utworzony po napisaniu configu działał bez żadnej migawki, bo nikt nie porównał jednego z drugim. Wymaga `zfs` na tym hoście |
| `--publish-inventory` | Zapisz nazwy zadań crontaba tego konta we wspólnym spisie (`/var/lib/zfs-snapshot-all-inventory/jobs.<konto>.names`) i zakończ. Z tej listy korzysta `--install` innego konta, zob. [Co wymusza generator](#co-egzekwuje-generator); `deploy.sh` uruchamia to jako root przy każdym wdrożeniu |
| `--migrate-recursion` | Przepisuje config, w którym rekursja była zapisana jako `-r`/`-R` wewnątrz dowolnego `flags`, na własne `recursive =` sekcji, i pokazuje crontab przed i po, żeby wynik można było porównać przed instalacją. Jednorazowa migracja |
| `--job-list=FILE` | Dodatkowo zapisz do FILE, co robi każda linia transferu i retencji, jako rekordy rozdzielone tabulatorem; blok na stdout się nie zmienia. FILE musi być nowy, pusty albo być starszą listą, nigdy configiem. Plik bez wiersza `#end` nie jest cały. Strażnik przyrostu z niego korzysta; czyta go też `--compare` strażnika pojemności. Nie z `--install`, `--uninstall`, `--migrate-recursion` ani `--reconcile` |
| `-V`, `--version` | Wypisz wersję i zakończ |
| `-h` | Wypisz pomoc |

Każde pole harmonogramu (`send_schedule`, `prune_schedule`, `monitor_schedule` oraz
`schedule` w `[prune-bookmarks:]`) musi mieć dokładnie pięć pól crontaba, każde w dozwolonym
zakresie; skróty w stylu `@daily` nie są przyjmowane. **Nieznane nazwy pól są odrzucane** w każdym
typie sekcji, więc literówka nie wygeneruje się bez błędu i nie zrobi nic.

### Bloki relacji: co zapisuje narzędzie

Relacja to jeden blok `[relation:NAME]`, który niesie całą jej politykę: szczeble, ich retencję
i harmonogramy obu stron. Sekcje `[dataset:]` i `[prune:]` tej relacji wskazują na niego przez
`relation = NAME` i podają, po której stronie są, przez `side`. Tak zapisują to `zfs-backup.sh`
i GUI; te bloki zwykle czytasz, a nie piszesz. Config kolektora dla jednego źródła z jednym
datasetem (przykład):

```ini
[relation:src-a]
	tiers = hourly, daily
	hourly.target_send_schedule = 1 * * * *     # values from the template;
	hourly.prune_schedule = 21 * * * *          # the minutes of each dataset below
	hourly.target_prefix = automated_hourly_    # are spread from these
	hourly.pattern = automated_hourly
	hourly.retain = -H24
	hourly.monitor = 90m 150m
	daily.target_send_schedule = 11 1 * * *
	daily.target_prefix = automated_daily_
	daily.target_retain = -D30
	daily.source_retain = -D5

[dataset:hdd/backups/src-a/hdd/data]           # the copy, on the collector
	relation     = src-a
	side         = target
	send_schedule_hourly = 13 * * * *           # this dataset's own minute
	send_schedule_daily = 23 1 * * *
	prune_schedule_hourly = 33 * * * *          # pruning of the COPY: send minute + 20
	prune_schedule_daily = 43 1 * * *
	# src, pair_label and flags are written by the tool

[prune:zfsbackup-collector@10.0.0.9:hdd/data]  # pruning of the SOURCE, over ssh
	relation     = src-a
	side         = source
	prune_schedule_hourly = 53 * * * *          # pruning of the SOURCE: send minute + 40
	prune_schedule_daily = 3 2 * * *
```

Druga i trzecia sekcja są ważne: backup tworzy migawki także na źródle, a bez prune z `side = source`
pula źródła rośnie bez końca.

Zasady:

- Klucze bloku to `tiers` (lista rozdzielona przecinkami, od najdrobniejszego), `gfs` (opcjonalny,
  każdy szczebel zasila jedną drabinę GFS), ustawienia silnika `history compression cipher autotune
  raw` (żyją tylko w bloku; ustawienie któregoś dodatkowo w sekcji jest odrzucane) oraz klucze
  per szczebel `<tier>.<field>`.
- `<field>` to dowolne pole szablonu (`send_schedule prune_schedule prefix pattern keep retain
  quiesce notify_word tier_label monitor_warn monitor_crit monitor_schedule gfs ...`) oraz
  `monitor` (= `monitor_warn monitor_crit`, dwa czasy: najpierw warn, potem crit).
  `<tier>.target_<field>` dotyczy tylko strony celu, a `<tier>.source_<field>` tylko strony
  źródła; zapis dla konkretnej strony wygrywa z zapisem ogólnym. `<tier>.target = no` lub
  `<tier>.source = no` wyłącza szczebel po tej stronie. Monitor szczebla czyta obie strony; źródło
  z `passive = yes` jest z niego pominięte, gdy kopia relacji (`[prune:]`) monitoruje ten szczebel --
  źródło ma tylko to, co zostawią inni (pvesr, krótka retencja źródła), więc liczy się wiek kopii.
- `side` jest zawsze podawane, nigdy zgadywane: `side = target` dla kopii, `side = source` dla
  oryginałów. (Retencja źródła relacji lokalnej to `[prune:<ścieżka źródła>]` bez `@` i nadal jest
  to źródło.)
- Sekcja bierze szczeble z jednego miejsca: `relation` i `use_template` w tej samej sekcji jest
  odrzucane, blok, na który nie wskazuje żadna sekcja, jest odrzucany, a sekcja, której `pair_label`
  nazywa inną relację, jest odrzucana. Szczebel zdefiniowany w bloku nie może jednocześnie istnieć
  jako sekcja `[template:]`.
- Każdy dataset i każda relacja dostają na kolektorze własną wolną minutę (wybraną raz, przy
  tworzeniu, z hasha nazwy, a potem jako pierwsza minuta, której host jeszcze nie używa); prune celu
  idzie o minutę wysyłki + 20, a prune źródła o minutę wysyłki + 40. `send_schedule_<tier>` i
  `prune_schedule_<tier>` ustawione w sekcji nadpisują wartości bloku.
- `zfs-backup.sh show-tiers NAME`, `set-tiers` i `edit-relation` czytają i zmieniają te bloki.
- `set-tiers --keep=N` zmienia liczbę i zostawia literę retencji (`-w4` z `--keep=6` daje `-w6`). Odmawia,
  gdy szczebel trzyma wiek w obcej jednostce (roczne `-h768` z krótkiej retencji źródła: `--keep=1`
  dałoby `-h1`); wtedy trzeba powiedzieć `--retain=-Y1` (liczba) albo `--retain=-h1` (wiek).
- Relacja pasywna (`PASSIVE=1`, `snapget -e`) nie robi i nie czyści migawek źródła: `set-tiers` odmawia
  `--src-tier`, `--add-src-tier` i `--drop-src-tier`, a GUI nie pokazuje dla niej „Retencja źródła”.
- Krótka retencja źródła (GUI, migawki zdalne) obejmuje wszystkie datasety relacji. Zmiana N jest
  odmawiana, gdy któryś dataset nie ma archiwum (kopii pasywnej na tym hoście); okno go nazywa.
  Powrót do liczb sztuk: Harmonogram -> wybór szablonu.

### Typy sekcji

Nagłówek ma zawsze postać `[type:name]`, dzieloną na pierwszym `:`, z wyjątkiem `[defaults]`.

| Sekcja | Przeznaczenie |
|---|---|
| `[defaults]` | `host_label` (używane w tekście powiadomień), opcjonalny domyślny `dst`, pięć ścieżek, które trafiają do każdej wygenerowanej linii (`repo_dir`, `notify_script`, `warn_script`, `digest_script` (`none` nie emituje linii digestu), `cron_log`; wszystkie bezwzględne, każdą nadpisuje zmienna środowiskowa pisana wielkimi literami o tej samej nazwie; ustaw je, gdy zadania nie działają jako root) oraz wartości domyślne pól szczebla `send_schedule prune_schedule prefix pattern dst src autotune quiesce monitor_schedule gfs_pattern`. Retencja, progi i treść powiadomień są per szczebel i tutaj są odrzucane |
| `[relation:<name>]` | Cała polityka jednej relacji; zob. wyżej |
| `[template:<tier>]` | Pełna polityka jednego szczebla — rytm i retencja: `send_schedule`, `prefix`, `prune_schedule`, `pattern`, `keep` lub `retain`, `monitor_warn`/`monitor_crit`, `monitor_schedule`, `notify_word`, `tier_label`, `notify_raw`, ... Używają ich ręcznie pisane configi i profile |
| `[dataset:<path>]` | Dataset, którym zarządzasz od początku do końca. `use_template` lub `relation`, plus pola per dataset. Wykonuje create(+send/pull) i wbudowany self-prune ograniczony do własnej ścieżki (albo jej poddrzewa przy `recursive`). `dst` czyni z niego wysyłkę (ścieżka sekcji to lokalne źródło), `src = [user@]host:path` czyni z niego pobranie (ścieżka sekcji to lokalny cel i musi kończyć się dokładnie `path`); oba na jednej sekcji są odrzucane. Ponadto: `flags` (tylko tożsamość: `-K -k -O -p`), `flags_<tier>`, `send_schedule_<tier>`, `prune_schedule_<tier>`, `quiesce`, `autotune`, `pair_label` oraz pola łącza i zakresu `bandwidth`, `compression`, `cipher`, `history`, `raw`, `passive` (przejmij najnowszą istniejącą migawkę, `-e`), `exclude_family` (`-E`), `exclude_child_<n>` (`-X`, numerowane od 1), `media`, `prune_foreign` |
| `[prune:<scope>]` | Samodzielny, addytywny prune dla zakresów, których lokalnie **nie** tworzysz (magazyn kopii, źródło pobrania). `recursive=`/`clear_cut=` włączają `-R`/`-F`; `prune = no` czyni z sekcji wyłącznie nośnik strażnika; `ssh_flags` dla zakresu zdalnego (`host:path`); `gfs = yes` plus `gfs_pattern` łączą wszystkie szczeble w jedną drabinę `-G`. `[prune:]` nigdy nie wysyła, więc pola transferu są odrzucane |
| `[snaponly:<[user@]host:dataset>]` | Migawki na zdalnym źródle, robione przez `snapget.sh -s`, bez kopiowania czegokolwiek. Nazwa sekcji to źródło. Szczeble pochodzą z `use_template`; `pair_label` jest wymagane; ponadto `recursive`, `notify`, `notify_raw`, `ssh_flags`. Cel, flagi silnika i pola prune po stronie celu są odrzucane. Retencja źródła to `[prune:<scope>]` z `side = source` |
| `[replica:<name>]` | Kolejna kopia datasetu, który ten host już ma, zwykle na dysk wymienny. `source` (lokalne datasety, lista rozdzielona przecinkami; zawsze lokalne, także nazwa z `:`, np. `tank/dane:czesc`), `dst` (bazowy dataset na nośniku, nigdy korzeń puli i nigdy zdalny), `schedule`, `prefix` lub `passive = yes`, `media = removable`, `media_guids`, `on_insert`, `recursive`, `keep`, `vacuum`, `first_copy` (domyślnie `newest`, albo `second-oldest`; wymaga `passive = yes`), `history`, `raw`, `flags`, `notify` oraz `monitor`/`monitor_warn`/`monitor_crit`. Nazwa tylko opisuje nośnik; źródło może mieć kilka replik |
| `[excluded:<prefix>]` | Ile **najnowszych** migawek z zarezerwowanym przez Proxmoxa prefiksem chronić, per dataset: `keep = <N>` lub `keep = all`. Dokłada `-P` do każdej linii prune migawek |
| `[prune-bookmarks:<scope>]` | Czyszczenie osieroconych bookmarków według wieku: `schedule`, `age` (surowe flagi wieku `delsnaps.sh`, wymagane), `pattern` (domyślnie `tgt-`), `recursive`, `notify`, `pair_label`. Zakres jest na tym hoście: zdalny jest odrzucany, tak samo `delsnaps.sh -B` dla innego hosta |

Linie monitora szczebla biegną według `monitor_schedule` (domyślnie `*/15 * * * *`). Monitory jednego
zdalnego peera nie startują w tej samej sekundzie: zdalna linia `*/N` bierze na peera kolejną minutę
swojego okna (`*/15`, `1-59/15`, `2-59/15`, ...), z tą samą częstotliwością, żeby sshd źródła ich
nie dławił (#224).

Nie ma osobnej sekcji `[monitor:]`. Sprawdzenie świeżości jest wyprowadzane automatycznie wszędzie
tam, gdzie `pattern` szczebla już się rozwiązuje na potrzeby prune, o ile ten szczebel ustawia też
`monitor_warn`/`monitor_crit` (oba albo żadne, a `pattern` jest wymagany). Używa tego samego
zakresu i rekursji, których potrzebował prune. Na zdalnym zakresie `[prune:]` sprawdzenie działa
przez ssh z `ssh_flags` tej sekcji (zob. `check-snap-age.sh`); odczyt, który się nie powiedzie, to
UNKNOWN strażnika („monitor BROKEN”), nigdy cichy OK. Tam, gdzie ten sam szczebel także wysyła,
`monitor_warn` musi być dłuższy niż najdłuższa przerwa między przebiegami tego szczebla (generator
przechodzi po prawdziwym kalendarzu według `send_schedule`: tydzień to 7 dni, miesiąc 31,
poniedziałek–piątek 72 godziny); próg równy lub niższy alarmowałby na zdrowym zadaniu w każdym
cyklu i jest odrzucany.

**`ssh_flags = <tylko -p/-k/-c/-K/-O>`** daje zdalnemu zakresowi sekcji `[prune:]`
opcje ssh `delsnaps.sh` (port, known_hosts, szyfr, klucz prywatny, dodatkowe
`-o`). Jest celowo wąskie: `-R`/`-F`/`-B`/`-n` są odrzucane, bo mają własne pole
(`recursive=`/`clear_cut=`) albo własny typ sekcji (`-B` to właśnie `[prune-bookmarks:]`). Każda opcja
ma dokładnie jedną wartość: port to liczba, pozostałe wartości tylko litery, cyfry i `. _ / @ : = , + -`
(wartość trafia do linii crona). `-O` w configu -- tu i w `flags` -- może ustawić tylko te opcje ssh
(wielkość liter dowolna): `HostKeyAlias`, `GlobalKnownHostsFile=/dev/null`, `CheckHostIP`, `ConnectTimeout`, `ConnectionAttempts`, `ServerAliveInterval`, `ServerAliveCountMax`, `ControlMaster`, `ControlPersist`, `IPQoS`, `AddressFamily`, `Port`, `Compression`, każda z wartością w postaci, którą ssh dla niej przyjmuje (yes/no, liczba, czas, stałe słowo jak `auto` czy `inet`, jedna nazwa -- `CheckHostIP=no,StrictHostKeyChecking=no` jest odrzucane, #168). Silniki dają `-O` na początek, a ssh bierze pierwszą
wartość, więc każda inna mogłaby wyłączyć przypięty klucz hosta albo uruchomić polecenie
(`StrictHostKeyChecking`, `ProxyCommand`, ...); własne `-O` silników w linii poleceń nie jest
ograniczone. Na zakresie
bez `:` jest to ostrzeżenie, a nie odrzucenie. Dwa zdalne zakresy, które mają ten sam harmonogram, wzorzec, wiek i rekursję, ale różne
`ssh_flags`, **nie** scalają się w jedną linię.

### Ręcznie pisane configi z szablonami

Sekcje `[template:]` z `use_template` pozostają poprawne w ręcznie pisanych configach (nie można ich
mieszać z `relation` w jednej sekcji). Używają ich także profile z katalogu `profiles/`. Ten
przykład wysyła dwa szczeble z jednego hosta:

```ini
[defaults]
host_label = src-a
dst        = hdd/backups/src-a

[template:hourly]
send_schedule    = 0 * * * *
prefix           = hourly_
pattern          = hourly_
keep             = 24
monitor_warn     = 90m
monitor_crit     = 3h

[template:daily]
send_schedule    = 30 2 * * *
prefix           = daily_
pattern          = daily_
keep             = 14
monitor_warn     = 26h
monitor_crit     = 48h

[dataset:rpool/data/vm-106-disk-0]
use_template = hourly,daily
notify       = vm106
quiesce      = agent
```

```bash
gen-cron.sh -c jobs.src-a.conf              # print the generated block for review
gen-cron.sh -c jobs.src-a.conf --install    # install it into this user's crontab
```

Zdalna sekcja prune w tym samym stylu:

```ini
[prune:root@10.0.0.9:hdd/pulled]
use_template = hourly
ssh_flags    = -p 2222 -k /etc/zfs-known-hosts -K /etc/zfs-backup-id_ed25519
notify       = pulled
```

### Co egzekwuje generator

- `flags="-f"` i `flags="-n"` są **odrzucane**: żadna z nich nie ma sensu w stałym, cyklicznym
  zadaniu (niszczenie i zakładanie od nowa w każdym przebiegu albo niewysyłanie niczego). `-r`/`-R`
  wewnątrz `flags` to także błąd; użyj `recursive =`.
- `-A` jest dodawane automatycznie do każdej wysyłki, której rozwiązane `dst` jest zdalne (zawiera
  `:`), chyba że `flags` już ustawia `-A` albo wprost nazywa kompresor, albo `autotune = no`.
- `-z`/`-Z`/`-g` na rozwiązanym **lokalnym** `dst` daje ostrzeżenie na stderr (nigdy błąd krytyczny),
  bo lokalne wysyłki i tak rezygnują z kompresji.
- Każda rozwiązana operacja prune jest porównywana z każdą inną na *tym samym* dosłownym zakresie:
  ponieważ `delsnaps.sh` dopasowuje po dosłownym prefiksie, wzorzec jednego szczebla będący
  prefiksem wzorca innego pozwoliłby jego migawkom przeciekać do cudzego przebiegu retencji, więc
  taki układ jest odrzucany.
- **Klucz obecny, ale pusty, jest traktowany dokładnie jak klucz nieobecny** dla `prefix`, `pattern`
  i `retain`/`keep`. Pusty `pattern` sprawiłby, że `delsnaps.sh` dopasuje każdą migawkę na zakresie,
  a pusty `retain` dałby linię bez flagi progu, która domyślnie działa w trybie wieku z progiem =
  teraz i kasuje niemal wszystko. Jedynym wyjątkiem jest `pattern` w `[prune-bookmarks:]`: pusta
  wartość wraca do domyślnego `tgt-`. `dst` zachowuje swoje uprawnione puste znaczenie (brak celu,
  tylko migawki).
- Pola tak/nie (`recursive`, `clear_cut`, `gfs`, `prune`, `passive`, ...) przyjmują wyłącznie `yes`
  lub `no`, w dowolnej wielkości liter; cokolwiek innego jest błędem, a nie cichym „no”.
- Datasety o tej samej rozwiązanej czwórce `(send_schedule, dst, prefix, flags)` scalają się
  w jedną linię wysyłki, a datasety o tej samej rozwiązanej czwórce `(prune_schedule, pattern,
  keep/retain, recursive)` scalają się w jedną linię prune, która wymienia je pełnymi ścieżkami.
  Rekursja nigdy nie jest domyślana ze wspólnego rodzica, a datasety pobierane (pull) nigdy się nie
  scalają. Dyski dwóch różnych strzeżonych gości PVE nie trafiają do jednej linii (strażnik gościa niżej).
- **Strażnik gościa PVE (`pve_guest_guard`, `pve_node`).** Linia, która robi albo przycina migawki
  na dysku gościa (`vm-N-disk-M`, `subvol-N-disk-M`) u źródła (wysyłka bez `-e`, pobranie,
  `[snaponly:]` i przycinanie tych samych datasetów), niesie `--pve-guests=<host>:<id>`. Przed
  uruchomieniem silnika `zfs-job.sh` sprawdza w `/etc/pve/nodes/<węzeł>/{qemu-server,lxc}/<id>.conf`,
  gdzie gość stoi. Gdy na innym węźle tego klastra: polecenie NIE rusza, END `rc=76`, alarm
  (dysk tu jest celem replikacji pvesr). Gdy host nie należy do klastra PVE albo gościa nie ma
  nigdzie: działa jak dotąd. Gdy host źródła jest adresem, którego nie da się przypisać do węzła
  (konto delegowane nie czyta `corosync.conf`): działa, a gdy gość jest w tym klastrze, daje
  ostrzeżenie; `pve_node = <węzeł>`
  w sekcji `[snaponly:]`/`[dataset:]` (pobranie) to rozstrzyga. Włączony sam;
  `pve_guest_guard = no` w `[defaults]`, `[dataset:]` albo `[snaponly:]` go wyłącza. Kopie
  pasywne (`-e`) i cele kopii nie są sprawdzane.
  **Drzewa** (1.0.1): linia rekurencyjna nad rodzicem, który nie jest dyskiem gościa (`rpool/data`,
  `hdd/vm-disks`), niesie `--pve-guests=<host>:tree`, a config zostaje jednym wpisem. Przy biegu
  `zfs-job.sh` listuje drzewo ŹRÓDŁA (`zfs list -r`; zdalne tymi samymi opcjami ssh co linia),
  z nazwy dysku (`vm-`/`subvol-`/`base-N-disk-M`) bierze numer gościa i sprawdza, gdzie gość stoi.
  Dysk gościa z innego węzła to replika pvesr: migawka `-R` (osobna migawka każdego datasetu)
  rusza z `-X` na dokładnie ten dysk i ostrzega; przycinanie i atomowe `-r` nie umieją pominąć
  dziecka, więc nie ruszają (`rc=76`, alarm). Zdalne drzewo, którego nie da się wylistować, rusza
  jak dotąd, z ostrzeżeniem. Cel kopii nie jest czytany.
- **Kopia lokalna pasywna zasilana przez pvesr** (`local-backup --passive`, U161/U181). Migawki
  przychodzą tu z repliki `pvesr`, więc relacja czyta `/etc/pve/replication.cfg`: progi monitora
  dostają odstęp repliki (ostrzeżenie = próg + odstęp, co najmniej 2x odstęp; alarm co najmniej
  3x), a kopia o stałej godzinie (nie godzinowa) przesuwa się na 10 minut po biegu repliki, który przynosi
  migawkę tego poziomu (np. kopia dzienna 01:11 za repliką `*/2:00` → 02:10). Kopia, która po
  przesunięciu przechodzi przez północ, przesuwa też dzień tygodnia albo miesiąca. Późniejsza
  zmiana godziny kopii pasywnej (`set-tiers NAZWA --tier=T --send-schedule=...`) ostrzega w planie, gdy odstęp
  od migawki do kopii przekracza próg ostrzeżenia monitora (poziomy godzinowy, dzienny i tygodniowy).
- **Replika aktywna z `keep` i migawki Proxmoxa.** Replika aktywna z `keep = N` trzyma na źródle
  tylko najnowszą własną migawkę (`--source-keep=1`), po jednej na nośnik, gdy replika ma ich
  kilka: starsze znikają po udanej kopii, każdy nośnik usuwa tylko migawki zrobione przez jego własne przebiegi (oznaczone na źródle,
  `zfsbackup:srckeep-owner`, według celu i GUID puli) i które sam ma; nieoznaczone zostają, a
  zakładka `#tgt-` niesie następny przyrost. `--source-keep` odrzuca `-e` i `-s` oraz uruchomienie bez `-m` albo
  bez `-i`; przy `history = all` lub `auto:N` generator go nie używa. Replika
  pasywna (`-e`) nigdy nie przyjmuje migawek samego Proxmoxa (`__replicate_`, `vzdump`,
  `__migration__`), także bez `-E`, chyba że jej `-m` nazywa jedną z tych rodzin
  (`-e -m __replicate_`). Wariant lustrzany repliki aktywnej (`-m P -M`, bez `keep`) nie dostaje
  `--source-keep`: pod `-M` nośnik idzie za źródłem, więc czyszczenie źródła usunęłoby też kopie
  na nośniku.
- **Nazwy są sprawdzane, zanim trafią do linii crontaba.** Nazwa rodziny migawek (`exclude_family`,
  `-E` w `flags` oraz `--exclude-family` w `add-replica`, `add-client`, `rux`, `local-backup`) przyjmuje
  tylko litery, cyfry i `_ . : -`; `-E a*b` w ręcznie edytowanym `flags` jest sprawdzane tak, jak
  napisano, i nigdy nie jest rozwijane do plików katalogu, z którego działa `gen-cron.sh`. `flags`
  zawierające `;`, `&`, `|`, `<`, `>`, odwrotny apostrof, `$(` albo znak nowej linii jest odrzucane,
  bo wartość trafia do linii crontaba bez zmian.
- **Zadanie, które inne konto już wykonuje, jest odrzucane.** `--install` odmawia, gdy crontab innego
  konta ma to samo zadanie: ta sama relacja, szczebel, rodzaj, silnik i datasety, bez względu na
  minutę. Root czyta cudze crontaby sam; konto delegowane porównuje z listami zadań w
  `/var/lib/zfs-snapshot-all-inventory` (`--publish-inventory`), a bez listy roota odmawia.
  Ręczna edycja crontaba omija tę straż.
- **Etykiety notify pozostają unikalne.** Dwa datasety jednej relacji o tej samej nazwie bazowej
  (`hdd/data`, `rpool/data`) dostają w etykiecie całą ścieżkę (`rel-hdd-data`, `rel-rpool-data`);
  etykieta, która już była unikalna, i ręcznie napisana, niekończąca się nazwą bazową, zostają bez
  zmian. Instalacja bloku relacji nie odmawia już, gdy zmieniła się tylko taka etykieta.
- `recursive` steruje wszystkimi trzema wygenerowanymi liniami z jednej deklaracji: `no` = ten
  dataset, `flat` = `-R` przy transferze, `delsnaps -R`, `check-snap-age -R`; `atomic` = `-r` przy
  transferze z tym samym `-R` dla prune i strażnika.
- Każde polecenie w wygenerowanej linii przekierowuje własny stderr do logu crona, także wywołania
  notify, bo cron wysyła mailem wszystko, co zadanie zapisze na stdout lub stderr. Wszystko, co
  dopiszesz do takiej linii, potrzebuje własnego przekierowania.

### Sekcje prune tylko ze strażnikiem

`prune = no` daje strażnika bez drugiego prune. Rekursywne `[prune:hdd/backups]` już pokrywa każdy
liść pod sobą, ale progi strażnika są per szczebel, a liść, który jest ważniejszy od sąsiadów,
chce mieć własne. Dodanie `[prune:hdd/backups/src-a/nextcloud]` tylko po to, żeby zawiesić na nim
`monitor_warn`/`monitor_crit`, wygląda na niewinny duplikat, ale dwie linie `delsnaps.sh` startują
w tej samej minucie i **ścigają się**: przegrywająca znajduje migawkę już usuniętą i kończy się
kodem różnym od zera z komunikatem `could not find any snapshots to destroy` oraz mylącą wskazówką
o zależnych klonach. Własny `flock` w `delsnaps.sh` tego nie wyłapuje, bo klucz blokady jest hashem
listy datasetów i wzorca, a obie linie zasadnie się różnią (`-R parent` kontra jawny liść).

`prune = no` nie emituje linii `delsnaps` i zachowuje strażnika. Jest odrzucane, jeśli sekcja nie
ma wtedy `monitor_warn`/`monitor_crit`, bo nie wyemitowałoby niczego. Powyższe porównanie
krzyżowe zestawia wzorce tylko na *tym samym dosłownym zakresie*; zawieranie się zakresów
pozostaje twoją dyscypliną. Jeśli zadanie `delsnaps` zgłasza według harmonogramu „could not find
any snapshots to destroy”, poszukaj drugiej linii prune, której zakres zawiera ten dataset
i która startuje w tej samej minucie, zanim zaczniesz szukać klonów albo holdów.

### Drabina GFS w sekcji prune

Zakres `[prune:]` zabezpieczający dataset bez własnej konwencji nazewnictwa (zob.
[Kaskadowa drabina GFS](#drabina-kaskadowa-gfs)) potrzebowałby inaczej jednego szczebla
na każdy stopień, z których każdy emituje własną płaską linię `delsnaps.sh`. `gfs = yes` łączy
wszystkie szczeble z `use_template` w jedną linię `delsnaps.sh -G`:

```ini
[template:store_hourly]
prune_schedule = 51 * * * *
pattern        = automated_hourly
retain         = -H24
monitor_warn   = 90m
monitor_crit   = 3h

[template:store_daily]
prune_schedule = 53 0 * * *
pattern        = automated_daily
retain         = -D7

[template:store_weekly]
prune_schedule = 55 0 * * 0
pattern        = automated_weekly
retain         = -W4

[prune:backup/store]
use_template = store_hourly,store_daily,store_weekly
recursive    = yes
gfs          = yes
gfs_pattern  = automated_
notify       = store
```

Zamiast trzech linii powstaje jedna linia prune, według harmonogramu pierwszego wymienionego
szczebla:

```
51 * * * * ... delsnaps.sh -G -R "backup/store" "automated_" -H24 -D7 -W4 ...
```

Własny `retain` każdego szczebla musi rozwiązać się do dokładnie jednej flagi liczebności
(`-H`/`-D`/`-W`/`-M`/`-Y` z liczbą); `retain=` oparty na wieku albo napis z wieloma flagami jest
odrzucany przy `gfs = yes`. `gfs_pattern` to *osobne* pole od `pattern` każdego szczebla:
`pattern` szczebla nadal steruje jego własnym strażnikiem, a `gfs_pattern` jest szerszą siecią,
której połączona drabina potrzebuje, żeby zobaczyć migawki wszystkich szczebli. `pattern` każdego
szczebla musi zaczynać się od `gfs_pattern`; pominięcie pola daje drabinę bez prefiksu. Szczebel
z `prune = no` jest pomijany w połączonej drabinie, ale zachowuje swojego strażnika.

## Alerty

**Konfigurowalne per host, domyślnie jeden mail dziennie.** Każde ustalenie trafia do kolejki,
a `alert-digest.sh` raz dziennie wysyła jedno zgrupowane podsumowanie; jeśli o to poprosisz, każde
ustalenie przychodzi mailem w chwili, gdy się pojawi. Ustalenie idzie dokładnie jedną z tych dwóch
dróg, więc nigdy nie jest zgłaszane dwa razy. Tekst maili jest po polsku.

### Droga poczty: F10 -> Poczta (`zfs-backup.sh mail`)

Dokąd i jak host wysyła, w jednym oknie (F10, pozycja „Poczta: odbiorca, nadawca, serwer
pośredniczący, mail próbny”) albo poleceniem `zfs-backup.sh mail`:

- **Odbiorca** (`alerts.email`), **nadawca** (adres, jakim wychodzi `root@<host>`: `smtp_generic_maps`
  postfixa; „-” = `root@<host>`), **serwer pośredniczący** (`HOST:PORT` dostawcy poczty; 587 STARTTLS,
  465 TLS od pierwszego bajtu; „-” = prosto do serwera odbiorcy na porcie 25, u wielu operatorów
  zablokowanym) i **konto** z hasłem (okno hasła; hasło nie jest pokazywane, nie trafia do linii
  poleceń ani do planu; trafia do `/etc/postfix/sasl_passwd` z uprawnieniami 600 i razem z nim do kopii niżej).
- **Zapisz zmiany** pokazuje plan (`zfs-backup.sh mail set ...`); **Uruchom** najpierw kopiuje
  `main.cf`, `sasl_passwd(.db)` i `smtp_generic` do `/etc/postfix/zfs-backup-relay.bak-<czas>`,
  przywraca je, gdy zawiedzie którykolwiek krok, `postfix check` albo przeładowanie, a potem wysyła
  mail próbny. Okno pokazuje, co postfix z nim zrobił: doręczył (linia z logu), serwer odrzucił
  (przyczyna i jedna rzecz do zmiany) albo mail czeka (przyczyna z kolejki).
  Nowy relay najpierw wysyła ponownie maile czekające na starej trasie (`postqueue -f`), żeby mail
  próbny nie był oceniany po ich starej przyczynie. `deploy.sh` sprawdza trasę przy każdym
  uruchomieniu: bez relaya szuka serwera poczty odbiorcy (MX) i próbuje jego portu 25; gdy ten nie
  odpowiada, mówi **MAIL WILL NOT LEAVE THIS HOST** (liczony problem, `--check-only` kończy się
  niezerowo).
- **Stan** i górny pasek: mail odrzucony (`status=bounced`) po ostatnim, który wyszedł, w ciągu
  24 godzin, albo mail czekający w kolejce ponad godzinę, daje na górnym pasku GUI czerwone
  **POCZTA NIE WYCHODZI (F10)** (`zfs-backup.sh mail health`: rc 0 dobrze, 1 nie wychodzi, 3 nie
  wiadomo -- to nie postfix). Log postfixa jest czytany z dziennika systemd, a gdy nie ma tam linii doręczeń, z
  `/var/log/mail.log`.
- Kod serwera pośredniczącego to ten sam, który wykonuje `deploy.sh --smtp-relay` (`lib-mail.sh`).
  `relay=-` przestawia też TLS z powrotem na „gdy się da” (`smtp_tls_security_level = may`). Okno
  wymaga postfixa; host bez niego dostaje go raz z `deploy.sh --smtp-relay`.

```bash
zfs-backup.sh mail                                   # odbiorca, nadawca, serwer, konto, stan
zfs-backup.sh mail test                              # mail próbny i co postfix z nim zrobił
zfs-backup.sh mail set relay=smtp.firma.pl:587 login=kopie@firma.pl \
    from=kopie@firma.pl --password-file=/root/pw     # plan; --yes go wykonuje
zfs-backup.sh mail set relay=- --yes                 # znów prosto, bez logowania
```

### Wybór rytmu

Jeden plik, `/etc/zfs-alert.conf`, czytany przez skrypty alertów jako dane, nie wykonywany: liczą się tylko linie `ZFS_*=wartość`
(dozwolone cudzysłowy, `export` i komentarz na końcu; wygrywa ostatnie przypisanie; `$...` w wartości
zostaje dosłowne; pusta wartość zostaje pusta) (dawna
lokalizacja `/root/scripts/zfs-alert.conf` jest nadal czytana jako zapasowa). **Zmienną do zmiany
jest `ZFS_ALERT_MODE`.**

| Zmienna | Domyślnie | Znaczenie |
|---|---|---|
| `ZFS_ALERT_MODE` | `daily` | `daily` = kolejkuj każdy ALERT, jeden mail z podsumowaniem na host na dzień. **`immediate` = wysyłaj mailem każdy ALERT, gdy się pojawi**; trafia też do kolejki, więc statystyka biegów („Zdarzenia z okresu”) pokazuje go w obu trybach |
| `ZFS_WARN_MODE` | `daily` | Ten sam wybór dla ustaleń na poziomie WARNING, ustawiany osobno (też kolejkowany w obu trybach) |
| `ZFS_ALERT_EMAIL` | ustawiane przy wdrożeniu | Dokąd trafiają alerty; zmienia wszystkie skrypty naraz |
| `ZFS_ALERT_COOLDOWN` | `14400` (4 h) | Tylko `immediate`: liczba sekund, zanim *ta sama* wiadomość może zostać wysłana ponownie. Ignorowane w `daily` (digest deduplikuje przez liczenie) |
| `ZFS_ALERT_STATE_DIR` | `/var/lib/zfs-snapshot-all/notify-state` | Tylko `immediate`: gdzie leżą znaczniki czasu cooldownu |
| `ZFS_ALERT_QUEUE` | `/var/lib/zfs-snapshot-all/alert-queue.log` | Tylko `daily`: kolejka, którą zużywa digest |
| `ZFS_DIGEST_DAYS` | `7` | Ile dni przebiegów obejmuje tabela digestu. Niezależne od tego, jak często wysyłany jest mail |
| `ZFS_DIGEST_QUIET` | `mon` | Kiedy host, który NIE MA nic do zgłoszenia, i tak wysyła pełny raport okresowy: `mon`..`sun`, `monthly` (1. dnia miesiąca), `1`..`28` (ten dzień miesiąca), `daily` albo `off`. Dzień z ustaleniami zawsze wysyła. `off` kosztuje gwarancję, że cisza oznacza martwy kanał |

**Pierwszeństwo**, od najwyższego: środowisko, potem `settings.ini`, potem `zfs-alert.conf`, potem
powyższe wartości domyślne. To, że środowisko wygrywa z plikiem, sprawia, że
`ZFS_ALERT_QUEUE=/tmp/q ./alert-digest.sh` jest bezpiecznym sposobem na próby. `settings.ini`
(`/etc/zfs-snapshot-all/settings.ini`, edytowany klawiszem F10 w GUI) mapuje się na te zmienne:

| `settings.ini` | Zmienna |
|---|---|
| `[alerts] email` | `ZFS_ALERT_EMAIL` |
| `[alerts] errors` | `ZFS_ALERT_MODE` |
| `[alerts] warnings` | `ZFS_WARN_MODE` |
| `[alerts] all_ok_mail` | `ZFS_DIGEST_QUIET` |
| `[alerts] stats_days` | `ZFS_DIGEST_DAYS` |
| `[alerts] site` | `ZFS_ALERT_SITE`: nazwa instalacji w nadawcy i temacie każdego maila (raport dzienny i każdy alert: `notify-fail.sh`, `notify-warn.sh`): nadawca `zfs-backup <site> <pełna nazwa hosta>`, temat `[ZFS][REPORT|WARNING|ALERT] <site> <pełna nazwa hosta> ...`; brak albo `-` daje `zfs-backup <pełna nazwa hosta>` i `[ZFS][...] <pełna nazwa hosta> ...`, zawsze pełną (`hostname -f`), nigdy krótką. Ustawia ją F10 albo `deploy.sh --site=NAZWA`; stopka raportu dziennego mówi, gdy jej brak. Znacznik po `[ZFS]` mówi, jaki to mail (dla reguł poczty): `REPORT` raport dzienny, `WARNING` ostrzeżenie, zajętość puli albo przyrost danych, `ALERT` nieudany bieg |
| `[alerts] repeat_after` | `ZFS_ALERT_COOLDOWN` (liczba sekund albo `30m`, `4h`) |
| `[capacity] threshold` | `ZFS_CAPACITY_THRESHOLD` |
| `[capacity] guard`, `guard_at`, `guard_target`, `guard_min_keep` | `ZFS_GUARD*` (strażnik pojemności) |
| `[growth] alert`, `factor`, `min_mib`, `max_ratio_pct`, `days` | `ZFS_GROWTH_*` (strażnik przyrostu) |

Strażnik przyrostu (`growth-guard.sh`, cron co godzinę) pilnuje datasetów z linii retencji
(`delsnaps.sh`) configów tego hosta. Zdalny wpis takiej linii (relacja „tylko migawki na
źródle”: migawki i retencję robi kolektor) jest liczony na źródle przez ssh, z tymi samymi
opcjami, z którymi łączy się ta linia, i progami `[growth]` kolektora; temat alarmu podaje
źródło, dataset i relację. Host bez własnego configu nie ma czego pilnować: kod 0, bez maila.

Przy alarmie o zamontowanym datasecie plikowym tego hosta mail mówi też, co się zmieniło między
dwiema migawkami (`zfs diff`): ile plików jest nowych, zmienionych, usuniętych i przemianowanych,
trzy miejsca (dwa poziomy katalogów), w których jest ich najwięcej, i trzy najczęstsze
rozszerzenia plików nowych i przemianowanych. Ta lista o niczym nie decyduje. Powstaje po ocenie
wszystkich datasetów, najwyżej 60 s i 10 par na bieg. Gdy `zfs diff` zawiedzie, przerwie go limit albo zmian
jest ponad 200000, mail podaje `lista zmian: brak (...)` albo `lista zmian NIEPEŁNA (...)`, a alarm i tak
wychodzi. Dataset plikowy na zdalnym źródle listy nie ma.

Przy alarmie o dysku maszyny z Windows mail podaje podobną listę, ile się da odczytać z samych zmienionych
bloków (`zfs send -i` tej pary): ile plików jest nowych, a ile zmienionych lub przemianowanych, trzy
miejsca, trzy rozszerzenia i do trzech największych z tych plików (cały rozmiar pliku, od 1 MiB). Dysk
nie jest montowany ani wystawiany hostowi, a na puli nic się nie zmienia; dane gościa czyta osobny program bez
uprawnień (`hostscripts/growth-ntfs.py`, wymaga `python3` i `setpriv`). Miejsce działania maszyny nie ma
znaczenia: wystarczy, że ten host ma migawki dysku, swoje albo z kopii; dla relacji „tylko migawki na
źródle” bloki idą ze źródła przez ssh tej relacji, najwyżej tyle, ile zdąży w limicie 60 s.
Liczby są przybliżone, bo zapisy plików są wybierane po datach: ten sam zapis może się powtórzyć (dwa
woluminy, obraz dysku albo kopia w tle wewnątrz gościa) albo zostać pominięty. Treści nikt nie porównuje, usuniętych plików nie widać, a plik z
folderu, którego opisu nie ma w zmienionych blokach, nie liczy się do miejsc (gdy brakuje tylko folderu wyżej:
`.../folder`). Dysk Linux, BitLocker
i kopia szyfrowana bez klucza: `lista zmian: brak (...)` z powodem.

Dla działającej VM Windows tego hosta mail cytuje też, co Windows zapisał o defragmentacji od początku tej pary
migawek: godzinę i treść każdego zakończonego przebiegu (najwyżej pięć) oraz stan i ostatni start zadania `ScheduledDefrag`.
Druga linia podaje ostatni start Windows, pliki stronicowania (rozmiar i zajętość) oraz datę definicji Defendera: po
restarcie Windows nadpisuje jedno i drugie, nawet przez kilka godzin.
To tylko informacja. Alarm wychodzi niezależnie od odpowiedzi, bo szyfrowanie może iść w tym samym czasie.

Znane przyczyny: `hostscripts/growth-known.tsv`, czytany z zainstalowanego checkoutu i
zmieniany wydaniem, razem z własnym plikiem hosta `/etc/zfs-snapshot-all/growth-known.local.tsv`
(pisze go `growth-known add`, niżej). Strażnik może alarmować o lokalnym zvolu `vm-<id>-disk-<n>`, który
jest dyskiem VM z Windows działającej na tym hoście (`qm config` i `pvesm path`). Przed takim alarmem pyta gościa (jego dziennik zdarzeń, a dla `win-dir` jego katalogi) w oknie
pary migawek, przez agenta QEMU (`qm guest exec`, tylko odczyt). Każda linia pliku to jedno
sprawdzenie: `win-event` (któreś z podanych zdarzeń jednego dziennika i dostawcy),
`win-update-kb` (instalacja Windows Update, zdarzenie 19, z numerem KB w tytule, bez podanych
usług i KB; dostarczany `win-update` pomija aplikacje ze Sklepu i trzy częste drobne aktualizacje:
definicje Defendera, narzędzie do usuwania złośliwego oprogramowania, platformę Defendera) albo
`win-dir` (katalog pasujący do podanej ścieżki gościa, z `*` i `?`, utworzony w oknie pary;
dostarczany `edge-update` to nowy katalog wersji Microsoft Edge, pułap 6144 MiB, bez progu nowych
danych, bo Edge nadpisuje pliki w miejscu jak szyfrowanie). Takie zdarzenie lub katalog w oknie to zbieżność w
czasie, nie dowód, co zapisało dane; liczy się tylko z zakończonego polecenia gościa z kodem 0,
a jego odpowiedź czyta `python3` jako jeden pełny dokument JSON (bez `python3` nic nie jest
potwierdzone).
Przyczyna znaleziona przy przyroście
poniżej jej pułapu (`cap_MiB`) nie wysyła maila: mówią o niej linia w logu `znana przyczyna, bez
alarmu` i wpis w `/var/lib/zfs-snapshot-all/growth-guard/known`. Przyczyna może też podać
najmniejszy udział nowych danych w przyroście (`min_new_pct`, zmiana `logicalreferenced`).
Instalacja pisze nowe dane, szyfrowanie w miejscu je nadpisuje; tego drugiego nie zmierzono
na prawdziwym ataku. Przy mniejszym udziale albo bez pomiaru gościa się nie pyta. W każdym innym przypadku
alarm idzie jak dotąd. Jego linia mówi, co sprawdzono i czemu niczego to nie dowiodło. Możliwe
powody: brak agenta, brak zdarzenia, ponad pułap, za mało nowych danych, brak pomiaru nowych danych, nie Windows, VM nie
działa tutaj, to nie dysk tej VM, wygasły wpis lokalny, zła linia, brak pliku lub plik
niezaufany. Zdalny wpis (relacja „tylko migawki na źródle”) jest tu sprawdzany tylko z wpisami
godzin tego hosta o nazwie `KONTO@HOST:DATASET`, takiej jak w `pairs.tsv`; gość nie jest pytany.
Gdy taki dataset jest dyskiem VM (`vm-<id>-disk-<n>`), strażnik pyta potem o werdykt jego źródła
(niżej). `--plan` pokazuje to samo.

Replikę na kolektorze (zvol `vm-<id>-disk-<n>`, który nie jest tu dyskiem żadnej VM) ocenia jej
źródło (REV-20261216-B30). W każdym biegu, z configiem albo bez, strażnik hosta ocenia dyski
swoich działających VM z Windows. Bierze każdą parę migawek zakończoną w ostatnich 2 dniach:
`small` (poniżej `min_mib`), `known:<id>` (potwierdzona przyczyna, z jej pułapem i najmniejszym
udziałem nowych danych) albo `none`. Nie wysyła przy tym alarmu (błąd oceny trafia do maila
o błędach strażnika). Wyniki zapisuje w
`/var/lib/zfs-growth-verdicts/verdicts.tsv` (katalog roota 0755, plik 0644, 8 dni, pierwsza
linia `# ran <epoka>`). Dzieje się to tylko przy `[growth] alert = on`: przy `off` strażnik nic
nie robi, więc źródło nie pisze werdyktów.
Dla gorącej pary repliki kolektor czyta ten plik przez `zfs-backup.sh growth-verdicts DATASET`.
Ten czasownik używa aktywnej relacji, która zarządza datasetem, oraz konta i klucza tej relacji; bez roota
na źródle. Plik liczy się tylko wtedy, gdy on i jego katalog należą do roota, nikt inny nie może w nich pisać i nie są
dowiązaniami; inaczej alarm wychodzi i podaje ten powód. GUID migawki przechodzi przez send/receive, więc para to łańcuch par źródła między
jej dwoma GUID-ami. Para nie dostaje maila, gdy:
- każde ogniwo łańcucha jest `small` albo `known`, a co najmniej jedno jest `known`;
- przyrost tutaj jest poniżej najmniejszego pułapu;
- udział nowych danych tutaj wynosi co najmniej największy `min_new_pct`.

W przeciwnym razie idzie alarm, a jego linia podaje powód: `werdykt źródła: ...` albo
`brak werdyktu źródła: ...`. Gdy źródło nie ma jeszcze werdyktu i nie biegło od końcowej
migawki, para czeka jeden bieg (`growth-guard/defer`), potem idzie alarm; para, której końcowa
migawka ma ponad 2 dni, alarmuje od razu. Dwie linie dla jednej migawki końcowej psują plik źródła.

Dysk VM z relacji „tylko migawki na źródle” podlega tym samym zasadom (#A6). Strażnik czyta plik
źródła przez ssh z opcjami linii retencji tej relacji (konto, klucz, sprawdzanie klucza hosta,
port), a nazwa datasetu musi być dokładnie ta sama. Inny dataset takiego źródła (kontener, udział
plikowy) nigdy nie ma werdyktu: strażnik o niego nie pyta, a jego para, jeśli nie obejmuje jej wpis godzin, alarmuje od razu.

Każda oceniona para o przyroście co najmniej `min_mib` dopisuje jedną linię do
`/var/lib/zfs-snapshot-all/growth-guard/pairs.tsv` (zostaje ostatnie 20000). Kolumny: bieg
(epoka, wspólna dla jednego biegu), dataset, migawka, początek i koniec okna, L, C, tempo,
mediana tempa, zmiana danych logicznych (`-` bez pomiaru), werdykt (`ok`, `alarm`,
`znana:<id>`, `czeka`) i uwaga. To cechy procesu, który zrobił przyrost, zbierane pod przyszłe
sygnatury. Na razie nic ich nie czyta. `--plan` niczego tu nie pisze.

`zfs-backup.sh growth-known` obsługuje przyczyny na hoście, ręcznie albo przez agenta:

| czasownik | co robi |
|---|---|
| `list` | oba pliki, każda linia ze źródłem (`repo`, `lokalny`) |
| `add ID --event='DZIENNIK\|DOSTAWCA\|ID[,ID]' --cap=MiB --why=OPIS [--min-new=PROCENT] [--expires=RRRR-MM-DD]` | dopisuje przyczynę do `/etc/zfs-snapshot-all/growth-known.local.tsv`; następny bieg strażnika już jej używa. Wpis jest ważny do `--expires`, domyślnie 30 dni; potem niczego nie dowodzi, a `list` i alarm oznaczają go jako wygasły. Drukuje linię zgłoszenia do `hostscripts/growth-known.tsv`, bez daty; wydanie rozsyła ją na wszystkie hosty. Odmawia istniejącego ID (także wygasłego), daty z przeszłości i pola o złym kształcie (pułap: do 7 cyfr, bez zera na początku). DOSTAWCA może zawierać `$` (nazwana instancja SQL Server pisze jako `MSSQL$<instancja>`), apostrofu nie |
| `add ID --dataset=DATASET --hours=GG-GG --cap=MiB --why=OPIS [--min-new=PROCENT] [--expires=RRRR-MM-DD]` | wpis lokalny dla jednego datasetu tego hosta, dowolnego rodzaju (kontener, VM z Linuksem): para tego datasetu leżąca w całości w tych godzinach jednej doby czasu lokalnego (`00`..`24`, początek przed końcem) i poniżej pułapu dowodzi przyczyny; gość nie jest pytany. Poza godzinami albo ponad pułapem para alarmuje jak dotąd. Wpis zostaje na tym hoście: nie ma linii zgłoszenia, a ta sama linia w `hostscripts/growth-known.tsv` jest zła. Odmawia datasetu, którego host nie ma. DATASET może być też datasetem źródła zdalnego, `KONTO@HOST:DATASET`, tak jak nazywa go `pairs.tsv`: konto i host muszą należeć do relacji z configów tego hosta, której korzeń to ten dataset albo, rekurencyjnie, jego przodek, a dataset musi istnieć na tym źródle (odczyt przez ssh z opcjami tej relacji; z żadnym innym hostem strażnik się nie łączy). Godziny są sprawdzane co do sekundy: koniec o 04:00:59 jest poza `02-04`, koniec dokładnie o północy mieści się w `..-24`. Wpis zawsze wygasa: linia w pliku lokalnym bez daty ważności jest zła |
| `remove ID` | usuwa wpis lokalny; wpis z pliku repo usuwa wydanie |
| `diagnose DATASET@MIGAWKA` | niczego nie zmienia: para kończąca się na MIGAWCE (okno, rozmiar), największa para tego datasetu z ostatnich 8 dni (do doboru pułapu), werdykt każdej przyczyny (wpis godzin dla każdego datasetu) i zdarzenia gościa z dzienników System i Application w tym oknie, pogrupowane po dostawcy i ID, żeby znaleźć nową przyczynę. `KONTO@HOST:DATASET@MIGAWKA` czyta parę źródła zdalnego przez jego relację, jak `add`; tam pokazuje tylko wpisy godzin |

`deploy.sh` zapisuje `/etc/zfs-alert.conf` jednorazowo, z opisem każdego klucza, i nigdy go nie
nadpisuje, więc ręcznie edytowany tryb przeżywa każde ponowne uruchomienie i aktualizację; host
wdrożony, zanim dany klucz istniał, nadal go przyjmuje — brakuje tylko komentarza.

```bash
sed -i 's/^ZFS_ALERT_MODE=.*/ZFS_ALERT_MODE=immediate/' /etc/zfs-alert.conf
```

**Ustaw `immediate`, gdy uruchamiasz host.** Zadanie źle skonfigurowane dziś to pięć minut
poprawki, jeśli dowiesz się o nim w ciągu godziny, i stracona noc backupów, jeśli przeczytasz o nim
w jutrzejszym digeście. Wdróż host w ten sposób przez `bash deploy.sh --alerts=immediate`, a po
kilku dniach czystej pracy hosta przełącz na `daily`.

Config leży w `/etc`, a kolejka w `/var/lib/zfs-snapshot-all/` (`2775 root:zfsalert`, setgid),
a nie w `/root/scripts`, ponieważ `/root` ma `0700`: delegowane konto nie-root nie może tam nic
czytać ani zapisywać. Otwarcie `/root/scripts` dla grupy byłoby eskalacją uprawnień, bo root
wykonuje te skrypty z crona. Katalog współdzielony trzyma więc wyłącznie dane; skrypty pozostają
prywatne dla każdego konta, a deploy daje koncie serwisowemu własne kopie `notify-fail.sh`
i `notify-warn.sh` wskazujące tę samą kolejkę. `alert-digest.sh` nie jest powielany: działa jako
root na wspólnej kolejce, więc host nadal wysyła jeden mail dziennie obejmujący oba konta.
*Harmonogram* digestu to linia crona emitowana przez `gen-cron.sh` (`DIGEST_SCHEDULE`, domyślnie
`0 7 * * *`).

**Dlaczego domyślne jest `daily`.** Przy mailach natychmiastowych cooldown jest kluczowany po
*wiadomości*, więc każde odrębne ustalenie ma własny licznik, a dwa zadania, które zawodzą w tym
samym takcie crona, wysyłają dwa maile w tej samej sekundzie. Liczba maili rośnie wraz z liczbą
odrębnych ustaleń, a nie hostów, a w całej flocie jest to strumień, który operator zaczyna
odfiltrowywać, co jest gorsze niż jedno dzienne podsumowanie, które się czyta. Kosztem jest to, że
pilne ustalenie czeka do uruchomienia digestu. Nie dotyczy to sprzętu: mail o kondycji puli z ZED
samego Proxmoxa to osobny mechanizm, którego ten projekt nie rusza, więc wypadnięcie dysku nadal
alarmuje natychmiast. Cichy dzień oznacza „nic nie trafiło do kolejki”, a nie „zdrowo”, bo martwy
cron też milczy; z tego powodu istnieje okresowy mail „wszystko OK” (`ZFS_DIGEST_QUIET`).

### Kolejka, digest i skrypty notify

Te skrypty leżą w [`hostscripts/`](../../hostscripts), a `deploy.sh` instaluje je przez kopiowanie,
więc „aktualny” znaczy bajt w bajt identyczny z checkoutem. `gen-cron.sh` wpina dwa pierwsze
bezpośrednio w każdą wygenerowaną linię strażnika (`[ $rc -eq 1 ] && notify-warn.sh ...; [ $rc -eq 2 ] &&
notify-fail.sh ...; [ $rc -ge 3 ] && notify-fail.sh ...`).

| Skrypt | Zapisuje | Jak |
|---|---|---|
| `notify-fail.sh` | Każde zadanie zwracające kod różny od zera (awaria `snapsend`/`snapget`/`delsnaps`), `check-snap-age.sh` CRITICAL/UNKNOWN albo pulę, która nie jest ONLINE | `daily`: dopisuje `epoch<TAB>ALERT<TAB>label<TAB>detail` do kolejki i nie wysyła maila. `immediate`: wysyła mail od razu, z limitem częstotliwości per wiadomość |
| `notify-warn.sh` | `check-snap-age.sh` WARNING (robi się nieświeże, jeszcze nie CRITICAL) | Ta sama kolejka z poziomem `WARN`, zgodnie z `ZFS_WARN_MODE` |
| `alert-digest.sh` | | Jedyny mail o backupie, jaki host wysyła w trybie `daily`. Raz dziennie wysyła jedną wiadomość z tematem `[ZFS][REPORT] <site> <host> <dd.mm>: OK, N relacje` (relacje i repliki liczone osobno: `OK, 1 relacja, 1 replika`) albo `...: N z M relacji wymaga uwagi, ...`; znacznik to `[ZFS][ALERT]`, gdy bieg zgłosił alarm (domyślny układ relacji; `ZFS_DIGEST_LAYOUT=jobs` zostawia dawną tabelę zadań z `STAN: OK\|UWAGA -- N alert / M warn`). Wymienia każdą relację z jej stanem, potem to, co *się wydarzyło*: najpierw ustalenia ALERT, potem WARNING, każde z tym, co mówiło. Raport okresowy w cichy dzień ma w temacie dopisek ` (raport okresowy)`. Jeśli `mail` zawiedzie, ustalenia wracają do kolejki, a skrypt kończy się kodem różnym od zera |
| `check-pool-capacity.sh` | Pulę albo dataset z refquota zbliżającą się do zapełnienia, zanim jakiekolwiek zadanie przez to zawiedzie. Także dysk repliki wymiennej, z rozmiaru i zajętości zapisanych przy ostatnim podłączeniu, bo w chwili sprawdzania jego pula jest odłączona. Zgłasza przez `notify-fail.sh`, więc trafia do tego samego digestu. Sprawdza też rekordy postępu transferów: rekord wciąż „running” bez aktualizacji od 30 minut, którego proces już nie istnieje, jest zgłaszany jako osierocony (i zamykany jako martwy), a nie jako zawieszona kopia | Cron, domyślny próg 90% (`ZFS_CAPACITY_THRESHOLD`) |
| `capacity-guard.sh` | Opcjonalny (domyślnie `off`): gdy pula przekroczy `ZFS_GUARD_AT` (domyślnie 89%), usuwa wyłącznie migawki, które można bezpiecznie usunąć: te należące do lokalnych linii `delsnaps` tego hosta, nigdy z holdem, nigdy najnowszą migawkę datasetu. Każda wątpliwość oznacza, że nie usuwa nic. `--compare` tylko czyta: wypisuje, czy to, co strażnik bierze z linii zadań, zgadza się z listą zadań; kod 0 zgodne, 3 różnice albo nie do porównania, 1 nie dało się odczytać | `[capacity]` w `settings.ini` |
| `growth-guard.sh` | Opcjonalny (domyślnie `off`), tylko alert: oznacza przyrost będący wielokrotnością (`ZFS_GROWTH_FACTOR`, domyślnie 5) niedawnej normy datasetu, a przy tym słabo kompresowalny, co jest sygnaturą masowego szyfrowania plików. Niczego nie usuwa i niczego nie wstrzymuje | `[growth]` w `settings.ini` |

**Co niesie ustalenie.** Sama etykieta (`src-a hourly getting stale (vm-archive)`) to napis z twojego
configu: identyfikuje zadanie i nic więcej. Dlatego ustalenie podróżuje z tekstem, który faktycznie
wytworzyło zadanie albo strażnik: strażnicy przekazują linię werdyktu `check-snap-age.sh` (dataset,
wzorzec, najnowsza migawka, wiek, progi), a nieudane zadania przekazują ostatnie 8 linii swojego
stderr (nadal dopisywanych do `cron.log`). Kolejka ma cztery kolumny rozdzielone tabulatorami
(epoch, poziom, etykieta, szczegół); starsze linie trzykolumnowe są pokazywane bez szczegółu.
Ustalenie pozostaje jedną linią, żeby równoległe dopisywania pozostały atomowe: tabulatory
w szczególe zamieniają się na spacje, a znaki nowej linii na `\001`, które digest zamienia z powrotem
na nowe linie. Pokazywany szczegół pochodzi z **ostatniego** wystąpienia, bo przy czymś, co odpala
się co piętnaście minut, najświeższy odczyt opisuje stan teraz. Skutkiem ubocznym jest to, że
wyjście zadania trafia do `cron.log` jako jeden ciągły blok po jego zakończeniu, co zarazem
powstrzymuje dwa nakładające się zadania przed przeplataniem linii.

`notify-fail.sh`, `notify-warn.sh` i `alert-digest.sh` czytają wspólną preambułę
`hostscripts/alert-env.sh`, którą `deploy.sh` instaluje obok nich.

### Kondycja puli

`snapsend.sh`/`snapget.sh` sprawdzają pulę ZFS stojącą za każdym datasetem, którego dotykają, przez
`check_pool_health()` w `lib-zfs-snap.sh`: stronę zawsze lokalną bezwarunkowo, a stronę zdalną
także wtedy, gdy transfer jest zdalny, przez połączenie, które transfer i tak otwiera. Pula, która
nie jest `ONLINE`, jest zgłaszana przez `notify-fail.sh` (czyli w trybie `daily` trafia do kolejki
digestu jak każdy inny ALERT, a w trybie `immediate` jest wysyłana mailem pod zwykłym cooldownem),
ze szczegółem w postaci pierwszych linii `zpool status`. Sprawdzenie jest celowo niezależne od kodu
wyjścia transferu: pula `DEGRADED` z ocalałą nogą lustra nadal wysyła bez problemu, więc powiązanie
alertu z powodzeniem transferu ukryłoby prawdziwą awarię dysku za kodem wyjścia „zadanie się
udało” albo zgłosiłoby działający transfer jako nieudany. Ponieważ sprawdzenie działa od strony,
która otwiera połączenie, jedno wykonanie zgłasza oba końce wysyłki lub pobrania; druga strona nie
potrzebuje własnego crona kondycji puli. Peer, którego bramka parowania odrzuca relację
(`disable-client`), jest logowany jako „could not be checked” i nie wywołuje alertu o puli:
blokada administracyjna to nie awaria storage.

### Rotacja logów

`/etc/logrotate.d/zfs-snapshot-all` (logi roota) i `/etc/logrotate.d/zfs-snapshot-all-<user>`
(logi konta serwisowego) są dostarczane ze skryptem deploy: miesięcznie, 24 zachowane, kompresja.
Są dwie stanzy z powodu `create`: rotacja logów konta serwisowego do pliku należącego do roota
pozostawiłaby to konto bez możliwości dopisywania. Żadna nie używa globu `*.log`, bo kolejka
alertów leży w tym samym katalogu i jest stanem, a nie logiem. Retencja jest celowo długa, ponieważ
diagnozowanie problemu z backupem oznacza porównywanie przebiegów sprzed tygodni, a ilość danych to
około 0,1 MB dziennie.

## deploy.sh (przygotowanie hosta)

Jeden skrypt na host, uruchamiany jako root, idempotentny, bezpieczny do ponownego uruchomienia.
Obsługuje też parowanie peerów (`--pair`, `--join`, `--leave`, `--unpair`, `--draft-scope`,
`--commit-scope` oraz czasowniki konserwacyjne `--pause`/`--resume` i
`--self-update`/`--rollback`/`--hold-updates`/`--resume-updates`); zwykle wywołuje je za ciebie `zfs-backup.sh`,
a opisane są w [WDROZENIE-PROXMOX.md](WDROZENIE-PROXMOX.md) i w `deploy.sh --help`.

```bash
bash deploy.sh                          # host setup; maintains an existing account if found
bash deploy.sh --check-only             # audit the WHOLE host, change nothing
bash deploy.sh --alerts=immediate       # mail every finding; use while bringing a host up
bash deploy.sh --backup-user=zfsbackup  # also CREATE the delegated non-root account
```

Wartości domyślne leżą w bloku konfiguracyjnym na początku skryptu (`NOTIFY_EMAIL`, `ALERT_MODE`,
`BACKUP_USER`, `BACKUP_USER_DATASETS`); edytuj je, żeby wybór był trwały dla hosta, albo przekaż
flagę na jedno uruchomienie. `--email=ADDR` ustawia adres alertów, `--site=NAZWA` nazwę instalacji
(`alerts.site`; litery, cyfry, `.` `_` `-`), którą dostają nadawca i temat każdego maila; bez niej niosą samą pełną nazwę hosta, a `deploy.sh`
tylko o tym mówi. `--test-mail` wysyła
próbny mail sprawdzający dostarczanie (automatycznie tylko przy pierwszej konfiguracji). Przebieg
kończy się następnym krokiem (`zfs-backup gui`), a nie ręcznie pisanymi przepisami na cron.

**404 z apta na zależności.** Przy każdej instalacji apta, którą robi narzędzie (zależności
`deploy.sh`, `git` i `sudo` na hoście źródłowym), gdy apt odpowie 404 (host Debian 11, którego lista
pakietów wskazuje pakiety security, których archiwum już nie serwuje), pakiet i każdy pakiet
wymieniony w liniach 404 apta są przypinane do najnowszej wersji spoza archiwum security, a instalacja
jest ponawiana, do trzech prób, z głośnym komunikatem.

**`BACKUP_USER` dotyczy tworzenia, nie utrzymania.** Pozostawione puste, istniejące delegowane
konto jest nadal wykrywane automatycznie i utrzymywane w aktualnym stanie (jego skrypty notify,
rotacja logów, członkostwo w grupach); o *utworzenie* trzeba poprosić. Samo `bash deploy.sh` jest
więc właściwym poleceniem na każdym hoście we flocie, niezależnie od tego, czy ma konto.

- **Fazy 1 do 7 (zawsze)** przygotowują host Proxmox/Debian jako **root**; przebieg drukuje je jako
  `>>> Phase N`: (1) sprawdzenie lub instalacja każdej zależności uruchomieniowej i samego ZFS,
  (2) sklonowanie lub aktualizacja checkoutu w `/root/scripts/zfs-snapshot-all`, ustawień hosta
  i dowiązania polecenia `zfs-backup`, (3) test dymny dostarczonych plików wykonywalnych plus próba
  „w obie strony” żywego kompresora, (4) współdzielony stan alertów i `notify-fail.sh`, stan
  update-control, `notify-warn.sh` i digest, (5) linia crona z auto-pull, (6) sprawdzenie, że `flock`
  naprawdę blokuje, oraz (7) alerty o pojemności, potem odświeżenie bramy pary. Celowo **nie** rusza twoich
  rzeczywistych linii zadań `snapsend`/`snapget`/`delsnaps`: te są per host i należą do
  `zfs-backup.sh` albo `gen-cron.sh`.
- **Faza 8 (opcjonalna)** przygotowuje dedykowane, delegowane konto **nie-root** (sugerowana nazwa
  `zfsbackup`), żeby replikacja nie wymagała roota: konto z zablokowanym hasłem, tylko z kluczem
  SSH, własny lock i katalog stanu, własny checkout i własna linia crona z auto-pull oraz delegacja
  `zfs allow` na datasetach podanych przez `--grant-datasets` (alias `--datasets`; domyślnie
  `rpool/data rpool/ROOT/pve-1`, standardowy układ Proxmoxa; nadpisz na każdym hoście, który od
  niego odbiega). Delegacja na datasecie (zwykłe `zfs allow`, nie `zfs allow -d`) obejmuje też
  potomków, które jeszcze nie istnieją, więc nowe dyski VM/CT tworzone później pod `rpool/data`
  ją dziedziczą. Z tego samego powodu wyjęcie jednego dziecka z relacji (`remove-source`,
  `set-datasets`) nie odbiera go kontu, dopóki jego rodzic jest w zakresie: grant rodzica nadal go obejmuje.
  `--allow-quiesce` dodatkowo pozwala temu kontu zamrażać gości, których dyski leżą
  pod tymi datasetami; `--revoke-quiesce` to cofa.

  Na Linuksie delegowane uprawnienie `mount` nadal nie pozwala montować ani odmontowywać bez
  `CAP_SYS_ADMIN`. Rutynowa replikacja przyrostowa jest tym nietknięta, a ponieważ każdy poziom
  ścieżki celu (nie tylko liść) jest tworzony jako `canmount=noauto`, konto może zainicjować od zera
  zupełnie nową, wielopoziomową ścieżkę celu. Root nadal jest potrzebny do: `-f` oraz `-F` na
  aktualnie zamontowanym celu lub klonie; oba wypisują wskazówkę odsyłającą tutaj, gdy zawiodą
  z tego powodu.

  **Ścieżki idą za kontem.** Uruchomione jako nie-root, `STATS_LOG`, `NOTIFY_SCRIPT` i `LOCKDIR`
  domyślnie wskazują na `$HOME/zfs-snapshot-stats.log`, `$HOME/notify-fail.sh` i `$HOME/run`
  zamiast na odpowiedniki pod `/root`, który ma `0700`. Jawna zmienna środowiskowa nadal wygrywa.
  W configu `gen-cron.sh` z tego samego powodu ustaw w `[defaults]` `repo_dir`, `notify_script`,
  `warn_script`, `digest_script` i `cron_log`.

  ```bash
  bash deploy.sh --backup-user=zfsbackup                        # default datasets
  bash deploy.sh --backup-user=zfsbackup --datasets="rpool/data tank/vm"
  ```

## Przykłady z praktyki

### 1. Od zera do działającego harmonogramu hourly/daily z ręcznie pisanym configiem

To jest droga ręczna; normalna droga to `zfs-backup.sh` (zob.
[WDROZENIE-PROXMOX.md](WDROZENIE-PROXMOX.md)).

```bash
# On the new host, as root:
bash deploy.sh

# Write /root/scripts/zfs-snapshot-all/jobs.$(hostname -s).conf (see the template
# example under gen-cron.sh), then:
cd /root/scripts/zfs-snapshot-all
./gen-cron.sh -c "jobs.$(hostname -s).conf"           # review the generated block
./gen-cron.sh -c "jobs.$(hostname -s).conf" --install # install it
crontab -l                                            # confirm the managed block landed
./gen-cron.sh -c "jobs.$(hostname -s).conf" --reconcile  # does every dataset have a send job?
```

`gen-cron.sh` już dodał `-A` do zdalnych linii wysyłki i odrzucił każde `-f`/`-n` wpisane do
`flags`. Sprawdzenia świeżości dla każdego szczebla, który ustawił `monitor_warn`/`monitor_crit`,
jadą w tym samym bloku crontaba.

### 2. Zdalna wysyłka z kompresją, autotune i zamrażaniem gościa

Dysk VM, replikowany na zdalny host, z zamrożeniem gościa (quiesce) dla czystego obrazu na
konkretny moment:

```bash
./snapsend.sh -q agent -A rpool/data/vm-107-disk-0 backup@offsite.example:tank/backups/src-a
```

`-A` mierzy prawdziwe łącze do `offsite.example` i kompresowalność tego datasetu, zanim zdecyduje,
czy kompresować. `-q agent` zamraża VM 107 przez jego qemu-guest-agent dokładnie na czas wywołania
`zfs snapshot` i odmraża go, zanim ruszy transfer, więc zamrożenie nigdy nie nakłada się na
(potencjalnie znacznie dłuższą) wysyłkę. Jeśli zamrożenie się nie powiedzie, migawka i tak zostaje
wykonana, nazwana `..._crash_...`, a przebieg kończy się kodem 8; dodaj `,strict`
(`-q agent,strict`), żeby zamiast tego odmówić.

### 3. Replikacja przez pobranie jako delegowany użytkownik nie-root

Na kolektorze jedno polecenie tworzy delegowane konto, deleguje mu cel, paruje ze źródłem
i instaluje zadania w crontabie tego konta:

```bash
./zfs-backup.sh --source=src-a:rpool/data --target=hdd/backups --local-user=zfsbackup --install
```

Klucze i przypięty klucz hosta są wymieniane przez parowanie, a nie ręcznie. Konto ma delegację
`zfs allow` na cel (i na wszystko, co zostanie pod nim później utworzone), więc odbiera przyrosty
bez roota, łącznie z zupełnie nową, wielopoziomową ścieżką celu; `-f` albo `-F` na zamontowanym
klonie nadal wymaga roota. Aby uruchomić zadanie ręcznie jako to konto, skopiuj polecenie silnika
z `crontab -l -u zfsbackup`: linia niesie potrzebne `-K` i `-k` i działa dokładnie tak, jak uruchamia ją cron.

### 4. Przetrwanie zmiany nazwy (dopasowanie po GUID)

```bash
./snapsend.sh -e tank/data backup/tank/data     # first sync: lands @a

zfs rename backup/tank/data@a backup/tank/data@archived   # admin tidies up the target
zfs snapshot tank/data@b

./snapsend.sh -e tank/data backup/tank/data     # exits 0
```

Szybka ścieżka oparta na nazwie nie znajduje dopasowania (cel nie ma migawki dosłownie o nazwie
`@a`), ale zapasowe dopasowanie po GUID rozpoznaje `@archived` jako tę samą migawkę według
tożsamości ZFS, więc pozostaje to prawdziwym przyrostem (`@archived` zostaje, `@b` jest dołączana),
a nie cofnięciem w stylu `-f`, które wymazałoby `@archived` z celu.

### 5. Wyjście z sytuacji, gdy migawka źródła została przycięta za wcześnie

```bash
./snapsend.sh -e tank/data backup/tank/data     # sync #1, bookmark refreshed for this target

zfs destroy tank/data@a                         # delsnaps.sh (or a human) prunes the source snapshot
zfs snapshot tank/data@c

./snapsend.sh -e tank/data backup/tank/data     # exits 0
```

Gdy `@a` zniknęła ze źródła, szybkie ścieżki po nazwie i po GUID nie znajdują nic wspólnego, ale
`find_bookmark_base()` odnajduje odświeżony bookmark `tank/data#tgt-<hash>`, której GUID zgadza się
z aktualną głową celu, i wysyła `-i <bookmark> @c` zamiast wracać do pełnej ponownej wysyłki.

### 6. Dwa niezależne harmonogramy lądujące w tym samym celu

```bash
./snapsend.sh -e -j hourly  tank/data backup/tank/data
./snapsend.sh -e -j offsite tank/data backup/tank/data
```

Bez `-j` dzieliłyby jeden lock (więc nakładanie się szeregowałoby się, a nie ścigało, co samo
w sobie jest poprawne) i jeden bookmark (więc ta, która ruszyła ostatnia, po cichu stałaby się
jedyną z ważną bazą przyrostu). Przy odrębnych tagach każde zadanie ma własny lock i własną
bookmark `tgt-<hash>`, więc na obu można polegać niezależnie.

### 7. Sprzątanie bookmarków po wycofanym celu

Trzy miesiące temu wycofano VM; jej bookmark na źródle od tamtej pory leży nietknięta. W configu:

```ini
[prune-bookmarks:tank/data]
schedule  = 0 4 * * 0
age       = -d30
recursive = yes
```

`gen-cron.sh --install` zamienia to w cotygodniowe `delsnaps.sh -B -R "tank/data" "tgt-" -d30`:
wszystko, co nie było odświeżane od 30 dni lub dłużej (z dużym zapasem ponad każdy realny cykl
backupu), jest przycinane.

### 8. Przerwany transfer wznawia się sam

Duża początkowa wysyłka na zdalny host urywa się w trakcie strumienia (chwilowy zanik sieci,
restart hosta):

```bash
./snapsend.sh tank/data user@host:backup/tank/data   # dies partway through
```

Cel zostaje z `receive_resume_token`. Nic nie trzeba robić ręcznie: *następne* zaplanowane
(albo ręczne) uruchomienie tego samego polecenia wykrywa token przez `get_resume_token()` i wznawia
przez `zfs send -t <token>`. Jeśli wznowienie nie powiedzie się 3 razy z rzędu, następne
uruchomienie czysto się poddaje (`zfs receive -A`, odrzucając wyłącznie utknięty stan częściowy)
i wraca do zwykłej wysyłki przyrostowej lub pełnej.

### 9. Przerzedzanie lat migawek bez wzorca do wieży GFS

Dataset jest migawkowany co godzinę od miesięcy bez prefiksu `-m`, więc przycinanie `delsnaps.sh`
oparte na wzorcu nie ma się czego uchwycić. Płaski prune według liczby potrzebowałby jednego
zadania na szczebel; `-G` zwija to w jedno:

```bash
# Preview first: how many would actually go, and does the shape look right?
./delsnaps.sh -n -G -R "hdd/backups" "" -H24 -D7 -W4 -M12 -Y3

# Looks right, run it for real:
./delsnaps.sh -G -R "hdd/backups" "" -H24 -D7 -W4 -M12 -Y3
```

Pusty wzorzec (`""`) dopasowuje każdą migawkę na zakresie; `-G` zmienia tylko to, co dzieje się
z tym dopasowanym zbiorem. Zamiast jednego płaskiego „zachowaj 50 najnowszych” wieża zachowuje 24
po jednej na godzinę, potem 7 po jednej na dzień zaraz za nimi, potem 4 po jednej na tydzień, 12 po
jednej na miesiąc i 3 po jednej na rok, przy czym każdy szczebel zaczyna tam, gdzie kończy się
pokrycie poprzedniego. Dataset, który naprawdę był migawkowany co godzinę przez cały czas, kończy
blisko sumy z liczby płaskiej tak czy owak; dataset o nieregularnej historii (seria dodatkowych
migawek jednego dnia, potem tydzień ciszy) dostaje dokładnie jedną ocalałą na każdy przedział,
którego dane faktycznie dosięgły, i tu oba schematy się rozchodzą, czasem znacznie. Przed
przełączeniem działającego zadania retencji z płaskich liczb na `-G` wykonaj próbę (dry-run)
**obu** i porównaj ich zbiory „would delete”: na nieregularnych danych wieża może zająć migawki,
których płaska liczba nigdy by nie ruszyła.
