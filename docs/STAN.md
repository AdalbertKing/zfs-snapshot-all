# STAN — bieżący stan projektu

Zastępuje `docs/PROJECT_STATUS.md` (zamrożony 2026-11-13). Najwyżej 150 linii.
Odświeżany raz na wydanie (`docs/project/WORKFLOW.md` W8, W9). Każda pozycja ma źródło;
pozycja bez dzisiejszego sprawdzenia jest tak oznaczona.

Stan na: 2026-11-18, `main` = `f3c17538`; kandydat 1.0.27 = `main` po scaleniu tego PR-a.

## Wydanie

| co | wartość | źródło |
|---|---|---|
| ostatnia wersja (wydana) | 1.0.26 (wydana 2026-11-17), zfsbackup `3ba55a8c`, release of `84e43d00` | `RELEASE-OF` w zfsbackup `main`, 2026-11-18 |
| kandydat, niewydany | 1.0.27: instalacja od zera (PVE 6.4 / Debian 10, czysty Debian 12): sonda awk (mawk), konto z kreatora, prawo zamrażania, właściciel `cron.log` (i komunikat, gdy `zfs-job.sh` nie może pisać logu), puste zamontowane lądowisko, zastane kopie w kreatorze i szacunek pełnej kopii bez podwójnego liczenia dzieci, ntfs-3g; `local-backup` odmawia źródła z dziećmi bez `--recursive`; konto bez własnego checkoutu kończone przez `--install`; PATH w zadaniach crona na ZFS przed 2.1 (U18); nieczytelny odczyt ZFS = odmowa (B01/B02 F1); okna przeglądania kopii i F4 (powroty, `..` na górze, kursor, Ctrl-G/Ctrl-W zamiast F8/F9 na F2 i F8 na F4, szybsze `..`, plan F9 bez ssh) | `CHANGELOG.md` `[1.0.27]` |
| co blokuje `publish.sh --push` | REV w stanie OPEN lub IMPLEMENTED; plik wysyłany na hosty bez złożonego zakresu recenzji | `release/review-gate.sh`, `release/coverage-gate.sh` |
| gotowość kandydata (W12.1) | REV-20261118-B01..B04 CLOSED (PR #1309, #1310); recenzent ogląda treść wydania raz, w tym PR; właściciel polecił publikację 2026-11-18 („sprawdź i publikuj”, W12.4) | ten PR |

## Recenzje

Kto ma ruch: job CI `ledger` w najnowszym biegu na `main`.

| REV | stan 2026-11-18 | źródło |
|---|---|---|
| REV-20261118-B01 (od zera P0: PR #1294; F1 fail-closed: #1306) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261118-B02 (`--recursive`, konto bez checkoutu: #1297; F1: #1306) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261118-B03 (PATH crona na ZFS przed 2.1: #1302) | CLOSED | `remote-suite.sh derive origin/main` |
| REV-20261118-B04 (okna przeglądania, F4: #1296, #1298, #1299, #1301, #1303) | CLOSED | `remote-suite.sh derive origin/main` |

## Hosty

Odczyt 1.0.26: 2026-11-18 21:21 UTC, `git log -1` w `/root/scripts/zfs-snapshot-all` (root), tylko lab.

| host | rola | wersja | sprawdzone |
|---|---|---|---|
| pve9 (192.168.28.99) | lab, host suit | checkout deweloperski, nie wydanie | tak |
| pve9b (192.168.28.98) | lab | `3ba55a8` (root) | tak |
| pve10 (192.168.28.97) | lab | `3ba55a8` (root) | tak |
| pve11 (192.168.28.96) | lab | `3ba55a8` (root) | tak |
| pve13 (192.168.28.95), pve14 (192.168.28.94) | lab od zera (Debian 10 / 12) | gałęzie testowe z lokalnego bundla, nie wydanie | tak |
| site-A pve1, pve2 | produkcja | — | nie dziś |
| Site-B pve0, pve1 | produkcja | — | nie dziś |
| PAGOK (192.168.1.11) | produkcja, PVE 6.4 / ZFS 2.0.7 | 1.0.26; każde zadanie crona konta rc=1 (U18) do aktualizacji na 1.0.27 | odczyt sesji wdrożeniowej 2026-11-18 |
| trzecia firma | produkcja, osobny projekt | — | nie |

Konta `zfsbackup` na labie nie odczytano: z roota git odmawia („dubious ownership”). Żaden odczytany host nie ma blokady aktualizacji (`update-hold`).

## Znane czerwone

Brak nowych. Baterie pve9 na głowach PR-ów tej wersji: #1306 `ce5fbafd` 12 suit rc 0, #1302 `b48e6e9b` 20 suit rc 0, #1303 `d907932e` 13 suit rc 0 (2026-11-18); `evalfree` był czerwony od 1.0.26 (naprawione w #1302). Otwarta para „P -R -e over scaffolding” w `test/snapsend` (W7): `snapsend` nie był w tej baterii; ostatni pełny bieg 494/0 na `ac79309d` (2026-11-15).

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
