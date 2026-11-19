# STAN — bieżący stan projektu

Zastępuje `docs/PROJECT_STATUS.md` (zamrożony 2026-11-13). Najwyżej 150 linii.
Odświeżany raz na wydanie (`docs/project/WORKFLOW.md` W8, W9). Każda pozycja ma źródło;
pozycja bez dzisiejszego sprawdzenia jest tak oznaczona.

Stan na: 2026-11-19, `main` = `cbcf59f7`; kandydat 1.0.28 = `main` po scaleniu tego PR-a.

## Wydanie

| co | wartość | źródło |
|---|---|---|
| ostatnia wersja (wydana) | 1.0.27 (wydana 2026-11-18), zfsbackup `097a0f2d`, release of `b495dc68` | `RELEASE-OF` w zfsbackup `main`, 2026-11-19 |
| kandydat, niewydany | 1.0.28: `install.sh` -- pierwsza instalacja jednym poleceniem (git, klon, `deploy.sh --backup-user=zfsbackup`; `--check` bez zmian; `--move-old` odsuwa stare skrypty i przepina crontab roota); README dev z adresem `zfsbackup.git`; test kreatora niezależny od kont hosta (PR #1312) | `CHANGELOG.md` `[1.0.28]` |
| co blokuje `publish.sh --push` | REV w stanie OPEN lub IMPLEMENTED; plik wysyłany na hosty bez złożonego zakresu recenzji | `release/review-gate.sh`, `release/coverage-gate.sh` |
| gotowość kandydata (W12.1) | REV-20261119-B01 (paczka PR #1312) zgłoszony, czeka na recenzenta; bateria pve9 `d7cfcf3a`: impact, install, release rc 0, tui 521/2 (kolejność przypadku kontrolnego); po poprawce `a2901615`: `tui` 523/0, `install` 29/0; właściciel polecił publikację 2026-11-19 („publikuj 1.0.28”, W12.4) | ten PR |

## Recenzje

Kto ma ruch: job CI `ledger` w najnowszym biegu na `main`.

| REV | stan 2026-11-18 | źródło |
|---|---|---|
| REV-20261118-B01 (od zera P0: PR #1294; F1 fail-closed: #1306) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261118-B02 (`--recursive`, konto bez checkoutu: #1297; F1: #1306) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261118-B03 (PATH crona na ZFS przed 2.1: #1302) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261118-B04 (okna przeglądania, F4: #1296, #1298, #1299, #1301, #1303) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261119-B01 (`install.sh`, README, izolacja testu tui: PR #1312) | IMPLEMENTED (zgłoszony tym PR-em) | `docs/internal/reviews/responses/REV-20261119-B01.md` |

## Hosty

Odczyt 1.0.27: 2026-11-19 18:45 UTC, `git log -1` w `/root/scripts/zfs-snapshot-all` (root), tylko lab.

| host | rola | wersja | sprawdzone |
|---|---|---|---|
| pve9 (192.168.28.99) | lab, host suit | checkout deweloperski, nie wydanie | tak |
| pve9b (192.168.28.98) | lab | `097a0f2` (root) | tak |
| pve10 (192.168.28.97) | lab | `097a0f2` (root) | tak |
| pve11 (192.168.28.96) | lab | `097a0f2` (root) | tak |
| pve13 (192.168.28.95), pve14 (192.168.28.94) | lab od zera (Debian 10 / 12) | gałęzie testowe z lokalnego bundla, nie wydanie | tak |
| site-A pve1, pve2 | produkcja | — | nie dziś |
| Site-B pve0, pve1 | produkcja | — | nie dziś |
| PAGOK (192.168.1.11) | produkcja, PVE 6.4 / ZFS 2.0.7 | 1.0.27 (`097a0f2`, root i konto zfsbackup); od 2026-11-18 23:29 wszystkie zadania crona rc=0 | odczyt 2026-11-19 |
| trzecia firma | produkcja, osobny projekt | — | nie |

Konta `zfsbackup` na labie nie odczytano: z roota git odmawia („dubious ownership”). Żaden odczytany host nie ma blokady aktualizacji (`update-hold`).

## Znane czerwone

Brak nowych. `tui` w CI był czerwony od 1.0.27 (4 przypadki kreatora zależne od konta `zfsbackup` na hoście; naprawione w #1312). Bateria pve9 `remote-battery.sh d7cfcf3a`: impact, install, release rc 0, tui 521/2 (kolejność przypadku kontrolnego, poprawione); `a2901615`: tui 523/0, install 29/0 (2026-11-19). Otwarta para „P -R -e over scaffolding” w `test/snapsend` (W7): `snapsend` nie był w tej baterii; ostatni pełny bieg 494/0 na `ac79309d` (2026-11-15).

## Otwarte

- Backlog: `docs/project/FINISZ-BACKLOG.md`.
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
