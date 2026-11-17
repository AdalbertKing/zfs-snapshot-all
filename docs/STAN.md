# STAN — bieżący stan projektu

Zastępuje `docs/PROJECT_STATUS.md` (zamrożony 2026-11-13). Najwyżej 150 linii.
Odświeżany raz na wydanie (`docs/project/WORKFLOW.md` W8, W9). Każda pozycja ma źródło;
pozycja bez dzisiejszego sprawdzenia jest tak oznaczona.

Stan na: 2026-11-16, `main` = `2e216afe`; kandydat 1.0.25 = `main` po scaleniu tego PR-a.

## Wydanie

| co | wartość | źródło |
|---|---|---|
| ostatnia wersja (wydana) | 1.0.24 (wydana 2026-11-16), nowe publiczne zfsbackup `7d3d91ca` (jeden commit, drzewo wydania `518bc96`, release of `f72c77cd`) | `git ls-remote` zfsbackup, 2026-11-16 |
| kandydat, niewydany | 1.0.25: `--uninstall` odmawia przy niedokończonym `delete-relation` i przy usuniętym rekordzie bez dowodu (U1, REV-20261116-B02, PR #1270, #1277); instrukcja wdrożenia, krok 1: `--grant-datasets` (D1); statystyka w mailu z raportem (REV-20261116-B03, PR #1271, #1273) | `CHANGELOG.md` `[1.0.25]` |
| co blokuje `publish.sh --push` | REV w stanie OPEN lub IMPLEMENTED; plik wysyłany na hosty bez złożonego zakresu recenzji | `release/review-gate.sh`, `release/coverage-gate.sh` |
| gotowość kandydata (W12.1) | wszystkie REV CLOSED; `publish-via-pve9.sh --dry-run` na `2e216afe`: rc 0; recenzent ogląda treść wydania raz, w tym PR; wydanie po wyraźnym poleceniu właściciela dla tej wersji (W12.4) | ten PR |

## Recenzje

Kto ma ruch: job CI `ledger` w najnowszym biegu na `main`.

| REV | stan 2026-11-16 | źródło |
|---|---|---|
| REV-20261116-B02 (U1, D1: PR #1270, #1277) | CLOSED na `0d373f28` | `remote-suite.sh derive origin/main` |
| REV-20261116-B03 (statystyka w mailu: PR #1271, #1273) | CLOSED na `94670a46` | `remote-suite.sh derive origin/main` |

## Hosty

Odczyt 1.0.24: 2026-11-16 20:00 CET (zegary labu 19:00 UTC), `git log -1` w `/root/scripts/zfs-snapshot-all` (root) i w checkoucie konta `zfsbackup`.

| host | rola | wersja | sprawdzone |
|---|---|---|---|
| pve9 (192.168.28.99) | lab, host suit | checkout deweloperski, nie wydanie; klon dev po ssh kluczem tylko do odczytu | tak |
| pve9b (192.168.28.98) | lab | `7d3d91c` (root) | tak |
| pve10 (192.168.28.97) | lab | `7d3d91c` (root); zainstalowany od zera z publicznego zfsbackup 2026-11-16 | tak |
| pve11 (192.168.28.96) | lab | `7d3d91c` (root) | tak |
| site-A pve1 (192.168.28.9) | produkcja | `7d3d91c` (root i konto) | tak |
| site-A pve2 (192.168.28.8) | produkcja | `7d3d91c` (root i konto) | tak |
| Site-B pve0 (192.168.11.10) | produkcja | — | nie: brak połączenia 20:00 CET (ssh timeout); ostatni odczyt `7d3d91c` przy przełączeniu repo 2026-11-16 |
| Site-B pve1 (192.168.11.11) | produkcja | — | nie: jak wyżej |
| trzecia firma | produkcja, osobny projekt | — | nie |

Konta `zfsbackup` na labie nie odczytano: z roota git odmawia („dubious ownership”). Żaden odczytany host nie ma blokady aktualizacji (`update-hold`).

## Znane czerwone

Brak nowych. Bateria pve9 (`test/remote-battery.sh`): 20 suit, rc 0 na `0d373f28` (2026-11-16); CI zielone na PR #1277. Otwarta para „P -R -e over scaffolding” w `test/snapsend` (W7): `snapsend` nie był w tej baterii; ostatni pełny bieg 494/0 na `ac79309d` (2026-11-15).

## Otwarte

- Backlog: `docs/project/FINISZ-BACKLOG.md`.
- SPROSTOWANIE 2026-11-15: awaria repliki z 2026-11-14 (poprawka pvesr w 1.0.23) była u trzeciej firmy (osobny projekt),
  nie na Site-B (źródło: HANDOFF `2026-11-09-usb-media`, sekcja 6a). Na Site-B `pvesr list` (20:40 CET) pokazuje
  zadania 100-0 i 106-0 z pve1 na pve0 oraz 101-0 z Enabled=No; żadnego dla VM 102/105. Odpowiedzi
  REV-20261115-198 i REV-20261115-B01 oraz pliki recenzenta tych REV (zamknięte) nazywają Site-B; zostają bez
  zmian, ten wpis je prostuje (E134).
- Dowody kandydata 1.0.25: U1 na żywo na labie 2026-11-16 (pve10 na `2e216afe`, relacja `u1t` z pve11): przy
  odciętym źródle `delete-relation` zapisał znacznik i stanął, `--uninstall --yes` odmówił i nic nie zmienił, rekord
  bez pola też blokował; po przywróceniu źródła `delete-relation` zrobił `--leave` na pve11 i usunął rekord, plan
  `--uninstall` bez blokad. Statystyka w mailu (B03) bez przejścia na żywo w tej rundzie.
- pve9b: po zaoraniu pve10 zostaje ręcznie `deploy.sh --leave=pve10` (10.98.0.2 nie odpowiadał, 2026-11-16).
- Porządek na GitHubie zrobiony 2026-11-16: repo dev prywatne, stare zfsbackup -> `zfsbackup-archive`
  (prywatne), nowe publiczne zfsbackup od `7d3d91ca`; wszystkie hosty przejęły nową historię (lab, site-A, Site-B).
- Tutorial `docs/tutorial/index.html` odświeżony 2026-11-17 na 1.0.25 (zrzuty PL+EN z labu, nowe kreatory,
  odzysk z lustra, replika); w `main` po scaleniu, w `zfsbackup` dopiero z wydaniem. Na labie zostały relacje
  testowe z tych zrzutów: pve10 `pve9b`, `lokalna-hdd-lab`, `pve11` (lustro) i replika `sejf-a` (`--exclude-child=/enc`).
