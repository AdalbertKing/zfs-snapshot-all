# STAN — bieżący stan projektu

Zastępuje `docs/PROJECT_STATUS.md` (zamrożony 2026-11-13). Najwyżej 150 linii.
Odświeżany raz na wydanie (`docs/project/WORKFLOW.md` W8, W9). Każda pozycja ma źródło;
pozycja bez dzisiejszego sprawdzenia jest tak oznaczona.

Stan na: 2026-11-27, `main` = `efee0e98`; kandydat 1.0.33 = `main` po scaleniu tego PR-a.

## Wydanie

| co | wartość | źródło |
|---|---|---|
| ostatnia wersja (wydana) | 1.0.32 (wydana 2026-11-27), zfsbackup `d16b5f4` (`RELEASE-OF` `af4a4c26`): paczka P1 -- pierwsza kopia lustra od najnowszej migawki, prune odracza zajętą migawkę, alarmy strażnika w temacie, `[BEZ FIRMY]`, reguła udev bez zvoli (PR #1347, #1350) | `CHANGELOG.md` `[1.0.32]`; SHA z wyniku publikacji 2026-11-27 |
| kandydat, niewydany | 1.0.33 (paczka P2, PR #1353, #1354): F2 czyta przebiegi w bezczynności, kolumny i zawijanie, prune bez źródła, F6 bajty i kolumna Dysk; kreator repliki: jedno okno „Co ma być na dysku repliki?”; F2 prune źródła przy znaczniku `(a+b)`; linia crona zostaje na miejscu („added” tylko przy nowej); `--unpair` podaje `rmdir` katalogu bramki; `--email` przy istniejącej konfiguracji ostrzega; `--smtp-relay` pokazuje host i pyta | `CHANGELOG.md` `[1.0.33]` |
| co blokuje `publish.sh --push` | REV w stanie OPEN lub IMPLEMENTED; plik wysyłany na hosty bez złożonego zakresu recenzji | `release/review-gate.sh`, `release/coverage-gate.sh` |
| gotowość kandydata (W12.1) | REV-20261127-B02 runda 2 (werdykt CHANGES-REQUIRED na `efee0e98`: F1 obietnice kreatora repliki, F2 zapis bloku crona bez sprawdzania kroków) -- poprawki: PR #1357 i ten PR; pve10 na `aa74a6e3`: wszystkie suity z `impact.sh` zielone (draftscope 70/0, restoregrant 211/0, localbackup 204/0 jako `tester` -- jako root czerwone ze względu na środowisko, W7), `scenarios` 74/0; na końcu gałęzi `e49b63f3`: `cron` 317/0, `tui` 534/0; publikacja dopiero po APPROVED i słowie właściciela | ten PR |

## Recenzje

Kto ma ruch: job CI `ledger` w najnowszym biegu na `main`.

| REV | stan 2026-11-27 | źródło |
|---|---|---|
| REV-20261118-B01 (od zera P0: PR #1294; F1 fail-closed: #1306) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261118-B02 (`--recursive`, konto bez checkoutu: #1297; F1: #1306) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261118-B03 (PATH crona na ZFS przed 2.1: #1302) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261118-B04 (okna przeglądania, F4: #1296, #1298, #1299, #1301, #1303) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261119-B01 (`install.sh`, README, izolacja testu tui: PR #1312) | CLOSED | job CI `ledger`, `main` `6fd626b5` |
| REV-20261122-B01 (`--smtp-relay`: PR #1321; F1/F2: #1323) | CLOSED | job CI `ledger`, `main` `6fd626b5` |
| REV-20261125-B01 (paczka 1.0.30: PR #1328-#1336; F1 nieudane `zfs release`: `8a9b011d`; runda 3: nazwy klientów w komentarzach `alert-digest.sh`, `f607fedd`) | APPROVED (runda 3, #1342); zamknięcie = ruch recenzenta | `remote-suite.sh derive origin/main`, `60950485` |
| REV-20261125-B02 (1.0.31: etykiety migawek w F2, PR #1343) | APPROVED (#1346); zamknięcie = ruch recenzenta | `remote-suite.sh derive origin/main`, `60950485` |
| REV-20261127-B01 (1.0.32: paczka P1, PR #1347; runda 2: #1350) | APPROVED (`622ddf80`); zamknięcie = ruch recenzenta | `docs/internal/reviews/REV-20261127-B01.md` |
| REV-20261127-B02 (1.0.33: paczka P2, PR #1353, #1354; runda 2) | CHANGES-REQUIRED (werdykt: PR #1356) -> IMPLEMENTED po scaleniu tego PR-a | `docs/internal/reviews/responses/REV-20261127-B02.md` |

## Hosty

Odczyt 1.0.32: 2026-11-27, wynik publikacji i odczyt labu po publikacji; tylko lab.

| host | rola | wersja | sprawdzone |
|---|---|---|---|
| pve9 (192.168.28.99) | lab, host suit | checkout deweloperski, nie wydanie | tak |
| pve9b (192.168.28.98) | lab | `d16b5f4` (root i konto) | 2026-11-27 |
| pve10 (192.168.28.97) | lab | `d16b5f4` (root i konto) | 2026-11-27 |
| pve11 (192.168.28.96) | lab | `d16b5f4` (root i konto) | 2026-11-27 |
| pve13 (192.168.28.95), pve14 (192.168.28.94) | lab od zera (Debian 10 / 12) | pve14: `main` dev; pve13: gałąź testowa; pve14 ma postfix z `relayhost` dostawcy, bez SASL (test `--smtp-relay`) | 2026-11-22 |
| site-A pve1, pve2 | produkcja | — | nie dziś |
| Site-B pve0, pve1 | produkcja | — | nie dziś |
| PAGOK (192.168.1.11) | produkcja, PVE 6.4 / ZFS 2.0.7 | 1.0.27 (`097a0f2`, root i konto zfsbackup); od 2026-11-18 23:29 wszystkie zadania crona rc=0 | odczyt 2026-11-19 |
| trzecia firma | produkcja, osobny projekt | — | nie |

Wersje kont z wyniku publikacji i `lab-dev.sh off`, nie z osobnego `git log`. Blokadę aktualizacji na pve10 zdjęto 2026-11-25 (`update-control.sh --resume-updates`).

## Znane czerwone

Brak nowych. Bateria pve9 `remote-battery.sh 6fd626b5 14976742` (zmiany od 1.0.28, 2026-11-22): 10 suit, rc 0 -- alertmail 238/0, awkcompat 1/0, draftscope 70/0, join 102/0, joinmanifest 58/0, joinremote 12/0, pause 83/0, quiescehelper 130/0, restoregrant 211/0, selfupdate 83/0. Otwarta para „P -R -e over scaffolding” w `test/snapsend` (W7): `snapsend` nie był w tej baterii; ostatni pełny bieg 494/0 na `ac79309d` (2026-11-15).

## Otwarte

- Backlog: `docs/project/FINISZ-BACKLOG.md`.
- Site-B 2026-11-27: `pvesr disable 100-0` na pve1 (polecenie właściciela) -- pierwsza kopia repliki
  `weekly-rotate` na pve0 trzyma zajętą migawkę celu pvesr (`@recv-2791485-1`), każdy bieg pvesr padał.
  Włączyć (`pvesr enable 100-0`) i posprzątać `@recv-…` dopiero po końcu tej kopii, ze zgodą właściciela.
  Poprawka w silniku: paczka P1, wydana w 1.0.32.
- Po 1.0.29 (uwaga recenzenta REV-20261122-B01, nieblokująca): przy pustej kolejce mail testowy nadal pisze najpierw „LEFT THIS MTA”, a dopiero potem dokładniejsze UNKNOWN; poprawić przy następnej zmianie tego miejsca w `deploy.sh`.
- Po 1.0.27: komentarze w kodzie, które nadal opisują F8/F9 jako przełączniki widoku lub „inny dysk” (`tui/zfs-tui.py`, `test/tui/run.sh`; do przejrzenia); komentarz testu 67c („TWO”); odmowa B02 bez komunikatu ZFS; ręczne `gen-cron.sh --install` dla konfiguracji konta wpisuje ścieżki roota; ekrany F4 w tutorialu nieaktualne.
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
