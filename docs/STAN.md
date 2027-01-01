# STAN — bieżący stan projektu

Zastępuje `docs/PROJECT_STATUS.md` (zamrożony 2026-11-13). Najwyżej 150 linii.
Odświeżany raz na wydanie (`docs/project/WORKFLOW.md` S9). Każda pozycja ma źródło;
pozycja bez dzisiejszego sprawdzenia jest tak oznaczona.

Stan na: 2026-12-31, 1.0.87 wydane 2026-12-30 (zfsbackup d312177, dev cae69209; REV-20261230-B52 APPROVED). Wcześniejsze wydania i ich odczyty: `CHANGELOG.md`, `docs/project/OWNER-DECISIONS.md`, historia tego pliku w git.

## Wydanie

| co | wartość | źródło |
|---|---|---|
| ostatnia wersja (wydana) | 1.0.89 (wydana 2027-01-01), zfsbackup `61cc178` (dev `240cf85c`): B54 strażnik przyrostu bierze datasety ze wspólnej listy zadań, a jeden zły config nie wyłącza pilnowania reszty. Odczyt 2027-01-01 po 22:15: 7 hostów produkcyjnych na tej wersji (site-A pve1 i pve2, Site-B pve0 i pve1, trzy dalsze firmy), trzy nieodczytane (klucz hosta); lab .96 i .98 też, .92 niezaktualizowany (pełny dysk) | `CHANGELOG.md`, wynik publikacji 2027-01-01, `RELEASE-OF` na hostach |
| co blokuje `publish.sh --push` | REV w stanie OPEN lub IMPLEMENTED; plik wysyłany na hosty bez złożonego zakresu recenzji; od 1.0.43 także pozycje pod `[Unreleased]` w CHANGELOG albo brak nowego nagłówka wersji | `release/review-gate.sh`, `release/coverage-gate.sh`, `release/publish.sh` |
| w toku | audyt Fable 2026-12-04, przebudowa „żadnych ukrytych szablonów” (A-B62..A-B66, #1494-#1498, scalone, niewydane): zmiana tabeli szczebli = relacja „bez szablonu” (`PROFILE` puste; #94 `TIERS_EDITED` wycofane); kreator zakłada relację z widocznego szablonu, a „Ręcznie”, retencja źródła i krótka retencja idą po utworzeniu przez `set-tiers`; import bez szablonu pomocniczego w rekordzie. Stare pliki `relacja-*`/`*-src*` na hostach zostają (usunięcie relacji ich nie kasuje) -- sprzątanie za zgodą. 05.12: recenzent 21 paczek APPROVED (B03 z 03.12 i 20 z B50-B78), 7 CHANGES-REQUIRED (#1516); poprawki B51 B54 B56 B69 B75 B76 B77 w PR #1517 | `CHANGELOG.md` `[Unreleased]` „Audit 2026-12-04”; odpowiedzi `REV-20261204-B62`..`B66`, `B51`..`B77` |
| REV-20261128-B01 po wydaniu | RISK-ACCEPTED na `61ddcbdc` (W15): znana luka -- wyścig w `name_hold_state` (`zfs get guid`, potem `zfs holds`, osobne wywołania) | `docs/project/OWNER-DECISIONS.md`, job CI `ledger` |
| REV-20261202-B03 po wydaniu | RISK-ACCEPTED na `4a5f55cc`: znana luka -- konto usunięte ręcznie (`userdel`), a jego UID dostaje nowe konto: nowe konto czyta stare rekordy relacji do najbliższego deployu; reguła: najpierw `deploy --leave` albo deploy | `docs/project/OWNER-DECISIONS.md`, issue #1383 |

## Recenzje

Kto ma ruch: NIE ten plik (odświeżany raz na wydanie). Tylko issue #1383 „Review ledger — whose move”, które CI nadpisuje po każdym pushu na `main`.

| REV | stan | źródło |
|---|---|---|
| REV-20261118-B01 (od zera P0: PR #1294; F1 fail-closed: #1306) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261118-B02 (`--recursive`, konto bez checkoutu: #1297; F1: #1306) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261118-B03 (PATH crona na ZFS przed 2.1: #1302) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261118-B04 (okna przeglądania, F4: #1296, #1298, #1299, #1301, #1303) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261119-B01 (`install.sh`, README, izolacja testu tui: PR #1312) | CLOSED | job CI `ledger`, `main` `6fd626b5` |
| REV-20261122-B01 (`--smtp-relay`: PR #1321; F1/F2: #1323) | CLOSED | job CI `ledger`, `main` `6fd626b5` |
| REV-20261125-B01 (paczka 1.0.30: PR #1328-#1336; F1 nieudane `zfs release`: `8a9b011d`; runda 3: nazwy klientów w komentarzach `alert-digest.sh`, `f607fedd`) | APPROVED (runda 3, #1342) | `remote-suite.sh derive origin/main`, `60950485` |
| REV-20261125-B02 (1.0.31: etykiety migawek w F2, PR #1343) | APPROVED (#1346) | `remote-suite.sh derive origin/main`, `60950485` |
| REV-20261127-B01 (1.0.32: paczka P1, PR #1347; runda 2: #1350) | APPROVED (`622ddf80`) | `docs/internal/reviews/REV-20261127-B01.md` |
| REV-20261127-B02 (1.0.33: paczka P2, PR #1353, #1354; runda 2: #1358) | APPROVED (#1359) | `docs/internal/reviews/REV-20261127-B02.md` |
| REV-20261128-B01 (1.0.34: paczka P3, PR #1360; runda 4: #1371) | RISK-ACCEPTED (decyzja właściciela, `61ddcbdc`); bez dalszych rund | `remote-suite.sh derive origin/main`, `6897871d` |
| REV-20261128-B02 (1.0.35: paczka P4, PR #1380) | APPROVED (#1382) | issue #1383 |
| REV-20261129-B01, B02; REV-20261130-B01..B06; REV-20261201-B01..B08; REV-20261202-B01, B02, B04 | APPROVED | issue #1383, `main` `2969e6be`, 2026-12-02 |
| REV-20261202-B03 (1.0.42: ACL na UID konta, PR #1474) | RISK-ACCEPTED (`4a5f55cc`, decyzja właściciela #1476) | issue #1383, `main` `2969e6be`, 2026-12-02 |

## Hosty

Lab: wynik publikacji 1.0.69 (`f5e9efd`) i odczyt .94/.95 po `update-control.sh --self-update`, 2026-12-17. site-A: odczyt 1.0.55 (`6515312`), 2026-12-10. Site-B i Site-X: 2026-12-02 nieodczytane -- bez VPN Site-B nie odpowiada, a pod 192.168.1.11 klucz SSH hosta nie zgadza się z zapamiętanym (połączenie przerwane, nic nie zaakceptowano). site-A pve2: od startu 26 dni temu `pve-firewall`, `pve-guests`, `pve-ha-crm`, `pve-ha-lrm` w stanie failed (przy starcie brak dostępu do konfiguracji klastra); kworum jest; poza zfsbackup, nie ruszane.

| host | rola | wersja | sprawdzone |
|---|---|---|---|
| pve9 (192.168.28.99) | lab, host suit | nie odpowiada (2026-12-12; 2026-12-14 ping i SSH bez odpowiedzi); suity, bateria i publikacja przez .92 (`REMOTE_SUITE_HOST`, `PUBLISH_HOST`) | 2026-12-14 |
| pve9b (192.168.28.98) | lab | `f5e9efd` (root i konto, wynik publikacji 1.0.69) | 2026-12-17 |
| pve10 (192.168.28.92, do 2026-12-10 .97) | lab, zastępczy host suit | `f5e9efd` (root i konto, wynik publikacji 1.0.69; cloud-init wyłączony) | 2026-12-17 |
| pve11 (192.168.28.96) | lab | `f5e9efd` (root i konto, wynik publikacji 1.0.69; dysk / 8G od 2026-12-10) | 2026-12-17 |
| lab-pve9 (192.168.28.95, PVE 9.3.1, ZFS 2.4.4, repliki vac1/vac2), lab-deb-a (192.168.28.94, Debian 13) | lab | `f5e9efd` (`update-control.sh --self-update`: rc 0, root na f5e9efd, wydanie 1.0.69; .94 bez checkoutu konta) | 2026-12-17 |
| site-A pve1, pve2 | produkcja | `9a96504` (1.0.79, checkout roota; konto nieodczytane) | 2026-12-23 |
| Site-B pve0, pve1 | produkcja | `4e339e4` (1.0.80, checkout roota; konto nieodczytane); pvesr 100-0 i 106-0 włączone 2026-11-29 | 2026-12-25 |
| Site-X (192.168.1.11) | produkcja, PVE 6.4 / ZFS 2.0.7 | `6403fa3` (root i konto zfsbackup), deploy rc 0 | 2026-12-01 |
| trzecia firma | produkcja, osobny projekt | — | nie |

Wersje 1.0.63: .92/.96/.98 root i konto z odczytu publikacji; .94/.95 root z `update-control.sh --self-update`, konta z deploy rc 0 (ich `git log` nieodczytany), 2026-12-14. Blokadę aktualizacji na pve10 zdjęto 2026-11-25 (`update-control.sh --resume-updates`).

## Znane czerwone

Brak nowych. Bateria pve9 `remote-battery.sh 6fd626b5 14976742` (zmiany od 1.0.28, 2026-11-22): 10 suit, rc 0 -- alertmail 238/0, awkcompat 1/0, draftscope 70/0, join 102/0, joinmanifest 58/0, joinremote 12/0, pause 83/0, quiescehelper 130/0, restoregrant 211/0, selfupdate 83/0. Otwarta para „P -R -e over scaffolding” w `test/snapsend` (W7): `snapsend` nie był w tej baterii; ostatni pełny bieg 494/0 na `ac79309d` (2026-11-15).

## Otwarte

- To jest lista właściciela (WORKFLOW S4.3): nowe pozycje tylko tutaj, jedna linia każda. Starszy backlog
  trybu FINISZ (10.2026): `docs/project/FINISZ-BACKLOG.md`.
- Moduł replik (A10): R2 w labie zrobiona 2026-12-30; R3 trwa od 2026-12-31 na jednej replice jednego serwera produkcyjnego
  (ocena po drugiej wymianie dysku, ok. 2027-01-12). R5: przygotowanie bez wdrożenia na słowo z 2026-12-31. R4 (taśma): osobne słowo.
- Wykomentowana linia crona ze ścieżką naszego skryptu hosta, gdy czynnej brak: `deploy.sh` bierze komentarz za istniejącą linię,
  odmawia i nie zakłada nowej (`cron_block_adopt_line`; od dawna, znalezione testem 2026-12-31).
- Bieg, który dokańcza przerwaną kopię, kończy się rc 0 i liczy dysk jako świeży, a nowsze migawki tego datasetu bierze dopiero
  następny bieg (silnik, oba moduły repliki; lab 2026-12-30). W oknie zamrożenia (quiesce) bierze je ten sam bieg.
- Dysk wymienny wyjęty w trakcie kopii: ZFS wstrzymuje pulę, `zfs recv` wisi do restartu, a `sync` też zawisa, więc potrzebny
  jest twardy restart (lab .95, ZFS 2.4.4, 2026-12-30). Nadzór świeżości zgłasza STALLED.
- Kopia dysku VM na kolektorze jest zwykłym urządzeniem hosta. Na Debianie z `lvm2` i `mdadm`, bez filtra `zd*`, host sam
  uruchomił LVM i RAID gościa (lab 2026-12-27, projekt A8); PVE 9.3 z domyślnym filtrem nie. Osłona: do decyzji.
- `zfs-restore.sh:4992` porównuje GUID w awk jak liczbę (ta sama klasa co REV-20261229-B48 F2): dwa bardzo bliskie GUID uzna
  za jeden. To kontrola po odtworzeniu; dwa trafienia odmawiają potwierdzenia (z kodu, nieodtworzone).
- Zgrupowana linia wysyłki albo porządków z bardzo wieloma datasetami może przekroczyć limit crona (998 bajtów):
  instalacja odmówi i nazwie linię, ale sama jej nie podzieli (#Z20261224-1, przegląd 2026-12-24).
- Strażnik przyrostu czyta plik werdyktów źródła bez sprawdzenia, kto jest jego właścicielem i kto może go
  zapisać (REV-20261223-B43 N1); źródło sprawdza to przy zapisie.
- Na ZFS 2.4.4 `delsnaps.sh` przy trwającym `zfs send -I` kończy się kodem 1 zamiast pominąć migawki „w użyciu”
  (`test/delsnaps` #47, lab .95, tak samo na `main` 4c9a35ce, 2026-12-23); niczego nie usuwa. Na 2.1.11 przechodzi. Przyczyna niezbadana.
- Strażnik pojemności liczy dataset wyłączony z repliki przez `-X` jako jej źródło: nie ma on kotwicy, więc strażnik nic
  w nim nie usuwa; przy replice wymiennej alert radzi włożyć dysk, co nie pomoże (REV-20261222-B42, z kodu).
- Dwie repliki na jednym dysku wymiennym: wycofanie dysku z jednej usuwa na wspólnych źródłach także kotwice drugiej
  (`add-replica` bierze każdą `#med-<guid>-`, od 1.0.76; z kodu, nieuruchamiane).
- `deploy.sh --leave` nie usuwa `/etc/logrotate.d/zfs-snapshot-all-<konto>` (robi to tylko `--uninstall`,
  deploy.sh:5538); brak wykrywania osieroconych wpisów.
- ZFS na czystym Debianie nie jest automatyzowany: `deploy.sh` próbuje tylko `zfsutils-linux` (deploy.sh:5784);
  bez `contrib`, `zfs-dkms`, `linux-headers`, kontroli Secure Boot.
- Site-B: pvesr 100-0 i 106-0 włączone ponownie 2026-11-29 po końcu pierwszej kopii repliki `weekly-rotate`
  (blokada celu pvesr; poprawka silnika wydana w 1.0.32). Sprzątanie `@recv-…` w tym odświeżeniu niesprawdzone.
- Site-B 2026-12-02: `rpool/data` wyjęte ze źródeł repliki `weekly-rotate` (za zgodą właściciela, #46c). Stare
  `replica/rpool/data` (565G) zostaje na nośniku do osobnej zgody. Pierwszy bieg po zmianie (22:00) nieodczytany.
- scenarios S16 niestabilny na .92: 4 porażki na 30 przebiegów od 2026-12-08 (run 2 rc 1, hold zostaje, S7 za nim);
  przyczyna nieznana; od c163dabd test przy porażce wypisuje log silnika, tokeny, holdy i żywe send/recv (B38 F5).
- Po 1.0.27: odmowa B02 bez komunikatu ZFS; ręczne `gen-cron.sh --install` dla konfiguracji konta wpisuje ścieżki roota; ekrany F4 w tutorialu nieaktualne.
- SPROSTOWANIE 2026-11-15: awaria repliki z 2026-11-14 (poprawka pvesr w 1.0.23) była u trzeciej firmy (osobny projekt),
  nie na Site-B (źródło: HANDOFF `2026-11-09-usb-media`, sekcja 6a). Na Site-B `pvesr list` (20:40 CET) pokazuje
  zadania 100-0 i 106-0 z pve1 na pve0 oraz 101-0 z Enabled=No; żadnego dla VM 102/105. Odpowiedzi
  REV-20261115-198 i REV-20261115-B01 oraz pliki recenzenta tych REV (zamknięte) nazywają Site-B; zostają bez
  zmian, ten wpis je prostuje (E134).
- Dowody wydania 1.0.25: U1 na żywo na labie 2026-11-16 (pve10 na `2e216afe`, relacja `u1t` z pve11): przy
  odciętym źródle `delete-relation` zapisał znacznik i stanął, `--uninstall --yes` odmówił i nic nie zmienił, rekord
  bez pola też blokował; po przywróceniu źródła `delete-relation` zrobił `--leave` na pve11 i usunął rekord, plan
  `--uninstall` bez blokad. Statystyka w mailu (B03) bez przejścia na żywo w tej rundzie.
- pve9b: po zaoraniu pve10 zostaje ręcznie `deploy.sh --leave=pve10` (10.98.0.2 nie odpowiadał, 2026-11-16).
- Porządek na GitHubie zrobiony 2026-11-16: repo dev prywatne, stare zfsbackup -> `zfsbackup-archive`
  (prywatne), nowe publiczne zfsbackup od `7d3d91ca`; wszystkie hosty przejęły nową historię (lab, site-A, Site-B).
- Tutorial `docs/tutorial/index.html` odświeżony 2026-11-17 na 1.0.25 (zrzuty PL+EN z labu, nowe kreatory,
  odzysk z lustra, replika); w `main` po scaleniu, w `zfsbackup` dopiero z wydaniem. Na labie zostały relacje
  testowe z tych zrzutów: pve10 `pve9b`, `lokalna-hdd-lab`, `pve11` (lustro) i replika `sejf-a` (`--exclude-child=/enc`).
- pve10 (.92) 2026-12-16: replika `sejf-a` zwolniona (`zpool export replab` i `media-detach sejf-a`,
  wynik `already_gone`). VM 111 ma dwa dyski testowe (scsi3 B25TEST01, scsi4 B25TEST02) pod
  replikę testową `b25t` (hdd/solab, dwa dyski, co miesiąc).
