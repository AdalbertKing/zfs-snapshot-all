# STAN — bieżący stan projektu

Zastępuje `docs/PROJECT_STATUS.md` (zamrożony 2026-11-13). Najwyżej 150 linii.
Odświeżany raz na wydanie (`docs/project/WORKFLOW.md` W8, W9). Każda pozycja ma źródło;
pozycja bez dzisiejszego sprawdzenia jest tak oznaczona.

Stan na: 2026-11-17, `main` = `0d341c9d`; kandydat 1.0.26 = `main` po scaleniu tego PR-a.

## Wydanie

| co | wartość | źródło |
|---|---|---|
| ostatnia wersja (wydana) | 1.0.25 (wydana 2026-11-16), zfsbackup `18d10bcf`, release of `0c0d72f0` | `RELEASE-OF` w zfsbackup `main`, 2026-11-17 |
| kandydat, niewydany | 1.0.26: `add-replica` odmawia zaszyfrowanego datasetu bez załadowanego klucza bez `--raw`, także gdy `zfs list` nie odpowie (REV-20261117-B01 F1); stały licznik kroków kreatora; `<pool>` w GUI EN; tutorial 1.0.25 + porównanie z syncoid (PR #1284, #1285, #1286, #1289) | `CHANGELOG.md` `[1.0.26]` |
| co blokuje `publish.sh --push` | REV w stanie OPEN lub IMPLEMENTED; plik wysyłany na hosty bez złożonego zakresu recenzji | `release/review-gate.sh`, `release/coverage-gate.sh` |
| gotowość kandydata (W12.1) | REV-20261117-B01 CLOSED; bateria pve9 `remote-battery.sh 0d341c9d 0c0d72f0` (cała paczka): 11 suit, rc 0; recenzent ogląda treść wydania raz, w tym PR; wydanie po wyraźnym poleceniu właściciela dla tej wersji (W12.4) | ten PR |

## Recenzje

Kto ma ruch: job CI `ledger` w najnowszym biegu na `main`.

| REV | stan 2026-11-17 | źródło |
|---|---|---|
| REV-20261117-B01 (tutorial, add-replica, licznik kroków, `<pool>`: PR #1284-#1286, #1289) | APPROVED na `722c4134`, CLOSED (PR #1290, #1291) | `docs/internal/reviews/closures/REV-20261117-B01.md` |
| REV-20261116-B02 (U1, D1: PR #1270, #1277) | CLOSED na `0d373f28` | `remote-suite.sh derive origin/main` |
| REV-20261116-B03 (statystyka w mailu: PR #1271, #1273) | CLOSED na `94670a46` | `remote-suite.sh derive origin/main` |

## Hosty

Odczyt 1.0.25: 2026-11-17 14:23 UTC, `git log -1` w `/root/scripts/zfs-snapshot-all` (root), tylko lab.

| host | rola | wersja | sprawdzone |
|---|---|---|---|
| pve9 (192.168.28.99) | lab, host suit | checkout deweloperski, nie wydanie; VM 109 na pve2 stała wyłączona od 2026-11-12 23:26 (nieudany shutdown), uruchomiona 2026-11-17 | tak |
| pve9b (192.168.28.98) | lab | `18d10bc` (root) | tak |
| pve10 (192.168.28.97) | lab | `18d10bc` (root) | tak |
| pve11 (192.168.28.96) | lab | `18d10bc` (root) | tak |
| site-A pve1, pve2 | produkcja | — | nie dziś; ostatni odczyt `7d3d91c` (1.0.24) 2026-11-16 |
| Site-B pve0, pve1 | produkcja | — | nie dziś |
| trzecia firma | produkcja, osobny projekt | — | nie |

Konta `zfsbackup` na labie nie odczytano: z roota git odmawia („dubious ownership”). Żaden odczytany host nie ma blokady aktualizacji (`update-hold`).

## Znane czerwone

Brak nowych. Bateria pve9 `test/remote-battery.sh 0d341c9d 0c0d72f0` (cała paczka): 11 suit, rc 0 (2026-11-17). Otwarta para „P -R -e over scaffolding” w `test/snapsend` (W7): `snapsend` nie był w tej baterii; ostatni pełny bieg 494/0 na `ac79309d` (2026-11-15).

## Otwarte

- Backlog: `docs/project/FINISZ-BACKLOG.md`.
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
